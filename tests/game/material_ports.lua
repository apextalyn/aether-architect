local P = require("__aether-architect__/scripts/pipeline")
local Jobs = require("__aether-architect__/scripts/jobs")
local Solver = require("__aether-architect__/scripts/solver")
local WARMUP, WINDOW = __WARMUP__, __WINDOW__
local report = { status = "running", engine = script.active_mods.base,
	mods = script.active_mods, scenarios = {} }
local cases = __CASES__
local mode_list = __MODES__
local case_index, mode_index, run_index = 1, 1, 0
local force, current, fixtures = nil, nil, {}

local direction = defines.direction
local deltas = { [direction.north] = {0,-1}, [direction.east] = {1,0},
	[direction.south] = {0,1}, [direction.west] = {-1,0} }
local function write()
	helpers.write_file("material-ports.json", helpers.table_to_json(report), false)
end
local function surface(name)
	local s = game.create_surface(name, { default_enable_all_autoplace_controls = false })
	s.request_to_generate_chunks({0,0},3)
	s.force_generate_chunk_requests()
	local tiles = {}
	for x = -24, 80 do for y = -24, 96 do
		tiles[#tiles+1] = { name = "landfill", position = {x,y} }
	end end
	s.set_tiles(tiles)
	return s
end
local function supply_power(s)
	local powered = {}
	for _, pole in ipairs(s.find_entities_filtered{ type = "electric-pole" }) do
		local id = pole.electric_network_id
		if not powered[id] then
			local e
			for dx = -2, 2 do
				for dy = -2, 2 do
					e = s.create_entity{ name = "electric-energy-interface",
						position = {pole.position.x+dx,pole.position.y+dy}, force = force }
					if e then break end
				end
				if e then break end
			end
			assert(e, "power fixture has no free cell")
			e.power_production, e.electric_buffer_size = 1e9, 1e9
			powered[id] = true
		end
	end
end
local function extend(s, e, facing, fluid, belt, name)
	local v = assert(deltas[facing], "port has no facing")
	local out = e
	for distance = 1, 2 do
		out = assert(s.create_entity{ name = fluid and "pipe" or belt, direction = fluid and nil or e.direction,
			position = { e.position.x+distance*v[1], e.position.y+distance*v[2] }, force = force },
			string.format("port cannot accept a two-tile approach: %s (%g,%g), facing=%d, step=%d",
				name,e.position.x,e.position.y,facing,distance))
	end
	return out
end
local function oil_output(s, tagged, pipe, level)
	-- Output ports face north; stagger neighboring pump+tank fixtures so
	-- their two real storage tank footprints don't overlap.
	local x,y = tagged.position.x,pipe.position.y
	for extra = 1, level*6 do
		assert(s.create_entity{ name="pipe", position={x,y-extra},force=force })
	end
	y=y-level*6
	assert(s.create_entity{ name="pump",direction=direction.north,position={x,y-1.5},force=force })
	local tank=assert(s.create_entity{ name="storage-tank",position={x-1,y-4},force=force })
	assert(s.create_entity{ name="small-electric-pole",position={x+1,y-2},force=force })
	return tank
end

local function inspect_oil(f)
	-- This is the post-import world, not a reconstruction from the plan.
	-- Individual fluid storage boxes, normal joints and underground
	-- endpoint pairs form one graph, even if a box itself has no segment ID.
	local parent = {}
	local function node(e,i) return e.unit_number .. ":" .. i end
	local function find(k)
		if not parent[k] then parent[k]=k end
		local p=k
		while parent[p]~=p do p=parent[p] end
		while parent[k]~=k do local prev=parent[k]; parent[k]=p; k=prev end
		return p
	end
	for _, e in ipairs(f.surface.find_entities_filtered{}) do
		if e.unit_number then
			local readable,n=pcall(function() return e.fluids_count end)
			for i=1,readable and n or 0 do
				local from=node(e,i)
				local resolved,conns=pcall(e.get_fluid_box_pipe_connections,i)
				for _, c in ipairs(resolved and conns or {}) do
					if c.target and c.target.valid and c.target.unit_number then
						local x,y=find(from),find(node(c.target,c.target_fluidbox_index or 1))
						if x~=y then parent[x]=y end
					end
				end
			end
		end
	end
	local boxes, nets, outlets = {}, {}, {}
	for _, port in ipairs(f.fluid_ports) do
		if port.output then outlets[port.key]=find(node(port.e,1)) end
	end
	for _,e in ipairs(f.machines) do
		local r=e.get_recipe()
		local recipe=r and (r.prototype or r)
		local roles={}
		for _,ing in ipairs(recipe and recipe.ingredients or {}) do
			if ing.type=="fluid" then roles[ing.name]="input" end
		end
		for _,product in ipairs(recipe and recipe.products or {}) do
			if product.type=="fluid" then
				assert(not roles[product.name],"fixture contains a returning fluid")
				roles[product.name]="output"
			end
		end
		for i=1,e.fluids_count do
			local filter=e.get_fluid_filter(i)
			local name=type(filter)=="string" and filter or filter and filter.name
			if name and type(name)~="string" then name=name.name end
			if name and roles[name] then
				local id=find(node(e,i))
				assert(not nets[id] or nets[id]==name,"two refinery/consumer products on one fluid segment")
				nets[id]=name
				local row=boxes[name] or { inputs={}, outputs={} }; boxes[name]=row
				local dest=roles[name]=="output" and row.outputs or row.inputs
				dest[#dest+1]={box=i,id=id,recipe=recipe.name,position=e.position}
			end
		end
	end
	f.row.imported_oil_boxes, f.row.imported_oil_outlets=boxes,outlets
	for _,name in ipairs(f.oil_paths.internal) do
		local m=assert(boxes[name]); local matched=false
		for _,out in ipairs(m.outputs) do for _,feed in ipairs(m.inputs) do
			if out.id==feed.id then matched=true end
		end end
		assert(matched,"fluid product does not reach consumer: "..name)
		if f.oil_paths.sources then
			local segment = assert(m.outputs[1]).id
			local source_recipes, consumer_recipes = {}, {}
			for _, port in ipairs(m.outputs) do
				assert(port.id == segment, "isolated producer: " .. port.recipe)
				source_recipes[port.recipe] = true
			end
			for _, port in ipairs(m.inputs) do
				assert(port.id == segment, "isolated consumer: " .. port.recipe)
				consumer_recipes[port.recipe] = true
			end
			local sources, consumers = 0, 0
			for _ in pairs(source_recipes) do sources = sources + 1 end
			for _ in pairs(consumer_recipes) do consumers = consumers + 1 end
			assert(sources == f.oil_paths.sources and consumers == f.oil_paths.consumers,
				"shared pipe did not connect every distinct recipe")
			f.row.shared_liquid = { fluid = name, sources = sources, consumers = consumers }
		end
		if f.oil_paths.require_branches then
			local recipes = {}
			for _, feed in ipairs(m.inputs) do
				local supplied = false
				for _, out in ipairs(m.outputs) do if out.id == feed.id then supplied = true end end
				assert(supplied, "isolated fluid consumer: " .. feed.recipe)
				recipes[feed.recipe] = true
			end
			local n = 0
			for _ in pairs(recipes) do n = n + 1 end
			assert(n >= 2, "test expected two distinct fluid consumer recipes")
		end
	end
	for _,name in ipairs(f.oil_paths.outlets) do
		local row=assert(boxes[name]); local matched=false
		for _,out in ipairs(row.outputs) do if out.id==outlets["fluid/"..name] then matched=true end end
		assert(matched,"fluid output is not connected to its export: "..name)
	end
end

local function make_fixture(c, built, bp)
	local row, r = c.row, c.args.result
	row.presentation = built.presentation
	if c.individual_ports then
		assert(row.presentation and row.presentation.material_verified,
			"blueprint omitted successful material verification status")
	end
	row.compact = built.compact and built.compact.winner or nil
	row.compact_reason = built.compact and built.compact.reason or nil
	row.compact_details = built.compact
	row.routing = built.plan.routing_issues
	row.geometry = { width = built.w, height = built.h, mismatches = built.plan.geometry_mismatch }
	row.ledger = r.material_flows
	row.steps = r.steps
	assert(bp and bp.valid_for_read and bp.is_blueprint_setup(), "empty exported blueprint")
	local str = bp.export_stack()
	helpers.write_file(row.name .. ".txt", str, false)
	local inv = game.create_inventory(1)
	local bp2 = inv[1]
	assert(bp2.import_stack(str) == 0, "blueprint import failed")
	local entities = bp2.get_blueprint_entities()
	assert(entities and #entities > 0)
	local world = surface(row.name .. "-placed")
	local ghosts = bp2.build_blueprint{ surface = world, force = force,
		position = {0,0}, build_mode = defines.build_mode.forced }
	assert(#ghosts == #entities, "blueprint incomplete on placement")
	row.objects, row.reimport = #entities, true
	local f = { row = row, surface = world, machines = {}, inputs = {}, outputs = {},
		accepted = {}, exported = {}, names = {}, snapshots = {}, fluid_ports = {},
		input_rates = c.individual_ports and {} or nil }
	local physical_ports = {}
	for _, g in ipairs(ghosts) do
		local tags = g.tags or {}
		local _, e = g.revive()
		assert(e and not e.name:find("infinity",1,true), "cheat entity or failed revive")
		if e.type == "assembling-machine" or e.type == "furnace" then f.machines[#f.machines + 1] = e end
		local inputs = tags["aether-architect-supplies"]
		if inputs then physical_ports[#physical_ports + 1] = { e = e, input = inputs } end
		local output = tags["aether-architect-product"]
		if output then physical_ports[#physical_ports + 1] = { e = e, output = output } end
	end
	inv.destroy()
	row.ports = {}
	local fluid_outputs={}
	for _, entry in ipairs(physical_ports) do
		local e = entry.e
		if entry.input then
			local first = entry.input[1]
			local end_point = extend(world, e, (first.direction+8)%16, first.type == "fluid", built.belt_set.belt, first.name)
			for _, p in ipairs(entry.input) do
				local key = p.type .. "/" .. p.name
				local owed = c.declared[key]
				assert(owed and owed > 0, "unexpected/hidden external: " .. key)
				f.inputs[key] = f.inputs[key] or {}
				f.inputs[key][#f.inputs[key] + 1] = end_point
				if f.input_rates then
					f.input_rates[key] = f.input_rates[key] or {}
					f.input_rates[key][#f.inputs[key]] = p.rate or false
				end
				row.ports[#row.ports + 1] = { key = key, direction = "input", position = e.position,
					role = p.role, port_rate = p.rate }
				if p.type == "fluid" then f.fluid_ports[#f.fluid_ports + 1] = { key = key, e = e } end
			end
		else
			local p = entry.output
			local key = p.type .. "/" .. p.name
			if c.expected[key] then
				local end_point = extend(world, e, (p.direction+8)%16, p.type == "fluid", built.belt_set.belt, p.name)
				f.outputs[key] = f.outputs[key] or {}
				f.outputs[key][#f.outputs[key] + 1] = end_point
				row.ports[#row.ports + 1] = { key = key, direction = "output", position = e.position,
					role = p.role, port_rate = p.rate }
				if p.type == "fluid" then
					f.fluid_ports[#f.fluid_ports + 1] = { key = key, e = e, output = true }
					fluid_outputs[#fluid_outputs+1]={key=key,e=e,pipe=end_point}
				end
			end
		end
	end
	table.sort(fluid_outputs,function(a,b) return a.e.position.x<b.e.position.x end)
	for i, out in ipairs(fluid_outputs) do f.outputs[out.key]={oil_output(world,out.e,out.pipe,i-1)} end
	for key, cap in pairs(c.declared) do
		assert(f.inputs[key], "missing declared external: " .. key)
		if f.input_rates then
			local rates = f.input_rates[key]
			if #rates == 1 and not rates[1] then rates[1] = cap end
			local declared = 0
			for _, n in ipairs(rates) do
				declared = declared + assert(n, "multiple input ports lack individual rates: " .. key)
			end
			assert(math.abs(declared-cap) < 1e-7, "blueprint input rates do not match the cap: " .. key)
		end
		f.names[#f.names + 1] = key
	end
	table.sort(f.names)
	for key in pairs(c.expected) do assert(f.outputs[key], "missing isolated export: " .. key) end
	supply_power(world)
	f.declared, f.expected, f.started = c.declared, c.expected, game.tick
	f.oil_paths = c.oil_paths
	row.declared, row.expected = c.declared, c.expected
	fixtures[#fixtures + 1] = f
end

local function args_for(kind, mode, n)
	local targets, externals, recipe_for, expected, declared, oil_paths, outside
	local branch = kind:find("^branches")
	if kind:find("^fluid%-many") then
		local rotated = kind == "fluid-many-rotated"
		local p = rotated and "aa-liquid-folio-" or "aa-fluid-merge-"
		local raw = rotated and {"water","crude-oil","light-oil","lubricant"}
			or {"water","crude-oil","petroleum-gas","heavy-oil"}
		local n = kind == "fluid-many-excess" and 3 or 4
		targets = {{kind="fluid",name=p.."out-a",rate=12},{kind="fluid",name=p.."out-b",rate=14},
			{name=p.."end-a",rate=2},{name=p.."end-b",rate=n}}
		declared = {["fluid/"..raw[1]]=8,["fluid/"..raw[2]]=10,["fluid/"..raw[3]]=6,
			["fluid/"..raw[4]]=11,["item/coal"]=2,["item/iron-plate"]=n}
		expected = {["fluid/"..p.."out-a"]=12,["fluid/"..p.."out-b"]=14,
			["item/"..p.."end-a"]=2,["item/"..p.."end-b"]=n}
		if not rotated then
			recipe_for = {["fluid/"..p.."out-a"]=p.."make-a",["fluid/"..p.."out-b"]=p.."make-b"}
		end
		oil_paths = { internal={p.."shared"}, outlets={p.."out-a",p.."out-b"}, sources=2, consumers=2 }
	elseif branch then
		local renamed = kind == "branches-renamed"
		local p = renamed and "aa-branch-rename-" or "aa-network-"
		local m = renamed and {"z-major","a-major"} or {"main-1","main-2"}
		local c = renamed and {"a-final","z-final"} or {"end-1","end-2"}
		local raw = renamed and {"copper-plate","stone-brick"} or {"iron-plate","steel-plate"}
		local n1, n2 = 2,3
		if kind == "branches-partial" then n1,n2 = 3,4
		elseif kind == "branches-excess" then n1,n2 = 1,2
		elseif kind == "branches-capacity" then n1,n2 = 16,16 end
		targets = {{name=p..m[1],rate=2},{name=p..m[2],rate=3},
			{name=p..c[1],rate=n1},{name=p..c[2],rate=n2}}
		declared = {["item/"..raw[1]]=2,["item/"..raw[2]]=3,["fluid/water"]=(n1+n2)*4}
		outside = {["item/"..raw[1]]=true,["item/"..raw[2]]=true,["fluid/water"]=true}
		if n1+n2 > 5 then declared["item/"..p.."shared"] = n1+n2-5 end
		expected = {["item/"..p..m[1]]=2,["item/"..p..m[2]]=3,
			["item/"..p..c[1]]=n1,["item/"..p..c[2]]=n2}
		oil_paths = { internal={p.."liquid"}, outlets={}, require_branches=true }
	elseif kind == "recipe-replay" or kind == "recipe-forced" or kind == "recipe-intermediate" then
		local p = "aa-replay-"
		targets = {{kind="fluid",name=p.."feed",rate=20}}
		declared = {["fluid/water"]=10,["fluid/crude-oil"]=20}
		expected = {["fluid/"..p.."feed"]=20,["fluid/"..p.."drain"]=10}
		oil_paths = { internal={}, outlets={p.."feed",p.."drain"} }
		if kind == "recipe-intermediate" then
			targets = {{name=p.."target",rate=2}}
			declared["item/coal"] = 2
			expected["fluid/"..p.."feed"], expected["item/"..p.."target"] = nil, 2
			oil_paths = { internal={p.."feed"}, outlets={p.."drain"} }
		end
		if kind == "recipe-forced" then recipe_for = {["fluid/"..p.."feed"]=p.."invalid-recipe"} end
	elseif kind == "oil" then
		targets = {{kind="item",name="plastic-bar",rate=1.1},{kind="fluid",name="lubricant",rate=5}}
		declared = {["fluid/crude-oil"]=20,["fluid/water"]=10,["item/coal"]=0.55}
		recipe_for = {["fluid/petroleum-gas"]="advanced-oil-processing",["fluid/heavy-oil"]="advanced-oil-processing",
			["fluid/lubricant"]="lubricant"}
		expected = {["item/plastic-bar"]=1.1,["fluid/lubricant"]=5,["fluid/light-oil"]=9}
		oil_paths = { internal={"petroleum-gas","heavy-oil"}, outlets={"light-oil","lubricant"} }
	elseif kind == "oil-variant" then
		targets = {{kind="item",name="aa-ports-sheet",rate=2}}
		declared = {["fluid/crude-oil"]=16,["fluid/water"]=8,["item/coal"]=1}
		recipe_for = {["fluid/aa-ports-feed"]="aa-ports-separate"}
		expected = {["item/aa-ports-sheet"]=2,["fluid/aa-ports-spill"]=6}
		oil_paths = { internal={"aa-ports-feed"}, outlets={"aa-ports-spill"} }
	else
		local p = "aether-solver-early-"
		local need = kind == "item-full" and 4 or 8
		targets = {{kind="item",name=p.."a-consumer",rate=need},{kind="item",name=p.."z-main",rate=3}}
		declared = {["item/iron-plate"]=(need*2+3)*1.5}
		if need > 6 then declared["item/"..p.."b-side"] = 2 end
		expected = {["item/"..p.."a-consumer"]=need,["item/"..p.."z-main"]=3}
		if need < 6 then expected["item/"..p.."b-side"] = 2 end
	end
	externals = outside or {}
	if not outside then
		for key in pairs(declared) do
			if not key:find("b-side",1,true) then externals[key] = true end
		end
	end
	local args = { plan_surface = game.surfaces.nauvis,
		stamp_surface = surface("material-lab-" .. n), origin = {x=0,y=0},
		force = force, mode = mode, targets = targets,
		material_routing = (kind == "branches-renamed" or kind == "fluid-many-rotated"
			or kind:find("^recipe%-")) and "auto" or true,
		prefs = { unit="sec", belt="fast-transport-belt", inserter="bulk-inserter", surplus="off",
			external=externals, recipe_for=recipe_for } }
	return args, declared, expected, oil_paths
end
local function start(kind, mode)
	run_index = run_index + 1
	local args, declared, expected, oil_paths = args_for(kind, mode, run_index)
	local row = { name = kind .. "-" .. mode, requested_mode = mode, ok = false }
	report.scenarios[#report.scenarios + 1] = row
	write()
	local function observed_solve(call)
		local solve, passes = Solver.solve, {}
		Solver.solve = function(params)
			local answer = solve(params)
			passes[#passes+1] = { material = params.material_routing, version = answer.flow_v,
				missing = answer.missing, steps = answer.steps,
				lubricant_candidates = answer.candidates and answer.candidates["fluid/lubricant"] }
			return answer
		end
		local ok, result, err, detail = pcall(P.solve, call)
		Solver.solve = solve
		assert(ok,result)
		return result, err, detail, passes
	end
	if kind == "oil" then
		-- Same force, surface, demands and caps. Only one ordinary recipe
		-- choice differs; neither pass stamps or starts a queue entry.
		local auto = {}
		for k,v in pairs(args) do auto[k]=v end
		auto.prefs={}
		for k,v in pairs(args.prefs) do auto.prefs[k]=v end
		auto.prefs.recipe_for={}
		for k,v in pairs(args.prefs.recipe_for) do
			if k~="fluid/lubricant" then auto.prefs.recipe_for[k]=v end
		end
		local chosen, reason, detail, passes = observed_solve(auto)
		row.automatic_preflight = { ok=chosen~=nil, reason=reason, detail=detail, passes=passes,
			lubricant_enabled=force.recipes["lubricant"].enabled,
			barrel_enabled=force.recipes["empty-lubricant-barrel"].enabled }
	end
	local result, err, detail, passes = observed_solve(args)
	row.solve_detail, row.solve_passes = detail, passes
	local expected_error = ({
		["branches-excess"] = "unsupported-shared-item-allocation",
		["branches-capacity"] = "unsupported-item-inlet-capacity",
		["fluid-many-excess"] = "unsupported-shared-fluid-allocation",
		["recipe-forced"] = "unsupported-fluid-collector",
	})[kind]
	if expected_error then
		assert(not result and err == "material-routing-unsupported" and detail.reason == expected_error,
			"expected explicit " .. expected_error .. ", got " .. tostring(detail and detail.reason or err))
		if kind == "recipe-forced" then
			assert(detail.alternative and detail.alternative.reason == "no-automatic-retry",
				"an explicitly fixed recipe cannot be replaced")
		end
		row.ok = true
		current = { finished=true }
		return
	end
	assert(result and not result.unconverged, err or "solve did not converge")
	assert(result.flow_v == 1 and result.material_routing == "enabled", "public planner did not enable material routing")
	if kind == "recipe-replay" or kind == "recipe-intermediate" then
		local d = assert(result.material_reason, "invalid-first recipe was not rejected by physical projection")
		assert(d.reason == "alternate-recipe" and d.rejected == "aa-replay-invalid-recipe"
			and d.selected == "aa-replay-viable-recipe", "wrong recipe replay")
		local chosen = false
		for _, step in ipairs(result.steps) do
			assert(step.recipe ~= "aa-replay-invalid-recipe", "rejected recipe leaked into the build")
			if step.recipe == "aa-replay-viable-recipe" then chosen = true end
		end
		assert(chosen, "replay did not select the compatible recipe")
	end
	for k, n in pairs(declared) do
		local flow = assert(result.material_flows[k], "declared material absent from solver: " .. k)
		assert(math.abs(n-flow.external) < 1e-7, "solver external rate mismatch: " .. k)
	end
	args.result = result
	current = { args = args, row = row, declared = declared, expected = expected, oil_paths = oil_paths,
		individual_ports = kind:find("^branches") ~= nil or kind:find("^fluid%-many") ~= nil
			or kind == "recipe-replay" or kind == "recipe-intermediate" }
	current.id = assert(Jobs.start{ owner = "material_test", args = args, profile = row.name,
		blueprint_out = true })
end
local function add_at(end_point, key)
	local k,n=key:match("^(%w+)/(.+)$")
	if k == "fluid" then return end_point.insert_fluid{ name=n,amount=1 } end
	for lane = 1, 2 do
		if end_point.get_transport_line(lane).insert_at_back{ name=n,count=1 } then return 1 end
	end
	return 0
end
local function stats(f, key)
	local k,n=key:match("^(%w+)/(.+)$")
	local s=k=="fluid" and force.get_fluid_production_statistics(f.surface) or force.get_item_production_statistics(f.surface)
	return s.get_input_count(n), s.get_output_count(n)
end
local function sample(f, elapsed)
	local v = { accepted = {}, consumed = {}, produced = {}, delivered = {}, full_output = f.blocked or 0,
		fluid_levels = {} }
	for key, count in pairs(f.accepted) do v.accepted[key] = count end
	for key in pairs(f.declared) do local _, n = stats(f,key); v.consumed[key] = n end
	for key in pairs(f.expected) do
		v.produced[key], v.delivered[key] = stats(f,key), f.exported[key] or 0
	end
	for _, port in ipairs(f.fluid_ports) do
		local id = port.e.get_fluid_segment_id(1)
		assert(id, "fluid port has no physical segment: " .. port.key)
		local fluid = port.e.get_fluid_segment_fluid(1)
		if fluid then
			assert(port.key == "fluid/"..fluid.name, "fluid product mixed at tagged port")
			v.fluid_levels[port.key] = (v.fluid_levels[port.key] or 0) + fluid.amount
		end
	end
	f.snapshots[#f.snapshots + 1] = v
	if elapsed ~= WARMUP+WINDOW then return end
	local row = f.row
	row.samples, row.warmup_ticks, row.measure_ticks = {}, WARMUP, WINDOW
	row.actual = { accepted = {}, consumed = {}, produced = {}, delivered = {}, warmup_accepted = f.snapshots[1].accepted }
	local before = f.snapshots[1]
	for field, by_key in pairs(row.actual) do
		if field ~= "warmup_accepted" then
			for key, count in pairs(v[field]) do by_key[key] = (count - (before[field][key] or 0)) * 60 / WINDOW end
		end
	end
	for i = 2, #f.snapshots do
		local a,b=f.snapshots[i-1],f.snapshots[i]
		local row_sample={delivered={},full_output=b.full_output-a.full_output,fluid_levels=b.fluid_levels}
		for key in pairs(f.expected) do row_sample.delivered[key]=((b.delivered[key]or 0)-(a.delivered[key]or 0))*300/WINDOW end
		row.samples[#row.samples+1]=row_sample
	end
	row.ok = true
	for key, cap in pairs(f.declared) do
		if (row.actual.accepted[key] or 0) > cap + 60/WINDOW
			or (row.actual.consumed[key] or 0) < cap*0.95 then row.ok = false end
	end
	for key, want in pairs(f.expected) do
		if math.abs((row.actual.delivered[key] or 0)-want) > want*0.05 then row.ok=false end
		for _, part in ipairs(row.samples) do
			if part.delivered[key] < want*0.95 - 300/WINDOW then row.ok=false end
		end
	end
	f.finished = true
	write()
end
local function step(f, tick)
	local elapsed = tick - f.started
	if elapsed < 1 then return end
	local used_segments = {}
	for _, port in ipairs(f.fluid_ports) do
		local id = port.e.get_fluid_segment_id(1)
		if id then
			assert(not used_segments[id] or used_segments[id] == port.key, "fluid nets share a segment")
			used_segments[id] = port.key
		end
	end
	for _, key in ipairs(f.names) do
		local cap, targets = f.declared[key], f.inputs[key]
		if f.input_rates then
			for i, limit in ipairs(f.input_rates[key]) do
				local left = math.floor(elapsed*limit/60+1e-8)-math.floor((elapsed-1)*limit/60+1e-8)
				while left > 0 do
					local placed = add_at(targets[i], key)
					if placed == 0 then break end
					f.accepted[key] = (f.accepted[key] or 0) + placed
					left = left - 1
				end
			end
		else
			local left = math.floor(elapsed*cap/60+1e-8)-math.floor((elapsed-1)*cap/60+1e-8)
			while left > 0 do
				local placed = 0
				for i = 1, #targets do
					placed = add_at(targets[(elapsed+i)%#targets+1], key)
					if placed > 0 then break end
				end
				if placed == 0 then break end
				f.accepted[key] = (f.accepted[key]or 0)+placed
				left = left-1
			end
		end
	end
	for key, points in pairs(f.outputs) do
		local k,n=key:match("^(%w+)/(.+)$")
		for _, e in ipairs(points) do
			local removed=0
			if k == "fluid" then
				local contents=e.remove_fluid(1,1000)
				if contents then assert(contents.name==n,"wrong drained fluid"); removed=contents.amount end
			else
				for lane=1,2 do
					local line=e.get_transport_line(lane)
					for _, stack in pairs(line.get_contents()) do
						assert(stack.name==n,"wrong item at a dedicated output: "..stack.name.." expected "..n)
						removed=removed+line.remove_item(stack)
					end
				end
			end
			f.exported[key]=(f.exported[key]or 0)+removed
		end
	end
	for _, e in ipairs(f.machines) do
		if e.status==defines.entity_status.full_output then f.blocked=(f.blocked or 0)+1 end
	end
	if (elapsed==60 or elapsed==WARMUP) and f.oil_paths then inspect_oil(f) end
	if elapsed>=WARMUP and (elapsed-WARMUP)%(WINDOW/5)==0 then sample(f,elapsed) end
end

Jobs.owners.material_test = {
	finished = function(_, built, bp)
		local ok, err = xpcall(make_fixture, debug.traceback, current, built, bp)
		if not ok then current.error=err end
		current.finished = true
	end,
	failed = function(_, err) current.error = err end,
}
script.on_event(defines.events.on_tick,function(event)
	if report.status ~= "running" then return end
	local ok, err = xpcall(function()
		if not force then
			force = game.create_force("material-check")
			force.research_all_technologies()
			for _, tech in pairs(force.technologies) do
				for _, effect in pairs(tech.prototype.effects) do
					if effect.type == "change-recipe-productivity" then tech.researched=false; break end
				end
			end
		end
		if not current and cases[case_index] then
			local ready = true
			if mode_index == 1 then
				-- Complete the earlier case before starting a new recipe family.
				-- A distinct shape failure must not discard completed measurements.
				for _, f in ipairs(fixtures) do if not f.finished then ready=false; break end end
			end
			if ready then start(cases[case_index],mode_list[mode_index]) end
		end
		if current then
			-- The target mod has its own queue event; explicitly drive the
			-- isolated worker with this test-mod owner registered here.
			Jobs.on_tick(event)
			assert(not current.error,current.error)
			if current.finished then
				current = nil
				mode_index = mode_index + 1
				if not mode_list[mode_index] then case_index, mode_index=case_index+1, 1 end
			end
		end
		local all_done = not current and not cases[case_index]
		for _, f in ipairs(fixtures) do
			if not f.finished then step(f,event.tick) end
			all_done = all_done and f.finished
		end
		if all_done then
			report.status="passed"
			for _, row in ipairs(report.scenarios) do if not row.ok then report.status="failed" end end
			write()
		end
	end,debug.traceback)
	if not ok then report.status,report.error="failed",err; write() end
end)
