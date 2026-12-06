-- Pipe autorouter: connects intermediate fluids' export headers
-- (plan.pipe_sources) to every consumer supply pipe (plan.pipe_sinks).
--
-- Pipes have no lanes and, at factory scale, no meaningful throughput
-- limit — but they JOIN ON CONTACT: a plain pipe laid beside a foreign
-- network mixes the fluids, and a plain pipe on a machine's fluidbox
-- connection tile plumbs straight into the machine. So the model is the
-- inverse of the belt router's: adjacency is the hazard, not the tool.
--
--   * Nodes are cells holding a PLAIN pipe. A surface step lays one
--     plain pipe; it must sit on a free, in-bounds cell that is not a
--     machine connection tile and has no foreign pipe in its 4
--     neighbourhood (own-fluid pipes are fine — joining them is the
--     goal).
--   * An UNDERGROUND HOP lays a pipe-to-ground pair: entrance beside
--     the current node facing back at it, exit before the landing node
--     facing forward. Both connect only on their facing side, so they
--     are immune to side contact — they need free cells but no
--     clearance. The buried span (up to 10 cells) crosses machines,
--     belts and foreign pipes freely; only a same-axis pipe-to-ground
--     in the span is forbidden (it would steal the pairing).
--   * Routes grow sink-by-sink from the source header's network; each
--     completed route joins the network, so later sinks may attach to
--     earlier plumbing instead of walking back to the header.
--
-- Costs count entities (surface pipe 1, hop 2) plus a whisker per cell
-- so long hops beat pipe carpets and short routes beat scenic ones.

local protos = require("scripts.protos")

local piper = {}

local DX = { 0, 1, 0, -1 } -- N E S W
local DY = { -1, 0, 1, 0 }
local DEF_DIR = { defines.direction.north, defines.direction.east,
	defines.direction.south, defines.direction.west }
local OPP = { 3, 4, 1, 2 }
local UG_SPAN = 10 -- pipe-to-ground max_underground_distance (base game)

-- Pipe cost profiles (autoprint_fork/DESIGN.md 3.6), chosen like the belt
-- router's: classic unless a compact candidate asks for a tidy routing
-- profile. classic IS today's search: surface step 1.05, hop 2 + 0.05 L
-- for L >= 3.
--   step              cost of one surface pipe
--   hop, hop_l, hop_min   an underground hop of length L >= hop_min costs
--                     hop + hop_l * L
-- tidy (stage S5) adds the (cell, dir) turn state (turn = elbow cost, the
-- flow direction a piece continues), the empty-span surcharge (hop_free:
-- a hop that buries nothing is a gratuitous pipe-to-ground pair) and the
-- Prim sink order (the sink nearest the grown network is piped first).
local COSTS = {
	classic = { name = "classic", step = 1.05, hop = 2, hop_l = 0.05, hop_min = 3 },
	tidy = { name = "tidy", step = 1.0, hop = 1.5, hop_l = 0.05, hop_min = 4,
		turn = 0.25, hop_free = 1, heap = true, prim = true },
}
piper.COSTS = COSTS

local function key(x, y) return x .. ":" .. y end

local function place(surface, force, name, x, y, direction, real)
	local args
	if real == "real" then
		args = { name = name, position = { x + 0.5, y + 0.5 },
			direction = direction, force = force }
	else
		args = { name = "entity-ghost", inner_name = name,
			position = { x + 0.5, y + 0.5 }, direction = direction,
			force = force, raise_built = true }
	end
	local ok, ent = pcall(surface.create_entity, args)
	return (ok and ent) or nil
end

-- world scan: occupancy, pipe cells (with surface-connection facts) and
-- machine fluidbox connection tiles
local function scan(params)
	local area = params.area
	local w = {
		x0 = math.floor(area.left_top.x), y0 = math.floor(area.left_top.y),
		x1 = math.ceil(area.right_bottom.x), y1 = math.ceil(area.right_bottom.y),
		occ = {}, -- cell -> true (any entity tile)
		pipe = {}, -- cell -> { kind = "pipe"|"inf"|"ug", dir = 1..4|nil }
		conn = {}, -- cell -> true (machine fluidbox connection tile)
		fluid_approach = {}, -- cells for future external supply pipes
	}
	w.ugspan = {} -- cell -> "h"|"v": buried span of an existing ug pair
	local GAME2D = {}
	for d = 1, 4 do GAME2D[DEF_DIR[d]] = d end
	for _, e in pairs(params.surface.find_entities_filtered{ area = area }) do
		if e.type ~= "character" then
			local et = e.type == "entity-ghost" and e.ghost_type or e.type
			local en = e.type == "entity-ghost" and e.ghost_name or e.name
			local bb = e.bounding_box
			local lx, ly = math.floor(bb.left_top.x), math.floor(bb.left_top.y)
			for x = lx, math.ceil(bb.right_bottom.x) - 1 do
				for y = ly, math.ceil(bb.right_bottom.y) - 1 do
					w.occ[key(x, y)] = true
				end
			end
			if et == "pipe" then
				w.pipe[key(lx, ly)] = { kind = "pipe" }
			elseif et == "infinity-pipe" then
				w.pipe[key(lx, ly)] = { kind = "inf" }
			elseif et == "pipe-to-ground" then
				w.pipe[key(lx, ly)] = { kind = "ug",
					dir = GAME2D[e.direction] or 1 }
			else
				local proto = prototypes.entity[en]
				local tiles = proto and protos.conn_tiles(proto, e.direction)
				for _, t in ipairs(tiles or {}) do
					w.conn[key(lx + t.dx, ly + t.dy)] = true
				end
			end
		end
	end
	for _, cell in ipairs(params.plan.heat_reserved or {}) do
		w.occ[key(cell.x, cell.y)] = true
	end
	-- Player-side approaches are obstacles for pipes too, not just belts.
	for _, port in ipairs(params.plan.supply_ports or {}) do
		for d = 1, 4 do
			if DEF_DIR[d] == port.direction then
				for i = 1, 2 do
					local k = key(port.x - i * DX[d], port.y - i * DY[d])
					w.occ[k] = true
					if port.type == "fluid" then w.fluid_approach[k] = true end
				end
			end
		end
	end
	-- buried spans of existing pipe-to-ground pairs: dropping a same-axis
	-- piece inside one would steal the pairing and cut that pipe line
	for k, p in pairs(w.pipe) do
		if p.kind == "ug" then
			local x, y = k:match("^(-?%d+):(-?%d+)$")
			x, y = tonumber(x), tonumber(y)
			local back = OPP[p.dir]
			for i = 1, UG_SPAN do
				local nk = key(x + DX[back] * i, y + DY[back] * i)
				local q = w.pipe[nk]
				-- perpendicular pieces cross underneath, no interruption
				if q and q.kind == "ug"
					and (q.dir == back or q.dir == p.dir) then
					if q.dir == back then
						local axis = (back == 2 or back == 4) and "h" or "v"
						for j = 1, i - 1 do
							w.ugspan[key(x + DX[back] * j,
								y + DY[back] * j)] = axis
						end
					end
					break
				end
			end
		end
	end
	return w
end

-- does the pipe record at `nk` offer a surface connection toward the
-- neighbour it is being probed from? (side = direction from nk toward us)
local function offers(p, side)
	if p.kind == "ug" then return p.dir == side end
	return true
end

-- flood-fill the pipe cells reachable from `seeds` through surface
-- contact and underground pairs — the source network the routes join
local function net_from(w, seeds)
	local net, stack = {}, {}
	for _, s in ipairs(seeds) do
		local k = key(s.x, s.y)
		if w.pipe[k] and not net[k] then
			net[k] = true
			stack[#stack + 1] = { x = s.x, y = s.y }
		end
	end
	while stack[#stack] do
		local c = table.remove(stack)
		local p = w.pipe[key(c.x, c.y)]
		for s = 1, 4 do
			if offers(p, s) then
				local nx, ny = c.x + DX[s], c.y + DY[s]
				local q = w.pipe[key(nx, ny)]
				if q and not net[key(nx, ny)] and offers(q, OPP[s]) then
					net[key(nx, ny)] = true
					stack[#stack + 1] = { x = nx, y = ny }
				end
			end
		end
		if p.kind == "ug" then
			local back = OPP[p.dir]
			for i = 1, UG_SPAN do
				local nx, ny = c.x + DX[back] * i, c.y + DY[back] * i
				local q = w.pipe[key(nx, ny)]
				-- plain pipes and PERPENDICULAR pieces don't interrupt
				if q and q.kind == "ug"
					and (q.dir == back or q.dir == p.dir) then
					if q.dir == back and not net[key(nx, ny)] then
						net[key(nx, ny)] = true
						stack[#stack + 1] = { x = nx, y = ny }
					end
					break
				end
			end
		end
	end
	return net
end

local function inb(w, x, y)
	return x >= w.x0 and x < w.x1 and y >= w.y0 and y < w.y1
end

-- may a PLAIN pipe sit at (x,y)? free cell, not a machine connection
-- tile, and no pipe contact except `friendly` cells (the fluid's own
-- network, its sink stubs, and pieces this route already placed)
local function plain_ok(w, friendly, x, y)
	local k = key(x, y)
	if not inb(w, x, y) or w.occ[k] or w.conn[k] then return false end
	for s = 1, 4 do
		local nk = key(x + DX[s], y + DY[s])
		-- A future supply pipe would side-connect here after export.
		if w.fluid_approach[nk] then return false end
		local q = w.pipe[nk]
		if q and not friendly[nk] and offers(q, OPP[s]) then return false end
	end
	return true
end

-- is (x,y) 4-adjacent to the network through a surface connection?
local function joins_net(w, net, x, y)
	local p = w.pipe[key(x, y)]
	for s = 1, 4 do
		local nk = key(x + DX[s], y + DY[s])
		local q = w.pipe[nk]
		if q and net[nk] and offers(q, OPP[s]) and (not p or offers(p, s)) then return true end
	end
	return false
end

-- w.fast (the compact engine's builds): the frontier is a binary heap
-- ordered by (d, insertion order). The linear scan pops the FIRST entry of
-- the smallest d, i.e. the same (d, insertion order) minimum, so both pop
-- the same entries in the same order: the same chains, without the
-- quadratic scan over every entry ever pushed
local function fbefore(a, b)
	if a.d ~= b.d then return a.d < b.d end
	return a.s < b.s
end
local function fpush(h, n)
	h[#h + 1] = n
	local i = #h
	while i > 1 do
		local p = math.floor(i / 2)
		if not fbefore(h[i], h[p]) then break end
		h[p], h[i] = h[i], h[p]
		i = p
	end
end
local function fpop(h)
	local top = h[1]
	if not top then return nil end
	local n = #h
	h[1] = h[n]
	h[n] = nil
	n = n - 1
	local i = 1
	while true do
		local l, r, m = 2 * i, 2 * i + 1, i
		if l <= n and fbefore(h[l], h[m]) then m = l end
		if r <= n and fbefore(h[r], h[m]) then m = r end
		if m == i then break end
		h[i], h[m] = h[m], h[i]
		i = m
	end
	return top
end

-- the search of a resumable route ran out of its slice's steps
local SUSPEND = setmetatable({}, { __tostring = function()
	return "piper: the slice's search budget is spent"
end })
piper.SUSPEND = SUSPEND

-- Dijkstra from the sink cell to any cell joining the network. Returns
-- the chain of moves, or nil.
-- bud, hold (the resumable route, fast only): bud.left frontier pops this
-- slice may still take (bud.n counts them); when they are spent the
-- search's state goes to hold.ss and SUSPEND is returned, and the next
-- call with the same hold goes on from there
local function search(w, net, friendly, sink, bud, hold)
	local start = key(sink.x, sink.y)
	local cfg = w.cfg or COSTS.classic
	-- tidy: the Dijkstra state is (cell, dir of the move that entered it);
	-- a step that changes direction pays cfg.turn, and an underground hop
	-- whose buried span covers nothing pays cfg.hop_free. classic keeps the
	-- plain cell state (no turn in the key, dir = 0 everywhere).
	local with_dir = cfg.turn ~= nil
	local function dkey(x, y, dir)
		return with_dir and (key(x, y) .. "#" .. dir) or key(x, y)
	end
	local dist = { [dkey(sink.x, sink.y, 0)] = 0 }
	local prev = {}
	local open = { { k = start, dk = dkey(sink.x, sink.y, 0), dir = 0,
		x = sink.x, y = sink.y, d = 0 } }
	local best -- goal key
	local axis_of = { "v", "h", "v", "h" }
	local step_cost, hop_cost, hop_l, hop_min = cfg.step, cfg.hop, cfg.hop_l,
		cfg.hop_min
	local turn_cost, hop_free = cfg.turn, cfg.hop_free
	-- w.fast: the heap frontier (above); `open` is then the heap and every
	-- entry carries its insertion number s
	local fast, seq = w.fast, 0
	if fast then open[1].s = 0 end
	if hold and hold.ss then
		local ss = hold.ss
		dist, prev, open, seq = ss.dist, ss.prev, ss.open, ss.seq or 0
		-- a pre-S5 checkpoint frontier has cell-only keys (the dir-0
		-- keys of this code): the search re-relaxes them and the unwind
		-- chain walks the stored predecessors
		hold.ss = nil
	end
	-- Occupancy and friendly contacts are fixed until this search returns.
	local legal = hold and hold.ss_legal or {}
	local keys = hold and hold.ss_keys or {}
	local stride = w.x1 - w.x0
	local function tile_key(x, y)
		local id = (y - w.y0) * stride + x - w.x0
		if not keys[id] then keys[id] = key(x, y) end
		return keys[id]
	end
	local function landing(x, y)
		if not inb(w, x, y) then return false end
		local id = (y - w.y0) * stride + x - w.x0
		if legal[id] == nil then legal[id] = plain_ok(w, friendly, x, y) end
		return legal[id]
	end
	if hold then hold.ss_legal, hold.ss_keys = nil, nil end
	while true do
		if bud then
			if bud.left <= 0 then
				hold.ss_legal, hold.ss_keys = legal, keys
				hold.ss = { dist = dist, prev = prev, open = open, seq = seq }
				return SUSPEND
			end
			bud.left = bud.left - 1
			bud.n = bud.n + 1
		end
		local cur
		if fast then
			cur = fpop(open)
			if not cur then return nil end
		else
		-- smallest-distance frontier entry (maps are small; O(n) pop is fine)
		local bi
		for i, n in ipairs(open) do
			if not n.dead and (not bi or n.d < open[bi].d) then bi = i end
		end
		if not bi then return nil end
		cur = open[bi]
		open[bi].dead = true
		end
		if cur.d > (dist[cur.dk] or math.huge) then goto continue end
		if joins_net(w, net, cur.x, cur.y) then
			best = cur
			break
		end
		-- Joining sources may start at an underground mouth, which has only one open side.
		local pipe = w.pipe[cur.k]
		local dir = pipe and pipe.kind == "ug" and pipe.dir or nil
		-- surface steps
		for s = dir or 1, dir or 4 do
			local nx, ny = cur.x + DX[s], cur.y + DY[s]
			if landing(nx, ny) then
				local nk = key(nx, ny)
				local nd = cur.d + step_cost
					+ ((turn_cost and cur.dir ~= 0 and cur.dir ~= s)
						and turn_cost or 0)
				local dk = dkey(nx, ny, with_dir and s or 0)
				if nd < (dist[dk] or math.huge) then
					dist[dk] = nd
					prev[dk] = { k = cur.dk, at = nk, move = "step" }
					if fast then
						seq = seq + 1
						fpush(open, { k = nk, dk = dk, dir = with_dir and s or 0,
							x = nx, y = ny, d = nd, s = seq })
					else
					open[#open + 1] = { k = nk, dk = dk, dir = with_dir and s or 0,
						x = nx, y = ny, d = nd }
					end
				end
			end
		end
		-- underground hops: entrance at +1, exit at +L-1, landing at +L
		for s = dir or 1, dir or 4 do
			local ex, ey = cur.x + DX[s], cur.y + DY[s]
			-- entrance/exit pieces: free cells off connection tiles and
			-- outside same-axis buried spans (pair stealing); immune to
			-- side contact (they only connect on their facing)
			local function ug_ok(x, y)
				if not inb(w, x, y) then return false end
				local k = tile_key(x, y)
				return not w.occ[k] and not w.conn[k] and w.ugspan[k] ~= axis_of[s]
			end
			if ug_ok(ex, ey) then
				local buried = false
				for L = hop_min, UG_SPAN + 2 do
					local lx, ly = cur.x + DX[s] * L, cur.y + DY[s] * L
					if not inb(w, lx, ly) then break end
					local xx, xy = lx - DX[s], ly - DY[s]
					-- the buried span must hold no same-axis pipe-to-ground;
					-- tidy also asks whether it buries ANYTHING (hop_free)
					-- Extending L adds exactly one tile to the buried interval.
					if L >= 4 then
						local sk = tile_key(lx - 2 * DX[s], ly - 2 * DY[s])
						buried = buried or w.occ[sk]
						local q = w.pipe[sk]
						if q and q.kind == "ug" and (q.dir == s or q.dir == OPP[s]) then break end
					end
					if ug_ok(xx, xy) and landing(lx, ly) then
						local nk = key(lx, ly)
						local nd = cur.d + hop_cost + L * hop_l
							+ ((turn_cost and cur.dir ~= 0 and cur.dir ~= s)
								and turn_cost or 0)
							+ ((hop_free and not buried) and hop_free or 0)
						local dk = dkey(lx, ly, with_dir and s or 0)
						if nd < (dist[dk] or math.huge) then
							dist[dk] = nd
							prev[dk] = { k = cur.dk, at = nk, move = "hop",
								dir = s, len = L }
							if fast then
								seq = seq + 1
								fpush(open, { k = nk, dk = dk,
									dir = with_dir and s or 0,
									x = lx, y = ly, d = nd, s = seq })
							else
							open[#open + 1] = { k = nk, dk = dk,
								dir = with_dir and s or 0,
								x = lx, y = ly, d = nd }
							end
						end
					end
				end
			end
		end
		::continue::
	end
	-- unwind into an ordered move list, sink -> goal
	local chain = {}
	local k = best.dk
	while k ~= dkey(sink.x, sink.y, 0) do
		local p = prev[k]
		chain[#chain + 1] = { at = p.at, move = p.move, dir = p.dir,
			len = p.len }
		k = p.k
	end
	local rev = {}
	for i = #chain, 1, -1 do rev[#rev + 1] = chain[i] end
	return rev
end

-- A fluid made
-- in several separate rows has several source headers. net_from seeds the
-- network with ALL of them, so a sink that reaches any one header counts
-- as connected and the other rows' output has nowhere to go
-- (fluids.undrained: every ice-melting row but the nearest, r022v). Seed
-- with each fluid's FIRST header only and make the others sinks of their
-- own, so the route joins them. Only fluids with a real consumer; a plan
-- with one header per fluid gets plan.pipe_sinks and its seeds unchanged.
-- Returns the sink list and the seeds per fluid.
local function join_sources(plan, src)
	local consumed = {}
	for _, sk in ipairs(plan.pipe_sinks) do consumed[sk.fluid] = true end
	local sinks, seeds, seen = nil, {}, {}
	for fluid, list in pairs(src) do seeds[fluid] = list end
	for _, s in ipairs(plan.pipe_sources) do
		if consumed[s.fluid] then
			if seen[s.fluid] then
				if not sinks then
					sinks = {}
					for i, sk in ipairs(plan.pipe_sinks) do sinks[i] = sk end
				end
				sinks[#sinks + 1] = { fluid = s.fluid, x = s.x, y = s.y,
					source = true }
			else
				seen[s.fluid] = true
				seeds[s.fluid] = { s }
			end
		end
	end
	return sinks or plan.pipe_sinks, seeds
end

-- the fluid's sink indices, in plan order
local function sink_indices(plan, fluid)
	local idx = {}
	for i, sk in ipairs(plan.pipe_sinks) do
		if sk.fluid == fluid then idx[#idx + 1] = i end
	end
	return idx
end

-- Prim step (DESIGN.md 3.6): the unconnected sink nearest the current
-- network - Manhattan distance to its nearest cell - is piped next; ties
-- break on plan order. Returns the entry's position in idx (removed).
local function nearest_sink(net, sinks, idx)
	local bi, bd
	for j = 1, #idx do
		local sk = sinks[idx[j]]
		local d = math.huge
		for k in pairs(net) do
			local nx, ny = k:match("^(-?%d+):(-?%d+)$")
			local dd = math.abs(sk.x - tonumber(nx))
				+ math.abs(sk.y - tonumber(ny))
			if dd < d then d = dd end
		end
		if not bd or d < bd
			or (d == bd and idx[j] < idx[bi]) then
			bd, bi = d, j
		end
	end
	return bi
end

-- lay a found chain (piper.route's commit; also the resumable route's)
local function commit_chain(params, w, net, friendly, res, chain)
	local pieces, spans = {}, {}
	local function add(x, y, dir)
		pieces[#pieces + 1] = { x = x, y = y, dir = dir }
	end
	for _, mv in ipairs(chain) do
		local x, y = mv.at:match("^(-?%d+):(-?%d+)$")
		x, y = tonumber(x), tonumber(y)
		if mv.move == "step" then
			add(x, y)
		else
			-- entrance beside the PREVIOUS node facing back at
			-- it; exit before the landing facing forward
			local s = mv.dir
			local ex = x - DX[s] * (mv.len - 1)
			local ey = y - DY[s] * (mv.len - 1)
			local xx, xy = x - DX[s], y - DY[s]
			add(ex, ey, OPP[s])
			add(xx, xy, s)
			-- protect the new buried span from pair stealing
			local axis = (s == 2 or s == 4) and "h" or "v"
			for i = 2, mv.len - 2 do
				spans[key(x - DX[s] * (mv.len - i),
					y - DY[s] * (mv.len - i))] = axis
			end
			add(x, y)
		end
	end
	local created = {}
	for _, p in ipairs(pieces) do
		local e = place(params.surface, params.force, p.dir and "pipe-to-ground" or "pipe",
			p.x, p.y, p.dir and DEF_DIR[p.dir], params.build)
		if not e then
			for _, placed in ipairs(created) do placed.destroy() end
			res.failed = res.failed + 1
			return false
		end
		created[#created + 1] = e
	end
	for _, p in ipairs(pieces) do
		local k = key(p.x, p.y)
		w.occ[k], net[k], friendly[k] = true, true, true
		w.pipe[k] = { kind = p.dir and "ug" or "pipe", dir = p.dir }
	end
	for k, axis in pairs(spans) do w.ugspan[k] = axis end
	res.piped = res.piped + #pieces
	return true
end

-- a chain may SELF-intersect: hop entrance/exit cells are
-- not Dijkstra nodes, so a later surface step can land on
-- one (a plain pipe over its own pipe-to-ground broke a
-- water main in half at scale) — and a hop's buried span
-- may cross an earlier same-axis piece of the same chain
-- (pair stealing). Validate; on conflict, block the cell
-- and re-search.
local function chain_conflict(chain, sink)
	local pieces = {} -- cell -> axis ("h"/"v") or "p" (plain)
	local spans = {}
	local function hit(x, y, what)
		local k = key(x, y)
		if pieces[k] then return k end
		if what ~= "p" and spans[k] == what then return k end
		pieces[k] = what
		return nil
	end
	for _, mv in ipairs(chain) do
		local x, y = mv.at:match("^(-?%d+):(-?%d+)$")
		x, y = tonumber(x), tonumber(y)
		if mv.move == "step" then
			local c = hit(x, y, "p")
			if c then return c end
		else
			local s2 = mv.dir
			local axis = (s2 == 2 or s2 == 4) and "h" or "v"
			local c = hit(x - DX[s2] * (mv.len - 1),
				y - DY[s2] * (mv.len - 1), axis)
				or hit(x - DX[s2], y - DY[s2], axis)
				or hit(x, y, "p")
			if c then return c end
			for i = 2, mv.len - 2 do
				local k = key(x - DX[s2] * (mv.len - i),
					y - DY[s2] * (mv.len - i))
				if pieces[k] == axis then return k end
				spans[k] = axis
			end
		end
	end
	return nil
end

-- piper.route{surface, force, area, plan, build, cand}
--   -> { piped, unpiped = {..}, failed, costs }
-- cand: compact candidate (nil = classic); failed counts pipe placements
-- that create_entity refused (observation only, both modes)
function piper.route(params)
	local plan = params.plan
	local res = { piped = 0, unpiped = {}, failed = 0 }
	local cand = params.cand
	local pname = (cand and cand.costs and cand.costs ~= "classic") and "tidy"
		or "classic"
	res.costs = pname
	if not plan.pipe_sinks[1] then return res end
	local w = scan(params)
	w.cfg = COSTS[pname]
	w.fast = params.fast -- the compact engine's builds: heap frontier

	-- sources per fluid
	local src = {}
	for _, s in ipairs(plan.pipe_sources) do
		local list = src[s.fluid] or {}
		list[#list + 1] = s
		src[s.fluid] = list
	end

	-- fluids in deterministic order
	local fluids, seen = {}, {}
	for _, s in ipairs(plan.pipe_sinks) do
		if not seen[s.fluid] then
			seen[s.fluid] = true
			fluids[#fluids + 1] = s.fluid
		end
	end
	table.sort(fluids)
	local all_sinks, seeds = join_sources(plan, src)
	src = seeds
	local pl = { pipe_sinks = all_sinks }

	for _, fluid in ipairs(fluids) do
		if not src[fluid] then
			res.unpiped[#res.unpiped + 1] = fluid .. " (no source header)"
		else
			local net = net_from(w, src[fluid])
			-- contact-allowed set: the network plus this fluid's sink
			-- stubs (grazing an unconnected sibling sink merely joins it)
			local friendly = {}
			for k in pairs(net) do friendly[k] = true end
			for _, sk in ipairs(pl.pipe_sinks) do
				if sk.fluid == fluid then
					friendly[key(sk.x, sk.y)] = true
				end
			end
			local function commit(chain)
				return commit_chain(params, w, net, friendly, res, chain)
			end
			local function pipe_sink(sk)
				if joins_net(w, net, sk.x, sk.y)
					or net[key(sk.x, sk.y)] then
					net[key(sk.x, sk.y)] = true -- already touching
				else
					local chain, tries = nil, 0
					local unblock = {}
					repeat
						chain = search(w, net, friendly, sk)
						local c = chain and chain_conflict(chain, sk)
						if c then
							-- forbid the collision cell and retry
							if not w.occ[c] then
								w.occ[c] = true
								unblock[#unblock + 1] = c
							end
							chain = nil
							tries = tries + 1
						else
							break
						end
					until tries > 5
					for _, c in ipairs(unblock) do w.occ[c] = nil end
					if chain and commit(chain) then
						net[key(sk.x, sk.y)] = true
					else
						res.unpiped[#res.unpiped + 1] = string.format(
							"%s to %d,%d", fluid, sk.x, sk.y)
					end
				end
			end
			if w.cfg.prim then
				-- tidy: the sink nearest the grown network first
				local idx = sink_indices(pl, fluid)
				while #idx > 0 do
					local j = nearest_sink(net, pl.pipe_sinks, idx)
					pipe_sink(pl.pipe_sinks[table.remove(idx, j)])
				end
			else
				for _, sk in ipairs(pl.pipe_sinks) do
					if sk.fluid == fluid then
						pipe_sink(sk)
					end
				end
			end
		end
	end
	return res
end


-- RESUMABLE ROUTE (stage S3, the compact engine's builds): piper.route as
-- an explicit state machine over its loops (the fluids, each fluid's
-- sinks, a sink's conflict retries) and the search in flight, with the
-- heap frontier (the same chains), so the compact job can stop after
-- `budget` frontier pops and go on in the next slice:
--   ps = piper.route_begin(params)
--   piper.route_step(params, ps, budget) -> true once done (ps.res is the
--       route's result), false when the budget ran out (call again)
-- ps is plain data: the scan's "x:y"-keyed maps, the fluid and sink in
-- progress, the search's frontier. Each chain is laid the moment it is
-- found, exactly as piper.route lays it; between slices those pipes stand
-- on the lab. ps.pops counts the frontier pops (the engine sizes its
-- slices with the classic reference's).
function piper.route_begin(params)
	local plan = params.plan
	local res = { piped = 0, unpiped = {}, failed = 0 }
	local cand = params.cand
	local pname = (cand and cand.costs and cand.costs ~= "classic") and "tidy"
		or "classic"
	res.costs = pname
	local ps = { res = res, pops = 0, fi = 0 }
	if not plan.pipe_sinks[1] then
		ps.done = true
		return ps
	end
	local w = scan(params)
	w.cfg = COSTS[pname]
	w.fast = true
	-- sources per fluid
	local src = {}
	for _, s in ipairs(plan.pipe_sources) do
		local list = src[s.fluid] or {}
		list[#list + 1] = s
		src[s.fluid] = list
	end
	-- fluids in deterministic order
	local fluids, seen = {}, {}
	for _, s in ipairs(plan.pipe_sinks) do
		if not seen[s.fluid] then
			seen[s.fluid] = true
			fluids[#fluids + 1] = s.fluid
		end
	end
	table.sort(fluids)
	local all_sinks, seeds = join_sources(plan, src)
	ps.w, ps.src, ps.fluids = w, seeds, fluids
	ps.pl = { pipe_sinks = all_sinks }
	return ps
end

function piper.route_step(params, ps, budget)
	if ps.done then return true end
	local plan = ps.pl -- the sink list, with any joined source headers
	local w, res = ps.w, ps.res
	local bud = { left = budget or math.huge, n = 0 }
	while true do
		local f = ps.f -- the fluid in progress
		if not f then
			ps.fi = ps.fi + 1
			local fluid = ps.fluids[ps.fi]
			if not fluid then
				ps.done = true
				ps.pops = ps.pops + bud.n
				return true
			end
			if not ps.src[fluid] then
				res.unpiped[#res.unpiped + 1] = fluid .. " (no source header)"
			else
				local net = net_from(w, ps.src[fluid])
				-- contact-allowed set: the network plus this fluid's sink
				-- stubs (grazing an unconnected sibling sink merely joins it)
				local friendly = {}
				for k in pairs(net) do friendly[k] = true end
				for _, sk in ipairs(plan.pipe_sinks) do
					if sk.fluid == fluid then
						friendly[key(sk.x, sk.y)] = true
					end
				end
				ps.f = { fluid = fluid, net = net, friendly = friendly,
					si = 0, idx = w.cfg.prim
						and sink_indices(plan, fluid) or nil }
			end
		elseif not f.sk then
			-- the fluid's next sink (plan order; tidy: nearest the network)
			local si
			if f.idx then
				local j = nearest_sink(f.net, plan.pipe_sinks, f.idx)
				si = j and table.remove(f.idx, j)
			else
				si = f.si + 1
				local sk = plan.pipe_sinks[si]
				while sk and sk.fluid ~= f.fluid do
					si = si + 1
					sk = plan.pipe_sinks[si]
				end
				f.si = si
			end
			local sk = si and plan.pipe_sinks[si]
			if not sk then
				ps.f = nil
			elseif joins_net(w, f.net, sk.x, sk.y) or f.net[key(sk.x, sk.y)] then
				f.net[key(sk.x, sk.y)] = true -- already touching
			else
				f.sk, f.tries, f.unblock = si, 0, {}
			end
		else
			-- the sink in flight: its search, then piper.route's retries
			-- (a conflict cell blocked, at most 5 more searches)
			local sk = plan.pipe_sinks[f.sk]
			local chain = search(w, f.net, f.friendly, sk, bud, f)
			if chain == SUSPEND then
				ps.pops = ps.pops + bud.n
				return false
			end
			local c = chain and chain_conflict(chain, sk)
			local finished = true
			if c then
				-- forbid the collision cell and retry
				if not w.occ[c] then
					w.occ[c] = true
					f.unblock[#f.unblock + 1] = c
				end
				chain = nil
				f.tries = f.tries + 1
				if f.tries <= 5 then finished = false end
			end
			if finished then
				for _, c2 in ipairs(f.unblock) do w.occ[c2] = nil end
				if chain and commit_chain(params, w, f.net, f.friendly, res, chain) then
					f.net[key(sk.x, sk.y)] = true
				else
					res.unpiped[#res.unpiped + 1] = string.format(
						"%s to %d,%d", f.fluid, sk.x, sk.y)
				end
				f.sk, f.tries, f.unblock = nil, nil, nil
			end
		end
	end
end

return piper
