-- Reserve and route heat inlets on cold surfaces, then check coverage.
local protos = require("scripts.protos")
local heat = {}

local vectors = {
	{x = 0, y = -1, dir = defines.direction.north},
	{x = 1, y = 0, dir = defines.direction.east},
	{x = 0, y = 1, dir = defines.direction.south},
	{x = -1, y = 0, dir = defines.direction.west},
}

local function key(x, y)
	return x .. ":" .. y
end

function heat.required(surface)
	return surface and surface.planet and surface.planet.prototype.entities_require_heating
end

local function pipe_for(surface, force)
	local buildable = protos.buildable_items(force)
	local names = {}
	for name, p in pairs(prototypes.get_entity_filtered{{filter = "type", type = "heat-pipe"}}) do
		local ends = {}
		for _, c in ipairs(p.heat_buffer_prototype.connections) do
			if (c.position.x or c.position[1]) == 0 and (c.position.y or c.position[2]) == 0 then ends[c.direction] = true end
		end
		if protos.is_buildable(p, buildable) and p.tile_width == 1 and p.tile_height == 1 and p.heating_energy == 0
			and ends[0] and ends[4] and ends[8] and ends[12]
			and protos.conditions_ok(p.surface_conditions, surface) then
			names[#names + 1] = name
		end
	end
	table.sort(names)
	return prototypes.entity[names[1] or ""]
end

local function footprint(e)
	local b = e.bounding_box
	return math.floor(b.left_top.x), math.floor(b.left_top.y),
		math.ceil(b.right_bottom.x) - 1, math.ceil(b.right_bottom.y) - 1
end

local function inspect(surface, area, force)
	local occupied, demands = {}, {}
	local bounds = {x0 = math.huge, y0 = math.huge, x1 = -math.huge, y1 = -math.huge}
	for _, e in ipairs(surface.find_entities_filtered{area = area, force = force}) do
		local x0, y0, x1, y1 = footprint(e)
		for y = y0, y1 do
			for x = x0, x1 do occupied[key(x, y)] = e end
		end
		bounds.x0, bounds.y0 = math.min(bounds.x0, x0), math.min(bounds.y0, y0)
		bounds.x1, bounds.y1 = math.max(bounds.x1, x1), math.max(bounds.y1, y1)
		if e.prototype.heating_energy > 0 then demands[#demands + 1] = e end
	end
	return occupied, demands, bounds
end

local function contacts(e, visit)
	local x0, y0, x1, y1 = footprint(e)
	for x = x0 - 1, x1 + 1 do visit(x, y0 - 1); visit(x, y1 + 1) end
	for y = y0, y1 do visit(x0 - 1, y); visit(x1 + 1, y) end
end

local function approaches(plan)
	local cells = {}
	local function protect(p, direction)
		for _, v in ipairs(vectors) do
			if v.dir == direction then
				for i = 1, 2 do cells[key(p.x + i * v.x, p.y + i * v.y)] = true end
			end
		end
	end
	for _, p in ipairs(plan.supply_ports or {}) do protect(p, (p.direction + 8) % 16) end
	for _, p in ipairs(plan.fluid_exports or {}) do protect(p, defines.direction.north) end
	for _, outlets in ipairs({plan.item_exports or {}, plan.waste_ports or {}}) do
		for _, p in ipairs(outlets) do protect(p, (p.direction + 8) % 16) end
	end
	return cells
end

-- Reserve a tile when a machine has only one place left for a heat pipe.
-- Plan the full heating network after placing the output controls.
function heat.reserve(surface, area, force, plan)
	local occupied, demands = inspect(surface, area, force)
	local forbidden = approaches(plan)
	local reserved = {}
	for _, cell in ipairs(plan.heat_reserved or {}) do reserved[key(cell.x, cell.y)] = true end
	for _, cell in ipairs(plan.blocked) do forbidden[key(cell.x, cell.y)] = true end
	for _, e in ipairs(demands) do
		local count, last = 0, nil
		contacts(e, function(x, y)
			local k = key(x, y)
			if not occupied[k] and not forbidden[k] then
				count, last = count + 1, {x = x, y = y}
			end
		end)
		if count == 1 and last and not reserved[key(last.x, last.y)] then
			reserved[key(last.x, last.y)] = true
			plan.blocked[#plan.blocked + 1] = last
			plan.heat_reserved = plan.heat_reserved or {}
			plan.heat_reserved[#plan.heat_reserved + 1] = last
		end
	end
end

local function describe(e)
	return ("%s at %.1f, %.1f"):format(e.name, e.position.x, e.position.y)
end

local function limits(pipe)
	local b = pipe.heat_buffer_prototype
	-- Keep a margin above the engine's 30 °C thaw point. Use the full
	-- subtree load at each edge, including loads shared by several rows.
	return 40, b.max_temperature, b.max_transfer * 60,
		b.min_temperature_gradient, b.specific_heat
end

local function budget(queue, loads, pipe)
	local floor, ceiling, transfer, gradient, capacity = limits(pipe)
	for i = #queue, 1, -1 do
		local n = queue[i]
		local w = loads[n] or 0
		if w > 0 then
			n.watts = w
			n.temperature = math.ceil(n.temperature or floor)
			if w * 1.1 > transfer or n.temperature > ceiling then
				return "Heat transfer limit at " .. n.x .. ", " .. n.y
			end
			local parent = n.parent
			if parent then
				loads[parent] = (loads[parent] or 0) + w
				local drop = 2 * gradient + 4 * w / capacity
				parent.temperature = math.max(parent.temperature or floor, n.temperature + drop)
			end
		end
	end
end

function heat.build(surface, plan_surface, area, force, plan, created)
	if not heat.required(plan_surface) then return end
	local occupied, demands, bounds = inspect(surface, area, force)
	local thermal = {ports = {}, pipes = 0, consumers = #demands}
	plan.heat = thermal
	if not demands[1] then return end
	local pipe = pipe_for(plan_surface, force)
	if not pipe then thermal.error = "No researched four-way heat pipe for this surface"; return end
	thermal.pipe = pipe.name
	thermal.approaches = {}
	local forbidden, cells, queue, loads = approaches(plan), {}, {}, {}
	local pickups = {}
	for _, e in ipairs(surface.find_entities_filtered{area = area, force = force, type = "inserter"}) do
		local pos = e.pickup_position
		pickups[key(math.floor(pos.x), math.floor(pos.y))] = true
	end
	-- Finished belts without a local pickup need a player-side continuation.
	for _, e in pairs(occupied) do
		if (e.type == "transport-belt" or (e.type == "underground-belt" and e.belt_to_ground_type == "output"))
			and not next(e.belt_neighbours.outputs) then
			local x, y = math.floor(e.position.x), math.floor(e.position.y)
			for _, v in ipairs(vectors) do
				if v.dir == e.direction and not pickups[key(x, y)] then forbidden[key(x + v.x, y + v.y)] = true end
			end
		end
	end
	local x0, y0, x1, y1 = bounds.x0 - 3, bounds.y0 - 3, bounds.x1 + 3, bounds.y1 + 3
	local function free(x, y)
		local k = key(x, y)
		return not occupied[k] and not forbidden[k]
	end
	local function add(x, y, parent, dir)
		local k = key(x, y)
		if cells[k] or not free(x, y) then return end
		local n = {x = x, y = y, parent = parent, direction = dir, depth = parent and parent.depth + 1 or 0}
		cells[k] = n
		queue[#queue + 1] = n
	end
	local function root(x, y, v)
		if not free(x + v.x, y + v.y) or not free(x + 2 * v.x, y + 2 * v.y) then return end
		local first = #queue + 1
		add(x, y, nil, v.dir)
		local i = first
		while queue[i] do
			local n = queue[i]
			for _, d in ipairs(vectors) do
				local nx, ny = n.x + d.x, n.y + d.y
				if nx >= x0 and nx <= x1 and ny >= y0 and ny <= y1 then add(nx, ny, n) end
			end
			i = i + 1
		end
	end
	local xm, ym = math.floor((x0 + x1) / 2), math.floor((y0 + y1) / 2)
	root(x0, ym, vectors[4])
	root(x1, ym, vectors[2])
	root(xm, y0, vectors[1])
	root(xm, y1, vectors[3])
	for y = y0, y1 do root(x0, y, vectors[4]); root(x1, y, vectors[2]) end
	for x = x0, x1 do root(x, y0, vectors[1]); root(x, y1, vectors[3]) end
	local used = {}
	local function assign(xa, ya, xb, yb, watts)
		local best, cost
		local function consider(x, y)
			local n = cells[key(x, y)]
			local steps, path = 0, n
			while path and not used[path] do steps, path = steps + 1, path.parent end
			if n and (not best or steps < cost or (steps == cost and n.depth < best.depth)) then
				best, cost = n, steps
			end
		end
		for x = xa - 1, xb + 1 do consider(x, ya - 1); consider(x, yb + 1) end
		for y = ya, yb do consider(xa - 1, y); consider(xb + 1, y) end
		if not best then return false end
		loads[best] = (loads[best] or 0) + watts
		while best and not used[best] do used[best], best = true, best.parent end
		return true
	end
	for _, e in ipairs(demands) do
		local xa, ya, xb, yb = footprint(e)
		if not assign(xa, ya, xb, yb, e.prototype.heating_energy * 60) then
			thermal.error = "No heat route to " .. describe(e)
			return
		end
	end
	for _, p in ipairs(plan.supply_ports or {}) do
		local connector = occupied[key(p.x, p.y)]
		if not connector then thermal.error = "Missing connector for " .. p.name; return end
		local prototype = p.type == "fluid" and prototypes.entity["pipe"] or connector.prototype
		for _, v in ipairs(vectors) do
			if p.direction == (v.dir + 8) % 16 and prototype.heating_energy > 0 then
				for d = 1, 2 do
					local x, y = p.x + v.x * d, p.y + v.y * d
					if not assign(x, y, x, y, prototype.heating_energy * 60) then
						thermal.error = "No heat route to supply approach at " .. x .. ", " .. y
						return
					end
					thermal.approaches[#thermal.approaches + 1] = {x = x, y = y, watts = prototype.heating_energy * 60}
				end
			end
		end
	end
	thermal.error = budget(queue, loads, pipe)
	if thermal.error then return end
	surface.request_to_generate_chunks({(x0 + x1)/2, (y0 + y1)/2},
		math.ceil(math.max(x1 - x0, y1 - y0) / 64) + 1)
	surface.force_generate_chunk_requests()
	for _, n in ipairs(queue) do
		if n.watts then
			local e = surface.create_entity{name = pipe.name, position = {n.x + 0.5, n.y + 0.5}, force = force}
			if not e then thermal.error = "Cannot place heat pipe at " .. n.x .. ", " .. n.y; return end
			if created then created[#created + 1] = e end
			area.left_top.x = math.min(area.left_top.x, n.x)
			area.left_top.y = math.min(area.left_top.y, n.y)
			area.right_bottom.x = math.max(area.right_bottom.x, n.x + 1)
			area.right_bottom.y = math.max(area.right_bottom.y, n.y + 1)
			thermal.pipes = thermal.pipes + 1
			if not n.parent then
				thermal.ports[#thermal.ports + 1] = {x = n.x, y = n.y, direction = (n.direction + 8) % 16,
					icon = pipe.items_to_place_this[1].name, watts = math.ceil(n.watts * 1.1), temperature = n.temperature, name = pipe.name}
			end
		end
	end
	thermal.error = heat.check(surface, plan_surface, area, force, thermal, true)
end

-- Recheck the physical network, including after a blueprint round trip.
function heat.check(surface, plan_surface, area, force, thermal, install_budget)
	if not heat.required(plan_surface) then return end
	if not thermal then return "Missing heating design" end
	if thermal.error then return thermal.error end
	local occupied, demands = inspect(surface, area, force)
	if not demands[1] and #thermal.ports == 0 then return end
	local pipe = prototypes.entity[thermal.pipe or ""]
	if not pipe then return "Missing heat pipe prototype" end
	local queue, seen, loads = {}, {}, {}
	local function add(x, y, parent, port)
		local k = key(x, y)
		local e = occupied[k]
		if not seen[k] and e and e.name == thermal.pipe then
			local n = {x = x, y = y, parent = parent, port = port, depth = parent and parent.depth + 1 or 0}
			queue[#queue + 1], seen[k] = n, n
		end
	end
	for _, p in ipairs(thermal.ports) do
		add(p.x, p.y, nil, p)
		if not seen[key(p.x, p.y)] then return "Missing heat port at " .. p.x .. ", " .. p.y end
		for _, v in ipairs(vectors) do
			if p.direction == (v.dir + 8) % 16 then
				for d = 1, 2 do
					if occupied[key(p.x + v.x * d, p.y + v.y * d)] then
						return "Blocked heat port at " .. p.x .. ", " .. p.y
					end
				end
			end
		end
	end
	for _, n in ipairs(queue) do
		for _, v in ipairs(vectors) do add(n.x + v.x, n.y + v.y, n) end
	end
	if #queue ~= thermal.pipes then return "Disconnected or missing heat pipes" end
	local function nearest(best, x, y)
		local n = seen[key(x, y)]
		return n and (not best or n.depth < best.depth) and n or best
	end
	for _, e in ipairs(demands) do
		local best
		contacts(e, function(x, y) best = nearest(best, x, y) end)
		if not best then return "No connected heat pipe for " .. describe(e) end
		loads[best] = (loads[best] or 0) + e.prototype.heating_energy * 60
	end
	for _, a in ipairs(thermal.approaches or {}) do
		local best
		for dy = -1, 1 do
			for dx = -1, 1 do best = nearest(best, a.x + dx, a.y + dy) end
		end
		if not best then return "Missing heat at supply approach " .. a.x .. ", " .. a.y end
		loads[best] = (loads[best] or 0) + a.watts
	end
	local err = budget(queue, loads, pipe)
	if err then return err end
	for _, n in ipairs(queue) do
		if n.port then
			local watts = math.ceil((n.watts or 0) * 1.1)
			local temperature = n.temperature or 40
			if install_budget then
				n.port.watts, n.port.temperature = watts, temperature
			elseif n.port.watts < watts or n.port.temperature < temperature then
				return "Insufficient heat at port " .. n.x .. ", " .. n.y
			end
		end
	end
end

return heat
