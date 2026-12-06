-- Layout metrics of a stamped plan: area A, tidiness T (0-100, higher is
-- tidier) with its six terms, the legacy ratio L (lower is tidier) and the
-- density rho. Definitions: autoprint_fork/DESIGN.md sections 1.2-1.3.
--
--   metrics.compute{ surface, area, blocked, routes, pipes, global_power, pole }
--
-- This is the ONE implementation. The compact engine calls it in-mod and
-- the test harness requires it across mods
-- (require("__autoprint-fixed__/scripts/metrics")). It only READS entities;
-- nothing on the classic build path calls it. No requires, so the cross-mod
-- require needs nothing else from this mod.
--
-- Inputs:
--   surface       the surface the plan was stamped on
--   area          the plan area (BoundingBox)
--   blocked       plan.blocked: { {x =, y =}, ... }, every tile the layout
--                 stamped. A belt or pipe entity on any OTHER tile was placed
--                 by the router or the piper: it is "routed"
--   routes        router result (routed, merged), optional
--   pipes         piper result (piped), optional
--   global_power  the plan surface has a global electric network
--   pole          pole prototype name (supply distance); optional, else the
--                 first pole found
-- Output: { A, real_w, real_h, W, H, plan_area, rho, T, S_route, S_line,
--   S_pipe, S_pole, S_sym, S_edge, L, n = { the counts behind each term } }

local metrics = {}

-- never part of a plan (same list as the harness's util.IGNORED)
local IGNORED = {
	["resource"] = true, ["item-entity"] = true, ["character"] = true,
	["corpse"] = true, ["character-corpse"] = true, ["highlight-box"] = true,
	["item-request-proxy"] = true, ["tile-ghost"] = true, ["explosion"] = true,
	["particle-source"] = true, ["smoke-with-trigger"] = true,
	["deconstructible-tile-proxy"] = true, ["fire"] = true, ["sticker"] = true,
	["projectile"] = true, ["speech-bubble"] = true, ["asteroid"] = true,
	["asteroid-chunk"] = true,
}
-- belt-like entities for T (DESIGN 1.3)
local BELT = { ["transport-belt"] = true, ["underground-belt"] = true, ["splitter"] = true }
-- the harness's legacy ratio L counts every belt-ish piece except loaders
local BELT_L = { ["transport-belt"] = true, ["underground-belt"] = true,
	["splitter"] = true, ["lane-splitter"] = true, ["linked-belt"] = true }
local PIPE = { ["pipe"] = true, ["pipe-to-ground"] = true }
local CRAFTER = { ["assembling-machine"] = true, ["furnace"] = true, ["rocket-silo"] = true }

local W_ROUTE, W_LINE, W_PIPE, W_POLE, W_SYM, W_EDGE = 0.25, 0.15, 0.10, 0.15, 0.15, 0.20

-- tile keys are numbers, not "x:y" strings: building a string from two
-- numbers per probe made the S_edge flood fill the slowest part of the
-- compact engine's evaluations. A bijection for |x|, |y| < 2^21, exact in a
-- double, so every map below holds the same tiles as before
local function key(x, y) return (x + 2097152) * 4194304 + (y + 2097152) end

-- tiles covered by a bounding box (inclusive integer ranges)
local function box_tiles(bb)
	return math.floor(bb.left_top.x + 0.01), math.floor(bb.left_top.y + 0.01),
		math.ceil(bb.right_bottom.x - 0.01) - 1, math.ceil(bb.right_bottom.y - 0.01) - 1
end

local function tile_of(e)
	return math.floor(e.position.x), math.floor(e.position.y)
end

-- unit vector of a cardinal direction (nil for anything else)
local function dir_vec(d)
	local D = defines.direction
	if d == D.north then return 0, -1 end
	if d == D.east then return 1, 0 end
	if d == D.south then return 0, 1 end
	if d == D.west then return -1, 0 end
	return nil
end

local function round(x, n)
	local m = 10 ^ (n or 4)
	return math.floor(x * m + 0.5) / m
end

local function sign(v)
	if v > 0.01 then return 1 elseif v < -0.01 then return -1 end
	return 0
end

local function pipe_connections(e)
	local ok, conns = pcall(e.get_fluid_box_pipe_connections, 1)
	if ok and conns then return conns end
	ok, conns = pcall(function() return e.fluidbox.get_pipe_connections(1) end)
	return ok and conns or {}
end

local function supply_distance(proto)
	if not proto then return 3 end
	local ok, d = pcall(function() return proto.get_supply_area_distance() end)
	if not (ok and d) then
		ok, d = pcall(function() return proto.supply_area_distance end)
	end
	return math.floor((ok and d) or 3.5)
end

local function is_consumer(e)
	if e.type == "electric-pole" or e.type == "electric-energy-interface" then
		return false
	end
	local ok, src = pcall(function() return e.prototype.electric_energy_source_prototype end)
	return ok and src ~= nil
end

local function recipe_name(e)
	local ok, r = pcall(e.get_recipe)
	if ok and r then return r.name end
	return "?" .. e.name -- no recipe set: machines of one name count as one recipe
end

function metrics.compute(a)
	local surface, area = a.surface, a.area
	-- is_consumer depends on the prototype only: once per entity name
	local consumer_of = {}
	local function consumer(e)
		local v = consumer_of[e.name]
		if v == nil then
			v = is_consumer(e)
			consumer_of[e.name] = v
		end
		return v
	end
	local ents = {}
	for _, e in pairs(surface.find_entities_filtered{ area = area }) do
		if e.valid and not IGNORED[e.type] then ents[#ents + 1] = e end
	end
	local blocked = {}
	for _, c in ipairs(a.blocked or {}) do blocked[key(c.x, c.y)] = true end
	local function routed(e)
		local x, y = tile_of(e)
		return not blocked[key(x, y)]
	end

	-- occupancy and the real entity bounding box (exactly harness static.lua)
	local occ, belt_tile = {}, {}
	local minx, miny, maxx, maxy
	for _, e in ipairs(ents) do
		local bb = e.bounding_box
		minx = math.min(minx or bb.left_top.x, bb.left_top.x)
		miny = math.min(miny or bb.left_top.y, bb.left_top.y)
		maxx = math.max(maxx or bb.right_bottom.x, bb.right_bottom.x)
		maxy = math.max(maxy or bb.right_bottom.y, bb.right_bottom.y)
		local x0, y0, x1, y1 = box_tiles(bb)
		for x = x0, x1 do
			for y = y0, y1 do occ[key(x, y)] = true end
		end
		if e.type == "transport-belt" or e.type == "underground-belt" then
			local tx, ty = tile_of(e)
			belt_tile[key(tx, ty)] = true
		end
	end
	local real_w = minx and (math.ceil(maxx - 0.01) - math.floor(minx + 0.01)) or 0
	local real_h = miny and (math.ceil(maxy - 0.01) - math.floor(miny + 0.01)) or 0
	local A = real_w * real_h

	-- inventory
	local n_routed_belts, n_routed_L, l_ug, l_spl = 0, 0, 0, 0
	local turns = 0
	local line_at, pieces = {}, {}
	local ug_inputs, splitters = {}, {}
	local plain_pipes, ptgs = {}, {}
	local crafters, poles, consumers = {}, {}, {}
	local machine_tiles = 0
	for _, e in ipairs(ents) do
		local t = e.type
		local is_routed = (BELT_L[t] or PIPE[t]) and routed(e)
		if BELT_L[t] and is_routed then
			n_routed_L = n_routed_L + 1
			if t == "underground-belt" then l_ug = l_ug + 1 end
			if t == "splitter" then l_spl = l_spl + 1 end
		end
		if BELT[t] and is_routed then
			n_routed_belts = n_routed_belts + 1
			local straight = true
			if t == "transport-belt" then
				local ok, shape = pcall(function() return e.belt_shape end)
				if ok and shape and shape ~= "straight" then
					turns = turns + 1
					straight = false
				end
			end
			if t == "splitter" then
				splitters[#splitters + 1] = e
			elseif straight then
				local x, y = tile_of(e)
				local p = { e = e, x = x, y = y, dir = e.direction,
					ug = t == "underground-belt" and e.belt_to_ground_type or nil }
				line_at[key(x, y)] = p
				pieces[#pieces + 1] = p
				if p.ug == "input" then ug_inputs[#ug_inputs + 1] = e end
			end
		end
		if PIPE[t] and is_routed then
			if t == "pipe" then plain_pipes[#plain_pipes + 1] = e else ptgs[#ptgs + 1] = e end
		end
		if CRAFTER[t] then crafters[#crafters + 1] = e end
		if CRAFTER[t] or t == "mining-drill" then
			machine_tiles = machine_tiles + (e.tile_width or 1) * (e.tile_height or 1)
		end
		if t == "electric-pole" then poles[#poles + 1] = e end
		if consumer(e) then consumers[#consumers + 1] = e end
	end

	-- S_route ---------------------------------------------------------------
	local R = ((a.routes and a.routes.routed) or 0) + ((a.routes and a.routes.merged) or 0)
	local ugX, ugG = 0, 0
	for _, e in ipairs(ug_inputs) do
		local n = e.underground_belt_neighbour
		if n and n.valid then
			local x0, y0 = tile_of(e)
			local x1, y1 = tile_of(n)
			local crossing = false
			if x0 == x1 then
				for y = math.min(y0, y1) + 1, math.max(y0, y1) - 1 do
					if occ[key(x0, y)] then crossing = true break end
				end
			elseif y0 == y1 then
				for x = math.min(x0, x1) + 1, math.max(x0, x1) - 1 do
					if occ[key(x, y0)] then crossing = true break end
				end
			end
			if crossing then ugX = ugX + 1 else ugG = ugG + 1 end
		end
	end
	-- splitters on one flow axis (a comb or a track) are aligned
	local axis_count = {}
	local function axis_key(e)
		local dx = dir_vec(e.direction)
		local coord = (dx == 0) and e.position.x or e.position.y
		return e.direction .. "|" .. round(coord, 2)
	end
	for _, e in ipairs(splitters) do
		local k = axis_key(e)
		axis_count[k] = (axis_count[k] or 0) + 1
	end
	local splA, splO = 0, 0
	for _, e in ipairs(splitters) do
		if axis_count[axis_key(e)] >= 2 then splA = splA + 1 else splO = splO + 1 end
	end
	local E = math.max(0, turns - 2 * R) + 0.5 * ugX + 2 * ugG + 0.5 * splA + 3 * splO
	local S_route = (R > 0) and R / (R + E) or 1

	-- S_line: routed belt pieces in straight runs of >= 4 ---------------------
	local function next_of(p)
		if p.ug == "input" then
			local n = p.e.underground_belt_neighbour
			if not (n and n.valid) then return nil end
			local q = line_at[key(tile_of(n))]
			return (q and q.dir == p.dir) and q or nil
		end
		local dx, dy = dir_vec(p.dir)
		if not dx then return nil end
		local q = line_at[key(p.x + dx, p.y + dy)]
		-- an underground exit is closed at the back: nothing feeds into it
		if q and q.dir == p.dir and q.ug ~= "output" then return q end
		return nil
	end
	local has_prev = {}
	for _, p in ipairs(pieces) do
		local q = next_of(p)
		if q then has_prev[q] = true end
	end
	local seen, in_line = {}, 0
	local function walk(p)
		local run = {}
		while p and not seen[p] do
			seen[p] = true
			run[#run + 1] = p
			p = next_of(p)
		end
		if #run >= 4 then in_line = in_line + #run end
	end
	for _, p in ipairs(pieces) do
		if not has_prev[p] then walk(p) end
	end
	for _, p in ipairs(pieces) do
		if not seen[p] then walk(p) end -- loops: no head
	end
	local S_line = (n_routed_belts > 0) and in_line / n_routed_belts or 1

	-- S_pipe ------------------------------------------------------------------
	local Rp = (a.pipes and a.pipes.piped) or 0
	local pipe_turns, ptgG = 0, 0
	for _, e in ipairs(plain_pipes) do
		local ex, ey = tile_of(e)
		local vecs = {}
		for _, c in ipairs(pipe_connections(e)) do
			if c.target and c.target_position then
				vecs[#vecs + 1] = { sign(math.floor(c.target_position.x) - ex),
					sign(math.floor(c.target_position.y) - ey) }
			end
		end
		if #vecs == 2 and not (vecs[1][1] == -vecs[2][1] and vecs[1][2] == -vecs[2][2]) then
			pipe_turns = pipe_turns + 1
		end
	end
	local pair_seen = {}
	for _, e in ipairs(ptgs) do
		for _, c in ipairs(pipe_connections(e)) do
			local o = c.target
			if c.connection_type == "underground" and o and o.valid then
				local u1, u2 = e.unit_number or 0, o.unit_number or 0
				local pk = math.min(u1, u2) .. "-" .. math.max(u1, u2)
				if not pair_seen[pk] then
					pair_seen[pk] = true
					local x0, y0 = tile_of(e)
					local x1, y1 = tile_of(o)
					local empty = true
					if x0 == x1 then
						for y = math.min(y0, y1) + 1, math.max(y0, y1) - 1 do
							if occ[key(x0, y)] then empty = false break end
						end
					else
						for x = math.min(x0, x1) + 1, math.max(x0, x1) - 1 do
							if occ[key(x, y0)] then empty = false break end
						end
					end
					if empty then ptgG = ptgG + 1 end
				end
			end
		end
	end
	local S_pipe = (Rp > 0) and Rp / (Rp + pipe_turns + 2 * ptgG) or 1

	-- S_pole ------------------------------------------------------------------
	local P = #poles
	local P_row, P_lb = 0, 0
	local S_pole = 1
	if not a.global_power and P > 0 then
		local rows = {}
		for _, e in ipairs(poles) do
			local k = tostring(round(e.position.y, 2))
			rows[k] = rows[k] or {}
			table.insert(rows[k], e.position.x)
		end
		for _, xs in pairs(rows) do
			if #xs >= 3 then
				table.sort(xs)
				local freq, mode = {}, nil
				for i = 2, #xs do
					local g = round(xs[i] - xs[i - 1], 2)
					freq[g] = (freq[g] or 0) + 1
				end
				for g, n in pairs(freq) do
					if not mode or n > freq[mode] or (n == freq[mode] and g < mode) then mode = g end
				end
				local run = 1
				for i = 2, #xs + 1 do
					if i <= #xs and round(xs[i] - xs[i - 1], 2) == mode then
						run = run + 1
					else
						if run >= 3 then P_row = P_row + run end
						run = 1
					end
				end
			end
		end
		local proto = a.pole and prototypes.entity[a.pole] or poles[1].prototype
		local s = supply_distance(proto)
		local cx0, cy0, cx1, cy1
		for _, e in ipairs(consumers) do
			local x0, y0, x1, y1 = box_tiles(e.bounding_box)
			cx0 = math.min(cx0 or x0, x0)
			cy0 = math.min(cy0 or y0, y0)
			cx1 = math.max(cx1 or x1, x1)
			cy1 = math.max(cy1 or y1, y1)
		end
		if cx0 then
			local Wp, Hp = cx1 - cx0 + 1, cy1 - cy0 + 1
			P_lb = math.ceil(Wp / (2 * s + 1)) * math.ceil(Hp / (2 * s + 1))
		end
		S_pole = (P_row / P) * math.min(1, P_lb / P)
	end

	-- S_sym -------------------------------------------------------------------
	local M, sym = #crafters, 0
	local info = {}
	for i, e in ipairs(crafters) do
		info[i] = { r = recipe_name(e), x = e.position.x, y = e.position.y,
			w = e.tile_width or 1, h = e.tile_height or 1 }
	end
	for i, m in ipairs(info) do
		local w = 0
		for j, o in ipairs(info) do
			if i ~= j and o.r == m.r then
				local dx, dy = o.x - m.x, o.y - m.y
				if math.abs(dx) < 0.01 and math.abs(dy) > 0.01 and math.abs(dy) <= 2 * m.h + 4 then
					-- mirrored across a shared output belt between them
					local my = (m.y + o.y) / 2
					if belt_tile[key(math.floor(m.x), math.floor(my))] then
						w = 1
						break
					end
				end
				if math.abs(dy) < 0.01 and math.abs(dx) >= m.w - 0.01 and math.abs(dx) <= m.w + 3.01 then
					w = math.max(w, 0.5) -- one pitch away in the same row
				end
			end
		end
		sym = sym + w
	end
	local S_sym = (M > 0) and sym / M or 1

	-- S_edge: empty tiles of the bbox reachable from its border ---------------
	local notch = 0
	if A > 0 then
		local X0, Y0 = math.floor(minx + 0.01), math.floor(miny + 0.01)
		local X1, Y1 = X0 + real_w - 1, Y0 + real_h - 1
		local seen_t, q = {}, {}
		local function push(x, y)
			local k = key(x, y)
			if not occ[k] and not seen_t[k] then
				seen_t[k] = true
				q[#q + 1] = { x, y }
			end
		end
		for x = X0, X1 do push(x, Y0) push(x, Y1) end
		for y = Y0, Y1 do push(X0, y) push(X1, y) end
		local head = 1
		while head <= #q do
			local c = q[head]
			head = head + 1
			notch = notch + 1
			local x, y = c[1], c[2]
			if x > X0 then push(x - 1, y) end
			if x < X1 then push(x + 1, y) end
			if y > Y0 then push(x, y - 1) end
			if y < Y1 then push(x, y + 1) end
		end
	end
	local S_edge = (A > 0) and 1 - notch / A or 1

	local T = 100 * (W_ROUTE * S_route + W_LINE * S_line + W_PIPE * S_pipe
		+ W_POLE * S_pole + W_SYM * S_sym + W_EDGE * S_edge)
	local L = (n_routed_L > 0) and (turns + 2 * l_ug + 3 * l_spl) / n_routed_L or 0
	local W = math.ceil(area.right_bottom.x) - math.floor(area.left_top.x)
	local H = math.ceil(area.right_bottom.y) - math.floor(area.left_top.y)
	return {
		A = A, real_w = real_w, real_h = real_h, W = W, H = H, plan_area = W * H,
		rho = (A > 0) and round(machine_tiles / A) or 0,
		T = round(T, 2),
		S_route = round(S_route), S_line = round(S_line), S_pipe = round(S_pipe),
		S_pole = round(S_pole), S_sym = round(S_sym), S_edge = round(S_edge),
		L = round(L),
		n = { R = R, turns = turns, ugX = ugX, ugG = ugG, splA = splA, splO = splO,
			routed_belts = n_routed_belts, line_belts = in_line,
			Rp = Rp, pipe_turns = pipe_turns, ptgG = ptgG,
			poles = P, poles_in_rows = P_row, poles_lb = P_lb,
			machines = M, sym = sym, notch = notch, machine_tiles = machine_tiles },
	}
end

return metrics
