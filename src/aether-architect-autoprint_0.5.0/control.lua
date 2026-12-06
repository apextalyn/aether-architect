-- Aether Architect — control-stage glue.
--
-- Flow: shortcut opens the planner GUI (scripts/gui.lua) -> declare products
-- + rates, pick belt/inserter tiers -> Solve previews machine counts ->
-- Create blueprint synthesizes the factory with real entities on a hidden lab
-- surface (scripts/layout.lua + scripts/router.lua), snapshots it into a
-- blueprint, and puts it in the cursor. The player places it wherever they
-- like; ordinary external belt/pipe inputs with resource displays mark every
-- raw input.
--
-- Per-player planner state lives in storage.ui[player_index]:
--   { targets, prefs, result } — persists across sessions of the GUI.
-- Compact & tidy layouts and large classic layouts are built by tick-chunked
-- jobs (scripts/jobs.lua, state in storage.compact_jobs): on_tick runs their
-- slices; leaving, removal and a configuration change cancel them.

local gui = require("scripts.gui")
local pipeline = require("scripts.pipeline")
local jobs = require("scripts.jobs")
local layout = require("scripts.layout")

-- Remote interface for test harnesses and other mods: the same pipeline
-- the GUI runs (scripts/pipeline.lua), returning serialisable summaries.
--   remote.call("aether-autoprint", "solve", { plan_surface, force, targets, prefs })
--     -> solver result (+ global_power), or { error = "no-targets" }
--   remote.call("aether-autoprint", "build", { plan_surface, stamp_surface, force,
--       result, targets, prefs, origin = {x, y}, keep = true, mode, trace,
--       blueprint = <LuaItemStack, optional>,
--       stage_hook = { interface, func } <optional observer, see pipeline.lua> })
--     -> pipeline.summary(...): area, w, h, plan digest, routes, pipes, ...
--     A missing `result` solves first (the result is returned as .result).
remote.add_interface("aether-autoprint", {
	version = function() return script.active_mods[script.mod_name] end,
	solve = function(args)
		local result, err, detail = pipeline.solve(args)
		return result or { error = err, detail = detail }
	end,
	build = function(args)
		if type(args) ~= "table" then
			return { error = "bad-args: args must be a table" }
		end
		local solved
		if not args.result then
			local err, detail
			solved, err, detail = pipeline.solve(args)
			if not solved then return { error = err, detail = detail } end
			args.result = solved
		end
		local too_big = pipeline.plan_limit_error(args.result)
		if too_big then return { error = too_big } end
		local ok, built = pcall(pipeline.build, args)
		if not ok then return { error = tostring(built) } end
		local thermal = built.plan and built.plan.heat
		if thermal and thermal.error then return { error = thermal.error } end
		local out = pipeline.summary(built)
		out.result = solved
		return out
	end,
	-- The Compact & tidy JOB, the planner's tick-chunked path (scripts/
	-- jobs.lua), for test harnesses: build's args (no blueprint: the job
	-- makes its own) plus
	--   blueprint_out = true   the result carries the blueprint string
	--   on_done = { interface, func }   remote.call(interface, func, id, out)
	--       when the job ends: out = pipeline.summary(...) (+ blueprint,
	--       entity_count) and out.job (slices, evaluations, ticks), or
	--       { error } / { cancelled }
	--   profile = "<label>"    every slice is logged as
	--       "AP-TIMING <label>#sNN-<phase> Duration: ..."
	--   -> { id }, or { error = "no-targets" }, or { error = "bad-args: ..." }
	--      (surfaces/force not valid LuaObjects, origin not {x, y} numbers:
	--      nothing is queued)
	job_start = function(args)
		local bad = jobs.check_args(args)
		if bad then return { error = bad } end
		if not args.result then
			local solved, err, detail = pipeline.solve(args)
			if not solved then return { error = err, detail = detail } end
			args.result = solved
		end
		local too_big = pipeline.plan_limit_error(args.result)
		if too_big then return { error = too_big } end
		local ok, id, err = pcall(jobs.start, { owner = "remote", args = args,
			on_done = args.on_done, profile = args.profile,
			blueprint_out = args.blueprint_out })
		if not ok then return { error = "job-start: " .. tostring(id) } end
		if not id then return { error = err or "job-start-failed" } end
		return { id = id }
	end,
	-- a running job's progress (phase, slices, evaluations), nil once ended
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
	-- S12 fix round (evidence-audit A): the calibrated derates for
	-- the harness's fixture/calibration runs. The harness CANNOT
	-- mutate these through its own require of scripts/layout - a
	-- cross-mod require builds a SECOND module instance (measured:
	-- the harness's set_di_derate logged v=0.3 while the engine's
	-- di_pair still priced DI_DERATE=1). This interface runs inside
	-- THIS mod's instance, so the write lands where pipeline/layout
	-- actually price. Values ride the run record on the harness side
	-- (run.di_derate_applied / run.bulk_derate_applied).
	set_di_derate = function(v)
		layout.set_di_derate(v)
		return layout.di_derate()
	end,
	set_bulk_derate = function(v)
		layout.set_bulk_derate(v)
		return layout.bulk_derate()
	end,
})

script.on_init(function()
	storage.ui = {}
	jobs.init()
end)

script.on_configuration_changed(function()
	storage.ui = storage.ui or {}
	jobs.init()
	-- a job of the old code stops: its state may not fit the new code.
	-- Cancelling removes what it has standing on the lab (the candidate
	-- between two slices, compact.job_abort)
	jobs.cancel_all("configuration")
	-- a planner left open in the save is restored with its OLD layout;
	-- rebuild it so new buttons/fields show up after an update
	for _, player in pairs(game.players) do
		if player.gui.screen["autoprint-frame"] then gui.open(player) end
	end
end)

-- one Compact & tidy slice every jobs.PACE ticks while a job runs (an
-- idle tick returns at once)
script.on_event(defines.events.on_tick, jobs.on_tick)

-- a player who leaves or is removed takes their job along
script.on_event(defines.events.on_player_left_game, function(event)
	jobs.cancel_player(event.player_index, "left")
end)
script.on_event(defines.events.on_player_removed, function(event)
	jobs.cancel_player(event.player_index, "removed")
end)

script.on_event(defines.events.on_lua_shortcut, function(event)
	if event.prototype_name ~= "aether-autoprint-planner" then return end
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
