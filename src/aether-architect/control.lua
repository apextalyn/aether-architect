-- Load the planner and expose the same solve and build pipeline to remote callers.
-- The planner saves targets and preferences per player. Factory generation uses
-- a queue, with each player's temporary build on a separate surface.
-- Remote callers must use a separate, disposable stamp_surface, not a live
-- game surface. Factory builds copy surface-wide properties from plan_surface,
-- and generation clears the build area.

local gui = require("scripts.gui")
local pipeline = require("scripts.pipeline")
local jobs = require("scripts.jobs")
local NEED_BUNDLE = pipeline.BUNDLE_REQUIRED

-- Only the production layouts are part of the remote interface. Diagnostic
-- candidates remain available to the isolated test harnesses.
local function public_build_error(args)
	local bad = jobs.check_args(args)
	if bad then return bad end
	if args.mode ~= nil and args.mode ~= "classic" and args.mode ~= "compact" then
		return "bad-args: mode must be classic or compact"
	end
end

-- Remote callers use the same pipeline as the planner and receive plain data.
--   remote.call("aether-architect", "solve", { plan_surface, force, targets, prefs, material_routing })
--     -> solver result (+ global_power), or { error, detail }
--     When solving targets, use material_routing=true for explicit routing
--     or material_routing="auto" to opt in to automatic routing selection. Auto
--     may try a compatible alternative for an intermediate fluid without
--     replacing a manual recipe or adding or increasing external inputs.
--     Inspect result.material_reason for the decision.
--     An enabled plan has result.material_routing == "enabled" and can report
--     planned per-copy input rates in result.material_external. Unsupported
--     plans return material-routing-unsupported. Omit the option for standard
--     routing; pass a previously solved result unchanged.
--   remote.call("aether-architect", "build", { plan_surface, stamp_surface, force,
--       result, targets, prefs, origin = {x = x, y = y}, keep = true, mode, trace,
--       blueprint = <LuaItemStack, optional> })
--     -> pipeline.summary(...): area, w, h, plan digest, routes, pipes, ...
--        presentation.material_verified, when true, means the connections
--        passed structural checks. It is not a measured throughput result.
--     A missing `result` solves first (the result is returned as .result).
remote.add_interface("aether-architect", {
	version = function() return script.active_mods[script.mod_name] end,
	solve = function(args)
		if type(args) ~= "table" then return { error = "bad-args: args must be a table" } end
		local result, err, detail = pipeline.solve(args)
		return result or { error = err, detail = detail }
	end,
	build = function(args)
		local bad = public_build_error(args)
		if bad then return { error = bad } end
		if jobs.stamp_busy(args.stamp_surface.index, nil, true) then return { error = "stamp-surface-busy" } end
		local solved
		if not args.result then
			local err, detail
			solved, err, detail = pipeline.solve(args)
			if not solved then return { error = err, detail = detail } end
			args.result = solved
		end
		local plan_error = pipeline.plan_error(args.result)
		if plan_error then return { error = plan_error } end
		if pipeline.classify(args.result) == "bundle" then return { error = NEED_BUNDLE } end
		local ok, built = pcall(pipeline.build, args)
		if not ok then return { error = tostring(built) } end
		local thermal = built.plan and built.plan.heat
		if thermal and thermal.error then return { error = thermal.error } end
		local out = pipeline.summary(built)
		out.result = solved
		return out
	end,
	-- Start a queued build with the same arguments as build, except the job
	-- supplies its own blueprint stack. With blueprint_out = true, a successful
	-- result includes blueprint and entity_count. Omit the option or set it to
	-- false for a summary only.
	--   on_done = { interface, func }: if still registered when the job ends,
	--     remote.call(interface, func, id, out) receives a build summary,
	--     { error }, or { cancelled }, plus out.job with slices and ticks.
	--     Classic reports machines; Compact reports evals and expansion counts.
	--   profile = "<label>" logs each timed build slice under AETHER-ARCHITECT-TIMING
	--     as <label>#sNN-<stage> in Classic or with the Compact phase and stage.
	--   -> { id }, or { error, detail }; invalid surfaces, force, or origin
	--      coordinates are rejected before queueing.
	job_start = function(args)
		local bad = public_build_error(args)
		if bad then return { error = bad } end
		if not args.result then
			local solved, err, detail = pipeline.solve(args)
			if not solved then return { error = err, detail = detail } end
			args.result = solved
		end
		local plan_error = pipeline.plan_error(args.result)
		if plan_error then return { error = plan_error } end
		if pipeline.classify(args.result) == "bundle" then return { error = NEED_BUNDLE } end
		local ok, id, err = pcall(jobs.start, { owner = "remote", args = args,
			on_done = args.on_done, profile = args.profile,
			blueprint_out = args.blueprint_out })
		if not ok then return { error = "job-start: " .. tostring(id) } end
		if not id then return { error = err or "job-start-failed" } end
		return { id = id }
	end,
	-- Explicit mixed placement. Same id/status/cancel and callback as job_start;
	-- the callback gets .bundle, and .blueprint_book only with blueprint_out = true.
	-- Progress includes member_index and member_count. No partial blueprint is sent.
	-- The book is a placement guide, not a kept stamp or automatic transport link.
	-- Each member can include per-copy requested rates, structural verification
	-- and warnings; its presence does not imply a measured output rate.
	job_start_bundle = function(args)
		local bad = public_build_error(args)
		if bad then return { error = bad } end
		if not args.result then
			local solved, err, detail = pipeline.solve(args)
			if not solved then return { error = err, detail = detail } end
			args.result = solved
		end
		local plan_error = pipeline.plan_error(args.result)
		if plan_error then return { error = plan_error } end
		local ok, id, err, detail = pcall(jobs.start_bundle, { owner = "remote", args = args,
			on_done = args.on_done, profile = args.profile, blueprint_out = args.blueprint_out })
		if not ok then return { error = "job-start: " .. tostring(id) } end
		if not id then return { error = err or "job-start-failed", detail = detail } end
		return { id = id }
	end,
	-- The running job's progress summary, or nil once it ends.
	job_status = function(id) return jobs.status(id) end,
	-- cancel a running job (its on_done gets { cancelled = "remote" })
	job_cancel = function(id) return jobs.cancel(id, "remote") end,
	-- every running job's progress
	jobs = function()
		local out = {}
		local r = storage.compact_jobs
		for _, id in ipairs(r and r.queue or {}) do out[#out + 1] = jobs.status(id) end
		return out
	end,
})

script.on_init(function()
	storage.ui = {}
	jobs.init()
end)

script.on_configuration_changed(function()
	storage.ui = storage.ui or {}
	jobs.init()
	-- Pending jobs may hold build state from an older version. Cancel them and
	-- remove their temporary entities before restoring the planner.
	jobs.cancel_all("configuration")
	-- A cached preview belongs to the old prototypes and planner contract.
	-- Keep targets, preferences, and any finished item waiting for delivery.
	for _, state in pairs(storage.ui) do
		state.result, state.solve_error, state.routing_issue = nil, nil, nil
	end
	-- Rebuild open planners to show any controls added by the update.
	for _, player in pairs(game.players) do
		if player.gui.screen["aether-architect-frame"] then gui.open(player) end
	end
end)

-- One generation slice per tick while the queue has work.
script.on_event(defines.events.on_tick, jobs.on_tick)

-- A preview depends on the player's surface, force, and researched recipes.
script.on_event(defines.events.on_player_changed_surface,
	function(event) gui.invalidate(game.get_player(event.player_index)) end)
script.on_event(defines.events.on_player_changed_force,
	function(event) gui.invalidate(game.get_player(event.player_index)) end)
script.on_event(defines.events.on_research_finished,
	function(event) gui.invalidate_force(event.research.force) end)
script.on_event(defines.events.on_research_reversed,
	function(event) gui.invalidate_force(event.research.force) end)

-- Cancel pending work when the player leaves or is removed.
script.on_event(defines.events.on_player_left_game, function(event)
	jobs.cancel_player(event.player_index, "left")
end)
-- A new player can reuse an index left in an older save.
---@param event EventData.on_player_removed|EventData.on_player_created
local function reset_player(event)
	jobs.cancel_player(event.player_index, "removed")
	gui.remove_scratch(event.player_index)
	storage.ui[event.player_index] = nil
end
script.on_event(defines.events.on_player_removed, reset_player)
script.on_event(defines.events.on_player_created, reset_player)

script.on_event(defines.events.on_lua_shortcut, function(event)
	if event.prototype_name ~= "aether-architect-planner" then return end
	local player = game.get_player(event.player_index)
	if player then gui.toggle(player) end
end)

script.on_event(defines.events.on_gui_click, gui.on_click)
script.on_event(defines.events.on_gui_elem_changed, gui.on_elem_changed)
script.on_event(defines.events.on_gui_text_changed, gui.on_text_changed)
script.on_event(defines.events.on_gui_selection_state_changed, gui.on_selection_changed)
script.on_event(defines.events.on_gui_checked_state_changed, gui.on_checked_changed)
script.on_event(defines.events.on_gui_closed, gui.on_closed)
script.on_event(defines.events.on_player_display_resolution_changed,
	function(event) gui.resize(game.get_player(event.player_index)) end)
script.on_event(defines.events.on_player_display_scale_changed,
	function(event) gui.resize(game.get_player(event.player_index)) end)
