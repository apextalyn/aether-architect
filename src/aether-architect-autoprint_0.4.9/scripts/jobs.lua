-- Compact & tidy jobs: the engine (scripts/compact.lua) run tick-chunked,
-- so a compact blueprint never freezes the game for the whole search
-- (autoprint_fork/DESIGN.md 3.7).
--
--   jobs.start{ owner, args, player_index, on_done, profile,
--               blueprint_out }                        -> job id
--   jobs.on_tick(event)                -- control.lua, every tick
--   jobs.cancel(id, why), jobs.cancel_player(index, why),
--   jobs.cancel_all(why)               -- lifecycle (control.lua, gui.lua)
--   jobs.of_player(index) -> job or nil, jobs.status(id) -> digest or nil
--
-- State: storage.compact_jobs = { jobs = { [id] = job }, queue = { id .. },
-- seq, next_tick }. A job is plain data only: its pipeline args with the
-- surfaces and the force as index/name (looked up again every slice), its
-- own copies of the solver result, targets and prefs, and the engine's
-- job (compact.job_new). No closures, no coroutines, no LuaObjects, so it
-- survives save/load and a player joining mid-job sees the same state.
--
-- Pacing: one slice every PACE ticks for all jobs together, round robin
-- (the queue), and a slice is one engine step: ONE STAGE of an evaluation
-- or of the final build (stamp, a share of the routing, piping or pole
-- pruning, a third of verify, metrics, the removal ...), a chunk of the
-- force's recipes, or P1_CHUNK widths of the P1
-- enumeration (scripts/compact.lua "SLICES"). Budgets are counted in
-- evaluations, A* expansions and pipe search steps (compact.BUDGET, EXP_*,
-- SLICE_*), never in wall-clock time, so every client runs the same slices
-- with the same results. Between slices the candidate being evaluated (or
-- the final build) stands on the job's patch of the stamp surface with its
-- inserters disabled; the job's state lists it, and cancelling or a
-- failure removes it (compact.job_abort).
--
-- Owners say what happens with a job's progress and its end:
--   "gui"     the planner (scripts/gui.lua registers jobs.owners.gui):
--             progress label, Cancel, the blueprint into the cursor
--   "remote"  the remote interface (control.lua job_start, used by the
--             test harness): on_done = { interface, func } is called as
--             remote.call(interface, func, id, out) when the job ends;
--             out = pipeline.summary(built) + blueprint (the export string,
--             when blueprint_out) + job, or { error } / { cancelled }
-- Owner handlers: progress(job), finished(job, built, bp, args),
-- failed(job, err, args), cancelled(job, why). `bp` is a blueprint stack
-- that lives for the call only (nil when the owner asked for none).
--
-- profile = "<label>": every slice is timed and logged as
--   AP-TIMING <label>#sNN-<phase>.<stage> Duration: <ms>ms
-- (LuaProfiler text: Lua cannot read the number, so nothing can depend on
-- it; the harness reads the log).

local compact = require("scripts.compact")
local pipeline = require("scripts.pipeline")

local jobs = {}

jobs.PACE = 2
jobs.owners = {}
-- A classic plan above this many machines is built by the same staged
-- pipeline the compact engine uses: one stage (or a budgeted part of a
-- route/pipe/prune stage) per slice, so a big chain never blocks a tick.
-- Budgets are counted in work units, not wall time, so every client gets
-- the same layout. The GUI keeps small classic plans synchronous.
jobs.CLASSIC_BUDGET = { exp = 1200, pops = 3000, prune = 15000 }

local function root(create)
	local r = storage.compact_jobs
	if not r and create then
		r = { jobs = {}, queue = {}, seq = 0, next_tick = 0 }
		storage.compact_jobs = r
	end
	return r
end

function jobs.init()
	root(true)
end

-- plain-data deep copy (the job's own args)
local function copy(t)
	if type(t) ~= "table" then return t end
	local o = {}
	for k, v in pairs(t) do o[k] = copy(v) end
	return o
end

local function remove(job)
	local r = root(false)
	if not r then return end
	r.jobs[job.id] = nil
	for i = #r.queue, 1, -1 do
		if r.queue[i] == job.id then table.remove(r.queue, i) end
	end
end

-- true when x is a valid LuaObject of class `name` (a plain table that
-- merely carries the fields, a number or a string never is)
local function is_obj(x, name)
	local t = type(x)
	if t ~= "userdata" and t ~= "table" then return false end
	local ok, n = pcall(function() return x.valid and x.object_name end)
	return ok and n == name
end

-- nil when spec.args can start a job, else why not. A job keeps only the
-- surfaces' indices and the force's name; storing a nil there (a
-- malformed remote job_start) used to fail every later slice and abort()
-- outside a pcall, and blocked cancel_all on a configuration change.
function jobs.check_args(a)
	if type(a) ~= "table" then return "bad-args: args must be a table" end
	if not is_obj(a.plan_surface, "LuaSurface") then
		return "bad-args: plan_surface must be a valid LuaSurface"
	end
	if not is_obj(a.stamp_surface, "LuaSurface") then
		return "bad-args: stamp_surface must be a valid LuaSurface"
	end
	if not is_obj(a.force, "LuaForce") then
		return "bad-args: force must be a valid LuaForce"
	end
	local o = a.origin
	if type(o) ~= "table" or type(o.x) ~= "number" or type(o.y) ~= "number" then
		return "bad-args: origin must be { x = <number>, y = <number> }"
	end
	return nil
end

-- spec.args: pipeline.build's args (LuaObjects allowed; the job keeps their
-- index or name only). args.blueprint is ignored: the final slice makes
-- the blueprint itself (owner "gui", or blueprint_out). Invalid args and a
-- plan above pipeline.MAX_PLAN_MACHINES return nil, reason before anything
-- is queued.
function jobs.start(spec)
	local a = spec.args
	local bad = jobs.check_args(a)
	if bad then return nil, bad end
	local too_big = pipeline.plan_limit_error(a.result)
	if too_big then return nil, too_big end
	local r = root(true)
	r.seq = r.seq + 1
	local job = {
		id = r.seq,
		owner = spec.owner,
		player_index = spec.player_index,
		on_done = copy(spec.on_done),
		profile = spec.profile,
		blueprint_out = spec.blueprint_out and true or false,
		started = game.tick,
		args = {
			plan_surface = a.plan_surface.index,
			stamp_surface = a.stamp_surface.index,
			force = a.force.name,
			result = copy(a.result),
			targets = copy(a.targets),
			prefs = copy(a.prefs),
			origin = { x = a.origin.x, y = a.origin.y },
			keep = a.keep and true or false,
			trace = a.trace and true or false,
			mode = a.mode or "classic",
			stage_hook = copy(a.stage_hook),
		},
	}
	job.machines = pipeline.plan_machines(job.args.result)
	-- classic large plans use the staged build (pipeline.build_begin /
	-- build_step); compact plans keep the engine's own job
	job.kind = (job.args.mode == "classic") and "classic" or "compact"
	if job.kind == "classic" then
		job.slices = 0
		job.deact = {}
	else
		local ok, engine = pcall(compact.job_new, job.args)
		if not ok then return nil, "compact-init: " .. tostring(engine) end
		job.engine = engine
		-- tick-chunked: route budgets per slice, idle candidates (compact.lua)
		job.engine.sliced = true
	end
	r.jobs[job.id] = job
	r.queue[#r.queue + 1] = job.id
	return job.id
end

function jobs.get(id)
	local r = root(false)
	return r and r.jobs[id] or nil
end

function jobs.of_player(index)
	local r = root(false)
	if not r then return nil end
	for _, id in ipairs(r.queue) do
		local job = r.jobs[id]
		if job and job.player_index == index then return job end
	end
	return nil
end

-- the largest build area the job has evaluated, W x H at its origin
function jobs.extent(job)
	if job.kind == "classic" then
		local bs = job.bs
		return bs and bs.width or 0, bs and bs.height or 0
	end
	return compact.job_extent(job.engine)
end

-- serialisable progress of a job
local function digest(job)
	if job.kind == "classic" then
		return { id = job.id, owner = job.owner,
			phase = job.bs and job.bs.stage or "gen", slices = job.slices or 0,
			machines = job.machines, ticks = game.tick - job.started }
	end
	local e = job.engine
	return { id = job.id, owner = job.owner, phase = e.phase, slices = e.slices,
		evals = e.st.evals, max_evals = e.max_evals, expansions = e.st.exp,
		ticks = game.tick - job.started }
end
jobs.digest = digest

function jobs.status(id)
	local job = jobs.get(id)
	return job and digest(job) or nil
end

local function call_owner(job, what, ...)
	local o = jobs.owners[job.owner]
	local f = o and o[what]
	if not f then return end
	local ok, err = pcall(f, job, ...)
	if not ok then
		log("AP-COMPACT owner " .. tostring(job.owner) .. "." .. what .. " failed: "
			.. tostring(err))
	end
end

-- what the job has standing on its stamp surface goes (compact.job_abort)
local function abort(job)
	-- the surface lookup sits inside the pcall too: a job saved by 0.2.0
	-- from a malformed remote call carries a nil index, and
	-- game.get_surface(nil) raises (this runs in cancel_all on a
	-- configuration change, which must clear such a job)
	local ok, err = pcall(function()
		local s = job.args.stamp_surface
		local surface = s ~= nil and game.get_surface(s) or nil
		if job.kind == "classic" then
			if surface and surface.valid and job.bs and job.bs.stage ~= "gen" then
				pipeline.clear_area(surface, job.bs.area)
			end
		else
			compact.job_abort(job.engine, surface)
		end
	end)
	if not ok then log("AP-COMPACT bug [job " .. job.id .. "] abort: " .. tostring(err)) end
end

function jobs.cancel(id, why)
	local job = jobs.get(id)
	if not job then return false end
	abort(job)
	remove(job)
	call_owner(job, "cancelled", why)
	return true
end

function jobs.cancel_player(index, why)
	local job = jobs.of_player(index)
	while job do
		jobs.cancel(job.id, why)
		job = jobs.of_player(index)
	end
end

function jobs.cancel_all(why)
	local r = root(false)
	if not r then return end
	local ids = {}
	for _, id in ipairs(r.queue) do ids[#ids + 1] = id end
	for id in pairs(r.jobs) do
		local seen = false
		for _, q in ipairs(ids) do
			if q == id then seen = true end
		end
		if not seen then ids[#ids + 1] = id end
	end
	table.sort(ids)
	for _, id in ipairs(ids) do jobs.cancel(id, why) end
end

-- the job's pipeline args with live objects, or nil and why not
local function live_args(job)
	local a = job.args
	-- nil-safe: a 0.2.0 save may hold a job queued with nil indices
	local ps = a.plan_surface ~= nil and game.get_surface(a.plan_surface) or nil
	local ss = a.stamp_surface ~= nil and game.get_surface(a.stamp_surface) or nil
	local force = type(a.force) == "string" and game.forces[a.force] or nil
	if not (ps and ps.valid) then return nil, "the plan surface is gone" end
	if not (ss and ss.valid) then return nil, "the stamp surface is gone" end
	if not (force and force.valid) then return nil, "the force is gone" end
	return { plan_surface = ps, stamp_surface = ss, force = force,
		result = a.result, targets = a.targets, prefs = a.prefs,
		origin = a.origin, keep = a.keep, trace = a.trace, mode = a.mode,
		stage_hook = a.stage_hook, profile = job.profile }
end
jobs.live_args = live_args

-- A classic large plan: pipeline.build_begin once, then one staged build
-- step per slice (gen, stamp, route budget, emit, pipe budget, prune
-- budget). The build's inserters are created disabled while the plan
-- stands on the lab, exactly like the compact engine's staged builds.
local function run_classic_slice(job, args)
	if not job.bs then
		local ok, bs = pcall(pipeline.build_begin, args, nil)
		if not ok then
			log("AP-COMPACT bug [job " .. job.id .. "] classic init: " .. tostring(bs))
			abort(job)
			remove(job)
			call_owner(job, "failed", tostring(bs), args)
			return true
		end
		job.bs = bs
	end
	local bs = job.bs
	local inv, bp
	if bs.stage == "prune" then
		-- this slice may be the one that finishes and snapshots
		inv = game.create_inventory(1)
		bp = inv[1]
		bp.set_stack("blueprint")
		args.blueprint = bp
	end
	args.fast = true
	args.deact = job.deact
	local phase = bs.stage
	local prof = job.profile and helpers.create_profiler() or nil
	local ok, built = pcall(pipeline.build_step, args, bs, jobs.CLASSIC_BUDGET)
	if prof then
		prof.stop()
		log({ "", "AP-TIMING ", job.profile, string.format("#s%02d-", (job.slices or 0) + 1),
			phase, " ", prof })
	end
	local ended = true
	if not ok then
		log("AP-COMPACT bug [job " .. job.id .. "] classic build: " .. tostring(built))
		abort(job)
		remove(job)
		call_owner(job, "failed", tostring(built), args)
	elseif built then
		-- the staged build deactivated every inserter: a delivered
		-- blueprint's machines must work again
		for _, e in ipairs(job.deact or {}) do
			if e.valid then e.disabled_by_script = false end
		end
		built.classic_job = { slices = (job.slices or 0) + 1, machines = job.machines }
		remove(job)
		call_owner(job, "finished", built, bp, args)
	else
		ended = false
		job.slices = (job.slices or 0) + 1
		call_owner(job, "progress")
	end
	if inv and inv.valid then inv.destroy() end
	return ended
end

-- One slice of one job. Returns true when the job ended (finished,
-- failed or abandoned) and is no longer in storage.
local function run_slice(job)
	local args, gone = live_args(job)
	if not args then
		abort(job)
		remove(job)
		call_owner(job, "failed", gone, nil)
		return true
	end
	-- the compact engine may re-solve in place; re-check the ceiling before
	-- every slice so that a grown plan cannot pass the launch check and then
	-- be built anyway
	local too_big = pipeline.plan_limit_error(args.result)
	if too_big then
		log("AP-COMPACT job " .. tostring(job.id) .. ": " .. too_big)
		abort(job)
		remove(job)
		call_owner(job, "failed", too_big, args)
		return true
	end
	if job.kind == "classic" then
		return run_classic_slice(job, args)
	end
	local e = job.engine
	local inv, bp
	if compact.job_final(e) and (job.owner == "gui" or job.blueprint_out) then
		inv = game.create_inventory(1)
		bp = inv[1]
		bp.set_stack("blueprint")
		args.blueprint = bp
	end
	local phase = compact.job_label(e)
	local prof = job.profile and helpers.create_profiler() or nil
	local ok, built = pcall(compact.job_step, e, args, pipeline)
	if prof then
		prof.stop()
		log({ "", "AP-TIMING ", job.profile, string.format("#s%02d-", e.slices),
			phase, " ", prof })
	end
	local ended = true
	if not ok then
		-- an error the engine did not contain (it contains every error of
		-- an evaluation; this is the final classic build, or a bug)
		log("AP-COMPACT bug [job " .. job.id .. "] " .. tostring(built))
		abort(job)
		remove(job)
		call_owner(job, "failed", tostring(built), args)
	elseif built then
		remove(job)
		call_owner(job, "finished", built, bp, args)
	else
		ended = false
		call_owner(job, "progress")
	end
	if inv and inv.valid then inv.destroy() end
	return ended
end

function jobs.on_tick(event)
	local r = storage.compact_jobs
	if not (r and r.queue[1]) then return end
	if event.tick < r.next_tick then return end
	r.next_tick = event.tick + jobs.PACE
	local id = table.remove(r.queue, 1)
	local job = r.jobs[id]
	if not job then return end
	-- back of the queue first: an owner handler may start or cancel jobs
	r.queue[#r.queue + 1] = id
	local ok, err = pcall(run_slice, job)
	if not ok then
		-- never leave a job that errors every tick in the queue
		log("AP-COMPACT bug [job " .. tostring(id) .. "] slice: " .. tostring(err))
		if jobs.get(job.id) then
			abort(job)
			remove(job)
			call_owner(job, "failed", tostring(err), nil)
		end
	end
end

------------------------------------------------------------------ remote

local function notify(job, out)
	local d = job.on_done
	if not (d and d.interface and d.func) then return end
	local iface = remote.interfaces[d.interface]
	if not (iface and iface[d.func]) then return end
	out.job = digest(job)
	local ok, err = pcall(remote.call, d.interface, d.func, job.id, out)
	if not ok then log("AP-COMPACT on_done failed: " .. tostring(err)) end
end

jobs.owners.remote = {
	finished = function(job, built, bp)
		local out = pipeline.summary(built)
		if bp and bp.valid_for_read and bp.is_blueprint_setup() then
			out.blueprint = bp.export_stack()
			out.entity_count = bp.get_blueprint_entity_count()
		end
		notify(job, out)
	end,
	failed = function(job, err)
		notify(job, { error = err })
	end,
	cancelled = function(job, why)
		notify(job, { cancelled = why or "cancelled" })
	end,
}

return jobs
