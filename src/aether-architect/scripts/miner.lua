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
-- With one row on each side, drills can feed the collector directly.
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

function miner.geometry(step, ctx)
	local drill = prototypes.entity[step.machine]
	local D, H = protos.footprint(drill)
	local drop = drill.vector_to_place_result
	-- Align opposite drills to one belt using the prototype's north-facing drop tile.
	if not drop then error("unsupported-mine-output: " .. step.machine, 0) end
	local offset = drop[1]
	local forward, back = math.floor(H / 2 - drop[2]), -math.floor(H / 2 + drop[2])
	if forward < H or back < 1 or math.abs(offset) >= D / 2 then
		error("unsupported-mine-output: " .. step.machine, 0)
	end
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
	-- Balance aspect ratio and occupied area, including incomplete columns.
	local _, reach = pole_stats(ctx.pole)
	local best, score
	for columns = 1, math.ceil(m / 4) do
		local pairs = math.ceil(m / (4 * columns))
		local direct = pairs == 1
		local pitch = direct and 2 * D + 1 or forward + back + H + 1
		local band_h = direct and forward + back + H or 2 * pairs * D + 1
		if n == 1 then band_h = forward + 1 end
		local cols = math.ceil(m / (4 * pairs))
		local right = m - (cols - 1) * 4 * pairs > 2
		local last_gap = right and cols or cols - 1
		local relay = ctx.pole ~= nil and last_gap > 0 and pitch > reach
		local w = right and cols * pitch + 1 or (cols - 1) * pitch + (direct and D or forward) + 2
		local h = bands * band_h + (relay and 1 or 0)
		local cost = math.max(w, h) / math.min(w, h) + w * h / (n * D * H)
		if not score or cost < score then
			score = cost
			best = {D = D, H = H, forward = forward, back = back, offset = offset,
				pitch = pitch, direct = direct, cols = cols, pairs = pairs, last_gap = last_gap,
				bands = bands, per_band = per_band, band_h = band_h,
				width = w, height = h, relay_row = relay}
		end
	end
	return best
end

-- Resume at a column or a pole. Only counters and placement results cross ticks.
function miner.stamp(params, state, budget)
	local surface, force, step = params.surface, params.force, params.step
	local belt, pole, g = params.belt_set.belt, params.pole, state.geometry
	-- Saved square fields from earlier builds have only D.
	local D, H = g.D, g.H or g.D
	local forward, back, offset = g.forward or D, g.back or 1, g.offset or 0
	local middle = g.direct and forward or g.pairs * D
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
			if name == step.machine then out.drills = out.drills + 1 end
		else
			out.failed = out.failed + 1
		end
	end

	for b = state.band or 1, g.bands do
		local cy = y0 + (b - 1) * g.band_h + middle
		for c = state.column or 1, g.cols do
			local x = x0 + (c - 1) * g.pitch + 1
			local bx, top, bottom = x + forward, cy, cy
			-- Alternate halves within each side, filling the nearest slots first.
			local n = math.min(4 * g.pairs, g.per_band[b] - (c - 1) * 4 * g.pairs)
			if n <= 0 then break end
			for i = 0, n - 1 do
				local left, above = i % 4 < 2, i % 2 == 0
				if g.direct then
					put(step.machine, x + (left and 0.5 or 1.5) * D,
						cy + (above and -forward or back) + H / 2, above and SOUTH or NORTH)
				else
					local dy = (math.floor(i / 4) + 0.5) * D
					local y = cy + (above and -dy or dy + 1)
					put(step.machine, (left and x or bx + back) + H / 2, y, left and EAST or WEST)
					local drop_y = math.floor(y + (left and offset or -offset))
					top, bottom = math.min(top, drop_y), math.max(bottom, drop_y)
				end
			end
			for y = top, cy - 1 do put(belt, bx + 0.5, y + 0.5, SOUTH) end
			for y = cy + 1, bottom do put(belt, bx + 0.5, y + 0.5, NORTH) end
			if out.placed + out.failed >= limit then
				state.band, state.column = b, c + 1
				return
			end
		end
		local last = x0 + g.width - 1
		local first = forward
		if g.direct then
			local shift = g.per_band[b] > 1 and math.abs(offset) or offset
			first = math.floor(D / 2 - shift)
		end
		for x = state.collector_x or x0 + 1 + first, last do
			if out.placed + out.failed >= limit then
				state.band, state.column, state.collector_x = b, g.cols + 1, x
				return
			end
			put(belt, x + 0.5, cy + 0.5, EAST)
		end
		state.collector_x = nil
		out.exits[#out.exits + 1] = { x = last, y = cy }
		state.band, state.column = b + 1, nil
		if out.placed + out.failed >= limit then return end
	end

	if pole then
		local supply, wire = pole_stats(pole)
		local row_h = g.direct and H or D
		local step_y = math.max(1, math.min(wire - 1, 2 * supply + row_h - 1))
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
				if (at - y0) % g.band_h == middle then at = at + 1 end
				put(pole, px + 0.5, math.min(at, y_end) + 0.5)
				if at + supply >= y_end - row_h + 1 or at >= y_end then break end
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
