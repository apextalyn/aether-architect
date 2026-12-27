-- Run one generation slice per tick across queued Classic and Compact jobs.
--
--   jobs.start{ owner, args, player_index, on_done, profile,
--               blueprint_out }                        -> job id
--   jobs.on_tick(event)                -- control.lua, every tick
--   jobs.cancel(id, why), jobs.cancel_player(index, why),
--   jobs.cancel_all(why)               -- lifecycle (control.lua, gui.lua)
--   jobs.of_player(index) -> job or nil, jobs.status(id) -> digest or nil
--
-- State: storage.compact_jobs = { jobs = { [id] = job }, queue = { id .. },
-- seq, next_tick }. A job stores surface and force references, indices and force name, a copy
-- of the plan and preferences, and the current build state. That state can
-- reference entities awaiting the next slice. Jobs resume from storage after
-- a normal save and load. A configuration change cancels pending builds.
--
-- Advance one job per tick and rotate through the queue. Each slice uses a
-- fixed work budget so every client advances the same build. Inserters stay
-- disabled between slices. A cancellation or failure removes the build.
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
--   AETHER-ARCHITECT-TIMING <label>#sNN-<phase>.<stage> Duration: <ms>ms
-- (LuaProfiler text: Lua cannot read the number, so nothing can depend on
-- it; the harness reads the log).

local book_presentation = require("scripts.book_presentation")
local compact = require("scripts.compact")
local heat = require("scripts.heat")
local pipeline = require("scripts.pipeline")

local jobs = {}

jobs.owners = {}
-- Classic uses the same staged pipeline as Compact. Count work units
-- independently of wall time to keep the result deterministic.
jobs.CLASSIC_BUDGET = { pops = compact.SLICE_POPS_MAX, prune = 2400, route = 1000 }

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
	local ok, valid = pcall(function()
		if not x.valid or x.object_name ~= name then return false end
		if name == "LuaSurface" then return game.get_surface(x.index) == x end
		if name == "LuaItemStack" then
			return x.valid_for_read and x.is_blueprint and not x.is_blueprint_setup()
		end
		return game.forces[x.name] == x
	end)
	return ok and valid
end

function jobs.check_plan(a)
	if type(a) ~= "table" then return "bad-args: args must be a table" end
	if not is_obj(a.plan_surface, "LuaSurface") then
		return "bad-args: plan_surface must be a valid LuaSurface"
	end
	if not is_obj(a.force, "LuaForce") then
		return "bad-args: force must be a valid LuaForce"
	end
end

function jobs.check_args(a, direct)
	local bad = jobs.check_plan(a)
	if bad then return bad end
	if not is_obj(a.stamp_surface, "LuaSurface") then
		return "bad-args: stamp_surface must be a valid LuaSurface"
	end
	local same = pipeline.surface_error(a)
	if same then return same end
	if not pipeline.fits_map(a.origin, 1, 1) then
		return "bad-args: origin must be { x = <number>, y = <number> } inside the map"
	end
	if a.keep ~= nil and type(a.keep) ~= "boolean" then return "bad-args: keep must be boolean" end
	if direct and a.blueprint ~= nil and not is_obj(a.blueprint, "LuaItemStack") then
		return "bad-args: blueprint must be a blank LuaItemStack blueprint"
	end
	-- Stamping changes the conditions of an entire surface, including other jobs' plans.
	local r = root(false)
	for _, job in pairs(r and r.jobs or {}) do
		local plan, stamp = job.args.plan_surface, job.args.stamp_surface
		if a.stamp_surface.index == plan or a.plan_surface.index == stamp
			or (a.stamp_surface.index == stamp and (direct or a.keep or job.args.keep)) then
			return "stamp-surface-busy"
		end
	end
end

-- spec.args: pipeline.build's args (LuaObjects allowed; the job keeps their
-- surface references and force name). args.blueprint is ignored: the job makes
-- the blueprint itself (owner "gui", or blueprint_out). Invalid args and a
-- plan above pipeline.MAX_PLAN_MACHINES return nil, reason before anything
-- is queued.
local function record(spec, a, id, result)
	return {
		id = id,
		owner = spec.owner,
		player_index = spec.player_index,
		debug = spec.debug or nil,
		on_done = copy(spec.on_done),
		profile = spec.profile,
		blueprint_out = spec.blueprint_out and true or false,
		started = game.tick,
		-- An index alone cannot distinguish a replacement surface after deletion.
		stamp_ref = a.stamp_surface,
		plan_ref = a.plan_surface,
		force_ref = a.force,
		args = {
			plan_surface = a.plan_surface.index,
			stamp_surface = a.stamp_surface.index,
			force = a.force.name,
			result = copy(result),
			targets = copy(a.targets),
			prefs = copy(a.prefs),
			origin = { x = a.origin.x, y = a.origin.y },
			keep = a.keep and true or false,
			trace = a.trace and true or false,
			mode = a.mode or "classic",
			russian = a.russian,
		},
	}
end

local function leaf_job(spec, a, id)
	local job = record(spec, a, id, a.result)
	job.machines = pipeline.plan_machines(job.args.result)
	-- classic plans use the staged build (pipeline.build_begin /
	-- build_step); compact plans keep the engine's own job
	job.kind = (job.args.mode == "classic") and "classic" or "compact"
	if job.kind == "classic" then
		job.slices = 0
		job.deact = {}
	else
		local ok, engine = pcall(compact.job_new, job.args)
		if not ok then return nil, "compact-init: " .. tostring(engine) end
		job.engine = engine
		-- Budget long routing work and keep inserters disabled between ticks.
		job.engine.sliced = true
	end
	return job
end

-- Surface properties are shared across the whole surface, so even disjoint
-- areas cannot be stamped concurrently with different plans.
function jobs.stamp_busy(index, except, include_queued)
	local r = root(false)
	for id, job in pairs(r and r.jobs or {}) do
		if id ~= except and (job.stamp_owned or include_queued)
			and job.args.stamp_surface == index then return true end
	end
	return false
end

local function queue(r, job)
	r.jobs[job.id] = job
	r.queue[#r.queue + 1] = job.id
	return job.id
end

function jobs.start(spec)
	local a = spec.args
	local bad = jobs.check_args(a)
	if bad then return nil, bad end
	local too_big = pipeline.plan_error(a.result)
	if too_big then return nil, too_big end
	if pipeline.classify(a.result) == "bundle" then return nil, "mixed-layout-requires-composition" end
	local r = root(true)
	r.seq = r.seq + 1
	local job, err = leaf_job(spec, a, r.seq)
	if not job then return nil, err end
	return queue(r, job)
end

-- A bundle is one queue entry. The member plans are isolated plain data;
-- only the active member has a resumable build state.
function jobs.start_bundle(spec)
	local a = spec.args
	local bad = jobs.check_args(a)
	if bad then return nil, bad end
	if a.keep then return nil, "bundle-blueprint-only" end
	local plan, err, detail = pipeline.partition(a)
	if not plan then return nil, err, detail end
	local r = root(true)
	r.seq = r.seq + 1
	local job = record(spec, a, r.seq, nil)
	job.kind, job.slices, job.member_index = "bundle", 0, 1
	job.machines = pipeline.plan_machines(a.result)
	job.bundle = {
		members = copy(plan.members), segments = plan.segments,
		transfers = copy(plan.transfers), completed = {},
	}
	return queue(r, job)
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
	if job.kind == "bundle" then
		local active = job.bundle.active
		if active then return jobs.extent(active) end
		return 0, 0
	end
	if job.kind == "classic" then
		local bs = job.bs
		return bs and bs.width or 0, bs and bs.height or 0
	end
	return compact.job_extent(job.engine)
end

-- Serializable progress of a job.
local function digest(job)
	if job.waiting_stamp then
		return { id = job.id, owner = job.owner, phase = "waiting-surface",
			slices = job.slices or 0, machines = job.machines, ticks = game.tick - job.started }
	end
	if job.kind == "bundle" then
		local member = job.bundle.members[job.member_index]
		return { id = job.id, owner = job.owner, phase = member and "bundle" or "book",
			slices = job.slices, machines = job.machines, ticks = game.tick - job.started,
			member_index = job.member_index, member_count = #job.bundle.members,
			member_id = member and member.id }
	end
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
	local owner = job.kind == "bundle" and job.owner == "gui" and "bundle_gui" or job.owner
	local o = jobs.owners[owner]
	local event = owner == "bundle_gui" and what == "bundle_finished" and "finished" or what
	local f = o and o[event]
	if not f then return end
	local ok, err = pcall(f, job, ...)
	if not ok then
		log("AETHER-ARCHITECT-JOBS owner " .. tostring(job.owner) .. "." .. what .. " failed: "
			.. tostring(err))
	end
end

local function stamp_surface(job)
	local ref = job.stamp_ref
	if job.owner == "gui" and (not ref or not storage.scratch_surfaces
		or storage.scratch_surfaces[job.player_index] ~= ref) then return end
	if ref and (not ref.valid or ref.index ~= job.args.stamp_surface) then return end
	return ref or (job.args.stamp_surface and game.get_surface(job.args.stamp_surface))
end

local function release_inventory(job)
	if job.inventory and job.inventory.valid then job.inventory.destroy() end
	job.inventory = nil
end

local function abort(job)
	release_inventory(job)
	-- Old saves can contain jobs created before distinct surfaces were enforced.
	-- Never clear the planning surface during cleanup.
	if job.args and job.args.plan_surface ~= nil
		and job.args.plan_surface == job.args.stamp_surface then return end
	-- A waiting job has not touched the surface owned by another job.
	if job.waiting_stamp then return end
	if job.kind == "bundle" then
		local bundle = job.bundle
		if bundle.active then abort(bundle.active) end
		bundle.active, bundle.completed = nil, {}
		return
	end
	-- A malformed or older job may have no stamp surface. Protect cleanup
	-- so cancellation can still remove the queue entry.
	local ok, err = pcall(function()
		local surface = stamp_surface(job)
		if not surface then return end
		if job.kind == "classic" then
			local bs = job.bs
			-- A new job can be cancelled between generating chunks and its first stamp.
			if bs and bs.area and (bs.cleared or not bs.mine_step and bs.stage ~= "gen" and bs.stage ~= "stamp") then
				pipeline.clear_area(surface, bs.area)
			end
		else
			compact.job_abort(job.engine, surface)
		end
	end)
	if not ok then log("AETHER-ARCHITECT-JOBS bug [job " .. job.id .. "] abort: " .. tostring(err)) end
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
	-- Snapshot the live registry before owner callbacks can enqueue new work.
	local ids = {}
	for id in pairs(r.jobs) do ids[#ids + 1] = id end
	table.sort(ids)
	for _, id in ipairs(ids) do jobs.cancel(id, why) end
end

-- the job's pipeline args with live objects, or nil and why not
local function live_args(job)
	local a = job.args
	-- Older saves can contain jobs with missing surface indices.
	local ps = a.plan_surface ~= nil and game.get_surface(a.plan_surface) or nil
	local ss = stamp_surface(job)
	local force = type(a.force) == "string" and game.forces[a.force] or nil
	if not (ps and ps.valid) or (job.plan_ref and not job.plan_ref.valid) then return nil, "the plan surface is gone" end
	if not (ss and ss.valid) then return nil, "the stamp surface is gone" end
	local same = pipeline.surface_error{plan_surface = ps, stamp_surface = ss}
	if same then return nil, same end
	if not (force and force.valid) or (job.force_ref and job.force_ref ~= force) then
		return nil, "the force is gone"
	end
	return { plan_surface = ps, stamp_surface = ss, force = force,
		result = a.result, targets = a.targets, prefs = a.prefs,
		origin = a.origin, keep = a.keep, trace = a.trace, mode = a.mode,
		profile = job.profile, russian = a.russian }
end
jobs.live_args = live_args

local function complete(job, what, ...)
	remove(job)
	call_owner(job, what, ...)
end

local function blueprint_stack(job, args, final)
	if final and (job.owner == "gui" or job.blueprint_out) and not job.inventory then
		job.inventory = game.create_inventory(1)
		assert(job.inventory[1].set_stack("blueprint"), "cannot create blueprint stack")
	end
	if job.inventory then args.blueprint = job.inventory[1] end
	return args.blueprint
end

local function log_build_error(job, phase, err)
	local message = tostring(err)
	-- These guards deliberately refuse a build; other exceptions remain bugs.
	local refused = message:match("^bad%-args: ")
		or message:match("^material%-route%-unverified: ")
		or message:match("^material%-cold%-start: ")
		or message:match("^unsupported%-[a-z%-]+: ")
		or message == heat.NO_PIPE
	log("AETHER-ARCHITECT-JOBS " .. (refused and "refused" or "bug")
		.. " [job " .. job.id .. "] " .. phase .. message)
	return message
end

local function log_slice(prof, profile, slices, phase)
	prof.stop()
	local message = { "", string.format("AETHER-ARCHITECT-TIMING %s#s%02d-%s ", profile, slices, phase), prof }
	log(message)
end

-- A classic plan: pipeline.build_begin once, then one staged build
-- step per slice (gen, stamp, route budget, emit, pipe budget, prune
-- budget). The build's inserters are created disabled while the plan
-- stands on the lab, exactly like the compact engine's staged builds.
local function run_classic_slice(job, args, on_end)
	if not job.bs then
		local ok, bs = pcall(pipeline.build_begin, args, nil)
		if not ok then
			local message = log_build_error(job, "classic init: ", bs)
			abort(job)
			on_end(job, "failed", message, args)
			return true
		end
		job.bs = bs
	end
	local bs = job.bs
	local bp = blueprint_stack(job, args, bs.stage == "finish")
	args.fast = true
	args.deact = job.deact
	local phase = bs.stage
	local prof = job.profile and helpers.create_profiler() or nil
	local ok, built = pcall(pipeline.build_step, args, bs, jobs.CLASSIC_BUDGET)
	job.slices = (job.slices or 0) + 1
	if prof then log_slice(prof, job.profile, job.slices, phase) end
	local ended = true
	if not ok then
		local message = log_build_error(job, "classic build: ", built)
		abort(job)
		on_end(job, "failed", message, args)
	elseif built then
		-- Resume inserters before handing a kept build to its caller.
		for _, e in ipairs(job.deact or {}) do
			if e.valid then e.disabled_by_script = false end
		end
		built.classic_job = { slices = job.slices, machines = job.machines }
		on_end(job, "finished", built, bp, args)
	else
		ended = false
		if on_end == complete then call_owner(job, "progress") end
	end
	if ended then release_inventory(job) end
	return ended
end

-- One slice of one job. Returns true when the job ended (finished,
-- failed or abandoned) and is no longer in storage.
local function run_slice(job, on_end)
	on_end = on_end or complete
	local args, gone = live_args(job)
	if not args then
		abort(job)
		on_end(job, "failed", gone, nil)
		return true
	end
	-- the compact engine may re-solve in place; re-check the ceiling before
	-- every slice so that a grown plan cannot pass the launch check and then
	-- be built anyway
	local too_big = pipeline.plan_error(args.result)
	if too_big then
		log("AETHER-ARCHITECT-JOBS job " .. tostring(job.id) .. ": " .. too_big)
		abort(job)
		on_end(job, "failed", too_big, args)
		return true
	end
	if job.kind == "classic" then
		return run_classic_slice(job, args, on_end)
	end
	local e = job.engine
	local bp = blueprint_stack(job, args, compact.job_final(e))
	local phase = compact.job_label(e)
	local prof = job.profile and helpers.create_profiler() or nil
	local ok, built = pcall(compact.job_step, e, args, pipeline)
	if prof then log_slice(prof, job.profile, e.slices, phase) end
	local ended = true
	if not ok then
		-- an error the engine did not contain (it contains every error of
		-- an evaluation; this is the final classic build, or a bug)
		local message = log_build_error(job, "", built)
		abort(job)
		on_end(job, "failed", message, args)
	elseif built then
		on_end(job, "finished", built, bp, args)
	else
		ended = false
		if on_end == complete then call_owner(job, "progress") end
	end
	if ended then release_inventory(job) end
	return ended
end

-- Convert the member's temporary stack into save-safe data before its
-- inventory is destroyed. No partial result is sent to the owner.
local function capture_member(member, built, bp)
	if member.kind == "mine" then
		local field = built.field
		assert(built.mine and field and field.failed == 0
			and field.drills == member.result.steps[1].count, "incomplete bundle mine")
	else
		assert(not built.mine and built.plan, "missing bundle factory")
	end
	assert(bp and bp.valid_for_read and bp.is_blueprint_setup(), "empty bundle member")
	local count = bp.get_blueprint_entity_count()
	assert(count > 0, "empty bundle member")
	if not bp.label or bp.label == "" then bp.label = member.id end
	local info = {
		id = member.id, kind = member.kind, order = member.order, entity_count = count,
		w = built.w, h = built.h, mode = built.mode, targets = copy(member.targets),
		requested = copy(member.result.requested),
	}
	if member.kind == "factory" then
		info.partial = book_presentation.factory_partial(built) or nil
		info.presentation = copy(built.presentation)
		if built.compact and built.compact.winner then info.compact = { winner = built.compact.winner } end
	end
	return { blueprint = bp.export_stack(), info = info }
end

local function finish_bundle(job, args)
	local inv = game.create_inventory(2)
	local ok, manifest, serialized = pcall(function()
		local book, part = inv[1], inv[2]
		assert(book.set_stack("blueprint-book"), "cannot create bundle book stack")
		local contents = assert(book.get_inventory(defines.inventory.item_main), "cannot open bundle book")
		local b = job.bundle
		local info = { segments = b.segments, members = {}, transfers = b.transfers }
		for i, entry in ipairs(b.completed) do
			assert(part.import_stack(entry.blueprint) == 0 and part.is_blueprint_setup(),
				"cannot import bundle member")
			assert(contents.insert(part) == 1, "cannot insert bundle member")
			local inserted = contents[i]
			assert(inserted.export_stack() == entry.blueprint, "bundle member changed on insertion")
			-- Decorate once after verifying the stored member survived insertion.
			-- Both GUI and remote receive the same complete, formatted book.
			book_presentation.member(inserted, entry.info, b.segments, args.russian)
			info.members[i] = entry.info
		end
		assert(#info.members == #b.members, "incomplete bundle book")
		book_presentation.book(book, info, args.russian)
		return info, assert(book.export_stack(), "cannot export bundle book")
	end)
	if ok then
		complete(job, "bundle_finished", manifest, inv[1], args, serialized)
	else
		complete(job, "failed", tostring(manifest), args)
	end
	inv.destroy()
end

local function run_bundle(job)
	local args, gone = live_args(job)
	if not args then
		abort(job)
		complete(job, "failed", gone, nil)
		return
	end
	local b = job.bundle
	local member = b.members[job.member_index]
	job.slices = job.slices + 1
	if not member then
		finish_bundle(job, args)
		return
	end
	args.result, args.targets = member.result, member.targets
	local built, err
	if not b.active then
		b.active, err = leaf_job({
			owner = job.owner, player_index = job.player_index, blueprint_out = true,
			profile = job.profile and (job.profile .. "-m" .. member.order),
		}, args, job.id)
	end
	if b.active then
		run_slice(b.active, function(_, what, result, bp)
			b.active = nil
			if what == "finished" then
				local ok, part = pcall(capture_member, member, result, bp)
				if ok then built = part else err = tostring(part) end
			else
				err = result
			end
		end)
	end
	if err then
		abort(job)
		complete(job, "failed", tostring(err), args)
		return
	end
	if built then
		b.completed[job.member_index] = built
		job.member_index = job.member_index + 1
	end
	call_owner(job, "progress")
end

-- A pre-ownership GUI job may point at somebody else's surface. Resume its
-- current layout on a fresh lab, retaining the ID and any completed book entries.
local function resume_legacy(job)
	local player = game.get_player(job.player_index)
	if not player then return jobs.cancel(job.id, "removed") end
	local surface = jobs.owners.gui.scratch(player)
	job.stamp_ref, job.args.stamp_surface = surface, surface.index
	job.stamp_owned, job.waiting_stamp = nil, nil
	if job.kind == "bundle" then
		job.bundle.active = nil
	elseif job.kind == "classic" then
		job.bs, job.deact = nil, {}
	else
		job.engine = compact.job_new(job.args)
		job.engine.sliced = true
	end
end

function jobs.on_tick(event)
	local r = storage.compact_jobs
	if not (r and r.queue[1]) then return end
	if event.tick < r.next_tick then return end
	local id = table.remove(r.queue, 1)
	local job = r.jobs[id]
	if not job then return end
	r.next_tick = event.tick + 1
	-- back of the queue first: an owner handler may start or cancel jobs
	r.queue[#r.queue + 1] = id
	if job.owner == "gui" and not job.stamp_ref then
		local ok, err = pcall(resume_legacy, job)
		if not ok then complete(job, "failed", tostring(err), nil) end
		return
	end
	if not job.stamp_owned then
		if jobs.stamp_busy(job.args.stamp_surface, id, false) then
			if not job.waiting_stamp then
				job.waiting_stamp = true
				call_owner(job, "progress")
			end
			return
		end
		job.waiting_stamp, job.stamp_owned = nil, true
	end
	local worker = job.kind == "bundle" and run_bundle or run_slice
	local ok, err = pcall(worker, job)
	if not ok then
		-- never leave a job that errors every tick in the queue
		log("AETHER-ARCHITECT-JOBS bug [job " .. tostring(id) .. "] slice: " .. tostring(err))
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
	if not ok then log("AETHER-ARCHITECT-JOBS on_done failed: " .. tostring(err)) end
end

jobs.owners.remote = {
	bundle_finished = function(job, manifest, _book, _args, serialized)
		local out = { bundle = manifest }
		if job.blueprint_out then out.blueprint_book = serialized end
		notify(job, out)
	end,
	finished = function(job, built, bp)
		local out = pipeline.summary(built)
		if job.blueprint_out and bp and bp.valid_for_read and bp.is_blueprint_setup() then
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
