-- Check generation, cancellation, and cleanup in the isolated Factorio
-- profile created by tools/stability_check.py.
local P = require("__MOD__/scripts/pipeline")
local Compact = require("__MOD__/scripts/compact")
local Jobs = require("__MOD__/scripts/jobs")
local Piper = require("__MOD__/scripts/piper")
local Supply = require("__MOD__/scripts/supply")
local Layout = require("__MOD__/scripts/layout")
local Metrics = require("__MOD__/scripts/metrics")
local Protos = require("__MOD__/scripts/protos")
local Router = require("__MOD__/scripts/router")
local Verify = require("__MOD__/scripts/verify")
local has_supply_belts, SupplyBelts = pcall(require, "__MOD__/scripts/supply_belts")
local report = { status = "running", checks = {}, stage = "setup" }
local callbacks, stage = {}, "setup"
local force, lab, args, small_id, cancel_id, cancel_tick, cancel_out
local fluid_fixture, mixed, summary_job, overlap
local output_fixtures, output_started = {}, nil

local function write()
	helpers.write_file("stability.json",
		helpers.table_to_json(report), false)
end

local function check(name, ok, detail)
	report.checks[#report.checks + 1] = { name = name, ok = ok and true or false,
		detail = detail and tostring(detail) or nil }
	if not ok then report.status = "failed" end
end

local function finish()
	local all = true
	for _, c in ipairs(report.checks) do all = all and c.ok end
	report.status = all and "passed" or "failed"
	report.finished_tick = game.tick
	stage = "done"
	write()
end

remote.add_interface("stability", {
	done = function(id, out)
		local f = callbacks[stage]
		if f then f(id, out) end
	end,
})

local function shallow(t)
	local o = {}
	for k, v in pairs(t) do o[k] = v end
	return o
end

local function clean_area()
	return #lab.find_entities_filtered{ force = force, area = {
		left_top = { x = -2048, y = -2048 },
		right_bottom = { x = 2048, y = 2048 } } }
end

local function check_external_fluid_network()
	-- A blocked inlet cannot tunnel through a closer, unrelated underground mouth.
	assert(lab.create_entity{name="pipe", position={6.5, 6.5}, force=force})
	local consumer = assert(lab.create_entity{name="pipe", position={7.5, 6.5}, force=force})
	assert(lab.create_entity{name="pipe-to-ground", position={4.5, 6.5},
		direction=defines.direction.west, force=force})
	local port = {type="fluid", name="water", x=6, y=6}
	local bs = {area={left_top={x=4,y=4}, right_bottom={x=8,y=8}},
		plan={placed=3, supply_ports={port}, blocked={{x=6,y=5},{x=6,y=7},{x=5,y=6}}}}
	local ok, err = pcall(Supply.decorate, {force=force}, bs, lab)
	local restored = lab.find_entity("pipe", {6.5,6.5})
	check("reject-stolen-underground-inlet", not ok and tostring(err):find("No free external pipe",1,true)
		and restored and restored.get_fluid_segment_id(1) == consumer.get_fluid_segment_id(1)
		and port.x == 6 and bs.plan.placed == 3, err)
	for _, e in pairs(lab.find_entities_filtered{area={{-6,4},{9,9}},force=force}) do e.destroy() end

	local machine = assert(lab.create_entity{
		name="chemical-plant", position={15.5,20.5}, force=force, recipe="sulfuric-acid"})
	local function port(name)
		for i = 1, machine.fluids_count do
			local filter = machine.get_fluid_filter(i)
			if filter and filter.name == name then
				local connection = machine.get_fluid_box_pipe_connections(i)[1]
				local pos = connection.target_position
				local stub = assert(lab.create_entity{name="pipe", position=pos, force=force})
				local dx = pos.x < 14.5 and -1 or pos.x > 16.5 and 1 or 0
				local dy = pos.y < 19.5 and -1 or pos.y > 21.5 and 1 or 0
				local mouth = assert(lab.create_entity{name="pipe", force=force,
					position={pos.x+2*dx,pos.y+2*dy}})
				return {x=math.floor(mouth.position.x),y=math.floor(mouth.position.y)},
					{pos.x+dx,pos.y+dy}, stub, mouth
			end
		end
		error("missing fluid box for " .. name)
	end
	local input, input_gap, input_stub, input_mouth = port("water")
	input.name, input.type = "water", "fluid"
	local output, output_gap, output_stub, output_mouth = port("sulfuric-acid")
	output.fluid = "sulfuric-acid"
	local target = {kind="fluid", name="sulfuric-acid", rate=60}
	local check_args = {surface=lab, plan_surface=game.surfaces.nauvis, force=force,
		created={machine,input_stub,input_mouth,output_stub,output_mouth},
		built={area={left_top={x=6,y=11},right_bottom={x=25,y=30}},
			plan={supply_ports={input}, fluid_exports={output}}},
		result={missing={["fluid/water"]=60}}, targets={target}}
	local detached = Verify.check(check_args).groups.fluids
	check("fluid-verifier-rejects-disconnected-marked-input", detached.unsupplied > 0)
	check("fluid-verifier-rejects-disconnected-marked-output", detached.undrained > 0)
	local input_link = assert(lab.create_entity{name="pipe", position=input_gap, force=force})
	local output_link = assert(lab.create_entity{name="pipe", position=output_gap, force=force})
	local attached = Verify.check(check_args).groups.fluids
	check("fluid-verifier-accepts-connected-marked-ports", attached.pass)
	input_link.destroy()
	output_link.destroy()
	for _, entity in ipairs(check_args.created) do entity.destroy() end
end

local function check_supply_belts()
	-- The release ZIP can still be tested with this harness.
	if not has_supply_belts then return end
	local east = defines.direction.east
	local belt = Protos.belt_set(Protos.buildable_items(force), "transport-belt")
	local function fixture(a, b, gap, tail, crossing)
		local x0, y0 = 48, 4
		local created = {}
		local function place(x, y)
			created[#created+1] = assert(lab.create_entity{
				name=belt.belt, position={x+.5,y+.5}, force=force, direction=east})
		end
		for x = x0, x0+tail+1 do place(x,y0); place(x,y0+gap) end
		if crossing then
			for y = y0+crossing[3], y0+(crossing[4] or crossing[3]) do
				for x = x0+crossing[1], x0+crossing[2] do place(x,y) end
			end
		end
		local original_count = #created
		local plan = {placed=original_count, supply_ports={
			{type="item",name="iron-plate",x=x0,y=y0,direction=east,rate=a,tail=x0+tail},
			{type="item",name="iron-plate",x=x0,y=y0+gap,direction=east,rate=b,tail=x0+tail},
		}}
		SupplyBelts.join(lab,force,plan,belt,created)
		local splitters = lab.find_entities_filtered{name=belt.splitter,force=force}
		local connected = #splitters == 1 and #splitters[1].belt_neighbours.inputs == 1
			and #splitters[1].belt_neighbours.outputs == 2
		local mouths = lab.find_entities_filtered{name=belt.underground,force=force}
		local lower = lab.find_entity(belt.belt,{x0+.5,y0+gap+.5})
		local restored = #splitters == 0 and lower and not next(lower.belt_neighbours.inputs)
			and #lab.find_entities_filtered{force=force} == original_count
		if connected and #mouths == 2 then
			local args = {surface=lab, built={plan=plan,
				area={{x0-1,y0-1},{x0+tail+5,y0+gap+2}}}}
			local live = Verify.check_a(args).net.orphans
			local crossing_only = #live == crossing[2]-crossing[1]+1
			for _, e in ipairs(live) do
				crossing_only = crossing_only and math.floor(e.y) == y0+crossing[3]
			end
			check("supply-verifier-reaches-both-rows-and-reports-unconnected-crossing", crossing_only, #live)
			for _, mouth in ipairs(mouths) do
				if mouth.belt_to_ground_type == "output" then mouth.destroy() end
			end
			local broken = Verify.check_a(args).net.orphans
			local lost_consumer = false
			for _, e in ipairs(broken) do
				if math.floor(e.y) == y0+gap then lost_consumer = true end
			end
			check("supply-verifier-reports-disconnected-branch", lost_consumer, #broken)
		end
		for _, entity in ipairs(created) do if entity.valid then entity.destroy() end end
		assert(clean_area()==0, "external supply left entities outside the created list")
		return plan, connected and #mouths==2 and not lower, restored
	end
	local merged, connected = fixture(4,5,6,6,{3,9,3})
	check("supply-joins-across-unrelated-belt", connected and #merged.supply_ports==1
		and merged.supply_ports[1].rate==9)
	local full, _, separate = fixture(8,8,6,6)
	check("supply-keeps-separate-above-capacity", separate and #full.supply_ports==2)
	local blocked, _, restored = fixture(4,5,3,2,{0,0,1,2})
	check("supply-restores-tails-on-extra-input", restored and #blocked.supply_ports==2)
end

local function check_cancel_all()
	local calls = {}
	Jobs.owners.stability_cancel_all = {
		cancelled = function(job, why)
			calls[#calls + 1] = { job.id, why }
		end,
	}
	local spec = {owner = "stability_cancel_all", args = args}
	local first = assert(Jobs.start(spec))
	local second = assert(Jobs.start(spec))
	-- Queue entries are only scheduling hints; configuration cancellation must
	-- drain every live job, even when an ID is absent or repeated in the queue.
	local queue = storage.compact_jobs.queue
	assert(#queue == 2 and queue[1] == first and queue[2] == second)
	queue[2] = first
	Jobs.cancel_all("configuration")
	Jobs.cancel_all("configuration")
	check("configuration-cancel-registry-once", #calls == 2
		and calls[1][1] == first and calls[1][2] == "configuration"
		and calls[2][1] == second and calls[2][2] == "configuration"
		and not Jobs.get(first) and not Jobs.get(second) and #queue == 0, #calls)
end

local function check_remote_args()
	local api = "aether-architect"
	local function reject(method, label, key, value)
		local bad = shallow(args)
		bad.result = nil
		bad[key] = value
		local ok, out = pcall(remote.call, api, method, bad)
		check("reject-" .. method .. "-" .. label, ok and not out.id
			and out.error and out.error:match("^bad%-args:"), ok and out.error or out)
		if ok and out.id then remote.call(api, "job_cancel", out.id) end
	end
	for _, method in ipairs{"solve", "build", "job_start", "job_start_bundle"} do
		reject(method, "force", "force", nil)
		reject(method, "targets", "targets", {true})
		reject(method, "belt", "prefs", {belt = "steel-chest"})
	end
	reject("solve", "sparse", "targets", {args.targets[1], [3] = args.targets[1]})
	reject("solve", "inserter", "prefs", {inserter = "missing-inserter"})
	reject("solve", "external-value", "prefs", {external = {["item/iron-plate"] = "false"}})
	reject("solve", "machine-value", "prefs", {machine_for = {["iron-plate"] = {}}})
	reject("solve", "recipe-key", "prefs", {recipe_for = {"iron-plate"}})
	reject("job_start", "callback", "on_done", {interface = "stability"})
	reject("job_start", "keep", "keep", "false")
	reject("job_start", "infinite", "origin", {x = math.huge, y = 0})
	reject("job_start", "nan", "origin", {x = 0, y = 0/0})
	reject("job_start", "outside", "origin", {x = -1000001, y = 0})
	reject("build", "extent", "origin", {x = 999999, y = 0})
	for _, method in ipairs{"build", "job_start", "job_start_bundle"} do
		reject(method, "step", "result", {steps = {true}})
		reject(method, "incomplete-step", "result", {steps = {{count = 1}}})
		local stale = shallow(args.result.steps[1])
		stale.machine = "steel-chest"
		reject(method, "wrong-machine", "result", {steps = {stale}})
		stale = shallow(args.result.steps[1])
		stale.item = "item/copper-cable"
		reject(method, "wrong-product", "result", {steps = {stale}})
		reject(method, "count", "result", {steps = {{count = 2001}, {count = -2}}})
	end
	local inv = game.create_inventory(1)
	local bp = inv[1]
	assert(bp.set_stack("blueprint"))
	bp.set_blueprint_entities{{name = "steel-chest", entity_number = 1, position = {0.5, 0.5}}}
	local original = bp.export_stack()
	reject("build", "nonempty", "blueprint", bp)
	check("preserve-supplied-blueprint", bp.export_stack() == original)
	inv.destroy()
	reject("build", "fake", "blueprint", {})
	check("reject-before-stamp", clean_area() == 0 and #remote.call(api, "jobs") == 0)

	local sentinel = assert(lab.create_entity{name="steel-chest", position={96.5, 96.5}, force=force})
	local direct = shallow(args)
	direct.result, direct.targets = nil, {{name = "iron-gear-wheel", rate = "60"}}
	direct.prefs = {unit = "min", belt = "transport-belt", inserter = "fast-inserter",
		external = {["item/iron-plate"] = false}}
	local internal = remote.call(api, "solve", direct)
	check("explicit-false-keeps-production", internal.missing and not internal.missing["item/iron-plate"])
	direct.prefs.external["item/iron-plate"] = true
	direct.material_routing = "auto"
	direct.clear_area, direct.created = {{96, 96}, {97, 97}}, {}
	local built = remote.call(api, "build", direct)
	check("remote-ignores-candidate-controls", built.result and built.plan.routing_issues.belt_network == 0
		and sentinel.valid and clean_area() == 1, built.error)
	-- A stale plan can fail during placement, after the first machines are standing.
	direct.result = built.result
	local step = direct.result.steps[1]
	step.crafts_per_sec = 15
	reject("job_start", "inconsistent-rate", "result", direct.result)
	step.crafts_per_machine = 15
	for _, mode in ipairs{"classic", "compact"} do
		direct.mode, direct.keep = mode, true
		local failed = remote.call(api, "build", direct)
		check("sync-failure-cleans-" .. mode, failed.error and sentinel.valid and clean_area() == 1, failed.error)
	end
	if sentinel.valid then sentinel.destroy() end
	direct.targets[1].rate = 1e-12
	local tiny = remote.call(api, "solve", direct)
	check("no-empty-plan", tiny.error == "target-unavailable" or tiny.steps and tiny.steps[1], tiny.error)
end

local function check_spatial_searches()
	-- Compare the indexed searches with complete pairwise tests. Include
	-- negative coordinates, unequal reach, off-grid centres and wide boxes.
	local poles, boxes, machines, belts = {}, {}, {}, {}
	for i=1,80 do
		local x,y = (i%10-5)*4, (math.floor(i/10)-4)*8
		poles[i] = {x=x, y=y, reach=6+i%9, supply=2+i%4}
		boxes[i] = {x0=x-3, x1=x+i%6, y0=y-2, y1=y+i%5}
		machines[i] = {x=x+0.5+(i%3)*0.004, y=y+0.5, w=2+i%3, h=2+i%5, r=math.floor(i%10/3)}
		if i%2==0 then belts[Protos.tile_key(x,y+4)] = true end
	end
	local count, served = Protos.pole_coverage(poles, boxes)
	local graph = Protos.pole_graph(poles)
	local expected, symmetry = {}, 0
	for i,p in ipairs(poles) do
		local neighbours, coverage, m, score = {}, 0, machines[i], 0
		for j,q in ipairs(poles) do
			if i~=j and (p.x-q.x)^2+(p.y-q.y)^2<=math.min(p.reach,q.reach)^2 then
				neighbours[#neighbours+1]=j
			end
			local b = boxes[j]
			if math.max(b.x0-p.x,p.x-b.x1,b.y0-p.y,p.y-b.y1)<=p.supply then
				coverage=coverage+1
				expected[j]=(expected[j] or 0)+1
			end
			local o = machines[j]
			if i~=j and o.r==m.r then
				local dx,dy=math.abs(o.x-m.x),math.abs(o.y-m.y)
				if dx<0.01 and dy>0.01 and dy<=2*m.h+4
					and belts[Protos.tile_key(math.floor(m.x),math.floor((m.y+o.y)/2))] then score=1 end
				if dy<0.01 and dx>=m.w-0.01 and dx<=m.w+3.01 then score=math.max(score,0.5) end
			end
		end
		assert(table.concat(neighbours,",")==table.concat(graph[i],",") and #served[i]==coverage)
		symmetry=symmetry+score
	end
	for i=1,#boxes do assert(count[i]==expected[i]) end
	check("power-coverage-and-symmetry-match-exhaustive-search",
		symmetry>0 and Metrics.symmetry(machines,belts)==symmetry, symmetry)
end

local function check_pole_pruning()
	-- Two paths between clients, a mandatory relay and an unused branch.
	local function run(adj, budget)
		local ps = {adj=adj, poles={}, alive={}, useful={[1]=true, [5]=true},
			pi=1, checks=0, pruned=0}
		for i=1,#adj do
			ps.alive[i] = true
			ps.poles[i] = {e={destroy=function() assert(not ps.alive[i]) end}}
		end
		local slices=1
		while not Layout.prune_step(ps, budget) do
			slices=slices+1
			assert(slices <= #adj+1)
		end
		return ps, slices
	end
	local graph = {{2,3},{1,4},{1,4},{2,3,5,6},{4},{4,7},{6}}
	local whole = run(graph)
	local sliced, slices = run(graph, 1)
	check("pole-prune-keeps-relay", whole.pruned==3 and whole.alive[3] and whole.alive[4]
		and not whole.alive[2] and not whole.alive[6] and not whole.alive[7])
	check("pole-prune-slice-equivalence", slices>1
		and helpers.table_to_json(whole.alive)==helpers.table_to_json(sliced.alive), slices)
	local broken = run({{2},{1,3},{2,4},{3},{}}, 1)
	check("pole-prune-preserves-disconnected-grid", broken.pruned==0)
end

local function check_compact_slots()
	local order = shallow(args)
	order.targets = {{kind="item", name="electronic-circuit", rate=45}}
	order.prefs = shallow(args.prefs)
	order.prefs.di = true
	order.keep, order.mode = true, "compact"
	order.result = assert(P.solve(order))
	local candidate = Compact.identity()
	candidate.di, candidate.inner, candidate.poles = true, 24, "exact"
	local built = P.build_one(order, candidate)
	local group = assert(built.plan.di_groups and built.plan.di_groups[1], "expected direct insertion")
	local function verify(candidate_build)
		return Verify.check{surface=lab, plan_surface=order.plan_surface, force=force,
			built=candidate_build or built, result=order.result, targets=order.targets,
			ins_ips=built.ins_ips, long_ips=built.long_ips}
	end
	local valid = verify()
	check("compact-direct-insertion", group.filters_ok and valid.ok, helpers.table_to_json(valid.failures))
	check("compact-direct-insertion-summary", verify(P.summary(built)).ok)
	group.filters_ok = false
	local bad = verify()
	local first = bad.groups.compact.slots_at[1]
	check("compact-reject-unfiltered-inserters", not bad.ok and first and first.kind == "di"
		and first.why == "di inserter filters not applied", helpers.table_to_json(bad.failures))
	group.filters_ok = true
	local column = group.dcols[1]
	local arm = assert(lab.find_entities_filtered{type="inserter", position={column.x + 0.5, column.y0 + 0.5}}[1])
	local filter = arm.get_filter(1)
	check("compact-normal-item-filter", arm.use_filters and filter and filter.name == group.item
		and filter.quality == "normal" and filter.comparator == "=", helpers.table_to_json(filter))
	arm.set_filter(1, {name=group.item})
	check("compact-reject-any-quality", not verify().groups.compact.pass)
	arm.set_filter(1, group.item)
	column.x = column.x + 1
	check("compact-reject-misplaced-column", not verify().groups.compact.pass)
	column.x = column.x - 1
	local slots = built.plan.slots
	local index
	for i, sl in ipairs(slots) do
		if sl.kind == "di" then index = i break end
	end
	local removed = table.remove(slots, assert(index))
	check("compact-reject-incomplete-column", not verify().groups.compact.pass)
	table.insert(slots, index, removed)
	removed.bulk = true
	check("compact-reject-unplanned-bulk", not verify().groups.compact.pass)
	P.clear_area(lab, built.area)

	order.targets = {{kind="item", name="advanced-circuit", rate=20}}
	order.result = assert(P.solve(order))
	candidate.di, candidate.lane2 = false, true
	built = P.build_one(order, candidate)
	local junction = assert(built.plan.junctions and built.plan.junctions[1], "expected shared far belt")
	local summary = P.summary(built)
	local packed = verify(summary).groups.compact
	check("compact-accept-shared-belt", packed.slots == 0, helpers.table_to_json(packed.slots_at))
	-- Reconstruct the feed order as for a summary without explicit lane order.
	summary.plan.junctions = {}
	for i, j in ipairs(built.plan.junctions) do
		summary.plan.junctions[i] = shallow(j)
		summary.plan.junctions[i].ings_order = nil
	end
	local key = "item/" .. junction.a3
	local rate = 0
	for _, source in ipairs(summary.plan.flows[key].sources) do rate = rate + source.rate end
	-- A metered supplement joins the existing belt instead of changing its lanes.
	local missing = order.result.missing[key]
	order.result.missing[key] = rate / 2
	summary.plan.material_items = {[key]={internal=rate / 2, external=rate / 2}}
	local supplied = verify(summary)
	check("compact-material-inlet-order", supplied.ok, helpers.table_to_json(supplied.failures))
	summary.plan.material_items = nil
	local issue = verify(summary).groups.compact.slots_at[1]
	check("compact-external-inlet-order", issue and issue.why == "junction lanes mismatch the model")
	order.result.missing[key] = missing
	junction.a2, junction.a3 = junction.a3, junction.a2
	check("compact-reject-swapped-lanes", verify().groups.compact.slots > 0)
	junction.a2, junction.a3 = junction.a3, junction.a2
	local step = order.result.steps[junction.si]
	step.crafts_per_sec = step.count * 1000
	check("compact-reject-overloaded-far-arm", verify().groups.compact.slots > 0)
	P.clear_area(lab, built.area)
end

local function setup()
	force = game.create_force("stability")
	force.research_all_technologies()
	lab = game.create_surface("stability-lab",
		{ default_enable_all_autoplace_controls = false })
	local tiles = {}
	for x = -16, 128 do
		for y = -16, 128 do
			tiles[#tiles + 1] = { name = "landfill", position = { x, y } }
		end
	end
	lab.set_tiles(tiles)
	lab.request_to_generate_chunks({ 0, 0 }, 4)
	lab.force_generate_chunk_requests()
	args = {
		plan_surface = game.surfaces.nauvis,
		stamp_surface = lab,
		force = force,
		origin = { x = 0, y = 0 },
		keep = false,
		mode = "classic",
		targets = { { kind = "item", name = "military-science-pack", rate = 45 } },
		prefs = { unit = "min", belt = "transport-belt",
			inserter = "fast-inserter", surplus = "off" },
	}
	local result = remote.call("aether-architect", "solve", args)
	if not (type(result) == "table" and result.steps and #result.steps > 0) then
		error("solve did not return steps")
	end
	args.result = result
	check_cancel_all()
	check_remote_args()
	check_spatial_searches()
	check_pole_pruning()
	check_compact_slots()
	report.factorio = script.active_mods.base
	report.mod_version = script.active_mods["aether-architect"]
	check("mod-version", remote.call("aether-architect", "version") == report.mod_version)
	check("limit-2000", P.plan_limit_error{steps = {{count = 2000}}} == nil)
	check("limit-2001", P.plan_limit_error{steps = {{count = 2001}}} ~= nil)
	local invalid, invalid_reason, invalid_row = P.solve{
		plan_surface = game.surfaces.nauvis, force = game.forces.player,
		targets = {{name = "electronic-circuit", rate = "60", kind = "item"},
			{name = "iron-gear-wheel", rate = "0", kind = "item"}},
	}
	check("invalid-target-rate", not invalid and invalid_reason == "invalid-target-rate" and invalid_row == 2)
	check_supply_belts()

	local spoil = shallow(args)
	spoil.targets = { { kind = "item", name = "iron-ore", rate = 60 } }
	spoil.prefs = shallow(args.prefs)
	spoil.prefs.recipe_for = { ["item/iron-ore"] = "spoil/iron-bacteria" }
	spoil.prefs.external = { ["item/iron-bacteria"] = true }
	local spoiled = assert(P.solve(spoil))
	check("explicit-spoil-instead-of-mine", #spoiled.steps == 1
		and spoiled.steps[1].kind == "spoil" and spoiled.steps[1].source_item == "iron-bacteria"
		and spoiled.missing["item/iron-bacteria"] == 1)

	spoil.targets[1].name = "iron-plate"
	spoil.prefs.recipe_for["item/iron-plate"] = "iron-plate"
	local plate = assert(P.solve(spoil))
	check("explicit-spoil-instead-of-import", #plate.steps == 2 and not plate.missing["item/iron-ore"]
		and plate.missing["item/iron-bacteria"] == 1 and plate.steps[2].kind == "spoil")

	local fluid_key = "fluid/holmium-solution"
	local fluid_args = shallow(args)
	fluid_args.targets = { { kind = "item", name = "holmium-plate", rate = 60 } }
	fluid_args.prefs = shallow(args.prefs)
	local automatic = P.solve(fluid_args)
	local choices = automatic.candidates[fluid_key] or {}
	check("fluid-auto-import", automatic.missing[fluid_key]
		and table.concat(choices, ",") == "holmium-solution")
	fluid_args.prefs.recipe_for = { [fluid_key] = "holmium-solution" }
	local selected = P.solve(fluid_args)
	local makes_solution = false
	for _, step in ipairs(selected.steps) do
		if step.recipe == "holmium-solution" then makes_solution = true end
	end
	check("fluid-explicit-recipe", makes_solution and not selected.missing[fluid_key]
		and selected.missing["item/holmium-ore"])
	fluid_args.prefs.external = { [fluid_key] = true }
	check("fluid-external-wins", P.solve(fluid_args).missing[fluid_key])

	-- Capacity must cover the whole order, including a fraction of the last machine.
	for _, name in ipairs{"battery", "iron-gear-wheel"} do
		local item = "item/" .. name
		local order = shallow(args)
		order.prefs = {unit="s", surplus="off", inserter="fast-inserter",
			external={["item/iron-plate"]=true, ["item/copper-plate"]=true, ["fluid/sulfuric-acid"]=true}}
		order.targets = {{kind="item", name=name, rate=1}}
		local fixture = assert(P.solve(order)).steps[1]
		local recipe = prototypes.recipe[fixture.recipe]
		local yield = Protos.product_amount(recipe, 1, recipe.products[1], fixture.productivity)
		for _, units in ipairs{4, 4.0000001, 4.1} do
			local crafts = units * fixture.crafts_per_machine
			order.targets[1].rate = crafts * yield
			local result = assert(P.solve(order))
			local step = result.steps[1]
			local exact = step.count == math.ceil(units) and math.abs(step.crafts_per_sec - crafts) < 1e-9
				and step.count * step.crafts_per_machine >= crafts - 1e-9
			for _, ing in ipairs(recipe.ingredients) do
				local k = ing.type .. "/" .. ing.name
				exact = exact and math.abs(result.missing[k] - crafts * ing.amount) < 1e-9
					and math.abs(result.edges[k][step.recipe] - result.missing[k]) < 1e-9
			end
			check("zero-reserve-" .. name .. "-" .. units, exact, step.count)
		end
	end

	-- The underground mouth of an external third feed belongs inside the stamp.
	local rails = shallow(args)
	rails.targets = {{kind="item", name="rail", rate=240}}
	rails.prefs = shallow(args.prefs)
	rails.prefs.external = {["item/iron-stick"]=true, ["item/steel-plate"]=true, ["item/stone"]=true}
	rails.result = assert(P.solve(rails))
	local ctx = P.compact_ctx(rails, {inner=5, chan={profile="auto"}})
	local geometry = Layout.geometry(rails.result.steps, ctx)
	check("compact-external-spur-in-bounds", geometry.geos[1].spur and geometry.top >= 1, geometry.top)

	-- At the shared limit, whole machines must fit each reserved lane.
	local smelt = shallow(args)
	smelt.targets = {{kind="item", name="iron-plate", rate=75000}}
	smelt.prefs = {unit="min", belt="transport-belt", inserter="fast-inserter",
		external={["item/iron-ore"]=true}, recipe_for={["item/iron-plate"]="iron-plate"},
		machine_for={["iron-plate"]="electric-furnace"}}
	smelt.result = assert(P.solve(smelt))
	local full = P.compact_ctx(smelt, {inner=36, u=0.95, lanes=true, chan={profile="one"}})
	local packed = Layout.geometry(smelt.result.steps, full)
	local total, max_row = 0, 0
	for _, row in ipairs(packed.rows[1]) do
		total, max_row = total + row, math.max(max_row, row)
	end
	check("compact-whole-lanes-at-limit", total == P.MAX_PLAN_MACHINES and full.max_extra == 0
		and max_row == 11 and not packed.extra, {total, max_row})

	-- A narrow, off-grid rectangle must not generate a square around its center.
	local chunks, requests = {}, 0
	local scratch = {
		is_chunk_generated = function(c) return chunks[c[1] .. ":" .. c[2]] end,
		request_to_generate_chunks = function(pos, radius)
			assert(radius == 0)
			chunks[math.floor(pos[1]/32) .. ":" .. math.floor(pos[2]/32)] = true
			requests = requests + 1
		end,
		force_generate_chunk_requests = function() end,
	}
	local bs = {stage="gen", width=32, height=320, area={left_top={x=-7,y=-7}}}
	repeat
		local prior = requests
		P.build_step({stamp_surface=scratch}, bs, {})
		assert(requests - prior <= 4 and requests <= 36)
	until bs.stage == "stamp"
	bs.stage, bs.chunk = "gen", nil
	P.build_step({stamp_surface=scratch}, bs, {})
	check("narrow-stamp-reuses-chunks", requests == 36 and chunks["-1:-1"]
		and chunks["1:10"] and bs.stage == "stamp", requests)

	local segment_args = shallow(args)
	segment_args.targets = { {kind="item", name="accumulator", rate=500} }
	segment_args.prefs = shallow(args.prefs)
	segment_args.prefs.segments = 2
	segment_args.prefs.external = { ["item/battery"]=true, ["item/iron-plate"]=true }
	local segment = assert(P.solve(segment_args))
	check("rate-segment", math.abs(segment.requested["item/accumulator"] * 60 - 250) < 1e-9
		and segment.steps[1].count == 14)
	segment_args.prefs.surplus = "5"
	local reserve = assert(P.solve(segment_args))
	check("rate-headroom", reserve.steps[1].count == 15
		and math.abs(reserve.steps[1].base_crafts - segment.steps[1].crafts_per_sec) < 1e-9
		and math.abs(reserve.steps[1].crafts_per_sec / segment.steps[1].crafts_per_sec - 1.05) < 1e-9)
	for _, invalid_segments in ipairs{2.5, 0, -1, "2", true, math.huge, -math.huge, 0/0} do
		segment_args.prefs.segments = invalid_segments
		local solved = remote.call("aether-architect", "solve", segment_args)
		check("invalid-segment-count-defaults-to-one", solved.requested
			and math.abs(solved.requested["item/accumulator"] * 60 - 500) < 1e-9, invalid_segments)
	end
	segment_args.prefs.segments = 5
	local custom_segments = remote.call("aether-architect", "solve", segment_args)
	check("remote-segment-count-outside-gui-presets", custom_segments.requested
		and math.abs(custom_segments.requested["item/accumulator"] * 60 - 100) < 1e-9)

	local fake = { plan_surface = args.plan_surface, stamp_surface = lab,
		force = force, origin = { x = 0, y = 0 },
		result = { missing = {}, steps = { { count = 2001 } } } }
	local built = remote.call("aether-architect", "build", fake)
	check("remote-build-limit", type(built) == "table" and built.error
		and built.error:find("plan%-too%-big"), built.error)
	local started = remote.call("aether-architect", "job_start", fake)
	check("remote-job-limit", type(started) == "table" and started.error
		and started.error:find("plan%-too%-big"), started.error)
	check("limit-no-job", #remote.call("aether-architect", "jobs") == 0)

	local unsafe = shallow(args)
	unsafe.plan_surface, unsafe.stamp_surface = lab, lab
	local sentinel = assert(lab.create_entity{name="steel-chest", position={0.5, 0.5}, force=force})
	for _, method in ipairs{"build", "job_start", "job_start_bundle"} do
		local out = remote.call("aether-architect", method, unsafe)
		check("same-surface-" .. method, out.error and out.error:find("stamp_surface", 1, true) and sentinel.valid)
	end
	local impostor = shallow(args)
	impostor.stamp_surface = {valid = true, object_name = "LuaSurface", index = lab.index}
	local bad_surface = remote.call("aether-architect", "job_start", impostor)
	check("reject-surface-lookalike", bad_surface.error and not bad_surface.id and sentinel.valid)
	local bs = P.build_begin(args)
	repeat P.build_step(args, bs, {}) until bs.stage == "stamp"
	for _, mode in ipairs{"classic", "compact"} do
		local early = shallow(args)
		early.mode = mode
		local id = assert(Jobs.start{owner = "remote", args = early})
		local job = Jobs.get(id)
		if mode == "classic" then job.bs = bs else job.engine.p4 = {bs = bs} end
		job.force_ref = game.forces.player
		local _, gone = Jobs.live_args(job)
		check("reject-reused-force-" .. mode, gone == "the force is gone")
		check("cancel-before-stamp-" .. mode, Jobs.cancel(id, "remote") and sentinel.valid)
	end
	local old_gui = assert(Jobs.start{owner = "gui", player_index = 713, args = args})
	local old = Jobs.get(old_gui)
	old.stamp_ref = nil
	old.bs = {stage = "route", area = {{0, 0}, {1, 1}}}
	Jobs.cancel(old_gui, "configuration")
	check("legacy-gui-ownership-unknown", sentinel.valid)
	-- A pre-existing unsafe save must never clear the planning surface on cancel.
	local legacy_id = assert(Jobs.start{owner = "stability_legacy", args = args})
	local legacy = Jobs.get(legacy_id)
	legacy.args.plan_surface = legacy.args.stamp_surface
	legacy.bs = {stage = "route", area = {left_top = {x = 0, y = 0}, right_bottom = {x = 1, y = 1}}}
	Jobs.cancel(legacy_id, "configuration")
	check("legacy-unsafe-cancel-preserves-surface", sentinel.valid)
	sentinel.destroy()
	local diagnostic = shallow(args); diagnostic.mode = "compact-identity"
	local unconverged = shallow(args); unconverged.result = shallow(args.result)
	unconverged.result.unconverged = true
	for _, method in ipairs{"build", "job_start", "job_start_bundle"} do
		local out = remote.call("aether-architect", method, diagnostic)
		check("public-diagnostic-" .. method, out.error and out.error:find("mode", 1, true))
		out = remote.call("aether-architect", method, unconverged)
		check("unconverged-" .. method, out.error == "plan-unconverged", out.error)
	end

	local item = "item/iron-plate"
	local head = { x = 5, y = 5 }
	local function output_slices(rate)
		local route = {surface=lab, force=force, fast=true, targets={item},
			area={left_top={x=0,y=0},right_bottom={x=15,y=15}},
			belt_set=Protos.belt_set(Protos.buildable_items(force),"transport-belt"),
			plan={flows={[item]={sources={{head=head,cells={head},rate=rate}}}},sinks={},blocked={}}}
		local state, slices = Router.route_begin(route), 0
		while not state.done do
			Router.route_pass(route, state, 16)
			slices = slices + 1
		end
		return slices
	end
	check("skip-empty-output-trunks", output_slices(1500) == output_slices(15))
	local blocked = Router.route{
		surface = lab, force = force, build = "real",
		area = { left_top = { x = 0, y = 0 }, right_bottom = { x = 15, y = 15 } },
		belt_set = Protos.belt_set(Protos.buildable_items(force), "transport-belt"),
		plan = { flows = { [item] = { sources = { { head = head, cells = { head }, rate = 1 } } } },
			sinks = { { item = item, cells = { { x = 9, y = 5 } }, rate = 1 } },
			blocked = { { x = 8, y = 5 }, { x = 9, y = 4 }, { x = 9, y = 6 } } },
	}
	check("blocked-approach", blocked.routed == 0 and blocked.expansions == 0
		and blocked.failed_sinks[1].reason == "blocked-approach")

	-- A wall requires an underground crossing. Resume inside A* and compare
	-- the actual construction operations with the uninterrupted solution.
	local wall, tail, lower_head = {}, {x=34, y=13}, {x=5, y=12}
	for y=0,17 do wall[#wall+1]={x=15,y=y} end
	local route = {surface=lab,force=force,build="real",fast=true,cand={costs="tidy"},
		area={left_top={x=0,y=0},right_bottom={x=36,y=18}},
		belt_set=Protos.belt_set(Protos.buildable_items(force),"transport-belt"),
		plan={flows={[item]={sources={{head=head,cells={head},rate=1},
			{head=lower_head,cells={lower_head},rate=1}}}},
			sinks={{item=item,cells={tail},rate=1},
				{item=item,cells={{x=34,y=8}},rate=1}},blocked=wall}}
	-- Expanding the label bounds later must not change the cached routing grid.
	route.cache = {}
	local original = route.area.right_bottom
	local snapshot = Router.route_begin(route)
	route.area.right_bottom = {x=37,y=18}
	local expanded = Router.route_begin(route)
	route.area.right_bottom = original
	check("route-cache-keeps-original-bounds",
		helpers.table_to_json(snapshot.inputs.area) ~= helpers.table_to_json(expanded.inputs.area))
	local uninterrupted = Router.route_begin(route)
	while not uninterrupted.done do Router.route_pass(route,uninterrupted) end
	local sliced, slices = Router.route_begin(route), 0
	while not sliced.done do
		Router.route_pass(route,sliced,7)
		slices=slices+1
	end
	check("routed-wall-slice-equivalence", slices>1 and sliced.best.result.routed==2
		and sliced.best.result.merged>0
		and sliced.total_expansions==uninterrupted.total_expansions
		and helpers.table_to_json(sliced.best.ops)==helpers.table_to_json(uninterrupted.best.ops), slices)
	local emit_lab = game.create_surface("route-emit-test")
	emit_lab.generate_with_lab_tiles = true
	emit_lab.request_to_generate_chunks({16, 8}, 2)
	emit_lab.force_generate_chunk_requests()
	route.surface = emit_lab
	local emitted, emits = nil, 0
	repeat
		emitted = Router.route_finish(route, sliced, 3)
		emits = emits + 1
	until emitted
	check("routed-wall-sliced-emit", emits>1 and emitted.build_failed==0
		and emit_lab.count_entities_filtered{force=force}>0, emits)
	game.delete_surface(emit_lab)

	local function pipe(x, y)
		return assert(lab.create_entity{name="pipe", position={x+.5,y+.5}, force=force})
	end
	fluid_fixture = { pipe(2,4), pipe(22,4), pipe(3,7) }
	local params = {surface=lab,force=force,build="real",plan={},
		area={left_top={x=0,y=0},right_bottom={x=28,y=15}}}
	params.plan.pipe_sources = {{x=2,y=4,fluid="water"}}
	params.plan.pipe_sinks = {{x=2,y=5,fluid="water"}}
	local crossing = {}
	for _, spec in ipairs{{10,8,12},{18,8,4},{14,4,0},{14,12,8}} do
		crossing[#crossing+1] = assert(lab.create_entity{name="pipe-to-ground", force=force,
			position={spec[1]+.5,spec[2]+.5}, direction=spec[3]})
	end
	local spans = Piper.route_begin(params).w.ugspan
	check("crossed-pipe-spans", spans["13:8"] == "h" and spans["14:7"] == "v"
		and spans["14:8"] == "both", spans["14:8"])
	for _, e in ipairs(crossing) do e.destroy() end
	local missing = Piper.route(params)
	check("piper-reports-missing-sink-stub", #missing.unpiped == 1 and missing.piped == 0)
	local sliced_pipe = Piper.route_begin(params)
	while not Piper.route_step(params, sliced_pipe, 7) do end
	check("sliced-piper-reports-missing-sink-stub", #sliced_pipe.res.unpiped == 1
		and sliced_pipe.res.piped == 0)
	params.plan.pipe_sources = {{x=2,y=4,fluid="water"},{x=22,y=4,fluid="water"}}
	params.plan.pipe_sinks = {{x=3,y=7,fluid="water"}}
	local routed = Piper.route(params)
	check("multi-header-route", #routed.unpiped == 0 and routed.failed == 0)
	local function pipe_path(clear)
		local path = {}
		for _,e in pairs(lab.find_entities_filtered{area=params.area,type={"pipe","pipe-to-ground"}}) do
			path[#path+1] = string.format("%s %g %g %d",e.name,e.position.x,e.position.y,e.direction)
			if clear and e~=fluid_fixture[1] and e~=fluid_fixture[2] and e~=fluid_fixture[3] then e.destroy() end
		end
		table.sort(path)
		return table.concat(path,";")
	end
	local expected = pipe_path(true)
	local resumed = Piper.route_begin(params)
	local passes = 1
	while not Piper.route_step(params, resumed, 2) do passes=passes+1 end
	check("multi-header-sliced-path", passes>1 and expected==pipe_path(false)
		and resumed.res.failed==0 and #resumed.res.unpiped==0, passes)
	stage = "fluid-check"
end

local function start_classic()
	local a,b,c = table.unpack(fluid_fixture)
	check("multi-header-fluid-transport", b.insert_fluid{name="water",amount=100} == 100
		and a.get_fluid_segment_id(1) == b.get_fluid_segment_id(1)
		and c.get_fluid_segment_fluid(1) and c.get_fluid_segment_fluid(1).name == "water")
	for _, e in pairs(lab.find_entities_filtered{force=force}) do e.destroy() end
	check_external_fluid_network()

	stage = "classic"
	callbacks.classic = function(id, out)
		check("classic-finished", type(out) == "table" and not out.error
			and not out.cancelled and type(out.blueprint) == "string"
			and out.blueprint:sub(1, 1) == "0", out.error or out.cancelled)
		check("classic-entities", out.entity_count and out.entity_count > 0)
		-- No other job shares these ticks. Include the slice that delivers the blueprint.
		check("classic-slices", out.job and out.job.slices > 0 and out.job.slices == out.job.ticks,
			out.job and out.job.slices)
		check("classic-clean", clean_area() == 0, clean_area())
		stage = "overlap-start"
	end
	local job = shallow(args)
	job.blueprint_out = true
	job.on_done = { interface = "stability", func = "done" }
	local id = remote.call("aether-architect", "job_start", job)
	check("classic-start", id and id.id, id and id.error)
	small_id = id and id.id or nil
	if not small_id then finish() end
end

local function start_overlap()
	stage = "overlap"
	overlap = { ids = {}, results = {}, started = game.tick }
	callbacks.overlap = function(id, out) overlap.results[id] = out end
	local job = shallow(args)
	job.blueprint_out = true
	job.on_done = { interface = "stability", func = "done" }
	local kept = shallow(job); kept.keep, kept.on_done = true, nil
	local reserved = remote.call("aether-architect", "job_start", kept)
	assert(reserved.id, reserved.error)
	local conflict = remote.call("aether-architect", "job_start", job)
	check("kept-surface-reservation", conflict.error == "stamp-surface-busy", conflict.error)
	remote.call("aether-architect", "job_cancel", reserved.id)
	for i = 1, 3 do
		local started = remote.call("aether-architect", "job_start", job)
		assert(started.id, started.error)
		overlap.ids[i] = started.id
	end
	local other = game.create_surface("stability-other")
	local cross = shallow(args)
	cross.plan_surface, cross.stamp_surface = lab, other
	for _, method in ipairs{"solve", "build", "job_start"} do
		local out = remote.call("aether-architect", method, cross)
		check("protect-active-stamp-" .. method, out.error == "stamp-surface-busy", out.error)
	end
	cross.plan_surface, cross.stamp_surface = other, args.plan_surface
	local busy = remote.call("aether-architect", "job_start", cross)
	check("protect-active-plan", busy.error == "stamp-surface-busy", busy.error)
	if busy.id then remote.call("aether-architect", "job_cancel", busy.id) end
	game.delete_surface(other)
	local blocked = remote.call("aether-architect", "build", args)
	check("sync-build-protects-queued-surface", blocked.error == "stamp-surface-busy", blocked.error)
end

local function check_overlap()
	local a, b, c = table.unpack(overlap.ids)
	local status = remote.call("aether-architect", "job_status", c)
	if not overlap.cancelled and status and status.phase == "waiting-surface" then
		local blocked = remote.call("aether-architect", "build", args)
		check("sync-build-protects-active-surface", blocked.error == "stamp-surface-busy", blocked.error)
		check("overlap-cancel-waiting", remote.call("aether-architect", "job_cancel", c))
		overlap.cancelled = true
	end
	if overlap.results[a] and overlap.results[b] and overlap.results[c] then
		for i = 1, 2 do
			local out = overlap.results[overlap.ids[i]]
			check("overlap-completes-" .. i, not out.error and out.blueprint and out.entity_count > 0,
				out.error)
		end
		check("overlap-cancelled-once", overlap.results[c].cancelled == "remote")
		check("overlap-clean", clean_area() == 0, clean_area())
		stage = "summary-start"
	elseif game.tick - overlap.started > 2400 then
		error("shared surface jobs did not finish")
	end
end

local exported_percent
local function start_summary(mode, keep)
	stage = "summary"
	local name = mode .. (keep and "-kept" or "")
	summary_job = { name = name, mode = mode, keep = keep, calls = 0, started = game.tick }
	callbacks.summary = function(id, out)
		summary_job.calls = summary_job.calls + 1
		summary_job.received, summary_job.out, summary_job.finished = id, out, game.tick
	end
	local job = shallow(args)
	job.result = nil
	job.targets = mode == "compact" and { { kind = "item", name = "electronic-circuit", rate = 45 } }
		or { { kind = "item", name = "iron-gear-wheel", rate = 30 } }
	job.mode, job.keep, job.blueprint_out = mode, keep, false
	job.on_done = { interface = "stability", func = "done" }
	summary_job.args = job
	local started = remote.call("aether-architect", "job_start", job)
	summary_job.id = started.id
	check("summary-start-" .. name, started.id, started.error)
	if not started.id then finish() end
end

local function check_summary()
	local state = summary_job
	if not state.finished then
		assert(game.tick - state.started < 1200, "queued summary timeout")
		return
	end
	if game.tick < state.finished + 3 then return end
	local out, name = state.out, state.name
	check("summary-finished-" .. name, not out.error and not out.cancelled
		and out.plan and out.w > 0 and out.h > 0 and out.blueprint == nil
		and out.entity_count == nil, out.error or out.cancelled)
	check("summary-once-" .. name, state.calls == 1 and state.received == state.id
		and not remote.call("aether-architect", "job_status", state.id), state.calls)
	local remaining = clean_area()
	check("summary-lab-" .. name, state.keep and remaining > 0
		or not state.keep and remaining == 0, remaining)
	if state.mode == "compact" then
		local c = out.compact
		check("summary-winner-" .. name, c and c.winner == "compact", c and c.reason)
		if state.keep then
			check("summary-keeps-unlabelled-layout", c and exported_percent and c.area_percent == exported_percent
				and lab.count_entities_filtered{force=force, name="display-panel"} == 0)
		else
			local inv = game.create_inventory(1)
			inv[1].set_stack("blueprint")
			state.args.blueprint = inv[1]
			local exported = remote.call("aether-architect", "build", state.args)
			exported_percent = exported.compact and exported.compact.area_percent
			check("summary-area-matches-export", c and c.area_percent and inv[1].is_blueprint_setup()
				and exported.compact and exported.compact.key == c.key
				and exported.w == out.w and exported.h == out.h
				and exported.compact.area_percent == c.area_percent, exported.error or (c and c.area_percent))
			inv.destroy()
		end
	end
	if state.keep then
		local active = true
		for _, e in ipairs(lab.find_entities_filtered{force=force, type="inserter"}) do
			active = active and not e.disabled_by_script
		end
		check("summary-inserters-" .. name, active)
		for _, e in ipairs(lab.find_entities_filtered{force=force}) do e.destroy() end
	end
	if name == "classic" then
		start_summary("compact", false)
	elseif name == "compact" then
		start_summary("classic", true)
	elseif name == "classic-kept" then
		start_summary("compact", true)
	else
		stage = "heat-start"
	end
end

local function start_heat()
	local planet = game.planets.aquilo
	local job = shallow(args)
	job.result = nil
	job.plan_surface = planet.surface or planet.create_surface()
	job.targets = { { kind = "item", name = "lithium-plate", rate = 12 } }
	job.prefs = shallow(args.prefs)
	job.prefs.external = { ["item/lithium"] = true }
	for _, trial in ipairs{
		{"lithium-plate", {["item/holmium-plate"] = true, ["fluid/ammonia"] = true,
			["fluid/lithium-brine"] = true}},
		{"ice-platform", {["item/ice"] = true, ["fluid/ammonia"] = true}},
	} do
		local multi = shallow(job)
		multi.prefs = shallow(job.prefs)
		multi.prefs.external = trial[2]
		multi.targets = {{kind = "item", name = trial[1], rate = 36}}
		local result = remote.call("aether-architect", "build", multi)
		local network = result.plan and result.plan.heat
		check("heat-rows-" .. trial[1], network and not network.error and network.pipes > 0
			and #network.ports > 0 and result.plan.routing_issues.belts == 0
			and result.plan.routing_issues.fluids == 0 and clean_area() == 0, result.error)
	end
	local pipe = force.recipes["heat-pipe"]
	local enabled = pipe.enabled
	pipe.enabled = false
	local function rejected(name, out)
		check("heat-refused-" .. name, out.error and out.error:find("heat pipe", 1, true)
			and not out.blueprint and clean_area() == 0, out.error)
	end
	rejected("build-summary", remote.call("aether-architect", "build", job))
	local inv = game.create_inventory(1)
	inv[1].set_stack("blueprint")
	job.blueprint = inv[1]
	rejected("build-export", remote.call("aether-architect", "build", job))
	check("heat-no-partial-blueprint", not inv[1].is_blueprint_setup())
	inv.destroy()
	job.blueprint = nil

	stage = "heat"
	local pending = {}
	callbacks.heat = function(id, out)
		rejected(pending[id], out)
		pending[id] = nil
		if not next(pending) then
			pipe.enabled = enabled
			stage = "cancel-start"
		end
	end
	job.on_done = { interface = "stability", func = "done" }
	for _, export in ipairs{false, true} do
		job.blueprint_out = export
		local started = remote.call("aether-architect", "job_start", job)
		pending[assert(started.id, started.error)] = export and "job-export" or "job-summary"
	end
end

local function start_cancel()
	stage = "cancel"
	callbacks.cancel = function(id, out)
		cancel_out = out
	end
	local job = shallow(args)
	job.mode = "compact"
	job.blueprint_out = false
	job.on_done = { interface = "stability", func = "done" }
	local id = remote.call("aether-architect", "job_start", job)
	check("compact-start", id and id.id, id and id.error)
	cancel_id = id and id.id or nil
	cancel_tick = game.tick + 10
	if not cancel_id then finish() end
end

local function start_fallback()
	stage = "fallback"
	callbacks.fallback = function(_, out)
		local compact = out.compact
		check("compact-fallback", compact and compact.winner == "classic"
			and compact.reason:find("re%-verification forced to fail"), out.error)
		check("compact-fallback-export", out.blueprint and out.routes
			and out.routes.total > 0 and out.routes.routed == out.routes.total)
		check("compact-fallback-clean", clean_area() == 0, clean_area())
		stage = "mixed-start"
	end
	local job = shallow(args)
	job.mode = "compact-p4fail"
	job.targets = { { kind = "item", name = "advanced-circuit", rate = 60 } }
	job.prefs = shallow(args.prefs)
	job.prefs.external = { ["item/iron-plate"] = true, ["item/copper-plate"] = true,
		["item/plastic-bar"] = true }
	job.result = nil
	job.blueprint_out = true
	job.on_done = { interface = "stability", func = "done" }
	-- Fault-injection modes are internal to the test harness.
	job.result = assert(P.solve(job))
	local cable
	for _, step in ipairs(job.result.steps) do
		if step.item == "item/copper-cable" then cable = step end
	end
	check("dependent-branches-share-input", cable and cable.count == math.ceil(cable.crafts_per_sec / cable.crafts_per_machine),
		cable and cable.count)
	local id, err = Jobs.start{owner = "remote", args = job,
		on_done = job.on_done, blueprint_out = true}
	check("compact-fallback-start", id, err)
	if not id then finish() end
end

-- Exercise the ordinary remote queue and import exactly what a caller gets.
-- Run the cancellation only after the factory member has temporary entities.
local function start_mixed(cancel)
	stage = "mixed"
	mixed = { calls = 0, cancel = cancel, started = game.tick }
	callbacks.mixed = function(id, out)
		mixed.calls = mixed.calls + 1
		mixed.received, mixed.out, mixed.finished = id, out, game.tick
	end
	local job = shallow(args)
	job.result = nil
	job.targets = {
		{ kind = "item", name = "iron-ore", rate = 60 },
		{ kind = "item", name = "iron-plate", rate = 120 },
	}
	job.prefs = shallow(args.prefs)
	job.prefs.segments = 2
	job.blueprint_out = true
	job.on_done = { interface = "stability", func = "done" }
	local started = remote.call("aether-architect", "job_start_bundle", job)
	check("mixed-start-" .. (cancel and "cancel" or "complete"), started.id, started.error)
	mixed.id = started.id
	if not mixed.id then finish() end
end

local function check_mixed()
	local api, state = "aether-architect", mixed
	local status = remote.call(api, "job_status", state.id)
	if state.cancel and not state.cancelled and status and status.member_id == "factory" and clean_area() > 0 then
		state.cancelled = true
		check("mixed-cancel-called", remote.call(api, "job_cancel", state.id))
	end
	if not state.finished then
		assert(game.tick - state.started < 1200, "queued mixed timeout")
		return
	end
	if game.tick < state.finished + 3 then return end
	local out = state.out
	local suffix = state.cancel and "cancel" or "complete"
	check("mixed-once-" .. suffix, state.calls == 1 and state.received == state.id and not status, state.calls)
	check("mixed-clean-" .. suffix, clean_area() == 0, clean_area())
	if state.cancel then
		check("mixed-cancel-no-partial", state.cancelled and out.cancelled == "remote"
			and not out.bundle and not out.blueprint and not out.blueprint_book, out.error)
		stage = "mine-start"
		return
	end

	local manifest = out.bundle
	local valid = manifest and manifest.segments == 2 and #manifest.members == 2
		and type(out.blueprint_book) == "string" and not out.blueprint and not out.error
	check("mixed-one-complete-book", valid, out.error)
	if valid then
		local inv = game.create_inventory(1)
		local book = inv[1]
		local imported = book.import_stack(out.blueprint_book) == 0 and book.is_blueprint_book
		local parts = imported and book.get_inventory(defines.inventory.item_main)
		local book_icons = imported and book.preview_icons
		check("mixed-roundtrip-book-metadata", parts and parts.get_item_count("blueprint") == 2
			and book.label and book.label ~= ""
			and book.blueprint_description:find("Place 2 copies", 1, true)
			and book_icons and #book_icons == 2)
		if parts then
			for i, member in ipairs(manifest.members) do
				local target = member.targets[1]
				local rate = target.name == "iron-ore" and 0.5 or 1
				local part = parts[i]
				local part_icons = part.preview_icons
				check("mixed-roundtrip-member-" .. i, member.order == i
					and member.requested and member.requested["item/" .. target.name] == rate
					and part.is_blueprint_setup() and part.get_blueprint_entity_count() == member.entity_count
					and part.label and part.label:find("[item=" .. target.name .. "]", 1, true)
					and part.blueprint_description:find("Planned targets per copy:", 1, true)
					and part.blueprint_description:find("Place 2 copies", 1, true)
					and part_icons and part_icons[1] and part_icons[1].signal.name == target.name
					and book_icons and book_icons[i] and book_icons[i].signal.name == target.name)
			end
		end
		inv.destroy()
	end
	start_mixed(true)
end

-- Use a long field on fresh lab tiles so both chunk generation and stamping
-- must yield. A book and a compact request must share the same staged path.
local mining
local function start_mining(mode, cancel)
	stage = "mining"
	local s = game.create_surface("field-" .. mode .. tostring(cancel))
	s.generate_with_lab_tiles = true
	local job = shallow(args)
	job.stamp_surface, job.origin = s, {x = -2, y = 31}
	job.prefs = shallow(args.prefs)
	job.prefs.unit = "s"
	job.targets = {{kind = "item", name = "iron-ore", rate = 500}}
	if mode == "bundle" then job.targets[2] = {kind = "item", name = "copper-ore", rate = 1} end
	job.mode = mode == "compact" and mode or "classic"
	local bonus = force.mining_drill_productivity_bonus
	force.mining_drill_productivity_bonus = 1
	job.result = assert(P.solve(job))
	force.mining_drill_productivity_bonus = bonus
	job.on_done = {interface = "stability", func = "done"}
	job.blueprint_out = true
	local method = mode == "bundle" and "job_start_bundle" or "job_start"
	local started = remote.call("aether-architect", method, job)
	mining = {id = assert(started.id, started.error), surface = s, started = game.tick,
		mode = mode, cancel = cancel}
	callbacks.mining = function(id, out)
		assert(id == mining.id and not mining.out)
		mining.out = out
	end
end

local function check_mining()
	local m = mining
	local n = m.surface.count_entities_filtered{force=force}
	if not m.out then
		assert(game.tick - m.started < 1000, "queued mining timeout")
		if n > 0 then
			m.placed = true
			if m.cancel then assert(remote.call("aether-architect", "job_cancel", m.id)) end
		end
		return
	end
	local out = m.out
	check("mine-clean-" .. m.mode, n == 0 and m.placed and not out.error, out.error)
	if m.cancel then
		check("mine-cancel-" .. m.mode, out.cancelled and not out.blueprint and not out.blueprint_book)
	else
		local inv = game.create_inventory(1)
		assert(inv[1].import_stack(out.blueprint) == 0)
		local drills, turns = 0, 0
		for _, e in pairs(inv[1].get_blueprint_entities()) do
			local kind = prototypes.entity[e.name].type
			if kind == "mining-drill" then drills = drills + 1 end
			if kind == "transport-belt" and e.direction ~= defines.direction.east then turns = turns + 1 end
		end
		check("mine-direct-collectors-" .. m.mode, #out.field.exits == 50 and turns == 0, turns)
		local chunks = 0
		for _ in m.surface.get_chunks() do chunks = chunks + 1 end
		check("mine-bounded-chunks-" .. m.mode, chunks < 400, chunks)
		check("mine-sliced-export-" .. m.mode, drills == 100 and out.field.failed == 0
			and out.job.slices > 4 and out.job.slices == out.job.ticks, out.job.slices)
		inv.destroy()
	end
	game.delete_surface(m.surface)
	if m.mode == "classic" then start_mining("compact", false)
	elseif m.mode == "compact" then start_mining("bundle", true)
	else stage = "belt-output" end
end

local function check_belt_output()
	if not output_started then
		local s = game.create_surface("inserter-output-test")
		s.generate_with_lab_tiles = true
		s.request_to_generate_chunks({0, 0}, 1)
		s.force_generate_chunk_requests()
		local function place(name, x, y, direction)
			return assert(s.create_entity{name=name, position={x+.5,y+.5},
				direction=direction, force=force})
		end
		local power = place("electric-energy-interface", -2, 0)
		power.power_production = 1e8
		power.electric_buffer_size = 1e8
		place("substation", -4, 0)
		local variants = {
			{"fast-inserter", "transport-belt"}, {"fast-inserter", "fast-transport-belt"},
			{"stack-inserter", "transport-belt"},
		}
		for i, variant in ipairs(variants) do
			local inserter, belt = table.unpack(variant)
			local y = i * 3
			local chest = place("steel-chest", 0, y-1)
			place(inserter, 0, y, defines.direction.north)
			place(belt, 0, y+1, defines.direction.east)
			local receiver = place(belt, 1, y+1, defines.direction.east)
			output_fixtures[i] = {chest=chest, receiver=receiver, belt=belt, inserter=inserter, count=0}
		end
		output_started = game.tick
	end
	local elapsed = game.tick - output_started
	for _, f in ipairs(output_fixtures) do
		f.chest.insert{name="iron-plate", count=100}
		local moved = 0
		for lane=1,2 do
			moved = moved + f.receiver.get_transport_line(lane).remove_item{name="iron-plate", count=100}
		end
		if elapsed>600 then f.count = f.count + moved end
	end
	if elapsed==3000 then
		for _, f in ipairs(output_fixtures) do
			local belt_ips = prototypes.entity[f.belt].belt_speed * 480
			local planned = Protos.inserter_belt_output(f.inserter, force, belt_ips)
			local measured = f.count / 40
			check("inserter-output-"..f.inserter.."-"..f.belt, math.abs(planned-measured)<0.1,
				string.format("%.2f items/s planned, %.2f measured", planned, measured))
		end
		finish()
	end
end

local function run_cancel()
	local ok = remote.call("aether-architect", "job_cancel", cancel_id)
	check("cancel-called", ok == true)
	check("cancel-callback", cancel_out and cancel_out.cancelled == "remote",
		cancel_out and cancel_out.cancelled)
	check("cancel-no-job", #remote.call("aether-architect", "jobs") == 0)
	check("cancel-clean", clean_area() == 0, clean_area())
	stage = "init"
	callbacks.init = function(id, out)
		check("init-error", type(out) == "table" and out.error,
			out and (out.error or out.cancelled or "no error"))
		check("init-no-job", #remote.call("aether-architect", "jobs") == 0)
		check("init-clean", clean_area() == 0, clean_area())
		stage = "refusal-start"
	end
	local job = shallow(args)
	job.mode = "classic"
	job.blueprint_out = false
	job.on_done = { interface = "stability", func = "done" }
	-- The origin is legal but the measured build crosses the map edge.
	-- A build_begin error must retire the job and notify its owner once.
	job.origin = {x = 999999, y = 0}
	local id = remote.call("aether-architect", "job_start", job)
	check("init-start", id and id.id, id and id.error)
	if not (id and id.id) then finish() end
end

local function start_refusal()
	stage = "refusal"
	callbacks.refusal = function(_, out)
		check("material-refusal", type(out.error) == "string"
			and out.error:match("^unsupported%-fluid%-"), out.error)
		check("material-refusal-clean", clean_area() == 0
			and #remote.call("aether-architect", "jobs") == 0)
		stage = "fallback-start"
	end
	local job = shallow(args)
	job.mode, job.blueprint_out = "classic", false
	job.on_done = { interface = "stability", func = "done" }
	-- A precomputed multi-output plan without a routable fluid ledger.
	job.result = { flow_v = 1, missing = {}, material_flows = {}, steps = {
		{ kind = "factory", count = 1, machine = "oil-refinery",
			crafts_per_sec = 0.1, crafts_per_machine = 0.2,
			recipe = "advanced-oil-processing", item = "fluid/petroleum-gas" },
	} }
	local started = remote.call("aether-architect", "job_start", job)
	check("material-refusal-start", started.id, started.error)
	if not started.id then finish() end
end

script.on_event(defines.events.on_tick, function(event)
	if stage == "done" then return end
	local ok, err = xpcall(function()
		-- Internal diagnostic jobs use this harness's own storage.
		Jobs.on_tick(event)
		if stage == "setup" then
			write()
			setup()
		elseif stage == "fluid-check" then
			start_classic()
		elseif stage == "overlap-start" then
			start_overlap()
		elseif stage == "overlap" then
			check_overlap()
		elseif stage == "summary-start" then
			start_summary("classic", false)
		elseif stage == "summary" then
			check_summary()
		elseif stage == "heat-start" then
			start_heat()
		elseif stage == "cancel-start" and not cancel_id then
			start_cancel()
		elseif stage == "cancel" and game.tick >= cancel_tick and (clean_area() > 0 or game.tick > cancel_tick + 600) then
			check("cancel-during-construction", clean_area() > 0)
			run_cancel()
		elseif stage == "refusal-start" then
			start_refusal()
		elseif stage == "fallback-start" then
			start_fallback()
		elseif stage == "mixed-start" then
			start_mixed(false)
		elseif stage == "mixed" then
			check_mixed()
		elseif stage == "mine-start" then
			start_mining("classic", false)
		elseif stage == "mining" then
			check_mining()
		elseif stage == "belt-output" then
			check_belt_output()
		end
	end, debug.traceback)
	if not ok then
		report.status = "error"
		report.error = err
		stage = "done"
		write()
	end
end)
