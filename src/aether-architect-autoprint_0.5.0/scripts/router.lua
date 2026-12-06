-- Belt autorouter: A* over the tile grid, one "net" per item flow.
--
-- Model:
--   * A net owns belt cells (the producer's output belt, the user's input
--     belt, and every routed piece). Each cell knows its facing.
--   * A search STATE is (cell, facing) = "a belt piece sits here facing d".
--     Moves place the NEXT piece at cell+d, facing anything but backwards.
--   * Undergrounds are jump moves in the current direction: entrance at the
--     next cell, exit 2..max_span tiles further, anything in between is
--     allowed to be occupied — except another underground on the same axis
--     (tracked in a per-axis reservation map, since same-tier undergrounds on
--     one axis would pair with each other).
--   * A route is found when a piece FACES a sink cell from any side except
--     head-on against its flow (back-feeding the west tail keeps both lanes;
--     side-loading fills one lane — accepted for now). Only sink cells at or
--     west of the sink's first inserter pickup (serve_x) are valid: items
--     flow east, so a delivery past the first pickup would starve it.
--
-- Growing a net toward its second, third... consumer inserts a SPLITTER:
-- every straight-fed non-port belt cell of the net with a free perpendicular
-- neighbour seeds the search as "replace this belt with a splitter, branch
-- out sideways" at a fixed extra cost (straight-fed because splitters cannot
-- be side-loaded). Multi-row producers and extra user input belts MERGE into
-- the net afterwards (belts accept input from back and sides, so merging is
-- just facing a net cell — own-source cells excluded so a row can't trivially
-- U-turn into itself).
--
-- Wrong-item leakage is prevented globally:
--   * a piece may never face a belt cell of another net unless that is its
--     goal (that would side-load our item into it);
--   * the cell each sink belt pushes into when backed up is hard-blocked
--     (a foreign belt there would get side-loaded by the overflow);
--   * net heads, splitter outputs, and each sink's last usable approach
--     cells (west tail entry + northern side-load slot) are soft-reserved
--     for their own item.
--
-- Congestion: routing runs in passes. If a sink can't be routed, everything
-- is thrown away and re-run with the failed sinks routed first (ghosts are
-- only placed for the best pass) — a lightweight rip-up-and-reroute.
--
-- Everything here is synchronous; platform-sized grids solve in milliseconds.
-- The Compact & tidy job runs the same passes resumably, a share of the A*
-- expansions per tick (route_pass with a budget, "resumable A*" below).

local router = {}

local floor, ceil, abs, huge = math.floor, math.ceil, math.abs, math.huge

-- directions: 1=N 2=E 3=S 4=W
local DX = { 0, 1, 0, -1 }
local DY = { -1, 0, 1, 0 }
local OPP = { 3, 4, 1, 2 }
local D2GAME = {
	defines.direction.north, defines.direction.east,
	defines.direction.south, defines.direction.west,
}
local GAME2D = {
	[defines.direction.north] = 1, [defines.direction.east] = 2,
	[defines.direction.south] = 3, [defines.direction.west] = 4,
}
local EAST = 2

local MAX_EXPANSIONS = 500000
local MAX_PASSES = 4
local SPLITTER_COST = 4
local UG_EXTRA_COST = 2

-- Routing cost profiles (autoprint_fork/DESIGN.md 3.6). route() picks
-- COSTS[params.cand.costs] (classic without a compact candidate) and keeps
-- it in g.cfg for every search of the pass. `classic` IS today's router:
-- the constants above, and every knob site runs its original statement
-- when the knob has its classic value. Added costs are non-negative, so
-- the Manhattan heuristic stays admissible.
--   turn         extra cost of a belt step that changes direction
--   ug_cross     underground extra cost when a buried cell is occupied
--   ug_free      ... when nothing is buried (a gratuitous underground)
--   splitter     splitter-branch seed cost
--   passes, expansions   rip-up passes / A* expansions per search
--   overload_weight      pass score += weight * lane_overloads
-- tidy/tidy2 (stage S5) additionally set the heap tie-break (f, h, seq),
-- the memoised heuristic, the aligned-splitter seed cost (B4, only for a
-- candidate with branch = "aligned") and the west-margin track cost.
local COSTS = {
	classic = { name = "classic", turn = 0, ug_cross = UG_EXTRA_COST,
		ug_free = UG_EXTRA_COST, splitter = SPLITTER_COST,
		passes = MAX_PASSES, expansions = MAX_EXPANSIONS, overload_weight = 0 },
	tidy = { name = "tidy", turn = 0.5, ug_cross = 2, ug_free = 3,
		splitter = 6, splitter_aligned = 4, passes = 8,
		expansions = MAX_EXPANSIONS, overload_weight = 100,
		tie = true, memo_h = true, track = 2 },
	tidy2 = { name = "tidy2", turn = 2, ug_cross = 2, ug_free = 6,
		splitter = 12, splitter_aligned = 4, passes = 8,
		expansions = MAX_EXPANSIONS, overload_weight = 100,
		tie = true, memo_h = true, track = 2 },
}
router.COSTS = COSTS

------------------------------------------------------------------------ grid

-- occ[cid] values:
--   true                      hard obstacle (machine, inserter, pole, ...)
--   { front = item }          reserved landing cell, usable only by that item
--   { item=, dir=, kind=, port=, src=, net= }  belt-ish cell; net set once live
--     kind: "belt" | "sink" | "ug" | "splitter"

local function new_grid(area)
	local x0, y0 = floor(area.left_top.x), floor(area.left_top.y)
	return {
		x0 = x0, y0 = y0,
		W = ceil(area.right_bottom.x) - x0,
		H = ceil(area.right_bottom.y) - y0,
		occ = {},
		ugres = { {}, {} }, -- [1] = N/S axis, [2] = E/W axis
	}
end

local function cid(g, x, y)
	return (y - g.y0) * g.W + (x - g.x0) + 1
end

local function inb(g, x, y)
	return x >= g.x0 and y >= g.y0 and x < g.x0 + g.W and y < g.y0 + g.H
end

local function free_for(g, id, item)
	local o = g.occ[id]
	if o == nil then return true end
	if o == true then return false end
	return o.front == item
end

------------------------------------------------------------------------ heap

-- (f) is the classic order. cfg.tie adds the (h, insertion sequence)
-- tie-break (DESIGN.md 3.6): equal-f nodes expand in ascending h first
-- (goal-ward), then in the order they were pushed, so a tidy search
-- resolves its ties deterministically toward the sink instead of by
-- heap geometry. Classic nodes carry no h/seq; the comparison never
-- looks at them without the flag.
local function hless(a, b, tie)
	if a.f ~= b.f then return a.f < b.f end
	if tie then
		if a.h ~= b.h then return a.h < b.h end
		return a.seq < b.seq
	end
	return false
end

local function hpush(h, node, tie)
	local i = #h + 1
	while i > 1 do
		local p = floor(i / 2)
		if not hless(node, h[p], tie) then break end
		h[i] = h[p]
		i = p
	end
	h[i] = node
end

local function hpop(h, tie)
	local n = #h
	local top, last = h[1], h[n]
	h[n] = nil
	if n == 1 then return top end
	local i = 1
	while 2 * i < n do
		local child = 2 * i
		if child + 1 < n and hless(h[child + 1], h[child], tie) then child = child + 1 end
		if not hless(h[child], last, tie) then break end
		h[i] = h[child]
		i = child
	end
	h[i] = last
	return top
end

------------------------------------------------------------ resumable A*

-- A route keeps its grid, current sink/merge and open A* search across ticks.
-- A suspension unwinds only Lua locals. All continuation state is plain data.
local SUSPEND = {}
router.SLICE_WORK = 1500
router.SLICE_EMIT = 120

-- A work unit is roughly one heap pop. Charge bulk Lua work before entering a
-- scan, and charge uncached heuristic distances separately from expansions.
local function checkpoint(g, cost)
	local work = g.work
	if not work then return end
	if work.left <= 0 or (work.left < cost and work.left < work.limit) then
		error(SUSPEND, 0)
	end
	work.left = work.left - cost
end

-------------------------------------------------------------------------- A*

-- seeds: { {x, y, dir, cost, head=?, splitter={px,py,sx,sy}, cell=?} }
-- sinkset: cid -> facing of that sink cell; sink_list for the heuristic.
-- banned_ug: cid set — no underground end may sit there (self-crossing repair).
-- opts (merges): backfeed_only — facing a sink cell only counts entering from
-- straight behind (side-loads fight over one lane); join — cid set of trunk
-- cells eligible for a SPLITTER MERGE: the path ends parallel to the trunk
-- and a splitter replaces the trunk cell, taking both flows from behind and
-- balancing the lanes.
-- Returns pieces (in placement order), seed used — or nil.
local function astar(g, item, seeds, sinkset, sink_list, max_span, banned, opts)
	local work = g.work
	local search = work and work.search
	local banned_ug = (banned and banned.ug) or {}
	local banned_cell = (banned and banned.cell) or {}
	local backfeed_only = opts and opts.backfeed_only
	local join = opts and opts.join
	local W = g.W
	local best = search and search.best or {}
	local rec = search and search.rec or {}
	local open = search and search.open or {}
	-- cost profile (classic: turn 0, ug_cross = ug_free = UG_EXTRA_COST,
	-- MAX_EXPANSIONS)
	local cfg = g.cfg or COSTS.classic
	local turn_cost = cfg.turn
	local ug_cross, ug_free = cfg.ug_cross, cfg.ug_free
	local track_cost = cfg.track or 0
	local max_expansions = cfg.expansions
	local limit_reason = "search-budget"
	-- compact job budget (route's params.exp_cap): what is left of it caps
	-- this search too; spent, every search fails at once
	if g.exp_cap then
		local left = g.exp_cap - (g.exp or 0)
		if left < max_expansions then
			max_expansions, limit_reason = left, "candidate-budget"
		end
	end

	-- splitter-join target beside (x,y,d), if any
	local function join_target(x, y, d)
		if not join then return nil end
		if _AF_DEBUG and _AF_TRACE then
			print("jt?", x, y, d)
		end
		for i2 = 1, 2 do
			local pdir = (i2 == 1) and (d % 4) + 1 or ((d + 2) % 4) + 1
			local nx, ny = x + DX[pdir], y + DY[pdir]
			if inb(g, nx, ny) and join[cid(g, nx, ny)] then
				local rec2 = g.occ[cid(g, nx, ny)]
				if type(rec2) == "table" and rec2.dir == d then
					return { x = nx, y = ny }
				end
			end
		end
		return nil
	end

	local function sink_goal(x, y, d)
		local tx, ty = x + DX[d], y + DY[d]
		if not inb(g, tx, ty) then return false end
		local sd = sinkset[cid(g, tx, ty)]
		if not sd then return false end
		if type(sd) == "table" then return sd[d] == true end
		if backfeed_only then return d == sd end
		return d ~= OPP[sd]
	end

	-- g.memo_h (the compact engine's builds): h memoised per search. The
	-- values are the same, so the search is too; merges into a long net
	-- otherwise rescan every net cell on every push (a short sink list is
	-- cheaper to scan than to look up)
	local hmemo = search and search.memo or ((g.memo_h and #sink_list > 8) and {} or nil)
	local single = #sink_list == 1 and sink_list[1]
	local function h(x, y)
		if single then return abs(x - single.x) + abs(y - single.y) end
		local hk
		if hmemo then
			hk = x * 1048576 + y
			local v = hmemo[hk]
			if v then return v end
		end
		if work then work.left = work.left - #sink_list / 64 end
		local m = huge
		for i = 1, #sink_list do
			local s = sink_list[i]
			local d = abs(x - s.x) + abs(y - s.y)
			if d < m then m = d end
		end
		if hmemo then hmemo[hk] = m end
		return m
	end

	local function sid_of(x, y, d)
		return (cid(g, x, y) - 1) * 4 + d
	end

	-- A new piece at (x,y,d) must not face another belt cell unless that IS
	-- the goal — facing a foreign belt side-loads the wrong item into it.
	local function face_ok(x, y, d)
		local tx, ty = x + DX[d], y + DY[d]
		if not inb(g, tx, ty) then return true end
		local o = g.occ[cid(g, tx, ty)]
		return not (type(o) == "table" and o.item) or sink_goal(x, y, d)
	end
	-- the tie profile's insertion counter (plain data: it rides the
	-- checkpoint, so a resumed search orders its heap exactly as the
	-- uninterrupted one)
	local seq = search and search.seq or 0
	local tie = cfg.tie
	local function push(x, y, d, cost, parent, move, seed)
		local sid = sid_of(x, y, d)
		if best[sid] and best[sid] <= cost then return end
		best[sid] = cost
		if parent then
			-- The sign distinguishes a surface step from an underground span.
			rec[sid] = move == "step" and parent or -(parent * (max_span + 1) + move)
		else
			rec[sid] = {move = "seed", seed = seed}
		end
		-- g.hwork (the compact engine's classic reference): the distances
		-- an unmemoised h computes here, the classic build's routing cost
		-- (observation only: it sizes the job's slices)
		if g.hwork then g.hwork = g.hwork + #sink_list end
		local hv = h(x, y)
		seq = seq + 1
		hpush(open, { sid = sid, x = x, y = y, d = d, gc = cost,
			f = cost + hv, h = hv, seq = seq }, tie)
	end

	local expansions = search and search.expansions or 0
	local function done(...)
		g.exp = (g.exp or 0) + expansions
		if work then work.search = nil end
		return ...
	end
	local function suspend(seed_index)
		work.search = {best = best, rec = rec, open = open,
			expansions = expansions, seq = seq, memo = hmemo, seed_index = seed_index}
		error(SUSPEND, 0)
	end
	if not search or search.seed_index then
		for i = search and search.seed_index or 1, #seeds do
			if work then
				if work.left <= 0 then suspend(i) end
				work.left = work.left - 1
			end
			local seed = seeds[i]
			if sink_goal(seed.x, seed.y, seed.dir)
				or (not seed.splitter and join_target(seed.x, seed.y, seed.dir)) then
				-- producer head (or fresh branch) already at the goal
				local pieces = {}
				if seed.splitter then
					pieces[1] = { kind = "splitter", dir = seed.dir, cell = seed.cell,
						px = seed.splitter.px, py = seed.splitter.py,
						sx = seed.splitter.sx, sy = seed.splitter.sy }
				else
					local jt = join_target(seed.x, seed.y, seed.dir)
					if jt then
						-- adjacent parallel rows: splitter straddles trunk + head
						pieces[1] = { kind = "splitter", dir = seed.dir,
							px = jt.x, py = jt.y, sx = seed.x, sy = seed.y,
							join = true }
					end
				end
				return done(pieces, seed)
			end
			push(seed.x, seed.y, seed.dir, seed.cost, nil, "seed", seed)
		end

		-- A direct seed has already been checked. Every other connection to a
		-- single-tile sink needs room for the belt or underground exit beside it.
		if #sink_list == 1 and not join then
			local tile, open_approach = sink_list[1], false
			for d = 1, 4 do
				local x, y = tile.x - DX[d], tile.y - DY[d]
				if inb(g, x, y) and sink_goal(x, y, d)
					and free_for(g, cid(g, x, y), item)
					and not banned_cell[cid(g, x, y)] then
					open_approach = true
					break
				end
			end
			if not open_approach then return done(nil, nil, "blocked-approach") end
		end
		-- A boxed-in destination can exhaust the entire source-side grid. Walk
		-- backwards from its legal approaches first. Stop as soon as a seed or a
		-- sizeable component is found; the forward search still chooses the path.
		if g.check_reachability and not join and #sink_list == 1 then
			local queue, seen = {}, {}
			local function visit(x, y, d)
				if not inb(g, x, y) then return false end
				local sid = sid_of(x, y, d)
				if best[sid] then return true end -- seeds may occupy a guarded cell
				local id = cid(g, x, y)
				if not seen[sid] and free_for(g, id, item) and not banned_cell[id] and face_ok(x, y, d) then
					seen[sid] = true
					queue[#queue + 1] = {x, y, d}
				end
				return false
			end
			local tile = sink_list[1]
			local reachable = false
			for d = 1, 4 do
				local x, y = tile.x - DX[d], tile.y - DY[d]
				if sink_goal(x, y, d) and visit(x, y, d) then reachable = true end
			end
			local i = 1
			while not reachable and i <= #queue and #queue <= 96 do
				if work then work.left = work.left - 0.5 end
				local state = queue[i]
				i = i + 1
				local x, y, d = state[1], state[2], state[3]
				for pd = 1, 4 do
					if pd ~= OPP[d] and visit(x - DX[pd], y - DY[pd], pd) then reachable = true end
				end
				-- A jump can only arrive straight. Ignoring path self-crossings here
				-- enlarges the reverse component, so rejection is still exact.
				local axis = (d == 1 or d == 3) and 1 or 2
				local reserved = g.ugres[axis]
				local id = cid(g, x, y)
				if not reserved[id] and not banned_ug[id] then
					for span = 1, max_span do
						local ex, ey = x - DX[d] * span, y - DY[d] * span
						if not inb(g, ex, ey) then break end
						local entrance = cid(g, ex, ey)
						if reserved[entrance] then break end
						if span >= 2 and free_for(g, entrance, item)
							and not banned_ug[entrance] and not banned_cell[entrance]
							and visit(ex - DX[d], ey - DY[d], d) then reachable = true end
					end
				end
			end
			if not reachable and i > #queue then return done(nil, nil, "no-path") end
		end
	end
	-- walk parents back to the seed, returning placement-order pieces
	local function build_pieces(goal_sid)
		local pieces, seed = {}, nil
		local cur = goal_sid
		while cur do
			local r = rec[cur]
			if type(r) == "table" and r.move == "seed" then
				seed = r.seed
				if seed.splitter then
					pieces[#pieces + 1] = { kind = "splitter", dir = seed.dir,
						cell = seed.cell,
						px = seed.splitter.px, py = seed.splitter.py,
						sx = seed.splitter.sx, sy = seed.splitter.sy }
				end
				break
			end
			local c = floor((cur - 1) / 4) + 1
			local cd = (cur - 1) % 4 + 1
			local px_ = g.x0 + (c - 1) % W
			local py_ = g.y0 + floor((c - 1) / W)
			local parent, move
			if type(r) == "table" then -- saved search from a previous build
				parent, move = r.parent, r.move
			elseif r < 0 then
				parent, move = floor(-r / (max_span + 1)), -r % (max_span + 1)
			else
				parent, move = r, "step"
			end
			if move == "step" then
				pieces[#pieces + 1] = { kind = "belt", x = px_, y = py_, dir = cd }
			else -- number: underground span
				pieces[#pieces + 1] = { kind = "ug_out", x = px_, y = py_, dir = cd }
				pieces[#pieces + 1] = { kind = "ug_in", dir = cd,
					x = px_ - DX[cd] * move, y = py_ - DY[cd] * move }
			end
			cur = parent
		end
		local out = {}
		for i = #pieces, 1, -1 do out[#out + 1] = pieces[i] end
		if work then work.left = work.left - #out end
		return out, seed
	end
	local stride = {-W, 1, W, -1}
	local xmax, ymax = g.x0 + W - 1, g.y0 + g.H - 1
	while #open > 0 do
		if work then
			if work.left <= 0 then suspend() end
			work.left = work.left - 1
		end
		expansions = expansions + 1
		if expansions > max_expansions then
			if _AF_DEBUG then print("EXPANSIONS EXHAUSTED") end
			return done(nil, nil, limit_reason)
		end
		local node = hpop(open, tie)
		local sid = node.sid
		if node.gc <= (best[sid] or huge) then
			local x, y, d = node.x, node.y, node.d


			if sink_goal(x, y, d) then
				return done(build_pieces(sid))
			end

			local fx, fy = x + DX[d], y + DY[d]
			local offset = stride[d]
			local front = floor((sid - 1) / 4) + 1 + offset
			if inb(g, fx, fy) and free_for(g, front, item) and not banned_cell[front] then
				-- belt step (straight or turn)
				for nd = 1, 4 do
					if nd ~= OPP[d] and face_ok(fx, fy, nd) then
						if join and nd == d then
							local jt = join_target(fx, fy, nd)
							if _AF_DEBUG and jt then
								print(string.format("JOIN HIT at (%d,%d) d=%d trunk=(%d,%d)",
									fx, fy, nd, jt.x, jt.y))
							end
							if jt then
								local out, seed = build_pieces(sid)
								out[#out + 1] = { kind = "splitter", dir = d,
									px = jt.x, py = jt.y, sx = fx, sy = fy,
									join = true }
								return done(out, seed)
							end
						end
						local extra = 0
						if nd ~= d then
							extra = turn_cost
							-- off-track vertical steps in the west
							-- margin (DESIGN 3.6 `track`, 4.5 Tracks):
							-- lane changes belong in the channel, not
							-- scattered down the margin; a flow riding
							-- ITS OWN assigned track column (G.tracks,
							-- stamped into the plan) pays nothing -
							-- that column is its free lane
							if track_cost > 0 and (nd == 1 or nd == 3)
								and g.west_x and fx < g.west_x then
								local own = g.track_cols and g.track_cols[item]
								if not own or fx ~= own then
									extra = extra + track_cost
								end
							end
						end
						push(fx, fy, nd, node.gc + 1 + extra, sid, "step")
					end
				end
				-- underground jump, straight only: entrance at (fx,fy)
				local axis = (d == 1 or d == 3) and 1 or 2
				local reserved = g.ugres[axis]
				if not reserved[front] and not banned_ug[front] then
					local crossing = false
					local room = (d == 1 and fy - g.y0) or (d == 2 and xmax - fx)
						or (d == 3 and ymax - fy) or (fx - g.x0)
					for span = 2, math.min(max_span, room) do
						local exit = front + offset * span
						local middle = exit - offset
						if reserved[middle] then break end
						if ug_free ~= ug_cross and not crossing then
							local o = g.occ[middle]
							crossing = o == true or (type(o) == "table" and o.item ~= nil)
						end
						local ex, ey = fx + DX[d] * span, fy + DY[d] * span
						if not reserved[exit] and not banned_ug[exit] and not banned_cell[exit]
							and free_for(g, exit, item) and face_ok(ex, ey, d) then
							if ug_free == ug_cross then
								push(ex, ey, d, node.gc + span + ug_cross, sid, span)
							else
								push(ex, ey, d, node.gc + span
									+ (crossing and ug_cross or ug_free), sid, span)
							end
						end
					end
				end
			end
		end
	end
	return done(nil, nil, "no-path")
end

---------------------------------------------------------------------- commit

-- real=true places actual entities (blueprint-surface mode); else ghosts.
local function build(surface, force, name, x, y, direction, belt_type, real)
	local args
	if real then
		args = {
			name = name,
			position = { x + 0.5, y + 0.5 }, direction = direction,
			force = force, type = belt_type,
		}
	else
		args = {
			name = "entity-ghost", inner_name = name,
			position = { x + 0.5, y + 0.5 }, direction = direction,
			force = force, type = belt_type, raise_built = true,
		}
	end
	local ok, ent = pcall(surface.create_entity, args)
	return (ok and ent) or nil
end

-- remove the belt (ghost or real) a splitter replaces
local function destroy_belt(surface, x, y)
	for _, e in pairs(surface.find_entities_filtered{
		position = { x + 0.5, y + 0.5 },
	}) do
		if e.type == "transport-belt"
			or (e.name == "entity-ghost" and e.ghost_type == "transport-belt") then
			e.destroy()
		end
	end
end

local function add_cell(g, net, x, y, dir, kind, port, src)
	local record = { item = net.item, net = net.item, dir = dir,
		kind = kind, port = port, src = src,
		trunk = net.active_trunk or 1 }
	g.occ[cid(g, x, y)] = record
	net.cells[#net.cells + 1] = { x = x, y = y, dir = dir, kind = kind,
		port = port, src = src, record = record }
end

-- Ghosts are NOT placed during routing — commit records ops into ctx.ops and
-- updates the grid, so a failed routing pass can be thrown away and re-run in
-- a different order (mini rip-up-and-reroute). The winning pass's ops are
-- emitted at the very end.
local function commit(g, net, pieces, ctx)
	local bs = ctx.belt_set
	local ops = ctx.ops
	local last_ug_in
	for _, p in ipairs(pieces) do
		if p.kind == "belt" then
			if _AF_DEBUG then
				local o = g.occ[cid(g, p.x, p.y)]
				if o ~= nil then
					print(string.format(
						"COMMIT OVER %s at (%d,%d) occ=%s item=%s front=%s",
						net.item, p.x, p.y,
						type(o) == "table" and (o.kind or "?") or tostring(o),
						type(o) == "table" and tostring(o.item) or "-",
						type(o) == "table" and tostring(o.front) or "-"))
				end
			end
			ops[#ops + 1] = { name = bs.belt, x = p.x, y = p.y, dir = D2GAME[p.dir] }
			add_cell(g, net, p.x, p.y, p.dir, "belt")
		elseif p.kind == "ug_in" then
			ops[#ops + 1] = { name = bs.underground, x = p.x, y = p.y,
				dir = D2GAME[p.dir], belt_type = "input" }
			add_cell(g, net, p.x, p.y, p.dir, "ug", true)
			last_ug_in = p
		elseif p.kind == "ug_out" then
			ops[#ops + 1] = { name = bs.underground, x = p.x, y = p.y,
				dir = D2GAME[p.dir], belt_type = "output" }
			add_cell(g, net, p.x, p.y, p.dir, "ug", true)
			if last_ug_in then
				local axis = (p.dir == 1 or p.dir == 3) and 1 or 2
				local steps = abs(p.x - last_ug_in.x) + abs(p.y - last_ug_in.y)
				for i = 0, steps do
					local rx = last_ug_in.x + DX[p.dir] * i
					local ry = last_ug_in.y + DY[p.dir] * i
					g.ugres[axis][cid(g, rx, ry)] = true
				end
				last_ug_in = nil
			end
		elseif p.kind == "splitter" then
			ops[#ops + 1] = { remove_belt = true, x = p.px, y = p.py }
			ops[#ops + 1] = { remove_belt = true, x = p.sx, y = p.sy }
			ops[#ops + 1] = { name = bs.splitter,
				x = (p.px + p.sx) / 2, y = (p.py + p.sy) / 2, dir = D2GAME[p.dir] }
			if p.cell then
				p.cell.kind = "splitter"
				if p.cell.record then p.cell.record.kind = "splitter" end
			end
			local trunk = g.occ[cid(g, p.px, p.py)]
			if type(trunk) == "table" then
				trunk.kind = "splitter"
				trunk.port = true
			end

			local record = { item = net.item, net = net.item, dir = p.dir,
				kind = "splitter", port = true }
			g.occ[cid(g, p.sx, p.sy)] = record
			-- the branch output cell now receives this net's items; keep it
			-- for this net so nothing foreign is ever built in front of it
			local ox, oy = p.sx + DX[p.dir], p.sy + DY[p.dir]
			if inb(g, ox, oy) and g.occ[cid(g, ox, oy)] == nil then
				g.occ[cid(g, ox, oy)] = { front = net.item }
			end
		end
	end
end

---------------------------------------------------------------------- seeds

local function build_seeds(g, net, banned_seed, sinkset, relaxed)
	banned_seed = banned_seed or {}
	local trunk = net.active_trunk or 1
	local seeds = {}
	local cfg = g.cfg or COSTS.classic
	-- splitter-branch seed cost (classic: SPLITTER_COST)
	local split_cost = cfg.splitter
	-- B4 (DESIGN.md 3.6/4.3): an ALIGNED seed costs cfg.splitter_aligned.
	-- The splitter a seed places occupies the seed cell; it is aligned
	-- when it continues a comb - a net splitter of the same direction
	-- sharing its flow axis (x for N/S-facing, y for E/W-facing, the T
	-- term's splA geometry) - or when the seed cell lies on this flow's
	-- own track: a net cell flowing in the same direction along the
	-- seed's column (N/S) or row (E/W). Soft preference, no extra pass.
	local aligned_cost = cfg.splitter_aligned
		-- B4 belongs to branch="aligned" candidates (DESIGN.md 4.3): the
		-- tidy seeds of plain ladder/seed candidates pay classic splitter
		if g.cand_branch ~= "aligned" then aligned_cost = nil end
	local spl_axis, trk_axis
	if aligned_cost then
		spl_axis, trk_axis = {}, {}
		for _, c2 in ipairs(net.cells) do
			local rc = c2.record or c2
			local ax = (rc.dir == 1 or rc.dir == 3) and c2.x or c2.y
			local k = rc.dir .. ":" .. ax
			if rc.kind == "splitter" then spl_axis[k] = true
			elseif rc.kind == "belt" then trk_axis[k] = true end
		end
	end
	local function seed_cost(sx, sy, d)
		if not aligned_cost then return split_cost end
		local k = d .. ":" .. ((d == 1 or d == 3) and sx or sy)
		if spl_axis[k] then return aligned_cost end
		if trk_axis[k] then return aligned_cost end
		return split_cost
	end
	for _, hd in ipairs(net.heads) do
		local fx, fy = hd.x + DX[hd.dir], hd.y + DY[hd.dir]
		-- a head whose front cell IS a sink is already at the goal —
		-- astar handles zero-piece paths (sweep find: drain stubs
		-- stamped directly beside the exit column seeded nothing,
		-- because the exit belt fails the free_for test)
		if (hd.trunk or 1) == trunk
			and inb(g, fx, fy)
			and (free_for(g, cid(g, fx, fy), net.item)
				or (sinkset and sinkset[cid(g, fx, fy)] ~= nil)) then
			seeds[#seeds + 1] = { x = hd.x, y = hd.y, dir = hd.dir, cost = 0, head = hd }
		end
	end
	for _, c in ipairs(net.cells) do
		-- A splitter can only replace a belt that is fed straight from behind
		-- (splitters can't be side-loaded), so require an upstream net cell
		-- flowing in the same direction.
		local straight_fed = false
		local rc0 = c.record or c
		local c_port = rc0.port or c.port
		if c.kind == "belt" and not c_port and (rc0.trunk or 1) == trunk then
			local ux, uy = c.x - DX[c.dir], c.y - DY[c.dir]
			if inb(g, ux, uy) then
				local uo = g.occ[cid(g, ux, uy)]
				straight_fed = type(uo) == "table" and uo.net == net.item
					and uo.dir == c.dir and uo.kind ~= "sink"
			end
		end
		if straight_fed and not (net.lane_trunks
			and net.lane_trunks[trunk] and not relaxed) then
			-- a lane-bearing trunk (a mirrored row pair fills both
			-- transport lines) must not be tapped mid-belt: a side
			-- branch drains ONE line and the other lane's items pile
			-- back to the drop inserter (live gate: green-45 sandbox
			-- copper-cable full_output 93/1674, crafts x0.943). Its
			-- consumers reach it past the head, head-on/join splitters
			-- take both flows from behind; if none fits the sink fails
			-- and the repair ladder widens or drops pairs (DESIGN 4.4)
			for _, s in pairs({ (c.dir % 4) + 1, ((c.dir + 2) % 4) + 1 }) do -- both perps
				local sx, sy = c.x + DX[s], c.y + DY[s]
				if inb(g, sx, sy) and free_for(g, cid(g, sx, sy), net.item)
					and not banned_seed[cid(g, sx, sy)] then
					seeds[#seeds + 1] = { x = sx, y = sy, dir = c.dir,
						cost = seed_cost(sx, sy, c.dir), cell = c,
						splitter = { px = c.x, py = c.y, sx = sx, sy = sy } }
				end
			end
		end
	end
	return seeds
end

local function crossing(g, pieces)
	local used = {}
	for _, p in ipairs(pieces) do
		local id = p.kind == "splitter" and cid(g, p.sx, p.sy) or cid(g, p.x, p.y)
		if used[id] then return {id = id, kind = p.kind, prev = used[id]} end
		used[id] = p.kind
	end
end

local function ban_crossing(banned, offender, banned_seed)
	local kind, prev = offender.kind, offender.prev
	if kind == "ug_in" or kind == "ug_out" or prev == "ug_in" or prev == "ug_out" then
		banned.ug[offender.id] = true
	elseif banned_seed and (kind == "splitter" or prev == "splitter") then
		banned_seed[offender.id] = true
	else
		banned.cell[offender.id] = true
	end
end

-- Run astar, rejecting self-crossing paths (a route may loop back and drop an
-- underground end or run a belt through its own splitter cell — the search
-- can't see its own partial path). Each illegal crossing gets banned and the
-- search re-runs; legal alternatives survive the bans.
-- Only feeds that need more than one lane require straight entry.
local function route_once(g, item, net, sinkset, sink_list, max_span,
	opts, relaxed)
	local st = g.once or {banned = {ug = {}, cell = {}}, banned_seed = {}, trial = 1}
	g.once = st
	local function done(...)
		g.once = nil
		return ...
	end
	for trial = st.trial, 6 do
		st.trial = trial
		if not st.seeds then
			checkpoint(g, (#net.cells + #net.heads) / 8 + #sink_list / 16 + 8)
			st.seeds = build_seeds(g, net, st.banned_seed, sinkset, relaxed)
		end
		if #st.seeds == 0 then
			if _AF_DEBUG then print("SINK FAIL no seeds", item) end
			return done(nil, nil, "no-seed")
		end
		local pieces, seed, reason = astar(g, item, st.seeds, sinkset, sink_list,
			max_span, st.banned, opts)
		if not pieces then return done(nil, nil, reason) end
		local offender = crossing(g, pieces)
		if not offender then return done(pieces, seed) end
		ban_crossing(st.banned, offender, st.banned_seed)
		st.seeds = nil
	end
	return done(nil, nil, "self-crossing")
end

-- A consumed head means that source row's flow continues somewhere — its
-- cells become LIVE, i.e. valid targets for other rows to merge into.
local function remove_head(g, net, head)
	for i, hd in ipairs(net.heads) do
		if hd == head then
			table.remove(net.heads, i)
			break
		end
	end
	if head.src then net.live[head.src] = true end
	local fx, fy = head.x + DX[head.dir], head.y + DY[head.dir]
	if inb(g, fx, fy) then
		local o = g.occ[cid(g, fx, fy)]
		if type(o) == "table" and o.front == net.item then
			g.occ[cid(g, fx, fy)] = nil
		end
	end
end

---------------------------------------------------------------------- driver

-- params: { surface, force, area, plan, inputs, belt_set,
--           cand }   -- compact candidate (DESIGN.md 3.2), nil = classic
-- returns { total, routed, unrouted = {item...}, merged, unmerged, passes,
--   lane_overloads,
--   -- observation only (both modes; DESIGN.md 3.6):
--   build_failed,      -- create_entity failures while emitting the ops
--   failed_sinks,      -- { { index, item, order, slot, blk } } unrouted
--   unmerged_items,    -- sorted item keys with stuck producer rows
--   lane_loads,        -- { { item, trunk, L, R } } converged trunk lanes
--   expansions,        -- A* expansions, every pass
--   costs }            -- the cost profile's name
--
-- router.route runs route_begin, route_pass until rs.done, route_finish.
-- The compact job runs the same steps in slices (scripts/pipeline.lua's
-- staged build): route_pass(params, rs, budget) with a budget of A*
-- expansions returns false when the budget ran out mid-pass (rs holds the
-- pass's progress, see "resumable A*") and true when the pass ended; the
-- next call goes on. rs is plain data. params.fast (the compact engine's
-- builds): h memoised per search, the same routes.
function router.route(params)
	local rs = router.route_begin(params)
	repeat router.route_pass(params, rs) until rs.done
	return router.route_finish(params, rs)
end

local function scan_world(params, g)
	local surface = params.surface
	-- obstacles: everything already in the world, then everything planned.
	-- Belt-ish obstacles are remembered separately: to the router they
	-- are equally solid, but a stub may NOT dead-end against one — a
	-- belt "wall" side-loads whatever pushes into it (the target-output
	-- stub once poured iron ore onto the seeder's jelly input belt)
	local beltish = { ["transport-belt"] = true,
		["underground-belt"] = true, ["splitter"] = true,
		["lane-splitter"] = true, ["loader"] = true,
		["loader-1x1"] = true, ["linked-belt"] = true }
	local world = {occ = {}, belt_under = {}}
	for _, e in pairs(surface.find_entities_filtered{ area = params.area }) do
		if e.type ~= "character" then
			local et = e.type == "entity-ghost" and e.ghost_type or e.type
			local bb = e.bounding_box
			for x = floor(bb.left_top.x), ceil(bb.right_bottom.x) - 1 do
				for y = floor(bb.left_top.y), ceil(bb.right_bottom.y) - 1 do
					if inb(g, x, y) then
						world.occ[cid(g, x, y)] = true
						if beltish[et] then
							world.belt_under[cid(g, x, y)] = true
						end
					end
				end
			end
		end
	end
	for _, c in ipairs(params.plan.blocked) do
		if inb(g, c.x, c.y) then world.occ[cid(g, c.x, c.y)] = true end
	end
	return world
end

-- Only the route's physical inputs matter. In particular, changing the
-- inserter class can leave every obstacle, source and sink identical.
local function same_inputs(a, b)
	if a == b then return true end
	if type(a) ~= "table" or type(b) ~= "table" then return false end
	for k, v in pairs(a) do
		if not same_inputs(v, b[k]) then return false end
	end
	for k in pairs(b) do if a[k] == nil then return false end end
	return true
end

function router.route_begin(params)
	local order = {}
	for i = 1, #params.plan.sinks do order[i] = i end
	local rs = { order = order, pass = 0, total_expansions = 0, done = false }
	if not params.fast then return rs end
	rs.world = scan_world(params, new_grid(params.area))
	if params.cache and params.cand then
		local c, plan = params.cand, params.plan
		for _, sk in ipairs(plan.sinks) do sk.rdir = GAME2D[sk.dir or defines.direction.east] or EAST end
		rs.inputs = {area = params.area, costs = c.costs, branch = c.branch, u = c.u,
			west = plan.west_x or (floor(params.area.left_top.x) + (c.west or 0)), loader = params.loader, tracks = plan.track_cols, bin_cap = plan.bin_cap,
			belts = params.belt_set, targets = params.targets, inputs = params.inputs,
			sinks = plan.sinks, flows = plan.flows, world = rs.world}
		for _, saved in ipairs(params.cache) do
			-- Without budget exhaustion the same passes fit any larger cap.
			if (params.exp_cap == saved.cap or (not saved.exhausted and
					(not params.exp_cap or params.exp_cap > saved.exp)))
				and same_inputs(rs.inputs, saved.inputs) then
				local result = {}
				for k, v in pairs(saved.best.result) do result[k] = v end
				rs.reused_passes = saved.pass
				rs.done, rs.best, rs.pass, rs.total_expansions = true,
					{ops = saved.best.ops, result = result}, saved.pass, saved.exp
				rs.inputs = nil
				break
			end
		end
	end
	return rs
end

-- one routing pass (rs.pass + 1); true when it ended, false when the
-- budget ran out first (resumable: call again)
function router.route_pass(params, rs, budget)
	if rs.done then return true end
	local plan = params.plan
	local max_span = params.belt_set.max_span
	-- cost profile, and the candidate's lane slack u (DESIGN.md 4.1): merge
	-- lane budgets at half*u where classic uses half*1.02. Trunk bins use
	-- the cap the layout planned its rows with, plan.bin_cap (compact
	-- stamps record layout.bin_cap: belt*u/1.02 with lane slack, since bins
	-- compare against cap*1.02), so rows and bins can never disagree
	-- (invariant 5). Classic plans carry no bin_cap: the belt, as always.
	local cand = params.cand
	local cfg = COSTS[(cand and cand.costs) or "classic"] or COSTS.classic
	local lane_u = cand and cand.u
	local bin_cap = plan.bin_cap
	local lane_tol = lane_u or 1.02
	local total_expansions = rs.total_expansions
	-- compact job budget (DESIGN.md 3.7, deterministic): A* expansions this
	-- route() may spend over all its passes. nil (classic): unlimited. Once
	-- spent every further search fails at once, so a runaway candidate
	-- fails fast (unrouted) and is never shipped
	local exp_cap = cand and params.exp_cap

	-- Build a fresh grid with all static markings: obstacles, source belts,
	-- sink guards and reservations. Called once per routing pass.
	local function prepare()
		local g = new_grid(params.area)
		g.cfg = cfg
		g.check_reachability = cand ~= nil
		g.cand_branch = cand and cand.branch
		if cfg.memo_h then g.memo_h = true end
		-- the west margin's first column (the track knob, DESIGN.md 3.6):
		-- vertical steps left of it are charged cfg.track
		if cfg.track and cfg.track > 0 and cand then
			g.west_x = (params.plan and params.plan.west_x)
				or g.x0 + (cand.west or 0)
			-- S7c: the flow's own track column (stamp's world mapping
			-- of G.tracks); vertical steps there are free (DESIGN 4.5)
			g.track_cols = params.plan and params.plan.track_cols or nil
		end
		if exp_cap then g.exp_cap = exp_cap - total_expansions end

		local world = rs.world or scan_world(params, g)
		if rs.world then
			for id in pairs(world.occ) do g.occ[id] = true end
		else
			g.occ = world.occ
		end
		g.belt_under = world.belt_under

		-- sources: planned output belts, plus the user's input belts. Marked
		-- as guarded belt cells now, attached to a live net on first demand.
		local sources_by_item = {}
		-- source.rate flows in from the plan (or belt capacity for user belts)
		local function add_source(item, source)
			local list = sources_by_item[item]
			if not list then
				list = {}
				sources_by_item[item] = list
			end
			source.src = #list + 1
			list[#list + 1] = source
			source.records = {}
			for _, c in ipairs(source.cells) do
				local record = { item = item, dir = source.dir or EAST,
					kind = "belt", port = c.port, src = source.src }
				if inb(g, c.x, c.y) then g.occ[cid(g, c.x, c.y)] = record end
				source.records[#source.records + 1] =
					{ x = c.x, y = c.y, dir = source.dir or EAST, kind = "belt",
						port = c.port, src = source.src, record = record }
			end
			-- reserve the head's landing cell so no other net squats it
			local hd = source.head
			local dir = source.dir or EAST
			local fx, fy = hd.x + DX[dir], hd.y + DY[dir]
			if inb(g, fx, fy) and g.occ[cid(g, fx, fy)] == nil then
				g.occ[cid(g, fx, fy)] = { front = item }
			end
		end

		local flow_items = {}
		for item in pairs(plan.flows) do flow_items[#flow_items + 1] = item end
		table.sort(flow_items)
		-- a plan source may carry dir (a game direction, like sink.dir;
		-- default east) and lanes = { L, R } (its per-lane rates; default:
		-- the whole rate on R, where inserter drops land on east belts)
		for _, item in ipairs(flow_items) do
			for _, s in ipairs(plan.flows[item].sources) do
				add_source(item, { cells = s.cells, head = s.head,
					dir = (s.dir and GAME2D[s.dir]) or EAST,
					is_row = true, rate = s.rate, lanes = s.lanes,
					extfed = s.extfed, cap_rate = s.cap_rate,
					lane_seg = s.lane_seg })
			end
		end
		for _, inp in ipairs(params.inputs or {}) do
			local dir = GAME2D[inp.direction or defines.direction.east]
			if inp.kind == "item" and inp.resource and dir and inp.position then
				local tx, ty = floor(inp.position.x), floor(inp.position.y)
				add_source("item/" .. inp.resource, {
					cells = { { x = tx, y = ty, port = true } }, -- real belt: never replaced
					head = { x = tx, y = ty },
					dir = dir,
					rate = params.belt_set.items_per_sec,
				})
			end
		end

		-- sinks: guard cells so no foreign route side-loads them. Sinks flow
		-- east (input belts) or south (side spurs); sink.dir says which.
		for _, sink in ipairs(plan.sinks) do
			local sdir = GAME2D[sink.dir or defines.direction.east] or EAST
			sink.rdir = sdir
			for _, c in ipairs(sink.cells) do
				if inb(g, c.x, c.y) then
					g.occ[cid(g, c.x, c.y)] = { item = sink.item, dir = sdir, kind = "sink" }
				end
			end
		end
		for _, sink in ipairs(plan.sinks) do
			local sdir = sink.rdir
			local first, last = sink.cells[1], sink.cells[#sink.cells]
			-- Head overflow guard: a backed-up input belt pushes items into
			-- the cell it faces; a foreign route there would get side-loaded
			-- with this sink's item. Nothing may ever be built on that cell.
			if last then
				local gx, gy = last.x + DX[sdir], last.y + DY[sdir]
				if inb(g, gx, gy) and g.occ[cid(g, gx, gy)] == nil then
					g.occ[cid(g, gx, gy)] = true
				end
			end
			-- Approach reservations: the tail entry and the side-load slots
			-- are often the ONLY cells that can still serve this sink — keep
			-- them for its own item. (S10 review F1: a `sink.nores` skip was
			-- planned for the junction A/B sinks but never set anywhere;
			-- the sinks work correctly WITH reservations, so the read is
			-- gone rather than wiring a flag no plan needs.)
			if first then
				local pa, pb = (sdir % 4) + 1, ((sdir + 2) % 4) + 1
				local slots = {
					{ first.x - DX[sdir], first.y - DY[sdir] },
					{ first.x + DX[pa], first.y + DY[pa] },
					{ first.x + DX[pb], first.y + DY[pb] },
				}
				for i, c in ipairs(slots) do
					if inb(g, c[1], c[2]) and g.occ[cid(g, c[1], c[2])] == nil then
						-- 0.2.2: a lane2 junction's B sink hands its back
						-- cell to the near feeder (layout's back_item)
						g.occ[cid(g, c[1], c[2])] = { front = (i == 1
							and sink.back_item) or sink.item }
					end
				end
			end
		end

		return g, sources_by_item
	end

	local order = rs.order
	local pass = rs.pass + 1

	-- Rip-up priorities may cycle. A repeated order sees the same stamped
	-- grid; reuse its outcome only when the remaining budget can finish it.
	local order_key
	if cand and params.fast then
		order_key = table.concat(order, ",")
		rs.history = rs.history or {}
		local old = rs.history[order_key]
		if old and (not exp_cap or exp_cap - total_expansions > old.exp) then
			rs.reused_passes = (rs.reused_passes or 0) + 1
			rs.total_expansions = total_expansions + old.exp
			rs.order, rs.pass, rs.done = old.order, pass, pass >= cfg.passes
			return true
		end
	end

	local function run_pass()
		local a = rs.active
		if not a then
			rs.rz = nil -- older saves can restart the unfinished, unbuilt pass
			local g, sources = prepare()
			if params.fast then g.memo_h = true end
			if params.count_h then g.hwork = 0 end
			a = {g = g, sources = sources, nets = {}, pos = 1, target = 1,
				ctx = {ops = {}, belt_set = params.belt_set}, failed = {},
				reasons = {}, unmerged = {}, last_pos = {}, sink_lists = {},
				result = {total = 0, passive = 0, routed = 0, unrouted = {},
					merged = 0, unmerged = 0, passes = pass, chest_fed = 0}}
			for i, sink in ipairs(plan.sinks) do
				if sink.passive then
					a.result.passive = a.result.passive + 1
				else
					a.result.total = a.result.total + 1
					local list = a.sink_lists[sink.item]
					if not list then list = {}; a.sink_lists[sink.item] = list end
					list[#list + 1] = i
				end
			end
			for pos, index in ipairs(order) do
				local sink = plan.sinks[index]
				if not sink.passive then a.last_pos[sink.item] = pos end
			end
			rs.active = a
		end
		local g, sources_by_item, nets, ctx = a.g, a.sources, a.nets, a.ctx
		local result, failed, failed_reason = a.result, a.failed, a.reasons
		local unmerged_items = a.unmerged
		if budget then
			g.work = g.work or {}
			g.work.left, g.work.limit = budget, budget
		end

		local function ensure_net(item)
			local net = nets[item]
			if net then return net end
			local sources = sources_by_item[item]
			if not sources then return nil end
			checkpoint(g, #sources / 4 + #(a.sink_lists[item] or {}) / 4 + 8)
			net = { item = item, cells = {}, heads = {}, live = {},
				trunks = 1, sink_trunk = {}, join_count = {} }
			nets[item] = net

			-- PARALLEL TRUNKS: a flow wider than one belt splits into several
			-- independent trunks. Consumer sinks partition contiguously into
			-- belt-sized bins; producer rows cover each bin in stamp order.
			-- (a compact plan bins at the cap its rows were planned with)
			local cap = bin_cap or params.belt_set.items_per_sec
			local isinks, total_demand, total_supply = a.sink_lists[item] or {}, 0, 0
			for _, index in ipairs(isinks) do
				total_demand = total_demand + (plan.sinks[index].rate or 0)
			end
			-- Use the planner's consumer order for bins.
			table.sort(isinks, function(first, second)
				return (plan.sinks[first].order or huge) < (plan.sinks[second].order or huge)
			end)
			for _, so in ipairs(sources) do
				total_supply = total_supply + (so.rate or 0)
			end
			if total_demand > cap * 1.02
				or (total_demand <= cap * 1.02 and total_supply > cap * 1.02
					and #isinks == 0) then
				local bins = { { demand = 0, supply = 0 } }
				if #isinks > 0 then
					for _, index in ipairs(isinks) do
						local r2 = plan.sinks[index].rate or 0
						local cur = bins[#bins]
						if cur.demand > 0 and cur.demand + r2 > cap * 1.02 then
							cur = { demand = 0, supply = 0 }
							bins[#bins + 1] = cur
						end
						cur.demand = cur.demand + r2
						net.sink_trunk[index] = #bins
					end
				else
					-- pure target: partition by supply into belt-sized trunks
					local nb = math.max(1, math.ceil(total_supply / cap - 0.02))
					for i2 = 2, nb do bins[i2] = { demand = 0, supply = 0 } end
					for i2 = 1, nb do bins[i2].demand = total_supply / nb end
				end
				local gi = 1
				local pair_bin = {}
				for _, so in ipairs(sources) do
					while gi < #bins
						and (pair_bin[gi]
							-- 0.2.2: full at CAPACITY (unlimited-fed rows'
						-- full-speed rate; = supply for every other row)
						or (bins[gi].capacity or bins[gi].supply) + 1e-9
							>= bins[gi].demand) do
						gi = gi + 1
					end
					if pair_bin[gi]
						or (so.lanes and so.pair_rule == 1
							and bins[gi].supply > 0) then
						-- DESIGN 4.4 rule 1: a pair-trunk mirrored pair
						-- is its bin's ONLY source - no merge ever
						-- funnels it. The last bin is taken too: open a
						-- fresh trunk (live gate: funneling a single row
						-- onto a pair trunk put both lanes' flow on one
						-- physical line - green-45 sandbox copper-cable
						-- full_output 93/1674, crafts x0.943). Rule 2
						-- (light segment) pairs side-load-share: their
						-- whole output fits one lane's budget (S6c,
						-- review finding 1)
						gi = gi + 1
						bins[gi] = { demand = 0, supply = 0 }
					end
					so.trunk = gi
					bins[gi].supply = bins[gi].supply + (so.rate or 0)
					bins[gi].capacity = (bins[gi].capacity or 0)
						+ (so.cap_rate or so.rate or 0)
					if so.lanes and so.pair_rule == 1 then
						pair_bin[gi] = true
					end
				end
				net.trunks = #bins
				-- observation only (exported as trunk_cover, verify V14):
				-- consumer bins and the supply their rows bring
				if #isinks > 0 then net.bins = bins end
				if _AF_DEBUG then
					local ds = {}
					for _, index in ipairs(isinks) do ds[#ds + 1] = string.format("%.1f@t%d", plan.sinks[index].rate or 0, net.sink_trunk[index] or 0) end
					print(string.format("BINS %s: %d bins, demand=%.1f supply=%.1f sinks={%s}",
						item, #bins, total_demand, total_supply, table.concat(ds, ",")))
				end
			else
				local fed = 0
				for _, so in ipairs(sources) do
					if so.extfed then fed = fed + 1 end
				end
				if fed > 1 then
					-- flooded byproducts (unlimited external supply):
					-- one trunk per external-fed producer, so no
					-- producer merges into a lane a flood saturates
					-- (S4 G-NOREG: platform thruster fuel)
					local gi = 1
					for _, so in ipairs(sources) do
						if so.extfed then
							so.trunk = gi
							gi = gi + 1
						else
							so.trunk = 1
						end
					end
					net.trunks = fed
					-- DESIGN 4.4 rule 1: a pair-trunk mirrored pair is
					-- its trunk's ONLY source here too - re-home it on a
					-- fresh trunk (a side-load squeezes both physical
					-- lines through one lane; live gate: green-45
					-- sandbox copper-cable full_output 93/1674, crafts
					-- x0.943). Rule 2 pairs stay with the flood trunks
					-- (S6c, review finding 1)
					for _, so in ipairs(sources) do
						if so.lanes and so.pair_rule == 1 then
							net.trunks = net.trunks + 1
							so.trunk = net.trunks
						end
					end
				else
					-- same rule without floods: plain sources and rule-2
					-- pairs share trunk 1 (their whole output fits one
					-- lane's budget; S6c, review finding 1); every
					-- rule-1 pair takes a trunk of its own
					local t = 1
					local has_plain = false
					for _, so in ipairs(sources) do
						if so.lanes and so.pair_rule == 1 then
							so.trunk = nil
						else
							so.trunk = 1
							has_plain = true
						end
					end
					if not has_plain then t = 0 end
					for _, so in ipairs(sources) do
						if so.trunk == nil then
							t = t + 1
							so.trunk = t
						end
					end
					net.trunks = t
				end
			end

			for _, source in ipairs(sources) do
				for _, rc in ipairs(source.records) do
					rc.record.net = item
					rc.record.trunk = source.trunk
					net.cells[#net.cells + 1] = rc
				end
				net.heads[#net.heads + 1] = { x = source.head.x, y = source.head.y,
					dir = source.dir or EAST, src = source.src,
					is_row = source.is_row, trunk = source.trunk,
					rate = source.rate, lanes = source.lanes,
					lane_seg = source.lane_seg }
				if _AF_DEBUG then
					local ln = source.lanes
					print(string.format(
						"HEAD %s (%d,%d) trunk=%s is_row=%s rate=%.2f lanes=%s",
						item, source.head.x, source.head.y, tostring(source.trunk),
						tostring(source.is_row), source.rate or 0,
						ln and string.format("L%.1fR%.1f", ln.L or 0, ln.R or 0) or "-"))
				end
			end
			return net
		end

		-- Merge leftover producer rows / extra input belts into their net —
		-- but ONLY into LIVE flow (routed path cells, or belts of rows whose
		-- head a route consumed). Anything else risks two dead rows merging
		-- into each other: a closed loop that fills up and stalls while
		-- looking "routed". Liveness propagates as merges succeed, so rows
		-- can chain through each other to reach the consumers.
		local function merge_net(net)
			local trunk = net.active_trunk or 1
			local m = net.merge or {changed = true}
			net.merge = m
			while m.changed or m.heads do
				if not m.heads then
					checkpoint(g, #net.heads / 4 + 4)
					m.changed = false
					m.heads, m.index = {}, 1
					for i = #net.heads, 1, -1 do
						local hd = net.heads[i]
						if (hd.trunk or 1) == trunk and not (hd.src and net.live[hd.src]) then
							m.heads[#m.heads + 1] = hd
						end
					end
				end
				while m.index <= #m.heads do
					local hd = m.heads[m.index]
					-- LANE-GROUP side-load merges. A side-load junction funnels
					-- its ENTIRE feeder belt into ONE trunk lane, so every flow
					-- belongs to a lane group: the canonical flow rides the
					-- trunk's right lane (group R — drop-fed flows ride right,
					-- preserved through corners); each merged row is assigned
					-- L or R alternately. Group L rows side-load the trunk
					-- from its LEFT side (tunnel over when approaching from
					-- the wrong side); group R from the right — OR either may
					-- join a path already in its group anywhere (that path's
					-- junction already decided the lane). This alternation is
					-- what fills both lanes instead of stacking every curve
					-- join onto the same one.
					local LEFT_OF = { 4, 1, 2, 3 }
					local RIGHT_OF = { 2, 3, 4, 1 }
					-- lane budgets: a lane holds half a belt, and the
					-- canonical flow already rides R. Each row takes the lane
					-- with room for its rate (else the lighter one) — plain
					-- alternation over-packed one lane and its last entrant
					-- stalled completely
					net.lane_load = net.lane_load or {}
					local loads = net.lane_load[trunk]
					if not loads then
						loads = { L = 0, R = 0 }
						net.lane_load[trunk] = loads
					end
					local half = params.belt_set.items_per_sec / 2
					-- a side-load junction can inject at most one lane's worth
					-- regardless of the feeder's own capacity (user input
					-- belts report their full dual-lane rate)
					local rate_h
					if hd.lanes then
						-- a two-lane source (a mirrored row pair, S6): a
						-- side-load puts BOTH its lanes onto the junction's
						-- one trunk lane, so its whole L + R is charged to
						-- that lane, uncapped: more than a lane's worth is a
						-- real overload, which the budget below and V5's
						-- exported lane_loads must see, not clip
						rate_h = (hd.lanes.L or 0) + (hd.lanes.R or 0)
					else
						rate_h = math.min(hd.rate or 0, half)
					end
					-- which lanes have room for this row's rate? Every goal
					-- derives from lane budgets — a budget-blind join pushes
					-- more than a lane's worth through one junction and the
					-- feeder stalls (a "full belt side-loading")
					-- (lane_tol: 1.02 classic, the candidate's u in compact)
					local allow = {}
					if loads.L + rate_h <= half * lane_tol then allow.L = true end
					if loads.R + rate_h <= half * lane_tol then allow.R = true end
					-- 0.2.2 round 4: the layout cut this trunk's rows into
					-- two lane groups that each fit one lane (row_plan's
					-- lane); the canonical row's group rides R, so a row
					-- of the same group joins R and the other group L.
					-- Greedy any-fit packed 4.95/s iron rows 3 onto one
					-- lane and left the next row with no lane at all.
					-- Only while that lane has room (else the old choice)
					-- (when that side has no path: the old choice, any lane with
					-- room - collect() runs again with allow0 below)
					local allow0 = allow
					local cseg = net.canon_seg and net.canon_seg[trunk]
					if hd.lane_seg and cseg and not hd.lanes then
						local want = (hd.lane_seg == cseg) and "R" or "L"
						if allow[want] then allow = { [want] = true } end
					end
					if not (allow.L or allow.R) then
						-- pure surplus: park it on the lighter lane. Only
						-- while the budget is the classic tolerance: in
						-- compact (lane_tol = the candidate's u) V5 caps a
						-- lane at half*u exactly, so a parked surplus is a
						-- guaranteed rejection (live gate: sw-barrel
						-- lane_slack=2) - leave the head unmerged instead
						-- and let the repair ladder widen the corridor
						if lane_tol >= 1.02 then
							allow[(loads.L <= loads.R) and "L" or "R"] = true
						end
					end
					local function collect(allow)
					local sinkset, sink_list = {}, {}
					for _, c in ipairs(net.cells) do
						local rc3 = c.record or c
						local c_port = rc3.port or c.port
						if c.kind == "belt" and not c_port and c.src ~= hd.src
							and (rc3.trunk or 1) == trunk
							and (c.src == nil or net.live[c.src]) then
							local dirs = {}
							if rc3.lane_group then
								-- a path carries ONE trunk lane's flow: joining
								-- it (either side) rides that lane
								if allow[rc3.lane_group] then
									if not rc3.sl_left then
										dirs[OPP[LEFT_OF[c.dir]]] = true
									end
									if not rc3.sl_right then
										dirs[OPP[RIGHT_OF[c.dir]]] = true
									end
								end
							else
								-- trunk cell: entering from a side fills that
								-- side's lane
								if allow.L and not rc3.sl_left then
									dirs[OPP[LEFT_OF[c.dir]]] = true
								end
								if allow.R and not rc3.sl_right then
									dirs[OPP[RIGHT_OF[c.dir]]] = true
								end
							end
							if next(dirs) then
								sinkset[cid(g, c.x, c.y)] = dirs
								sink_list[#sink_list + 1] = c
							end
						end
					end
					return sinkset, sink_list
					end
					if not m.head then
						checkpoint(g, (#net.cells + #net.heads) / 8 + 8)
						local sinkset, sink_list = collect(allow)
						-- other heads' landing cells are hard-blocked for this
						-- attempt: a merge path flowing through the live
						-- (canonical) head's front loops the trunk into itself
						local saves = {}
						for _, oh in ipairs(net.heads) do
							if oh ~= hd then
								local ox2, oy2 = oh.x + DX[oh.dir], oh.y + DY[oh.dir]
								if inb(g, ox2, oy2) then
									local id2 = cid(g, ox2, oy2)
									local o2 = g.occ[id2]
									if o2 == nil or (type(o2) == "table"
										and o2.front == net.item) then
										saves[#saves + 1] = { id2, o2 }
										g.occ[id2] = true
									end
								end
							end
						end
						local seeds = {}
						local fx, fy = hd.x + DX[hd.dir], hd.y + DY[hd.dir]
						if inb(g, fx, fy) and free_for(g, cid(g, fx, fy), net.item) then
							seeds[1] = { x = hd.x, y = hd.y, dir = hd.dir,
								cost = 0, head = hd }
						end
						m.head = {sinkset = sinkset, sink_list = sink_list, seeds = seeds,
							saves = saves, fallback = allow ~= allow0}
					end
					do
						local st = m.head
						local function attempt()
							if #st.sink_list == 0 or #st.seeds == 0 then return nil end
							st.banned = st.banned or {ug = {}, cell = {}}
							for trial = st.trial or 1, 6 do
								st.trial = trial
								if trial > 1 then checkpoint(g, 4) end
								local pieces = astar(g, net.item, st.seeds, st.sinkset,
									st.sink_list, max_span, st.banned, {backfeed_only = true})
								if not pieces then return nil end
								local offender = crossing(g, pieces)
								if not offender then return pieces end
								ban_crossing(st.banned, offender)
							end
						end
						local pieces = attempt()
						if not pieces and st.fallback then
							st.fallback = false
							st.sinkset, st.sink_list = collect(allow0)
							st.banned, st.trial = nil, nil
							pieces = attempt()
						end
						for _, sv in ipairs(st.saves) do g.occ[sv[1]] = sv[2] end
						if pieces then
							commit(g, net, pieces, ctx)
							-- derive the ACTUAL junction and entered side (the
							-- fallback may have used either)
							local lastp = pieces[#pieces]
							local ed = lastp and lastp.dir or hd.dir
							local tx4, ty4
							if lastp then
								tx4, ty4 = lastp.x + DX[lastp.dir], lastp.y + DY[lastp.dir]
							else
								tx4, ty4 = hd.x + DX[hd.dir], hd.y + DY[hd.dir]
							end
							local jgroup = "R"
							if inb(g, tx4, ty4) then
								local tr = g.occ[cid(g, tx4, ty4)]
								if type(tr) == "table" then
									if tr.lane_group then
										jgroup = tr.lane_group
									elseif tr.dir then
										jgroup = (ed == OPP[LEFT_OF[tr.dir]]) and "L" or "R"
									end
									if tr.dir and ed == OPP[LEFT_OF[tr.dir]] then
										tr.sl_left = true
									else
										tr.sl_right = true
									end
									tr.joined = true
								end
							end
							-- this row and its path now carry jgroup's lane:
							-- everything joining THEM later shares it
							for _, p in ipairs(pieces) do
								local pr = g.occ[cid(g, p.x or p.px, p.y or p.py)]
								if type(pr) == "table" then pr.lane_group = jgroup end
							end
							for _, c2 in ipairs(net.cells) do
								if c2.src == hd.src then
									local rc4 = c2.record or c2
									rc4.lane_group = jgroup
								end
							end
							net.join_count[trunk] = (net.join_count[trunk] or 0) + 1
							loads[jgroup] = (loads[jgroup] or 0) + rate_h
							remove_head(g, net, hd) -- marks the row live
							result.merged = result.merged + 1
							m.changed = true
						elseif _AF_DEBUG then
							local fx2, fy2 = hd.x + DX[hd.dir], hd.y + DY[hd.dir]
							local fo = inb(g, fx2, fy2) and g.occ[cid(g, fx2, fy2)]
							local desc = fo == nil and "free"
								or (type(fo) == "table"
									and string.format("%s %s net=%s front=%s",
										fo.kind or "?", fo.name or "?",
										tostring(fo.net), tostring(fo.front))
									or tostring(fo))
							print(string.format(
								"MERGE FAIL %s head=(%d,%d) trunk=%s seeds=%d sinks=%d front=(%d,%d)=%s",
								net.item,
								hd.x, hd.y, tostring(hd.trunk), #st.seeds,
								#st.sink_list, fx2, fy2, desc))
						end
					end
					m.head, m.index = nil, m.index + 1
				end
				m.heads = nil
			end
			net.merge = nil
			-- heads of THIS trunk that never reached the live flow: their
			-- rows stall (live heads are fine — canonical outputs dead-end;
			-- other trunks' heads are someone else's business)
			local live_exists = false
			for _, c in ipairs(net.cells) do
				local rc5 = c.record or c
				if c.kind == "belt" and (rc5.trunk or 1) == trunk
					and (c.src == nil or net.live[c.src]) then
					live_exists = true
					break
				end
			end
			local stuck, stuck_west = 0, 0
			for _, hd in ipairs(net.heads) do
				if (hd.trunk or 1) == trunk
					and not (hd.src and net.live[hd.src]) then
					stuck = stuck + 1
					if hd.dir == 4 then stuck_west = stuck_west + 1 end
				end
			end
			if live_exists and stuck > 0 then
				result.unmerged = result.unmerged + stuck
				-- only a stuck plan carries the field: the repair ladder reads it
				if stuck_west > 0 then
					result.unmerged_west = (result.unmerged_west or 0) + stuck_west
				end
				unmerged_items[net.item] = true
			end
		end

		-- Multi-row producers converge BEFORE any of their sinks route:
		-- otherwise the net becomes a forest — some sinks tap one row's
		-- 2-furnace tree while the other rows' flow dead-ends elsewhere.
		-- The bottom row is the canonical trunk; the rest splitter-join it.
		-- After convergence only the trunk's tail — canonical head back to
		-- the nearest join splitter — may host branches. A branch anywhere
		-- upstream of a join would tap a subset of the supply while the rest
		-- flows past it.
		local function seal_upstream(net, canon)
			local trunk = net.active_trunk or 1
			local open_cells = {}
			local cx3, cy3 = canon.x, canon.y
			while inb(g, cx3, cy3) do
				local o3 = g.occ[cid(g, cx3, cy3)]
				if type(o3) == "table" and o3.net == net.item and o3.kind == "belt"
					and not o3.joined then
					open_cells[cid(g, cx3, cy3)] = true
					cx3, cy3 = cx3 - DX[o3.dir], cy3 - DY[o3.dir]
				else
					break
				end
			end
			for _, c in ipairs(net.cells) do
				local rc2 = c.record or c
				if (rc2.trunk or 1) == trunk
					and not open_cells[cid(g, c.x, c.y)] then
					rc2.port = true
				end
			end
		end

		local function converge_trunk(net, trunk)
			net.active_trunk = trunk
			if not net.converging then
				checkpoint(g, #net.heads / 4 + 8)
				-- canonical trunk = the bottom PRODUCER row of this trunk group.
				-- Nets fed only by user input belts have nothing to pre-converge
				-- onto; their extra heads merge into consumer flow later.
				local canon, nheads = nil, 0
				for i = #net.heads, 1, -1 do
					local h2 = net.heads[i]
					if (h2.trunk or 1) == trunk then
						nheads = nheads + 1
						if h2.is_row and not canon then canon = h2 end
					end
				end
				if not canon or nheads <= 1 then
					-- a single-row trunk is trivially converged: its one row
					-- IS the canonical flow. A consumer may legally branch
					-- mid-belt through a splitter (when the head's straight
					-- extension is reserved), leaving the canonical head as
					-- the usual dead-end — mark the row live so the stall
					-- check doesn't count a functional row as stuck (sweep
					-- find: single-row iron plates flagged "unmerged")
					if canon and canon.src then net.live[canon.src] = true end
					if canon and canon.lanes then
						net.lane_trunks = net.lane_trunks or {}
						net.lane_trunks[trunk] = true
					end
					if _AF_DEBUG and nheads > 0 then
						print(string.format("CONVERGE SKIP %s trunk=%d heads=%d canon=%s",
							net.item, trunk, nheads, tostring(canon and true)))
					end
					return
				end
				if _AF_DEBUG then
					print(string.format("CONVERGE %s trunk=%d canon=(%d,%d) src=%s heads=%d",
						net.item, trunk, canon.x, canon.y, tostring(canon.src), nheads))
				end
				if canon.src then net.live[canon.src] = true end
				net.lane_load = net.lane_load or {}
				if canon.lanes then
					-- a source that fills both lanes (a mirrored row pair)
					net.lane_load[trunk] = { L = canon.lanes.L or 0,
						R = canon.lanes.R or 0 }
					net.lane_trunks = net.lane_trunks or {}
					net.lane_trunks[trunk] = true
				else
				net.lane_load[trunk] = { L = 0, R = canon.rate or 0 }
				-- 0.2.2 round 4: the canonical row's lane group rides R
				net.canon_seg = net.canon_seg or {}
				net.canon_seg[trunk] = canon.lane_seg
				end
				-- keep the trunk's straight extension clear while merging: sink
				-- routes grow from the canonical head, and merge paths crawling
				-- along this line entomb it before any sink can route
				local saves2 = {}
				local px5, py5 = canon.x + DX[canon.dir], canon.y + DY[canon.dir]
				for _ = 1, 24 do
					if not inb(g, px5, py5) then break end
					local id5 = cid(g, px5, py5)
					local o5 = g.occ[id5]
					if o5 == nil or (type(o5) == "table" and o5.front == net.item) then
						saves2[#saves2 + 1] = { id5, o5 }
						g.occ[id5] = true
					elseif o5 ~= true then
						break
					end
					px5, py5 = px5 + DX[canon.dir], py5 + DY[canon.dir]
				end
				net.converging = {canon = canon, saves = saves2}
			end
			merge_net(net)
			seal_upstream(net, net.converging.canon)
			for _, sv in ipairs(net.converging.saves) do g.occ[sv[1]] = sv[2] end
			net.converging = nil
		end

		local function converge(net)
			if net.converged then return end
			for t = net.converge_index or 1, (net.trunks or 1) do
				net.converge_index = t
				converge_trunk(net, t)
			end
			net.converge_index, net.converged = nil, true
		end

		local function route_sink(sink, si, net)
			if not net then
				result.unrouted[#result.unrouted + 1] = sink.item .. " (no source)"
				failed[#failed + 1] = si
				failed_reason[si] = "no-source"
			else
				local input = a.input
				if not input then
					checkpoint(g, #sink.cells / 16 + 4)
					input = {set = {}, list = {}}
					a.input = input
					local sinkset, sink_list = input.set, input.list
					if sink.headon then
						-- full-capacity input belt: deliveries enter head-on at
						-- the tail only, preserving both lanes of the flow
						local tail = sink.cells[1]
						if tail and inb(g, tail.x, tail.y) then
							sinkset[cid(g, tail.x, tail.y)] = sink.rdir or EAST
							sink_list[#sink_list + 1] = tail
						end
					else
						for _, c in ipairs(sink.cells) do
							if inb(g, c.x, c.y) and c.x <= (sink.serve_x or huge) then
								sinkset[cid(g, c.x, c.y)] = sink.rdir or EAST
								sink_list[#sink_list + 1] = c
							end
						end
					end
				end
				---@type table?, table?, string?
				local pieces, seed, reason = nil, nil, "no-goal"
				if #input.list > 0 then
					local opts = sink.headon and (sink.rate or 0) > params.belt_set.items_per_sec / 2 + 1e-9
						and { backfeed_only = true } or nil
					if not a.relaxed then
						pieces, seed, reason = route_once(g, sink.item, net,
							input.set, input.list, max_span, opts)
					end
					if not pieces and net.lane_trunks
						and net.lane_trunks[net.active_trunk or 1] then
						-- strict-first relaxed-retry (S6b): a lane-bearing
						-- trunk bans mid-belt splitter taps; when NOTHING
						-- else routes this sink, allow them once (a tap is
						-- legal where the pair belt's lanes still drain -
						-- real green-45's stepping stone; jamming taps are
						-- caught by the live gate, then the repair ladder
						-- drops pairs)
						a.relaxed = true
						pieces, seed, reason = route_once(g, sink.item, net,
							input.set, input.list, max_span, opts, true)
						a.relaxed = nil
					end
				end
				a.input = nil
				if pieces then
					commit(g, net, pieces, ctx)
					if seed.head then remove_head(g, net, seed.head) end
					result.routed = result.routed + 1
				else
					result.unrouted[#result.unrouted + 1] = sink.item
					failed_reason[si] = reason
					if _AF_DEBUG then
						print("S10DBGU si=" .. si .. " " .. sink.item
							.. " headon=" .. tostring(sink.headon)
							.. " n=" .. #sink.cells
							.. " c1=" .. (sink.cells[1] and (sink.cells[1].x .. "," .. sink.cells[1].y) or "-")
							.. " cl=" .. (sink.cells[#sink.cells] and (sink.cells[#sink.cells].x .. "," .. sink.cells[#sink.cells].y) or "-")
							.. " dir=" .. tostring(sink.dir) .. " passive=" .. tostring(sink.passive))
					end
					if _AF_DEBUG then
						if c0 then
							for yy = c0.y - 2, c0.y + 2 do
								local row = {}
								for xx = c0.x - 4, c0.x + 2 do
									local o = g.occ[cid(g, xx, yy)]
									row[#row + 1] = (o == nil and "."
										or (o == true and "#"
										or (o.kind == "sink" and "S" .. (o.item or "?"):sub(6)
										or (o.kind == "belt" and "B" .. (o.item or "?"):sub(6)
										or ("R" .. tostring(o.front or o.item or "?"):sub(6))))))
								end
								print("S10DBGG y=" .. yy .. " " .. table.concat(row, " "))
							end
						end
					end
					failed[#failed + 1] = si
				end
			end
		end

		-- Merge leftover rows immediately after the item's last consumer.
		for p = a.pos, #order do
			a.pos = p
			local si = order[p]
			local sink = plan.sinks[si]
			if not sink.passive then
				local net = ensure_net(sink.item)
				if net then converge(net) end
				if not a.merging then
					if net then net.active_trunk = net.sink_trunk[si] or 1 end
					route_sink(sink, si, net)
					a.merging = true
				end
				if net and a.last_pos[sink.item] == p and (#net.heads > 0 or a.trunk) then
					for t = a.trunk or 1, (net.trunks or 1) do
						a.trunk, net.active_trunk = t, t
						merge_net(net)
					end
				end
				a.merging, a.trunk = nil, nil
			end
			a.pos = p + 1
		end

		-- converge TARGET outputs: nothing consumes them, so their rows never
		-- merge on their own — five rows of gears means five dead-end belts.
		-- The bottom row becomes the canonical output, extended into a short
		-- SOUTH-facing stub in the margin: descending merge paths join it (or
		-- each other, chaining upward) with naturally parallel geometry, and
		-- the stub's end is the plan's single tap point.
		local targets = params.targets or {}
		for i = a.target, #targets do
			a.target = i
			local item = targets[i]
			local net = ensure_net(item)
			if net and not net.converged then
				for t = a.trunk or 1, (net.trunks or 1) do
					a.trunk, net.active_trunk = t, t
					if not a.merging then
						checkpoint(g, #net.heads / 4 + 8)
						local canon, nheads = nil, 0
						for i = #net.heads, 1, -1 do
							local h2 = net.heads[i]
							if (h2.trunk or 1) == t then
								nheads = nheads + 1
								if not canon then canon = h2 end
							end
						end
						-- with a loader mod present, the target's dead end gets a
						-- CONSUMING infinity loader: the output vanishes into
						-- infinity so sandbox players watch the factory RUN instead
						-- of back up. Real games have no loader prototype (same
						-- gate as the input loaders) and keep the plain dead end.
						local function void_at(vx, vy, vd)
							if not params.loader then return false end
							if not inb(g, vx, vy) then return false end
							local o = g.occ[cid(g, vx, vy)]
							if o ~= nil and not (type(o) == "table"
								and o.front == net.item) then
								return false
							end
							ctx.ops[#ctx.ops + 1] = { name = params.loader,
								x = vx, y = vy, dir = D2GAME[vd],
								belt_type = "input" }
							g.occ[cid(g, vx, vy)] = true
							return true
						end
						if canon and nheads > 1 then
							if canon.src then net.live[canon.src] = true end
							net.lane_load = net.lane_load or {}
							if canon.lanes then
								net.lane_load[t] = { L = canon.lanes.L or 0,
									R = canon.lanes.R or 0 }
							else
							net.lane_load[t] = { L = 0, R = canon.rate or 0 }
							net.canon_seg = net.canon_seg or {}
							net.canon_seg[t] = canon.lane_seg
							end
							local sx2, sy2 = canon.x + DX[canon.dir], canon.y + DY[canon.dir]
							local stub_ok = inb(g, sx2, sy2 + 2)
								and free_for(g, cid(g, sx2, sy2), item)
								and free_for(g, cid(g, sx2, sy2 + 1), item)
								and free_for(g, cid(g, sx2, sy2 + 2), item)
							-- the stub's mouth must not be someone's belt: an
							-- interior trunk's stub would side-load its whole
							-- flow into whatever runs below (gears into a plate
							-- feed line). A free mouth gets blocked off below;
							-- a solid one is a true dead end; a belt is a leak.
							-- BOTH kinds of belt count: router-routed cells
							-- (table records) AND belts the layout or the player
							-- already placed (plain obstacles to the router, but
							-- they still side-load — one such stub poured iron
							-- ore onto the seeder's jelly input belt)
							if stub_ok and inb(g, sx2, sy2 + 3)
								and (type(g.occ[cid(g, sx2, sy2 + 3)]) == "table"
									or g.belt_under[cid(g, sx2, sy2 + 3)]) then
								stub_ok = false
							end
							if stub_ok then
								commit(g, net, {
									{ kind = "belt", x = sx2, y = sy2, dir = 3 },
									{ kind = "belt", x = sx2, y = sy2 + 1, dir = 3 },
									{ kind = "belt", x = sx2, y = sy2 + 2, dir = 3 },
								}, ctx)
								remove_head(g, net, canon)
								-- the stub's end: a voider loader, or failing
								-- that it stays a true dead end
								if not void_at(sx2, sy2 + 3, 3)
									and inb(g, sx2, sy2 + 3)
									and g.occ[cid(g, sx2, sy2 + 3)] == nil then
									g.occ[cid(g, sx2, sy2 + 3)] = true
								end
							else
								-- no room for a stub: dead-end the head in
								-- place (voider if it fits)
								local fx, fy = canon.x + DX[canon.dir], canon.y + DY[canon.dir]
								if not void_at(fx, fy, canon.dir)
									and inb(g, fx, fy) then
									local o = g.occ[cid(g, fx, fy)]
									if o == nil or (type(o) == "table"
										and o.front == net.item) then
										g.occ[cid(g, fx, fy)] = true
									end
								end
							end
							a.merging = true
						elseif canon then
							-- single producer row: nothing to converge, but the
							-- lone head still deserves its voider
							void_at(canon.x + DX[canon.dir],
								canon.y + DY[canon.dir], canon.dir)
						end
					end
					if a.merging then
						merge_net(net)
						a.merging = nil
					end
				end
				a.trunk, net.converged = nil, true
			end
			a.target = i + 1
		end

		checkpoint(g, #plan.sinks / 4 + 4)
		-- lane-budget audit: a trunk lane loaded far beyond half a belt
		-- means some row's flow can never inject (it stalls completely)
		result.lane_overloads = 0
		local half_cap = params.belt_set.items_per_sec / 2
		local lane_loads = {} -- exported (observation only): verify's V5
		for item2, net2 in pairs(nets) do
			for tr2, ld in pairs(net2.lane_load or {}) do
				if _AF_DEBUG then
					print(string.format("LANES %s trunk %s: L=%.2f R=%.2f (half=%.1f)",
						item2, tostring(tr2), ld.L or 0, ld.R or 0, half_cap))
				end
				if (ld.L or 0) > half_cap * 1.25 then
					result.lane_overloads = result.lane_overloads + 1
				end
				if (ld.R or 0) > half_cap * 1.25 then
					result.lane_overloads = result.lane_overloads + 1
				end
				lane_loads[#lane_loads + 1] = { item = item2, trunk = tr2,
					L = ld.L or 0, R = ld.R or 0 }
			end
		end
		table.sort(lane_loads, function(a, b)
			if a.item ~= b.item then return a.item < b.item end
			return a.trunk < b.trunk
		end)
		result.lane_loads = lane_loads
		-- trunk coverage (observation only, verify V14): per consumer bin of
		-- a multi-trunk flow, its sinks' demand and its rows' supply
		local trunk_cover = {}
		for item2, net2 in pairs(nets) do
			for tr2, b2 in ipairs(net2.bins or {}) do
				trunk_cover[#trunk_cover + 1] = { item = item2, trunk = tr2,
					demand = b2.demand, supply = b2.supply,
					capacity = b2.capacity }
			end
		end
		table.sort(trunk_cover, function(a, b)
			if a.item ~= b.item then return a.item < b.item end
			return a.trunk < b.trunk
		end)
		result.trunk_cover = trunk_cover
		local fs = {}
		for _, si in ipairs(failed) do
			local sk = plan.sinks[si]
			local c = sk.cells[1] or {}
			fs[#fs + 1] = { index = si, item = sk.item, order = sk.order, x = c.x, y = c.y,
				slot = sk.slot, blk = sk.blk, dir = sk.dir, reason = failed_reason[si] }
		end
		result.failed_sinks = fs
		local um = {}
		for item2 in pairs(unmerged_items) do um[#um + 1] = item2 end
		table.sort(um)
		result.unmerged_items = um
		result.costs = cfg.name
		result.pass_expansions = g.exp or 0
		total_expansions = total_expansions + (g.exp or 0)
		return g, result, ctx, failed, unmerged_items
	end

	local g, result, ctx, failed, unmerged_items
	if budget then
		local ok, r1, r2, r3, r4, r5 = pcall(run_pass)
		if not ok then
			if r1 == SUSPEND then return false end
			rs.active = nil
			error(r1, 0)
		end
		g, result, ctx, failed, unmerged_items = r1, r2, r3, r4, r5
	else
		g, result, ctx, failed, unmerged_items = run_pass()
	end
	rs.active = nil
	rs.total_expansions = total_expansions
	if g.hwork then rs.hwork = (rs.hwork or 0) + g.hwork end

	local best = rs.best
	local score = #result.unrouted * 1000 + result.unmerged
	if cfg.overload_weight > 0 then
		score = score + cfg.overload_weight * result.lane_overloads
	end
	if not best or score < best.score then
		-- the grid only for the debug map (never into a job's storage)
		rs.best = { result = result, ops = ctx.ops, score = score,
			g = _AF_DEBUG_RECT and g or nil }
	end
	rs.pass = pass
	if score == 0 then
		rs.done = true
		return true
	end

	-- next pass: failed sinks first, then every sink of an item whose
	-- rows couldn't merge (routing that item earlier frees its space)
	local seen, next_order = {}, {}
	local function push_index(si)
		if not seen[si] then
			seen[si] = true
			next_order[#next_order + 1] = si
		end
	end
	for _, si in ipairs(failed) do push_index(si) end
	for _, si in ipairs(order) do
		if unmerged_items[plan.sinks[si].item] then push_index(si) end
	end
	for _, si in ipairs(order) do push_index(si) end
	local same = true
	for i2 = 1, #order do
		if order[i2] ~= next_order[i2] then
			same = false
			break
		end
	end
	if same then -- an identical pass would repeat exactly
		rs.done = true
		return true
	end
	if order_key and (not exp_cap or total_expansions < exp_cap) then
		rs.history[order_key] = {exp = result.pass_expansions, order = next_order}
	end
	rs.order = next_order
	if pass >= cfg.passes then rs.done = true end
	return true
end

-- emit the best pass's entities; the route's result
function router.route_finish(params, rs, budget)
	local surface = params.surface
	local best = rs.best
	local total_expansions = rs.total_expansions
	local exp_cap = params.cand and params.exp_cap
	-- emit the best pass's entities (build failures were never counted:
	-- build_failed is observation only, for the harness and verify)
	local real = params.build == "real"
	local first = rs.emit_next or 1
	local last = budget and math.min(#best.ops, first + budget - 1) or #best.ops
	local build_failed = rs.emit_failed or 0
	for index = first, last do
		local op = best.ops[index]
		if op.remove_belt then
			destroy_belt(surface, op.x, op.y)
		else
			if not build(surface, params.force, op.name, op.x, op.y, op.dir,
				op.belt_type, real) then
				build_failed = build_failed + 1
			end
		end
	end
	if last < #best.ops then
		rs.emit_next, rs.emit_failed = last + 1, build_failed
		return nil
	end
	rs.emit_next, rs.emit_failed = nil, nil
	best.result.build_failed = build_failed
	best.result.expansions = total_expansions
	best.result.attempted_passes = rs.pass
	if exp_cap and total_expansions >= exp_cap then
		best.result.budget_exhausted = true
	end
	if _AF_DEBUG_RECT then
		local r = _AF_DEBUG_RECT
		for y2 = r[2], r[4] do
			local row = {}
			for x2 = r[1], r[3] do
				local g2 = best.g
				local o = inb(g2, x2, y2) and g2.occ[cid(g2, x2, y2)]
				local ch = "."
				if type(o) == "table" then
					local n2 = tostring(o.net or "?")
					ch = n2:match("item/(%a)") or "?"
					if o.net and o.net:find("gear") then ch = "G" end
					if o.net and o.net:find("plate") then ch = "p" end
					if o.kind == "ug_in" or o.kind == "ug_out" then ch = ch:upper() end
					if o.port then ch = ch == "p" and "q" or (ch == "G" and "H" or ch) end
				elseif o then
					ch = "#"
				end
				row[#row + 1] = ch
			end
			print(string.format("NET %3d %s", y2, table.concat(row)))
		end
	end
	if rs.inputs and params.cache and total_expansions >= 1000 then
		local cache = params.cache
		if #cache == 8 then table.remove(cache, 1) end
		cache[#cache + 1] = {inputs = rs.inputs, cap = exp_cap,
			exhausted = best.result.budget_exhausted, exp = total_expansions,
			pass = rs.pass, best = best}
	end
	return best.result
end

return router
