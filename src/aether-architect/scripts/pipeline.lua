-- Solve production plans and build blueprints for the planner and remote callers.
--
--   pipeline.solve{ plan_surface, force, targets, prefs, material_routing }
--       -> solver result (+ global_power), or nil, error, detail
--   pipeline.build{ plan_surface, stamp_surface, force, result, targets,
--                   prefs, origin, keep, blueprint, mode, trace }
--       -> { area, w, h, plan, routes, pipes, gp, belt_set, ... }
--
-- `targets` are GUI rows: { kind = "item"|"fluid", name, rate } with the
-- rate in prefs.unit ("s", "min" or "belt"). `prefs` is the GUI's prefs
-- table: { unit, belt, inserter, surplus, segments, recipe_for,
-- machine_for, external }.
--
-- A nil candidate builds Classic. Compact evaluates candidates through
-- build_one and exports the selected build or a Classic fallback.
-- The caller supplies a separate, disposable stamp surface. Factory builds copy
-- surface-wide properties from the plan surface and clear the build area.
-- The optional args.created list records entities for candidate cleanup.

local supply = require("scripts.supply")
local heat = require("scripts.heat")
local solver = require("scripts.solver")
local layout = require("scripts.layout")
local router = require("scripts.router")
local piper = require("scripts.piper")
local material = require("scripts.material")
local miner = require("scripts.miner")
local protos = require("scripts.protos")
local compact = require("scripts.compact")
local rate = require("scripts.rate")
local verify = require("scripts.verify")

local pipeline = {}

pipeline.DEFAULT_MODE = "classic"

-- One ceiling for every launch point: the planner GUI, the remote build and
-- the remote job. It is a memory/save-size limit, not a timeout.
pipeline.MAX_PLAN_MACHINES = 2000
function pipeline.plan_machines(result)
	local steps = type(result) == "table" and result.steps
	if type(steps) ~= "table" then return 0 end
	local n = 0
	for i = 1, table_size(steps) do
		local step = steps[i]
		local count = type(step) == "table" and step.count
		if type(count) ~= "number" or count < 1 or count % 1 ~= 0 then return 0 end
		n = n + count
	end
	return n
end

-- nil when the plan may be built, else a serialisable reason (remote API).
function pipeline.plan_limit_error(result)
	local n = pipeline.plan_machines(result)
	if n == 0 then return "bad-args: result.steps must list positive integer machine counts" end
	if n > pipeline.MAX_PLAN_MACHINES then
		return string.format("plan-too-big: %s machines (limit %d)",
			tostring(n), pipeline.MAX_PLAN_MACHINES)
	end
end

-- Factorio limits even an unbounded map to a million tiles in each direction.
local function fits_axis(origin, length, size)
	local limit = size and size > 0 and size / 2 or 1000000
	return type(origin) == "number" and origin >= -limit and origin + length <= limit
end

function pipeline.fits_map(origin, width, height, map)
	return type(origin) == "table" and fits_axis(origin.x, width, map and map.width)
		and fits_axis(origin.y, height, map and map.height)
end

-- A build mutates the entire stamp surface's properties and clears its area.
function pipeline.surface_error(args)
	if args and args.plan_surface and args.plan_surface == args.stamp_surface then
		return "bad-args: stamp_surface must differ from plan_surface"
	end
end

function pipeline.plan_error(result)
	if type(result) == "table" and result.unconverged then return "plan-unconverged" end
	return pipeline.plan_limit_error(result)
end

-- surplus headroom choices: solver params.headroom values by key
pipeline.SURPLUS = {
	{ key = "off", value = 0, label = { "aether-architect.surplus-off" } },
	{ key = "auto", value = "auto", label = { "aether-architect.surplus-auto" } },
	{ key = "1", value = 0.01, label = "1 %" },
	{ key = "2", value = 0.02, label = "2 %" },
	{ key = "5", value = 0.05, label = "5 %" },
}
function pipeline.surplus_index(k)
	for i, o in ipairs(pipeline.SURPLUS) do
		if o.key == k then return i end
	end
	return 1
end
function pipeline.surplus_value(k)
	return pipeline.SURPLUS[pipeline.surplus_index(k)].value
end

-- Divide the target rates before solving so the blueprint shows one of N
-- identical copies. Each copy needs its own connections, and rounding its
-- machine counts can add machines to the combined design.
pipeline.SEGMENTS = { 1, 2, 3, 4, 6, 8 }
function pipeline.segments_index(n)
	for i, v in ipairs(pipeline.SEGMENTS) do
		if v == n then return i end
	end
	return 1
end
function pipeline.segments_of(prefs)
	local n = prefs and prefs.segments
	if type(n) == "number" and n >= 1 and n < math.huge and n == math.floor(n) then
		return n
	end
	return 1
end

pipeline.BUNDLE_REQUIRED = "mixed-layout-requires-composition"

function pipeline.classify(result)
	local fields, factory = 0, false
	for _, step in ipairs((result or {}).steps or {}) do
		if step.kind == "mine" then fields = fields + 1
		else factory = true end
	end
	if fields > 1 or (fields == 1 and factory) then return "bundle" end
	if fields == 1 then return "mine" end
	return factory and "factory" or "empty"
end

-- A mine step reserves its own requested target. A matching factory import
-- is not evidence that the reserved ore can be counted a second time.
function pipeline.partition(args)
	local result = args.result
	if pipeline.classify(result) ~= "bundle" then return nil, "not-a-bundle" end
	local limit = pipeline.plan_error(result)
	if limit then return nil, limit end
	local out = { kind = "bundle", segments = pipeline.segments_of(args.prefs),
		members = {}, transfers = {} }
	local ids, mine_targets, members_of_step = {}, {}, {}
	local function add(id, kind)
		local view = { composition_member = id, steps = {}, requested = {},
			global_power = result.global_power, missing = {} }
		if kind == "factory" then
			for k, v in pairs(result) do
				if view[k] == nil and k ~= "material_flows" then view[k] = v end
			end
			view.missing = result.missing or {}
		end
		local member = { id = id, order = #out.members + 1, kind = kind,
			targets = {}, result = view }
		out.members[#out.members + 1], ids[id] = member, member
		return member
	end
	for _, step in ipairs(result.steps) do
		local member
		if step.kind == "mine" then
			local name = type(step.item) == "string" and step.item:match("^item/(.+)$")
			if not name or mine_targets[step.item] then
				return nil, "invalid-mine-member", step.item
			end
			member = add("mine/" .. name, "mine")
			mine_targets[step.item] = member
		else
			member = ids.factory or add("factory", "factory")
		end
		member.result.steps[#member.result.steps + 1] = step
		if step.flow_id then members_of_step[step.flow_id] = member end
	end
	for _, target in ipairs(args.targets or {}) do
		if target.name then
			local key = (target.kind or "item") .. "/" .. target.name
			local member = mine_targets[key] or ids.factory
			if not member then return nil, "unassigned-bundle-target", key end
			member.targets[#member.targets + 1] = target
			member.result.requested[key] = (result.requested or {})[key]
		end
	end
	for _, member in ipairs(out.members) do
		if not member.targets[1] then return nil, "missing-bundle-target", member.id end
	end
	if result.flow_v == 1 and result.material_flows then
		local factory = ids.factory
		if factory then factory.result.material_flows = {} end
		for key, flow in pairs(result.material_flows) do
			local copy, exclude = nil, false
			for _, p in ipairs(flow.producers) do
				local m = members_of_step[p.step]
				if not m then return nil, "invalid-bundle-flow", key end
				if m.kind == "mine" then
					if p.internal > 1e-9 or p.surplus > 1e-9 then
						return nil, "unallocated-bundle-transfer", key
					end
					exclude = true
				end
			end
			if factory then
				if not exclude then copy = flow
				else
					copy = { required = flow.required, internal = flow.internal,
						external = flow.external, produced = 0, target = 0, surplus = 0,
						consumers = flow.consumers, producers = {} }
					local indexes = {}
					for i, p in ipairs(flow.producers) do
						if members_of_step[p.step] == factory then
							local index = #copy.producers + 1
							indexes[i], copy.producers[index] = index, p
							copy.produced = copy.produced + p.rate
							copy.target = copy.target + p.target
							copy.surplus = copy.surplus + p.surplus
						end
					end
					if flow.transfers then
						copy.transfers = {}
						for _, t in ipairs(flow.transfers) do
							local producer = indexes[t.producer]
							if not producer then return nil, "unallocated-bundle-transfer", key end
							copy.transfers[#copy.transfers + 1] = {
								producer = producer, consumer = t.consumer, rate = t.rate }
						end
					end
					copy.target_requested = factory.result.requested[key] or 0
					copy.target_shortfall = flow.target_shortfall
					if #copy.producers == 0 and #copy.consumers == 0 then copy = nil end
				end
				factory.result.material_flows[key] = copy
			end
		end
	end
	return out
end

-- router target keys for GUI target rows: fluid targets leave through
-- export pipe headers, never belts
function pipeline.target_keys(targets)
	local keys = {}
	for _, t in ipairs(targets or {}) do
		if t.name and t.kind ~= "fluid" then
			keys[#keys + 1] = (t.kind or "item") .. "/" .. t.name
		end
	end
	return keys
end

local function fluid_exports(targets, steps)
	local requested, exports = {}, {}
	for _, target in ipairs(targets or {}) do
		if target.kind == "fluid" and target.name then requested[target.name] = true end
	end
	if not next(requested) then return exports end
	for _, step in ipairs(steps) do
		local recipe = step.recipe and prototypes.recipe[step.recipe]
		for _, product in ipairs(recipe and recipe.products or {}) do
			if product.type == "fluid" and requested[product.name] then
				exports[product.name] = true
			end
		end
	end
	return exports
end

local function declared_imports(result, projection)
	local inputs = material.externals(result, projection)
	for _, inlet in ipairs(projection and projection.inputs or {}) do inputs[inlet.key] = inlet.rate end
	return inputs
end

-- A replacement may reduce imports, but may not add or increase any,
-- including inputs declared only by the material projection.
local function imports_unchanged(before, after)
	for key, rate in pairs(after) do
		local flow = before.material_flows and before.material_flows[key]
		local limit = flow and flow.external or before.missing[key] or 0
		if rate > limit + 1e-8 then return false end
	end
	return true
end

function pipeline.solve(args)
	local prefs = args.prefs or {}
	local targets = {}
	local inserter = prefs.inserter or protos.DEFAULT_INSERTER
	local belt = prefs.belt and prototypes.entity[prefs.belt]
	local buildable, by_product = protos.buildable_items(args.force, args.plan_surface)
	local belt_ips = belt and belt.belt_speed * 480 or protos.belt_set(buildable).items_per_sec
	local mult = 1
	if prefs.unit == "min" then
		mult = 1 / 60
	elseif prefs.unit == "belt" then
		mult = belt_ips
	end
	-- The result describes one copy, including its machine counts and rates.
	local segments = pipeline.segments_of(prefs)
	for i, t in ipairs(args.targets or {}) do
		local rate = tonumber(t.rate)
		-- fluid rows: "belts" doesn't apply (pipes, not belts) — the
		-- number is read as plain per-second instead
		local m = (t.kind == "fluid" and prefs.unit == "belt") and 1 or mult
		if t.name then
			rate = rate and rate * m / segments
			if not rate or not (rate > 0 and rate < math.huge) then
				return nil, "invalid-target-rate", i
			end
			targets[#targets + 1] = { type = t.kind or "item", name = t.name, rate = rate }
		end
	end
	if #targets == 0 then
		return nil, "no-targets"
	end
	-- A target marked external would erase its own plan — strip target keys
	-- (the GUI also hides the checkbox on target rows; this is the backstop)
	local external = {}
	for k, enabled in pairs(prefs.external or {}) do
		if enabled then external[k] = true end
	end
	for _, t in ipairs(targets) do
		external[t.type .. "/" .. t.name] = nil
	end
	local output_ips, output_swings = protos.inserter_belt_output(inserter, args.force, belt_ips)
	local solve_params = {
		buildable = buildable, by_product = by_product,
		surface = args.plan_surface,
		force = args.force,
		targets = targets,
		provided = {},
		inserter_ips = protos.inserter_throughput(inserter, args.force, belt_ips),
		output_ips = output_ips, output_swings = output_swings,
		long_ips = protos.inserter_throughput("long-handed-inserter", args.force, belt_ips),
		belt_ips = belt_ips,
		mine_belt = prefs.belt or false,
		headroom = pipeline.surplus_value(prefs.surplus),
		recipe_overrides = prefs.recipe_for,
		machine_overrides = prefs.machine_for,
		external = external,
		-- Compact can estimate inserter throughput using the slot model.
		anatomy = prefs.anatomy or nil,
		-- Forward the lane-sharing option. The layout tests it for each candidate.
		lane2 = prefs.lane2 or nil,
		-- Mark eligible producer and consumer steps for direct insertion.
		di = prefs.di or nil,
		-- The optional machine policy ranks automatic choices by tiles per
		-- productivity-adjusted craft. Explicit machine choices take priority.
		machine_policy = prefs.machine_policy or nil,
	}
	local result = solver.solve(solve_params)
	local auto = args.material_routing == "auto"
	if auto or args.material_routing == true then
		local fluids = material.wants_explicit_fluids(result, prefs.recipe_for, external)
		local items = material.wants_item_collection(result)
		if auto or fluids or items then
			solve_params.material_routing = true
			solve_params.material_auto = auto
			local candidate = solver.solve(solve_params)
			if candidate.material_plan_error then
				return nil, "material-routing-unsupported", candidate.material_plan_error
			end
			local projection, err, channel, rejected = material.project(candidate)
			local decision
			if auto and err and rejected and solver.material_alternative then
				local alternate, alternate_reason = solver.material_alternative(solve_params, candidate, rejected)
				if alternate then
					local alternative_projection, failure, material_key = material.project(alternate)
					if alternative_projection and (not fluids or alternative_projection.liquids)
						and imports_unchanged(candidate, declared_imports(alternate, alternative_projection))
						and not pipeline.plan_limit_error(alternate) then
						local prior = candidate.steps[rejected]
						local key = prior and prior.item
						local selected
						for _, step in ipairs(alternate.steps) do
							if step.item == key then selected = step.recipe; break end
						end
						decision = { reason = "alternate-recipe", material = key or channel,
							rejected = prior and prior.recipe, selected = selected, cause = err }
						candidate, projection, err, channel = alternate, alternative_projection, nil, nil
					else
						decision = { reason = failure or "alternate-unavailable", material = material_key or channel }
					end
				else
					decision = { reason = alternate_reason or "alternate-unavailable", material = channel }
				end
			end
			if err or (fluids or items) and (not projection or (fluids and not projection.liquids)) then
				return nil, "material-routing-unsupported", {
					reason = err or "no-supported-allocation", material = channel, alternative = decision }
			end
			if projection then
				local belt_set = protos.belt_set(solve_params.buildable, prefs.belt)
				local fits, capacity_error, item_key = material.check_inlets(projection, belt_set)
				if not fits then
					return nil, "material-routing-unsupported", { reason = capacity_error, material = item_key }
				end
				result = candidate
				result.material_routing = "enabled"
				result.material_policy = auto and "auto" or "manual"
				result.material_reason = decision
				result.material_shared = projection.shared
				-- The planner and stamped inlets use the same declarations.
				result.material_external = declared_imports(result, projection)
			elseif auto then
				result.material_policy = "auto"
				result.material_reason = { reason = "standard-topology" }
			end
		end
	end
	if result.unconverged then return nil, "plan-unconverged" end
	local mine_target = {}
	for _, step in ipairs(result.steps) do
		if step.kind == "mine" then mine_target[step.item] = step.crafts_per_sec end
	end
	for _, target in ipairs(targets) do
		local key = solver.key(target.type, target.name)
		-- A separately placed field already reserves this ore target. A
		-- factory needing imported ore still owns its missing/port entry.
		local requested = (result.requested or {})[key] or target.rate
		local flow = result.material_routing == "enabled" and result.material_flows[key]
		local paid = (mine_target[key] or 0) >= requested - 1e-9
			or (flow and flow.target >= requested - 1e-9)
		if not result.steps[1] or (result.missing[key] or flow) and not paid then
			local detail = solver.target_surface_blocker(args.force, args.plan_surface, target)
			if detail then
				return nil, "target-surface-conditions", detail
			end
			return nil, "target-unavailable", { type = target.type, name = target.name }
		end
	end
	-- Read the destination's power network. A space platform with a global
	-- network needs no poles in the blueprint.
	result.global_power = args.plan_surface.has_global_electric_network
	return result
end

-- trace = true: hand the libraries a stand-in for the stamp surface that
-- records every create_entity call that fails (the libraries only count
-- failures). Pure observation: the real call, its arguments and its
-- outcome are unchanged. A failure followed by a success at the same spot
-- (layout.place retrying a furnace without its preset recipe) is dropped.
-- `created` (optional, args.created): every entity the build created is
-- appended to it, so the compact engine can remove exactly what one of its
-- evaluations built and nothing else on the caller's surface.
-- A staged build tracks disabled inserters so they cannot move items on
-- the temporary surface between slices. A kept build re-enables them before
-- delivery. `pending` tracks placement retries between stages.
-- failures == nil: no failure is recorded (the stand-in only disables).
local DEACT = { ["inserter"] = true }
local function traced_surface(real, failures, created, pending, deact)
	pending = pending or {}
	local function spot(spec)
		local p = spec.position or {}
		local x = p.x or p[1] or 0
		local y = p.y or p[2] or 0
		return tostring(spec.name) .. "@" .. x .. "," .. y, x, y
	end
	local function create_entity(spec)
		local ok, ent = pcall(real.create_entity, spec)
		if not failures then
			-- deactivation only (an untraced staged build)
			if ok and ent and deact and DEACT[ent.type] then
				ent.disabled_by_script = true
				deact[#deact + 1] = ent
			end
			if not ok then error(ent, 0) end
			return ent
		end
		if ok and ent then
			if created then created[#created + 1] = ent end
			if deact and DEACT[ent.type] then
				ent.disabled_by_script = true
				deact[#deact + 1] = ent
			end
			if next(pending) then
				local k = spot(spec)
				if pending[k] then
					failures[pending[k]].retried = true
					pending[k] = nil
				end
			end
		else
			local k, x, y = spot(spec)
			failures[#failures + 1] = {
				name = spec.name, inner_name = spec.inner_name,
				x = x, y = y, direction = spec.direction, type = spec.type,
				recipe = spec.recipe,
				error = (not ok) and tostring(ent) or nil,
			}
			pending[k] = #failures
		end
		if not ok then error(ent, 0) end
		return ent
	end
	return setmetatable({}, { __index = function(_, k)
		if k == "create_entity" then return create_entity end
		return real[k]
	end })
end

local function clear_area(surface, area)
	local n = surface.find_entities_filtered{ area = area }
	for _, e in pairs(n) do
		e.destroy()
	end
end
pipeline.clear_area = clear_area

local function finish(built, args, surface, force, area, defer_clear, progress)
	if built.plan and not built.mine and not (progress and progress.join) then
		local plan, routes, pipes = built.plan, built.routes, built.pipes
		plan.routing_issues = plan.routing_issues or {
			belts = #(routes.unrouted or {}), fluids = #(pipes.unpiped or {}),
			ingredients = plan.skipped_ingredients or 0,
			unmerged = routes.unmerged or 0,
			placements = (plan.failed or 0) + (routes.build_failed or 0) + (pipes.failed or 0),
			lane_deficits = 0,
		}
		local issues = plan.routing_issues
		if built.verified_feeds then
			local belts, feeds, fluids = built.verified_feeds.belts,
				built.verified_feeds.feeds, built.verified_feeds.fluids
			issues.belts = math.max(issues.belts, belts.sinks_unfed)
			issues.ingredients = math.max(issues.ingredients, feeds.unfed_ingredients)
			issues.belt_network = belts.joined_flows + belts.stray_dead_ends + belts.orphans
				+ belts.stranded_sources + belts.row_overruns + #belts.targets_without_exit
				+ feeds.foreign_drops + feeds.no_output + feeds.bad_supplies + feeds.unliftable_ends + feeds.tap_steals
			+ (feeds.bad_collectors or 0)
			issues.fluid_network = fluids.unconnected + fluids.mixed + fluids.unsupplied
				+ fluids.undrained + fluids.product_supplied + fluids.bad_ports + (fluids.overextended or 0)
			built.verified_feeds = nil
		end
		for _, sk in ipairs(plan.sinks) do
			if not sk.passive and sk.item:match("^item/") then
				local cap = built.belt_set.items_per_sec * (sk.headon and 1 or 0.5)
				if (sk.rate or 0) > cap + 1e-9 then
					plan.routing_issues.lane_deficits = plan.routing_issues.lane_deficits + 1
				end
			end
		end
	end
	local function clean()
		clear_area(surface, args.clear_area or area)
		if args.clear_area and built.plan and built.plan.heat then clear_area(surface, area) end
	end
	local thermal = built.plan and built.plan.heat
	if thermal and thermal.error and not args.created then
		clean()
		error(thermal.error, 0)
	end
	if args.blueprint and built.plan then
		local w, h, err = supply.blueprint(args.blueprint, surface, force, area, built.plan, args.keep,
			built.belt_set, args.created, args.russian, progress)
		if w == false then return end
		if not w then
			if not args.keep then clean() end
			error(err or "external display placement failed", 0)
		end
		if w and h then built.w, built.h = w, h end
	elseif args.blueprint then
		args.blueprint.create_blueprint{surface = surface, force = force, area = area}
	end
	if args.blueprint then supply.set_icons(args.blueprint, args.targets, false) end
	if not args.keep and not defer_clear then
		clean()
	end
	if built.failures then
		local kept = {}
		for _, f in ipairs(built.failures) do
			if not f.retried then kept[#kept + 1] = f end
		end
		built.failures = kept
	end
	return built
end

-- Drill fields use the same staged runner for direct calls, jobs and book members.
local function begin_mine(args, step, mode)
	local buildable = protos.buildable_items(args.force)
	local belts = protos.belt_set(buildable, (args.prefs or {}).belt)
	local pole = protos.pole_name(buildable)
	local g = miner.geometry(step, { belt_ips = belts.items_per_sec, pole = pole })
	local x, y = args.origin.x, args.origin.y
	return { stage = "gen", mode = mode, mine_step = step, geometry = g,
		area = { left_top = {x = x, y = y}, right_bottom = {x = x + g.width, y = y + g.height} },
		width = g.width, height = g.height, belt_set = belts, pole = pole,
		field = { placed = 0, failed = 0, drills = 0, exits = {}, width = g.width, height = g.height },
		failures = (args.trace or args.created) and {} or nil, pending = {} }
end

function pipeline.build(args)
	local bad = pipeline.surface_error(args) or pipeline.plan_error(args.result)
	if bad then error(bad, 0) end
	if pipeline.classify(args.result) == "bundle" then error(pipeline.BUNDLE_REQUIRED, 0) end
	local mode = args.mode or pipeline.DEFAULT_MODE
	if compact.MODES[mode] then
		return compact.run_sync(args, pipeline)
	end
	return pipeline.build_one(args, nil)
end

-- Use the same geometry inputs when predicting a candidate's footprint and
-- building it, including the solver's inserter throughput estimates.
function pipeline.compact_ctx(args, cand)
	local result = args.result
	local st = args.static or pipeline.static(args)
	local projection, err, channel = material.project(result)
	if err then error(err .. ": " .. channel, 0) end
	local externals = material.externals(result, projection)
	-- Keep belts that carry by-products or returned catalysts out of shared
	-- far rows. A third item could stall both lanes when no inserter takes it.
	local multi_out = {}
	for _, st in ipairs(result.steps or {}) do
		local r = st.kind ~= "spoil" and st.recipe and prototypes.recipe[st.recipe]
		if r then
			local n = 0
			for _, p in pairs(r.products) do
				if p.type == "item" then n = n + 1 end
			end
			if n > 1 then
				for _, p in pairs(r.products) do
					if p.type == "item" then multi_out["item/" .. p.name] = true end
				end
			end
		end
	end
	return { belt_ips = st.belt_set.items_per_sec,
		externals = externals, material = projection,
		loader = true,
		pipe = true,
		global_power = result.global_power,
		mode = args.mode or pipeline.DEFAULT_MODE,
		cand = cand,
		multi_out = multi_out,
		max_extra = pipeline.MAX_PLAN_MACHINES - pipeline.plan_machines(result),
		ins_ips = st.ins_ips,
		long_ips = st.long_ips,
		-- The build and verifier use these bulk inserter details when the force
		-- can build that inserter.
		bulk = st.bulk,
		-- Reserve space for the output connector of a target that spans several rows.
		targets = pipeline.target_keys(args.targets), heating = heat.required(args.plan_surface) }
end

-- The force-derived context every build of one plan computes the same way
-- (pipeline.build_begin and compact_ctx): the compact engine computes it
-- once per job (args.static) instead of once per candidate. Plain data.
function pipeline.static(args)
	return pipeline.static_of(args, protos.buildable_items(args.force))
end

function pipeline.static_of(args, buildable)
	local force = args.force
	local prefs = args.prefs or {}
	local belt_set = protos.belt_set(buildable, prefs.belt)
	return {
		belt_set = belt_set,
		pole = protos.pole_name(buildable),
		ins_ips = protos.inserter_throughput(prefs.inserter or protos.DEFAULT_INSERTER, force, belt_set.items_per_sec),
		long_ips = protos.inserter_throughput("long-handed-inserter", force, belt_set.items_per_sec),
		-- S12: the bulk class's facts, once per job like the prices
		bulk = protos.bulk_info(buildable, force),
	}
end

-- Collect buildable items in batches, reading recipes in name order.
--   sc = pipeline.static_begin(args)
--   pipeline.static_step(args, sc, n) -> true once every recipe is read
--   pipeline.static_of(args, sc.items)
function pipeline.static_begin(args)
	local names = {}
	for name in pairs(prototypes.recipe) do names[#names + 1] = name end
	table.sort(names)
	return { names = names, i = 0, items = {} }
end

function pipeline.static_step(args, sc, n)
	local recipes = args.force.recipes
	local last = math.min(#sc.names, sc.i + n)
	for i = sc.i + 1, last do
		local recipe = recipes[sc.names[i]]
		if recipe and recipe.enabled and not recipe.hidden then
			for _, product in pairs(recipe.prototype.products) do
				if product.type == "item" then sc.items[product.name] = true end
			end
		end
	end
	sc.i = last
	return last >= #sc.names
end

-- Classic and Compact use the same staged build. A Compact candidate supplies
-- the geometry and routing choices used to size, stamp, and route the plan.
-- build_begin prepares state, and build_step returns the build after the last
-- stage. The router, pipe search, and pole pruning can yield when the current
-- slice's work budget is exhausted. State and entity lists persist in storage
-- between slices. `build_one` runs the stages in one call without a budget.
-- Engine-only args (scripts/compact.lua): static (pipeline.static), fast
-- (memoised A* heuristic and sliced searches),
-- deact (a list: inserters are built disabled and listed), count_h (the
-- router counts what an unmemoised heuristic computes: built.route_hwork).
function pipeline.build_one(args, cand)
	local bs = pipeline.build_begin(args, cand)
	while true do
		local ok, built = pcall(pipeline.build_step, args, bs)
		if not ok then
			if bs.cleared and not args.created then clear_area(args.stamp_surface, bs.area) end
			error(built, 0)
		end
		if built then return built end
	end
end

function pipeline.build_begin(args, cand)
	local bad = pipeline.surface_error(args) or pipeline.plan_error(args.result)
	if bad then error(bad, 0) end
	local kind = pipeline.classify(args.result)
	if kind == "bundle" then error(pipeline.BUNDLE_REQUIRED, 0) end
	local mode = args.mode or pipeline.DEFAULT_MODE
	-- The queued Classic runner requests its blueprint stack on the finish stage.
	if kind == "mine" then return begin_mine(args, args.result.steps[1], mode) end
	local result = args.result
	local force = args.force
	local prefs = args.prefs or {}
	local st = args.static

	local buildable = (not st) and protos.buildable_items(force) or nil
	local belt_set = st and st.belt_set or protos.belt_set(buildable, prefs.belt)

	-- Provide external inputs at marked connections. The pipe router connects
	-- fluids produced in the plan to the machines that use them.
	local projection, err, channel = material.project(result)
	if err then error(err .. ": " .. channel, 0) end
	local fits, capacity_error, item_key = material.check_inlets(projection, belt_set)
	if not fits then error(capacity_error .. ": " .. item_key, 0) end
	local externals = material.externals(result, projection)

	-- size the build area to whatever the plan needs (row length scales with
	-- the chosen belt's throughput)
	local has_loader = true
	local has_pipe = true
	local geo_ctx = { belt_ips = belt_set.items_per_sec,
		externals = externals, loader = has_loader, pipe = has_pipe,
		material = projection, global_power = result.global_power, mode = mode,
		targets = pipeline.target_keys(args.targets),
		edges = result.edges, heating = heat.required(args.plan_surface),
		classic_extra = pipeline.MAX_PLAN_MACHINES - pipeline.plan_machines(result) }
	local exports = fluid_exports(args.targets, result.steps)
	for name in pairs(projection and projection.fluid_exports or {}) do exports[name] = true end
	local geometry
	if cand then
		-- the compact ctx: one ctx for measure,
		-- suggest_width and stamp, plus the solver's inserter prices
		geo_ctx = pipeline.compact_ctx(args, cand)
		if next(exports) then geo_ctx.edges, geo_ctx.fluid_exports = result.edges, exports end
		geometry = layout.geometry(result.steps, geo_ctx)
		-- measure and suggest_width read the same pure geometry: computed
		-- once (layout.geometry_of)
		geo_ctx.G, geo_ctx.G_cand = geometry, cand
	end
	local width = layout.suggest_width(result.steps, geo_ctx)
	local height = layout.measure(result.steps, width, geo_ctx)
	if cand then geo_ctx.G, geo_ctx.G_cand = nil, nil end
	local ox, oy = args.origin.x, args.origin.y
	local area = {
		left_top = { x = ox, y = oy },
		right_bottom = { x = ox + width, y = oy + height },
	}
	local stamp_area = area
	local export_names = {}
	for name in pairs(exports) do export_names[#export_names + 1] = name end
	local input_count = projection and #projection.inputs or 0
	if #export_names > 0 or input_count > 0 then
		table.sort(export_names)
		width = math.max(width, 2 * (#export_names + input_count) - 1)
		local band = input_count > 0 and 4 or 2
		height = height + band
		stamp_area = { left_top = {x = ox, y = oy + band}, right_bottom = {x = area.right_bottom.x, y = oy + height} }
		area.right_bottom = {x = ox + width, y = oy + height}
	end
	return { stage = "gen", mode = mode, cand = cand, geo_ctx = geo_ctx,
		geometry = geometry, width = width, height = height, area = area,
		stamp_area = stamp_area, exports = exports, export_names = export_names,
		belt_set = belt_set, externals = externals,
		pole = st and st.pole or protos.pole_name(buildable),
		has_pipe = has_pipe,
		loader = belt_set.belt,
		failures = (args.trace or args.created) and {} or nil, pending = {} }
end

-- the stamp surface the build's library calls see: the traced stand-in
-- (failures, created entities, deactivation) or the surface itself
local function build_surface(args, bs)
	local scratch = args.stamp_surface
	if bs.failures or args.deact then
		return traced_surface(scratch, bs.failures, args.created, bs.pending, args.deact)
	end
	return scratch
end

local function route_params(args, bs, surf)
	if bs.cand and args.static and not args.static.route_cache then args.static.route_cache = {} end
	return {
		cache = args.static and args.static.route_cache,
		surface = surf, force = args.force, area = bs.area,
		plan = bs.plan, inputs = {}, belt_set = bs.belt_set,
		targets = pipeline.target_keys(args.targets),
		-- same sandbox gate as the input loaders: with EE present the
		-- target dead ends get CONSUMING loaders (output vanishes into
		-- infinity — watch the flow run); without EE, plain dead ends
		loader = nil,
		build = "real",
		mode = bs.mode,
		cand = bs.cand,
		-- the compact engine's A* budget for this build (nil: unlimited)
		exp_cap = bs.cand and args.exp_cap or nil,
		fast = args.fast,
		count_h = args.count_h,
	}
end

local STAGE = {}
local CLEAR_TILES = 4096

function STAGE.gen(args, bs, budget)
	local scratch = args.stamp_surface
	local area, width, height = bs.area, bs.width, bs.height
	if (bs.chunk or 0) == 0 and not pipeline.fits_map(area.left_top, width, height, scratch.map_gen_settings) then
		error("bad-args: layout exceeds the stamp surface bounds", 0)
	end
	local ox, oy = area.left_top.x, area.left_top.y
	-- Include a possible underground input (10 tiles) and its two approach tiles.
	local pad = bs.mine_step and 0 or 12
	local x0, y0 = math.floor((ox - pad) / 32), math.floor((oy - pad) / 32)
	local cols = math.ceil((ox + width + pad) / 32) - x0
	local total = cols * (math.ceil((oy + height + pad) / 32) - y0)
	local i, requested = bs.chunk or 0, 0
	while i < total do
		local x, y = x0 + i % cols, y0 + math.floor(i / cols)
		if not scratch.is_chunk_generated({x, y}) then
			scratch.request_to_generate_chunks({x * 32 + 16, y * 32 + 16}, 0)
			requested = requested + 1
		end
		i = i + 1
		if budget and requested >= 4 then break end
	end
	if requested > 0 then scratch.force_generate_chunk_requests() end
	bs.chunk = i
	if i == total then bs.stage = "stamp" end
end

function STAGE.stamp(args, bs, budget)
	local scratch = args.stamp_surface
	if bs.mine_step then
		if not bs.cleared then
			clear_area(scratch, bs.area)
			bs.cleared = true
		end
		local field = miner.stamp({ surface = build_surface(args, bs), force = args.force,
			area = bs.area, step = bs.mine_step, belt_set = bs.belt_set, pole = bs.pole,
			build = "real" }, bs, budget and 128)
		if field then
			-- A single chain has no other column to connect or redundant relays.
			bs.stage = bs.geometry.last_gap == 0 and "finish" or "prune"
		end
		return
	end
	local result = args.result
	local area, cand, geo_ctx = bs.area, bs.cand, bs.geo_ctx
	-- A queued caller sharing the surface may have built here since chunk generation.
	if not bs.cleared then
		protos.copy_surface_properties(args.plan_surface, scratch)
		clear_area(scratch, args.clear_area or area)
		bs.cleared = true
	end

	local surf = build_surface(args, bs)
	local plan
	plan, bs.stamping = layout.stamp({
		surface = surf, force = args.force, area = bs.stamp_area or area,
		steps = result.steps, belt_set = bs.belt_set,
		pole = bs.pole,
		global_power = result.global_power,
		externals = bs.externals,
		inserter = (args.prefs or {}).inserter,
		-- Editor Extensions' infinity loader feeds raw-input belts from
		-- nothing; without it, raw inputs fall back to per-machine chests
		loader = bs.loader,
		pipe = bs.has_pipe and "pipe" or nil,
		build = "real",
		mode = bs.mode,
		cand = cand, ctx = geo_ctx, geometry = bs.geometry,
		classic_extra = geo_ctx.classic_extra,
		fluid_exports = bs.exports,
	}, bs.stamping, budget and 320)
	if not plan then return end
	if bs.export_names and #bs.export_names > 0 then
		plan.fluid_exports = {}
		local y = math.floor(area.left_top.y)
		for i, fluid in ipairs(bs.export_names) do
			local x = math.floor(area.left_top.x) + 2 * (i - 1)
			assert(surf.create_entity{name = "pipe", position = {x + 0.5, y + 0.5}, force = args.force},
				"Cannot place fluid export for " .. fluid)
			local port = { fluid = fluid, x = x, y = y }
			local extra = geo_ctx.material and geo_ctx.material.fluid_exports[fluid]
			if extra then port.rate, port.role = extra.rate, extra.role end
			plan.fluid_exports[#plan.fluid_exports + 1] = port
			plan.pipe_sinks[#plan.pipe_sinks + 1] = port
			plan.blocked[#plan.blocked + 1] = { x = x, y = y }
			plan.placed = plan.placed + 1
		end
	end
	if geo_ctx.material then
		for i, inlet in ipairs(geo_ctx.material.inputs) do
			local x = math.floor(area.left_top.x) + 2 * (#bs.export_names + i - 1)
			local y = math.floor(area.left_top.y)
			material.item_inlet(surf, args.force, plan, bs.belt_set, inlet, x, y)
		end
		plan.material_items = geo_ctx.material.items
		if geo_ctx.material.fluid_networks and next(geo_ctx.material.fluid_networks) then
			plan.material_fluids = geo_ctx.material.fluid_networks
		end
	end
	bs.plan = plan
	supply.decorate(args, bs, surf)
	if heat.required(args.plan_surface) then heat.reserve(surf, area, args.force, plan) end
	bs.stage = "route"
end

-- Route work and world changes are budgeted separately from search limits.
function STAGE.route(args, bs, budget)
	local params = route_params(args, bs, build_surface(args, bs))
	local work = budget and (budget.route or router.SLICE_WORK)
	bs.rs = bs.rs or router.route_begin(params)
	repeat
		if not router.route_pass(params, bs.rs, work) then return end
	until bs.rs.done or work
	if bs.rs.done then bs.stage = "emit" end
end

function STAGE.emit(args, bs, budget)
	local params = route_params(args, bs, build_surface(args, bs))
	local routes = router.route_finish(params, bs.rs, budget and router.SLICE_EMIT)
	if not routes then return end
	bs.route_hwork = bs.rs.hwork
	bs.rs = nil
	bs.routes = routes
	bs.stage = "pipe"
end

function STAGE.pipe(args, bs, budget)
	-- inter-block pipes: intermediate fluids (ice-melting's water) reach
	-- their consumer blocks' supply pipes
	local params = {
		surface = build_surface(args, bs), force = args.force, area = bs.area,
		plan = bs.plan, build = "real",
		mode = bs.mode,
		cand = bs.cand,
	}
	local pipes
	if args.fast then
		-- Continue the pipe search for at most `budget.pops` steps this slice.
		bs.pipe_calls = (bs.pipe_calls or 0) + 1
		bs.ps = bs.ps or piper.route_begin(params)
		if not piper.route_step(params, bs.ps, budget and budget.pops) then return end
		pipes = bs.ps.res
		bs.pipe_pops = bs.ps.pops
		bs.ps = nil
	else
		pipes = piper.route(params)
	end
	bs.pipes = pipes
	bs.stage = "prune"
end

function STAGE.prune(args, bs, budget)
	if bs.mine_step then
		bs.prs = bs.prs or layout.prune_begin(args.stamp_surface, bs.area)
		if layout.prune_step(bs.prs, budget and budget.prune) then
			bs.prs, bs.stage = nil, "finish"
		end
		return
	end
	local result = args.result
	local area, cand = bs.area, bs.cand
	-- Keep poles that power a machine or connect the grid. Compact's exact pole
	-- layout also removes poles with duplicate coverage and restores the wiring.
	local exact = cand and cand.poles == "exact" and not result.global_power
	if args.fast then
		-- Scan once, then prune within the slice's work budget.
		if not bs.pruned then
			if not bs.prs then
				bs.prs = layout.prune_begin(build_surface(args, bs), area)
				if budget then return end
			end
			bs.prune_calls = (bs.prune_calls or 0) + 1
			local done = layout.prune_step(bs.prs, budget and budget.prune)
			bs.prune_work = (bs.prune_work or 0) + math.ceil(bs.prs.work / 8)
			if not done then return end
			bs.prs = nil
			bs.pruned = true
			if budget then return end
		end
		if cand and bs.pole and not result.global_power and bs.poles_filled == nil then
			local keepouts = supply.approach_cells(bs.plan, bs.routes.output_ports)
			if bs.plan.extended_feeds then
				for _, c in ipairs(bs.plan.blocked) do keepouts[#keepouts + 1] = c end
			end
			bs.poles_filled = layout.fill_power(build_surface(args, bs), area,
				bs.pole, args.force, keepouts)
			if budget then return end
		end
		if exact then
			if not bs.rps then
				bs.rps = layout.redundant_begin(build_surface(args, bs), area)
				if budget then return end
			end
			if not layout.redundant_step(bs.rps, budget and budget.prune) then return end
			bs.redundant = { pruned = bs.rps.pruned, wires = bs.rps.wires_added }
			bs.rps = nil
		end
	else
		layout.prune_poles(build_surface(args, bs), area)
		if exact then
			local rs = layout.redundant_begin(build_surface(args, bs), area)
			layout.redundant_step(rs, nil)
			bs.redundant = { pruned = rs.pruned, wires = rs.wires_added }
		end
	end
	bs.stage = "rate"
end

function STAGE.rate(args, bs)
	rate.apply(args, args.stamp_surface, bs.area, bs.plan, bs.belt_set, bs.routes.output_ports)
	bs.stage = "heat"
end

function STAGE.heat(args, bs, budget)
	if heat.required(args.plan_surface) then
		bs.heating = heat.build(args.stamp_surface, args.plan_surface, bs.area, args.force, bs.plan,
			args.created, bs.heating or (budget and {}))
		if bs.heating then return end
	end
	bs.stage = (not bs.cand and not args.created) and "verify_belts" or "finish"
end

local function built_state(bs, result)
	local cand, geo_ctx = bs.cand, bs.geo_ctx
	local built = { area = bs.area, w = bs.width, h = bs.height, plan = bs.plan,
		routes = bs.routes, pipes = bs.pipes, gp = result.global_power,
		belt_set = bs.belt_set, pole = bs.pole,
		loader = bs.loader, pipe = bs.has_pipe and "pipe" or nil,
		mixed = layout.mixed_inputs(result.steps, geo_ctx),
		mode = bs.mode, failures = bs.failures }
	-- the compact engine's piper search steps, the classic reference's
	-- heuristic work and its prune's work (they size the job's slices;
	-- observation only)
	built.pipe_pops = bs.pipe_pops
	built.route_hwork = bs.route_hwork
	built.prune_work = bs.prune_work
	if cand then
		built.cand = cand
		built.geometry = bs.geometry
		built.ins_ips, built.long_ips = geo_ctx.ins_ips, geo_ctx.long_ips
		-- exact poles: the stamp's pole plan, the redundant prune's count
		built.redundant = bs.redundant
	end
	return built
end

local function verify_args(args, bs)
	return { surface = args.stamp_surface, plan_surface = args.plan_surface,
		result = args.result, targets = args.targets, built = bs.built, force = args.force,
		u = bs.geo_ctx.material and 1 or nil }
end

function STAGE.verify_belts(args, bs, budget)
	bs.built = bs.built or built_state(bs, args.result)
	bs.vs = verify.check_a(verify_args(args, bs), bs.vs, budget ~= nil)
	if bs.vs.progress_belts then return end
	bs.stage = "verify_feeds"
end

function STAGE.verify_feeds(args, bs, budget)
	if not verify.check_f(verify_args(args, bs), bs.vs, budget ~= nil) then return end
	bs.stage = "verify_fluids"
end

function STAGE.verify_fluids(args, bs)
	local projection = bs.geo_ctx.material
	if projection and (projection.shared or args.result.material_policy == "auto") then
		bs.stage = "verify_material"
		return
	end
	local groups = bs.vs.groups
	groups.fluids = verify.check_fluids(verify_args(args, bs), bs.vs.ents)
	bs.built.verified_feeds = groups
	bs.vs = nil
	bs.stage = "finish"
end

function STAGE.verify_material(args, bs, budget)
	local v = verify.check_b(verify_args(args, bs), bs.vs, budget ~= nil)
	if not v then return end
	if not v.ok then
		clear_area(args.stamp_surface, args.clear_area or bs.area)
		local failure = v.failures[1]
		error("material-route-unverified: " .. failure.group .. "." .. failure.counter, 0)
	end
	bs.built.verified_feeds = v.groups
	pipeline.material_presentation(bs.built, args.result, "classic", true)
	bs.vs = nil
	bs.stage = "finish"
end

function pipeline.material_presentation(built, result, layout_used, verified, layout_reason)
	if result.material_policy then
		built.presentation = { material_policy = result.material_policy,
			material_reason = result.material_reason, material_verified = verified,
			layout_used = layout_used, layout_reason = layout_reason }
	end
end

-- Keep the captured stack in the job while removing a large build in strips.
function STAGE.cleanup(args, bs)
	local a = bs.area
	local y = bs.cleanup_y
	local last = math.min(a.right_bottom.y, y + math.max(1, math.floor(CLEAR_TILES / bs.width)))
	clear_area(args.stamp_surface, {{a.left_top.x, y}, {a.right_bottom.x, last}})
	bs.cleanup_y = last
	if last == a.right_bottom.y then
		bs.stage = "done"
		return bs.built
	end
end

function STAGE.finish(args, bs, budget)
	local built
	if bs.mine_step then
		-- Older saves can have a mine waiting at finish before any placement.
		if not bs.field then
			local initial = begin_mine(args, bs.mine_step, bs.mode)
			for k, v in pairs(initial) do bs[k] = v end
			return
		end
		built = { mine = true, step = bs.mine_step, area = bs.area, w = bs.width, h = bs.height,
			field = bs.field, belt_set = bs.belt_set, pole = bs.pole, gp = args.result.global_power,
			mode = bs.mode, failures = bs.failures }
		if heat.required(args.plan_surface) then
			built.plan = {}
			heat.build(args.stamp_surface, args.plan_surface, bs.area, args.force, built.plan, args.created)
		end
	else
		built = bs.built or built_state(bs, args.result)
		if not built.presentation then
			pipeline.material_presentation(built, args.result, bs.cand and "compact" or "classic")
		end
	end
	local defer_clear = budget and not args.keep and not args.clear_area and bs.width * bs.height > CLEAR_TILES
	if not finish(built, args, args.stamp_surface, args.force, bs.area, defer_clear, budget and bs) then
		bs.built = built
		return
	end
	if defer_clear then
		bs.stage, bs.built, bs.cleanup_y = "cleanup", built, bs.area.left_top.y
		return
	end
	bs.built = nil
	bs.stage = "done"
	return built
end

-- the build's next stage; the built table once the last one ran.
-- budget: { pops, prune } for this call's pipe or prune stage
-- (nil: all)
function pipeline.build_step(args, bs, budget)
	local f = STAGE[bs.stage]
	if not f then error("pipeline.build_step in stage " .. tostring(bs.stage), 0) end
	return f(args, bs, budget)
end

-- Serialisable digest of a build for remote callers (no LuaObjects, no
-- functions): counters, routing/piping results and the routing contract
-- (flows, sinks, pipe sources/sinks, blocked cells).
function pipeline.summary(built)
	local out = { area = built.area, w = built.w, h = built.h, gp = built.gp,
		belt_set = built.belt_set, pole = built.pole, mode = built.mode,
		loader = built.loader, pipe = built.pipe, failures = built.failures }
	out.presentation = built.presentation
	-- compact engine report and the candidate's geometry
	out.compact = built.compact
	out.geometry = layout.geometry_digest(built.geometry)
	out.cand_key = built.cand and built.cand.key or nil
	-- the solver's inserter prices a candidate was stamped against, so a
	-- remote verifier can run V13's rate half too (nil on classic builds)
	out.ins_ips, out.long_ips = built.ins_ips, built.long_ips
	if built.mine then
		out.mine = true
		out.field = built.field
		out.plan = built.plan
		return out
	end
	local plan = built.plan
	local p = {}
	for k, v in pairs(plan) do
		if type(v) ~= "table" then p[k] = v end
	end
	p.heat = plan.heat
	p.supply_ports = plan.supply_ports
	p.routing_issues = plan.routing_issues
	p.target_rates = plan.target_rates
	p.waste_ports = plan.waste_ports
	p.item_exports = plan.item_exports
	p.material_items = plan.material_items
	p.material_fluids = plan.material_fluids
	p.material_sorters = plan.material_sorters
	p.flows = plan.flows
	p.sinks = plan.sinks
	p.drain_exit = plan.drain_exit
	p.pipe_sources = plan.pipe_sources
	p.pipe_sinks = plan.pipe_sinks
	p.fluid_exports = plan.fluid_exports
	p.blocked = plan.blocked
	-- Keep Compact's inserter slot records for the verifier. Classic has no slot records.
	p.slots = plan.slots
	p.extended_feeds = plan.extended_feeds
	p.co_steps = plan.co_steps
	-- The verifier uses the shared far rows' junction records.
	p.junctions = plan.junctions
	-- Keep the producer and consumer indices and inserter cells for each direct-insertion group.
	p.di_groups = plan.di_groups
	-- The verifier needs the bulk inserter's name, throughput, calibration factor,
	-- and researched capacity bonus to check the exported slot records.
	p.bulk_info = plan.bulk_info
	out.plan = p
	out.routes = built.routes
	out.pipes = built.pipes
	local mixed = {}
	for name in pairs(built.mixed or {}) do mixed[#mixed + 1] = name end
	table.sort(mixed)
	out.mixed = mixed
	return out
end

return pipeline
