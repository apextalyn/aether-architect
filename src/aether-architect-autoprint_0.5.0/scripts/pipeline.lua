-- Pipeline: the GUI-independent half of AutoPrint.
--
--   pipeline.solve{ plan_surface, force, targets, prefs }
--       -> solver result (+ global_power), or nil, "no-targets"
--   pipeline.build{ plan_surface, stamp_surface, force, result, targets,
--                   prefs, origin, keep, blueprint, mode, trace,
--                   stage_hook }
--       -> { area, w, h, plan, routes, pipes, gp, belt_set, ... }
--
-- The planner GUI (scripts/gui.lua) and the remote interface (control.lua,
-- used by the autoprint-harness test mod) both run through these two
-- functions, so what the harness measures is exactly what the GUI ships.
--
-- `targets` are GUI rows: { kind = "item"|"fluid", name, rate } with the
-- rate in prefs.unit ("s", "min" or "belt"). `prefs` is the GUI's prefs
-- table: { unit, belt, inserter, surplus, segments, recipe_for,
-- machine_for, external }.
--
-- `mode` ("classic" by default) is threaded into every library call.
-- "compact" runs the Compact & tidy engine (scripts/compact.lua,
-- autoprint_fork/DESIGN.md): it evaluates candidates through
-- pipeline.build_one(args, cand) and ships the winner, or exactly the
-- classic build. Test modes: "compact-identity" ships the compact-identity
-- candidate as is, "compact-forcefail" makes every candidate fail (the
-- classic fallback). Any other string builds classic.
-- pipeline.build_one(args, cand) is one build: cand == nil is today's
-- classic build, a candidate threads into geo_ctx, layout.stamp,
-- router.route and piper.route (built.cand, built.geometry).
-- args.created (optional, a list): every entity the build creates is
-- appended to it (the build is traced). The compact engine uses it to
-- remove exactly what an evaluation built; nothing else is touched.
--
-- `stage_hook` (optional, for test harnesses): { interface, func }. After
-- each build stage pipeline.build calls
--   remote.call(interface, func, stage, info)
-- with stage "stamp", "route", "pipe" or "prune" and info = { area, ... }
-- (serialisable). The callee may only READ the stamp surface; the build
-- continues unchanged. Absent (the GUI path) it is a no-op.

local supply = require("scripts.supply")
local heat = require("scripts.heat")
local solver = require("scripts.solver")
local layout = require("scripts.layout")
local router = require("scripts.router")
local piper = require("scripts.piper")
local miner = require("scripts.miner")
local protos = require("scripts.protos")
local compact = require("scripts.compact")
local rate = require("scripts.rate")

local pipeline = {}

pipeline.DEFAULT_MODE = "classic"

-- One ceiling for every launch point: the planner GUI, the remote build and
-- the remote job. It is a memory/save-size limit, not a timeout.
pipeline.MAX_PLAN_MACHINES = 2000
-- Classic plans up to this size stay synchronous in the GUI; larger ones use
-- the tick-chunked build in scripts/jobs.lua.
pipeline.CLASSIC_SYNC_MACHINES = 80

function pipeline.plan_machines(result)
	local n = 0
	local steps = result and result.steps
	if type(steps) ~= "table" then return 0 end
	for _, step in ipairs(steps) do
		if type(step) == "table" then n = n + (tonumber(step.count) or 0) end
	end
	return n
end

-- nil when the plan may be built, else a serialisable reason (remote API).
function pipeline.plan_limit_error(result)
	local n = pipeline.plan_machines(result)
	if n > pipeline.MAX_PLAN_MACHINES then
		return string.format("plan-too-big: %d machines (limit %d)",
			n, pipeline.MAX_PLAN_MACHINES)
	end
end

-- "sync" (small classic build), "staged" (tick-chunked classic build) or
-- "too-big". The GUI and its failure fallback both use this decision.
function pipeline.plan_build_kind(machines)
	if machines > pipeline.MAX_PLAN_MACHINES then return "too-big" end
	if machines > pipeline.CLASSIC_SYNC_MACHINES then return "staged" end
	return "sync"
end

-- surplus headroom choices: solver params.headroom values by key
pipeline.SURPLUS = {
	{ key = "off", value = 0, label = { "autoprint.surplus-off" } },
	{ key = "auto", value = "auto", label = { "autoprint.surplus-auto" } },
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

-- SEGMENTS: build the plan as N identical tiles instead of one monolith.
-- Purely a solve-time division — each target's rate is divided by N, so the
-- blueprint IS one segment and the player places N copies to hit the asked
-- rate. Nothing downstream knows or cares: layout, router and piper see an
-- ordinary smaller plan. That keeps the feature free of the phase-3 2D
-- placement work, at the cost of per-segment integer rounding (each step
-- rounds its machine count up independently, so N segments provision
-- slightly more than the monolith) and of each segment carrying its own
-- routing margins and supply chests. Users asked for this because one
-- 96x169 ribbon can't be threaded around cliffs; 8 tiles of 35x32 can.
pipeline.SEGMENTS = { 1, 2, 3, 4, 6, 8 }
function pipeline.segments_index(n)
	for i, v in ipairs(pipeline.SEGMENTS) do
		if v == n then return i end
	end
	return 1
end
function pipeline.segments_of(prefs)
	local n = prefs and prefs.segments
	return (type(n) == "number" and n >= 1) and n or 1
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

local function mixed_fluid_exports(targets, steps)
	local requested, exports = {}, {}
	for _, target in ipairs(targets or {}) do
		if target.kind == "fluid" and target.name then requested[target.name] = true end
	end
	if not next(requested) then return exports end
	for _, step in ipairs(steps) do
		local recipe = step.recipe and prototypes.recipe[step.recipe]
		local has_item = false
		for _, product in ipairs(recipe and recipe.products or {}) do
			if product.type == "item" then has_item = true break end
		end
		if recipe and has_item then
			for _, product in ipairs(recipe.products) do
				if product.type == "fluid" and requested[product.name] then
					exports[product.name] = true
				end
			end
		end
	end
	return exports
end

function pipeline.solve(args)
	local prefs = args.prefs or {}
	local targets = {}
	local mult = 1
	if prefs.unit == "min" then
		mult = 1 / 60
	elseif prefs.unit == "belt" then
		-- one full belt of the currently selected tier
		local proto = prefs.belt and prototypes.entity[prefs.belt]
		mult = ((proto and proto.belt_speed) or 0.03125) * 480
	end
	-- one segment carries 1/N of the asked rate; everything downstream
	-- (tree, machine counts, blueprint) then describes that single tile
	local segments = pipeline.segments_of(prefs)
	for _, t in ipairs(args.targets or {}) do
		local rate = tonumber(t.rate)
		-- fluid rows: "belts" doesn't apply (pipes, not belts) — the
		-- number is read as plain per-second instead
		local m = (t.kind == "fluid" and prefs.unit == "belt") and 1 or mult
		if t.name and rate and rate > 0 then
			targets[#targets + 1] = { type = t.kind, name = t.name,
				rate = rate * m / segments }
		end
	end
	if #targets == 0 then
		return nil, "no-targets"
	end
	-- surface conditions come from the surface the plan is FOR (the GUI:
	-- where the player is standing). Inserter throughputs cap each
	-- machine's effective rate so feeds can actually keep up.
	local belt_proto = prefs.belt and prototypes.entity[prefs.belt]
	local belt_ips = belt_proto and belt_proto.belt_speed * 480 or nil
	local output_belt_ips = belt_ips
	if not output_belt_ips and prefs.inserter then
		output_belt_ips = protos.belt_set(protos.buildable_items(args.force), prefs.belt).items_per_sec
	end
	-- a target marked external would erase its own plan — strip target keys
	-- (the GUI also hides the checkbox on target rows; this is the backstop)
	local external = {}
	for k in pairs(prefs.external or {}) do external[k] = true end
	for _, t in ipairs(targets) do
		external[t.type .. "/" .. t.name] = nil
	end
	local result = solver.solve{
		surface = args.plan_surface,
		force = args.force,
		targets = targets,
		provided = {},
		inserter_ips = protos.inserter_throughput(prefs.inserter, args.force),
		output_ips = output_belt_ips and protos.inserter_belt_output(prefs.inserter, args.force, output_belt_ips),
		long_ips = protos.inserter_throughput("long-handed-inserter", args.force),
		belt_ips = belt_ips,
		headroom = pipeline.surplus_value(prefs.surplus),
		recipe_overrides = prefs.recipe_for,
		machine_overrides = prefs.machine_for,
		external = external,
		-- S9 (DESIGN.md 4.7): opt-in anatomy pricing (S9 review F6: the
		-- ONLY caller that sets it is the harness for the
		-- "compact-anatprobe" kind — there is no preview solve; the GUI
		-- never ticks it). With it, every effective_crafts in the solver
		-- delegates to anatomy.eff_crafts (scripts/anatomy.lua).
		anatomy = prefs.anatomy or nil,
		-- S10 (DESIGN 4.7): opt-in lane2 anatomy pricing, same opt-in
		-- discipline as anatomy (probe kinds only; classic inert)
		lane2 = prefs.lane2 or nil,
		-- S11 (DESIGN 4.7, C5): opt-in direct-insertion fuse, same
		-- opt-in discipline (probe kinds only; classic and the accepted
		-- compact kinds never set it, so their solves stay byte-identical)
		di = prefs.di or nil,
		-- S12 (DESIGN 4.7 hardware): opt-in machine policy (the
		-- compact-anatprobe-mp kind only; the solve ranks the
		-- AUTOMATIC machine pick by tiles per productivity-adjusted
		-- craft - overrides and every other caller untouched)
		machine_policy = prefs.machine_policy or nil,
	}
	for _, target in ipairs(targets) do
		if result.missing[solver.key(target.type, target.name)] then
			local detail = solver.target_surface_blocker(args.force, args.plan_surface, target)
			if detail then
				return nil, "target-surface-conditions", detail
			end
			return nil, "target-unavailable", { type = target.type, name = target.name }
		end
	end
	-- captured at solve time with the rest of the surface context: real
	-- space platforms power everything through the foundation (global
	-- electric network), so the layout must plant NO poles for them —
	-- decided by the surface the plan is FOR, not the scratch lab it is
	-- stamped on (which never has one)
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
-- `pending` (optional): the retry bookkeeping, kept by a staged build
-- across its stages. `deact` (optional, the compact job's staged builds):
-- every inserter is created disabled (disabled_by_script; `active` is read
-- only in 2.1) and listed there, so nothing moves an item into a machine (a
-- furnace would take its recipe) or onto the ground while the build stands
-- on the lab between slices (a powered lab: a platform's global network); a
-- kept build is enabled again before anyone sees it. The checks read
-- inserter positions, never the flag. Loaders stay as they are: one nobody
-- registered with EE is inert.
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
		local k, x, y = spot(spec)
		if ok and ent then
			if created then created[#created + 1] = ent end
			if deact and DEACT[ent.type] then
				ent.disabled_by_script = true
				deact[#deact + 1] = ent
			end
			if pending[k] then
				failures[pending[k]].retried = true
				pending[k] = nil
			end
		else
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

local function stage_done(args, stage, info)
	local h = args.stage_hook
	if h then remote.call(h.interface, h.func, stage, info) end
end

-- the scalar fields of a stamp plan (counters such as overflow, failed)
local function scalars(t)
	local out = {}
	for k, v in pairs(t or {}) do
		if type(v) ~= "table" and type(v) ~= "function" then out[k] = v end
	end
	return out
end

local function clear_area(surface, area)
	local n = surface.find_entities_filtered{ area = area }
	for _, e in pairs(n) do
		e.destroy()
	end
end
pipeline.clear_area = clear_area

local function finish(built, args, surface, force, area)
	if built.plan and not built.mine then
		local plan, routes, pipes = built.plan, built.routes, built.pipes
		plan.routing_issues = {
			belts = #(routes.unrouted or {}), fluids = #(pipes.unpiped or {}),
			ingredients = plan.skipped_ingredients or 0,
			placements = (routes.build_failed or 0) + (pipes.failed or 0),
			lane_deficits = 0,
		}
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
	if args.blueprint and built.plan then
		local w, h, err = supply.blueprint(args.blueprint, surface, force, area, built.plan, args.keep,
			built.belt_set, args.created)
		if not w then
			if not args.keep then clean() end
			error(err or "external display placement failed", 0)
		end
		if w and h then built.w, built.h = w, h end
	elseif args.blueprint then
		args.blueprint.create_blueprint{surface = surface, force = force, area = area}
	end
	if not args.keep then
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

-- A drill field for a mined target (scripts/miner.lua): stamped on the
-- lab like a factory. Unlike factories the lab's surface properties are
-- left alone (drills carry no surface-locked recipes).
local function build_mine(args, step, mode)
	local force = args.force
	local prefs = args.prefs or {}
	local buildable = protos.buildable_items(force)
	local belt_set = protos.belt_set(buildable, prefs.belt)
	local pole = protos.pole_name(buildable)
	local width, height = miner.measure(step,
		{ belt_ips = belt_set.items_per_sec, pole = pole, mode = mode })
	local ox, oy = args.origin.x, args.origin.y
	local area = {
		left_top = { x = ox, y = oy },
		right_bottom = { x = ox + width, y = oy + height },
	}
	local scratch = args.stamp_surface
	scratch.request_to_generate_chunks(
		{ ox + width / 2, oy + height / 2 },
		math.ceil(math.max(width, height) / 64) + 1)
	scratch.force_generate_chunk_requests()
	clear_area(scratch, area)
	local failures = (args.trace or args.created) and {} or nil
	local surf = failures and traced_surface(scratch, failures, args.created) or scratch
	local field = miner.stamp{ surface = surf, force = force, area = area,
		step = step, belt_set = belt_set, pole = pole, build = "real",
		mode = mode }
	stage_done(args, "stamp", { area = area, field = field })
	layout.prune_poles(surf, area)
	stage_done(args, "prune", { area = area })
	local built = { mine = true, step = step, area = area, w = width,
		h = height, field = field, belt_set = belt_set, pole = pole,
		gp = args.result.global_power, mode = mode, failures = failures }
	if heat.required(args.plan_surface) then
		built.plan = {}
		heat.build(scratch, args.plan_surface, area, force, built.plan, args.created)
	end
	return finish(built, args, scratch, force, area)
end

function pipeline.build(args)
	local too_big = pipeline.plan_limit_error(args.result)
	if too_big then error(too_big, 0) end
	local mode = args.mode or pipeline.DEFAULT_MODE
	if compact.MODES[mode] then
		return compact.run_sync(args, pipeline)
	end
	return pipeline.build_one(args, nil)
end

-- The compact ctx (DESIGN.md 3.2) for a candidate: exactly the ctx
-- build_one sizes and stamps that candidate with (the classic geo_ctx plus
-- the candidate and the solver's inserter prices, the same calls
-- pipeline.solve makes), so the engine's pure geometry (seeds, P1) and its
-- builds agree
function pipeline.compact_ctx(args, cand)
	local result = args.result
	local force = args.force
	local prefs = args.prefs or {}
	-- args.static (the compact engine's builds): the same values, computed
	-- once per job (pipeline.static) instead of once per candidate
	local st = args.static
	local belt_set = st and st.belt_set
	if not belt_set then
		local buildable = protos.buildable_items(force)
		belt_set = protos.belt_set(buildable, prefs.belt)
	end
	local externals = {}
	for k, rate in pairs(result.missing) do
		externals[k] = rate
	end
	-- 0.2.2 round 3: items whose producing recipe puts MORE than one item
	-- on its output belt (by-products, returned catalysts such as the
	-- asteroid chunks a crusher hands back). A lane2-packed far row must
	-- not be fed from such a belt: a third item reaching the packed row
	-- has no taker and jams both lanes (r022k-ll2: space-science sandbox
	-- ran at 0.02 with chunks on the carbon/ice row)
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
	local ins_ips, long_ips
	if st then
		ins_ips, long_ips = st.ins_ips, st.long_ips
	else
		ins_ips = protos.inserter_throughput(prefs.inserter, force)
		long_ips = protos.inserter_throughput("long-handed-inserter", force)
	end
	return { belt_ips = belt_set.items_per_sec,
		externals = externals,
		loader = true,
		pipe = true,
		global_power = result.global_power,
		mode = args.mode or pipeline.DEFAULT_MODE,
		cand = cand,
		multi_out = multi_out,
		ins_ips = ins_ips,
		long_ips = long_ips,
		-- S12 (DESIGN 4.7 hardware): the bulk class's stamp-ready facts
		-- (nil when the class is not buildable here); the bulk knob's
		-- qualification and the bulk stamp's records read this
		bulk = (st and st.bulk) or protos.bulk_info(
			protos.buildable_items(force), force),
		-- the router's target item keys (B1: a multi-row target's stub
		-- needs rows below its last sub-row)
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
	return {
		belt_set = protos.belt_set(buildable, prefs.belt),
		pole = protos.pole_name(buildable),
		ins_ips = protos.inserter_throughput(prefs.inserter, force),
		long_ips = protos.inserter_throughput("long-handed-inserter", force),
		-- S12: the bulk class's facts, once per job like the prices
		bulk = protos.bulk_info(buildable, force),
	}
end

-- protos.buildable_items in steps, for the compact job's slices (on a
-- small plan the scan of every recipe costs about as much as the whole
-- classic build): the same set, a recipe at a time in name order.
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

-- One build of the plan. cand == nil: the classic build, exactly as
-- pipeline.build has always done it. A compact candidate (DESIGN.md 3.2)
-- joins geo_ctx (with the inserter rates the solver priced), so measure,
-- suggest_width and stamp read the one layout.geometry; the router and
-- piper pick their cost profiles from it.
--
-- STAGED (stage S3, DESIGN.md 3.7): the compact job runs one build over
-- several slices.
--   bs = pipeline.build_begin(args, cand)         sizes and contexts (pure)
--   built = pipeline.build_step(args, bs, budget) the next stage; the built
--                                                 table after the last one
-- Stages, in order: "gen" (the lab impersonates the plan surface, chunks),
-- "stamp" (clear the area, layout.stamp), "route" (router passes), "emit"
-- (the routes' entities), "pipe" (piper), "prune" (poles, then the
-- caller's blueprint and keep). budget = { exp = A* expansions, pops =
-- pipe search steps, prune = work units } per call: the route, pipe and
-- prune stages may then stop part-way and the next call goes on
-- (scripts/router.lua, piper.lua, layout.prune_step). bs is
-- plain data (plus the lists of created and deactivated entities), so a
-- job keeps it in storage between slices. build_one runs every stage at
-- once, without a budget: the statements it always ran, in the same order.
-- Engine-only args (scripts/compact.lua): static (pipeline.static), fast
-- (memoised A* heuristic, heap pipe search: the same layouts, faster),
-- deact (a list: inserters are built disabled and listed), count_h (the
-- router counts what an unmemoised heuristic computes: built.route_hwork).
function pipeline.build_one(args, cand)
	local mode = args.mode or pipeline.DEFAULT_MODE
	-- mined targets get a drill field (the GUI refuses mixing a field with
	-- factory steps; a field and a factory don't share one blueprint)
	for _, s in ipairs(args.result.steps) do
		if s.kind == "mine" then return build_mine(args, s, mode) end
	end
	local bs = pipeline.build_begin(args, cand)
	while true do
		local built = pipeline.build_step(args, bs)
		if built then return built end
	end
end

function pipeline.build_begin(args, cand)
	local mode = args.mode or pipeline.DEFAULT_MODE
	local result = args.result
	local force = args.force
	local prefs = args.prefs or {}
	local st = args.static

	local buildable = (not st) and protos.buildable_items(force) or nil
	local belt_set = st and st.belt_set or protos.belt_set(buildable, prefs.belt)

	-- items nothing produces get auto-provisioned supply chests; missing
	-- fluids get infinity pipes, while solver-expanded fluids are piped
	-- from their producer block by the piper
	local externals = {}
	for k, rate in pairs(result.missing) do
		externals[k] = rate
	end

	-- size the build area to whatever the plan needs (row length scales with
	-- the chosen belt's throughput)
	local has_loader = true
	local has_pipe = true
	local geo_ctx = { belt_ips = belt_set.items_per_sec,
		externals = externals, loader = has_loader, pipe = has_pipe,
		global_power = result.global_power, mode = mode,
		targets = pipeline.target_keys(args.targets),
		edges = result.edges, heating = heat.required(args.plan_surface),
		classic_extra = pipeline.MAX_PLAN_MACHINES - pipeline.plan_machines(result) }
	local exports = mixed_fluid_exports(args.targets, result.steps)
	local geometry
	if cand then
		-- the compact ctx (DESIGN.md 3.2): one ctx for measure,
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
	if #export_names > 0 then
		table.sort(export_names)
		width = math.max(width, 2 * #export_names - 1)
		height = height + 2
		stamp_area = { left_top = {x = ox, y = oy + 2}, right_bottom = {x = area.right_bottom.x, y = oy + height} }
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

function STAGE.gen(args, bs)
	local scratch = args.stamp_surface
	local area, width, height = bs.area, bs.width, bs.height
	local ox, oy = area.left_top.x, area.left_top.y
	scratch.request_to_generate_chunks(
		{ ox + width / 2, oy + height / 2 },
		math.ceil(math.max(width, height) / 64) + 1)
	scratch.force_generate_chunk_requests()
	bs.stage = "stamp"
end

function STAGE.stamp(args, bs)
	local scratch = args.stamp_surface
	local result = args.result
	local area, cand, geo_ctx = bs.area, bs.cand, bs.geo_ctx
	-- Another queued job may have used the shared lab after chunk generation.
	protos.copy_surface_properties(args.plan_surface, scratch)
	clear_area(scratch, args.clear_area or area)

	local surf = build_surface(args, bs)
	local plan = layout.stamp{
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
	}
	if bs.export_names and #bs.export_names > 0 then
		plan.fluid_exports = {}
		local y = math.floor(area.left_top.y)
		for i, fluid in ipairs(bs.export_names) do
			local x = math.floor(area.left_top.x) + 2 * (i - 1)
			assert(surf.create_entity{name = "pipe", position = {x + 0.5, y + 0.5}, force = args.force},
				"Cannot place fluid export for " .. fluid)
			local port = { fluid = fluid, x = x, y = y }
			plan.fluid_exports[#plan.fluid_exports + 1] = port
			plan.pipe_sinks[#plan.pipe_sinks + 1] = port
			plan.blocked[#plan.blocked + 1] = { x = x, y = y }
			plan.placed = plan.placed + 1
		end
	end
	bs.plan = plan
	supply.decorate(args, bs, surf)
	if heat.required(args.plan_surface) then heat.reserve(surf, area, args.force, plan) end
	stage_done(args, "stamp", { area = area, plan = scalars(plan) })
	bs.stage = "route"
end

-- Route work and world changes are budgeted separately from search limits.
function STAGE.route(args, bs, budget)
	local params = route_params(args, bs, build_surface(args, bs))
	local work = budget and router.SLICE_WORK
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
	stage_done(args, "route", { area = bs.area, routes = routes })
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
		-- the compact engine: the resumable piper (the same pipes), at
		-- most budget.pops search steps per call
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
	stage_done(args, "pipe", { area = bs.area, pipes = pipes })
	bs.stage = "prune"
end

function STAGE.prune(args, bs, budget)
	local result = args.result
	local area, cand = bs.area, bs.cand
	-- stamp places poles generously; now that every belt is down, take
	-- back every pole that powers nothing and isn't a needed relay — dead
	-- pole columns down the routing margin otherwise ship in the blueprint
	-- compact exact poles (DESIGN.md 4.2): the redundant prune and the
	-- wires follow the classic prune
	local exact = cand and cand.poles == "exact" and not result.global_power
	if args.fast then
		-- the compact engine: the resumable prune (the same poles go), its
		-- scan in one call, then at most budget.prune work units per call
		if not bs.pruned then
			if not bs.prs then
				bs.prs = layout.prune_begin(build_surface(args, bs), area)
				if budget then return end
			end
			bs.prune_calls = (bs.prune_calls or 0) + 1
			if not layout.prune_step(bs.prs, budget and budget.prune) then return end
			local n = #bs.prs.poles
			bs.prune_work = math.ceil(bs.prs.checks * n * n / 50)
			bs.prs = nil
			bs.pruned = true
			if budget then return end
		end
		if cand and bs.pole and not result.global_power and bs.poles_filled == nil then
			bs.poles_filled = layout.fill_power(build_surface(args, bs), area,
				bs.pole, args.force)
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
	rate.apply(args, args.stamp_surface, bs.area, bs.plan, bs.belt_set)
	bs.stage = "heat"
end

function STAGE.heat(args, bs)
	if heat.required(args.plan_surface) then
		heat.build(args.stamp_surface, args.plan_surface, bs.area, args.force, bs.plan, args.created)
	end
	bs.stage = "finish"
end

function STAGE.finish(args, bs)
	local result = args.result
	local area, cand, geo_ctx = bs.area, bs.cand, bs.geo_ctx
	stage_done(args, "prune", { area = area })

	local built = { area = area, w = bs.width, h = bs.height, plan = bs.plan,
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
	bs.stage = "done"
	return finish(built, args, args.stamp_surface, args.force, area)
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
	-- compact engine report and the candidate's geometry (DESIGN.md 3.4)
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
	p.flows = plan.flows
	p.sinks = plan.sinks
	p.drain_exit = plan.drain_exit
	p.pipe_sources = plan.pipe_sources
	p.pipe_sinks = plan.pipe_sinks
	p.fluid_exports = plan.fluid_exports
	p.blocked = plan.blocked
	-- compact stamps record every priced inserter (V13's slot audit); the
	-- harness runs verify on this digest (classic plans have no slots)
	p.slots = plan.slots
	-- S10 (DESIGN 4.7): the lane2 junction records (packed far rows);
	-- the harness's lane-purity and round-trip checks read them
	p.junctions = plan.junctions
	-- S11 (DESIGN 4.7, C5): the fused-pair records (P/C indices, k,
	-- inserter cells); the harness's DI audit and gates read them
	p.di_groups = plan.di_groups
	-- S12 (DESIGN 4.7 hardware): the bulk class facts the stamp recorded
	-- (name/ips/derate/bonus) - V13 audits every bulk slot's entity name
	-- against them, so the digest MUST carry them (the scalar loop above
	-- drops tables; the live barrel run failed 88 bulk slots on
	-- 'bulk class not the planned one' with plan.bulk_info nil here)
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
