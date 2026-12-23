-- Build drill-field blueprints for mined resources such as iron ore or coal.
--
-- Arrange drill columns in a roughly square field sized for the target rate:
--
--   G DDD B DDD G DDD B DDD G      G  pole lane (poles every few rows)
--   G D>D v D<D G D>D v D<D G      D  drill, facing the column belt
--   G DDD v DDD G DDD v DDD G      B  column belt
--   G DDD B DDD G DDD B DDD G
--   G =====>=========>======>  <- collector, exits east (one per band)
--   G DDD B DDD G DDD B DDD G
--   G D>D ^ D<D G D>D ^ D<D G
--   G DDD ^ DDD G DDD ^ DDD G
--
-- Each column belt runs TOWARD the collector from both halves. A belt ending
-- in the side of another collapses both its lanes onto the target's near
-- lane, so the upper half fills the collector's north lane and the lower
-- half its south lane: one full belt out, both lanes used. A field bigger
-- than one belt stacks BANDS (half, collector, half), one exit belt each.
--
-- Place poles between drill columns. When the columns are too far apart,
-- a row of poles along the top connects them.

local protos = require("scripts.protos")

local miner = {}

local NORTH, EAST, SOUTH, WEST = 0, 4, 8, 12

local function pole_stats(pole)
	local p = pole and prototypes.entity[pole]
	local ok_s, supply = pcall(function() return p.get_supply_area_distance() end)
	local ok_w, reach = pcall(function() return p.get_max_wire_distance() end)
	return math.floor(ok_s and supply or 2.5), math.floor(ok_w and reach or 7.5)
end

-- The field's shape for `step` (a solver "mine" step):
--   { D, pitch, cols, pairs (per half, per column), bands, per_band = drills
--     placed in each band, band_h, width, height, relay_row = bool }
-- ctx: { belt_ips, pole }
function miner.geometry(step, ctx)
	local D = protos.footprint(prototypes.entity[step.machine])
	local pitch = 2 * D + 2 -- gap + drill + belt + drill
	local n = step.count
	-- A drill can fill only its collector lane. Do not stamp a stale plan priced above it.
	local lane = ctx.belt_ips / 2
	local load = step.lane_load or step.per_drill
	if not (step.per_drill > 0 and step.per_drill <= load and load <= lane + 1e-9) then
		error("unsupported-mine-lane: " .. step.item, 0)
	end
	local per_lane = math.max(1, math.floor(lane / load + 1e-6))
	-- drills per band: two halves of `per_lane` drills each
	local bands = math.max(1, math.ceil(n / (2 * per_lane)))
	local per_band = {}
	for b = 1, bands do
		per_band[b] = math.floor(n / bands) + ((b <= n % bands) and 1 or 0)
	end
	local m = per_band[1] -- the biggest band sets the grid
	-- pick columns x pairs (4 drill slots each) as square as possible.
	-- Lanes need no constraint here: the band holds <= 2*per_lane drills
	-- and stamp alternates halves, so neither half exceeds per_lane
	local best
	for cols = 1, m do
		local pairs = math.ceil(m / (4 * cols))
		local w = cols * pitch + 2
		local h = bands * (2 * pairs * D + 1)
		local waste = 4 * pairs * cols - m
		local score = math.max(w, h) / math.min(w, h) + waste / m
		if not best or score < best.score then
			best = { cols = cols, pairs = pairs, score = score }
		end
	end
	-- Empty columns add long belts and entire chains of unused poles.
	local slots = 4 * best.pairs
	local cols = math.ceil(m / slots)
	local last_gap = cols - 1
	if m - last_gap * slots > 2 then last_gap = cols end
	local _, reach = pole_stats(ctx.pole)
	local relay_row = ctx.pole ~= nil and last_gap > 0 and pitch > reach
	local band_h = 2 * best.pairs * D + 1
	return {
		D = D, pitch = pitch, cols = cols, pairs = best.pairs, last_gap = last_gap,
		bands = bands, per_band = per_band, band_h = band_h,
		width = cols * pitch + 2,
		height = bands * band_h + (relay_row and 1 or 0),
		relay_row = relay_row,
	}
end

-- Resume at a column or a pole. Only counters and placement results cross ticks.
function miner.stamp(params, state, budget)
	local surface, force, step = params.surface, params.force, params.step
	local belt, pole, g = params.belt_set.belt, params.pole, state.geometry
	local D = g.D
	local x0 = math.floor(params.area.left_top.x)
	local y0 = math.floor(params.area.left_top.y) + (g.relay_row and 1 or 0)
	local real = params.build == "real"
	local out = state.field
	local limit = budget and out.placed + out.failed + budget or math.huge

	local function put(name, x, y, dir)
		local args = { name = name, position = { x, y }, direction = dir,
			force = force }
		if not real then
			args.inner_name, args.name = name, "entity-ghost"
		end
		local ok, e = pcall(surface.create_entity, args)
		if ok and e then
			out.placed = out.placed + 1
		else
			out.failed = out.failed + 1
		end
		return ok and e
	end

	for b = state.band or 1, g.bands do
		local cy = y0 + (b - 1) * g.band_h + g.pairs * D
		for c = state.column or 1, g.cols do
			local bx = x0 + (c - 1) * g.pitch + 1 + D
			-- Alternate halves within each side, filling the nearest slots first.
			local n = math.min(4 * g.pairs, g.per_band[b] - (c - 1) * 4 * g.pairs)
			if n <= 0 then break end
			for i = 0, n - 1 do
				local pair = math.floor(i / 4) + 1
				local left = i % 4 < 2
				local dx = left and bx - D or bx + 1
				local dy = i % 2 == 0 and cy - pair * D or cy + 1 + (pair - 1) * D
				put(step.machine, dx + D / 2, dy + D / 2, left and EAST or WEST)
				out.drills = out.drills + 1
			end
			for y = cy - math.ceil(n / 4) * D, cy - 1 do put(belt, bx + 0.5, y + 0.5, SOUTH) end
			for y = cy + 1, cy + math.ceil((n - 1) / 4) * D do put(belt, bx + 0.5, y + 0.5, NORTH) end
			if out.placed + out.failed >= limit then
				state.band, state.column = b, c + 1
				return
			end
		end
		local last = x0 + g.width - 1
		for x = x0 + 1 + D, last do put(belt, x + 0.5, cy + 0.5, EAST) end
		out.exits[#out.exits + 1] = { x = last, y = cy }
		state.band, state.column = b + 1, nil
		if out.placed + out.failed >= limit then return end
	end

	if pole then
		local supply, wire = pole_stats(pole)
		local step_y = math.max(1, math.min(wire - 1, 2 * supply + D - 1))
		local y_end = y0 + g.bands * g.band_h - 1
		for c = state.pole_column or 0, g.last_gap do
			local px = x0 + c * g.pitch
			local py = state.pole_y or y0 + 1
			while true do
				if out.placed + out.failed >= limit then
					state.pole_column, state.pole_y = c, py
					return
				end
				local at = py
				if (at - y0) % g.band_h == g.pairs * D then at = at + 1 end
				put(pole, px + 0.5, math.min(at, y_end) + 0.5)
				if at + supply >= y_end - D + 1 or at >= y_end then break end
				py = at + step_y
			end
			state.pole_y = nil
		end
		if g.relay_row then
			-- top relay row: the gap-column heads plus evenly spaced
			-- relays between them, every hop within wire reach
			local ry = y0 - 1
			local hops = math.ceil(g.pitch / (wire - 1))
			for c = 0, g.last_gap do
				local px = x0 + c * g.pitch
				put(pole, px + 0.5, ry + 0.5)
				if c < g.last_gap then
					for h = 1, hops - 1 do
						put(pole, px + math.floor(h * g.pitch / hops) + 0.5, ry + 0.5)
					end
				end
			end
		end
	end

	out.rate = out.drills * step.per_drill
	return out
end

return miner
