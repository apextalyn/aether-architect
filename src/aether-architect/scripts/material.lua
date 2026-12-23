local protos = require("scripts.protos")
local material = {}
local EPS = 1e-8
local function active(n) return (n or 0) > EPS end

-- The standard production row has two clear horizontal faces. Distinct
-- plain-pipe stubs on the same face need at least one tile between them.
local function separated_boxes(proto, n_in, n_out)
	if not proto then return end
	local w,h = protos.footprint(proto)
	local dir = defines.direction
	local facings = w == h and {dir.north,dir.south,dir.east,dir.west} or {dir.north,dir.south}
	local function fits(boxes, n, edge, row)
		if #boxes ~= n then return false end
		local taken = {}
		for _, off in ipairs(boxes) do
			if off.edge ~= edge or off.dy ~= row or off.dx < 0 or off.dx >= w
				or taken[off.dx-1] or taken[off.dx] or taken[off.dx+1] then return false end
			taken[off.dx] = true
		end
		return true
	end
	for _, facing in ipairs(facings) do
		local inputs = protos.conns_by_box(proto, facing, "input") or {}
		local outputs = protos.conns_by_box(proto, facing, "output") or {}
		if fits(inputs, n_in, "south", h-1) and fits(outputs, n_out, "north", 0) then
			return facing, { input = inputs, output = outputs }
		end
	end
end

-- A requested multi-fluid recipe can need a provisional solve to reveal the
-- chosen machine. Don't turn this into a guess about auto-selected recipes.
function material.wants_explicit_fluids(result, overrides, external)
	for key, name in pairs(overrides or {}) do
		local used = not external[key] and (result.requested[key] or result.edges[key] or result.missing[key])
		local recipe = used and type(key) == "string" and key:sub(1,6) == "fluid/" and prototypes.recipe[name]
		if recipe then
			local n = 0
			for _,p in ipairs(recipe.products) do if p.type == "fluid" then n = n + 1 end end
			if n > 1 then return true end
		end
	end
	return false
end

function material.wants_item_collection(result)
	for _,step in ipairs(result.steps) do
		local key = step.item
		local recipe = key and active(result.requested[key]) and step.recipe and prototypes.recipe[step.recipe]
		if recipe and key:sub(1,5) == "item/" and #recipe.products == 2 and not protos.catalyst_of(recipe) then
			for _,p in ipairs(recipe.products) do
				local side = "item/" .. p.name
				if p.type == "item" and side ~= key and result.edges[side] then return true end
			end
		end
	end
	return false
end

-- A balanced internal fluid can use one shared pipe segment. The ledger
-- describes steady, temperature-compatible products and no outside/sale
-- sink. Keep the actual recipe names to check the stamped boxes by role.
local function shared_fluid(flow, name, steps)
	if not active(flow.internal) or active(flow.target + flow.surplus)
		or active(flow.external) or flow.cold_start_blocked then return end
	local spec = { input = {}, output = {} }
	local function matches(entry, field, index_key)
		local step = steps[entry.step]
		local recipe = step and step.recipe and prototypes.recipe[step.recipe]
		local product = recipe and recipe[field][entry[index_key]]
		return product and product.type == "fluid" and product.name == name and recipe.name or nil
	end
	local function balanced(a, b)
		return math.abs(a - b) <= EPS * math.max(1, a, b)
	end
	local supply, demand = 0, 0
	for _, p in ipairs(flow.producers) do
		local r = matches(p, "products", "product_index")
		if not r or spec.output[r] or not active(p.rate)
			or not balanced(p.internal, p.rate) or active(p.target + p.surplus) then return end
		spec.output[r] = true
		supply = supply + p.rate
	end
	for _, c in ipairs(flow.consumers) do
		local r = matches(c, "ingredients", "ingredient_index")
		if not r or spec.input[r] or spec.output[r] or not active(c.rate)
			or not balanced(c.internal, c.rate) or active(c.external) then return end
		spec.input[r] = true
		demand = demand + c.rate
	end
	if balanced(supply, flow.internal) and balanced(demand, flow.internal) then return spec end
end

-- Only recognize rows for which we have a physical splitter or fluid-box
-- geometry. In particular a returned catalyst isn't a second saleable output.
function material.project(result)
	if result.flow_v ~= 1 or not result.material_flows then return nil end
	local steps = {}
	for _, s in ipairs(result.steps) do
		if s.flow_id then steps[s.flow_id] = s end
	end
	local out = { by_step = {}, items = {}, inputs = {}, fluid_exports = {}, fluid_networks = {} }
	-- A shared side stream is one named network, not one flow per
	-- producer. Stamp a local sorter for each mixed output, give it only
	-- its own allocation, and create any outside supplement exactly once.
	local keys = {}
	for key in pairs(result.material_flows) do keys[#keys + 1] = key end
	table.sort(keys)
	for _, key in ipairs(keys) do
		local flow = result.material_flows[key]
		-- An unrelated routable row cannot prime a dependent item producer.
		if flow.cold_start_blocked and key:sub(1, 5) == "item/" then
			return nil, "material-cold-start", key
		end
		local outside_only = not active(flow.internal) and active(flow.external) and active(flow.surplus)
		if outside_only then
			for _, c in ipairs(flow.consumers) do
				if c.external_reason ~= "explicit" and c.external_reason ~= "provided" then
					outside_only = false
					break
				end
			end
		end
		if key:sub(1, 5) == "item/" and (active(flow.internal) or outside_only) then
			local mixed = false
			for _, p in ipairs(flow.producers) do
				local s = steps[p.step]
				if s and s.item ~= key and active(p.rate) then mixed = true; break end
			end
			if mixed then
				local n = 0
				for _, p in ipairs(flow.producers) do if active(p.rate) then n = n + 1 end end
				-- Separate local priority splits cannot guarantee every mixed
				-- producer keeps running on an oversupplied common trunk.
				if n > 1 then out.shared = true end
				if active(flow.target) or (n > 1 and (active(flow.surplus) or outside_only)) then
					return nil, "unsupported-shared-item-allocation", key
				end
				local name = key:sub(6)
				if not prototypes.item[name] or prototypes.item[name].get_spoil_ticks() ~= 0 then
					return nil, "unsupported-item-co-product", key
				end
				out.items[key] = { internal = flow.internal, external = flow.external, surplus = flow.surplus }
				for _, p in ipairs(flow.producers) do
					if active(p.rate) then
						local s = steps[p.step]
						local r = s and s.recipe and prototypes.recipe[s.recipe]
						local pp = r and r.products[p.product_index]
						if not (pp and pp.type == "item" and pp.name == name
							and (active(p.internal) or outside_only)) then
							return nil, "unsupported-item-source", key, p.step
						end
						if s.item == key then
							-- An ordinary single-product row already registers its
							-- whole output as a source of this exact material.
							if #r.products ~= 1 then return nil, "unsupported-item-source", key, p.step end
						else
							local main = s.item and s.item:match("^item/(.+)$")
							local main_flow = main and result.material_flows[s.item]
							if #r.products ~= 2 or not main_flow
								or not active(main_flow.target) or active(main_flow.internal)
								or out.by_step[p.step] or s.seeder or s.fuel or protos.catalyst_of(r)
								or not (prototypes.item[main] and prototypes.item[main].get_spoil_ticks() == 0) then
								return nil, "unsupported-item-co-product", key, p.step
							end
							if n > 1 and active(main_flow.surplus) then
								return nil, "unsupported-item-primary-surplus", s.item, p.step
							end
							for _, q in ipairs(r.products) do
								if q.type ~= "item" or (q.name ~= name and q.name ~= main) then
									return nil, "unsupported-item-co-product", key, p.step
								end
							end
							for _, ing in ipairs(r.ingredients) do
								if ing.type ~= "item" then
									return nil, "unsupported-item-co-product", key, p.step
								end
							end
							if #r.ingredients > 2 then return nil, "unsupported-item-co-product", key, p.step end
							out.by_step[p.step] = { kind = "item", key = key, name = name, main = main,
								surplus = p.surplus, internal = p.internal }
						end
					end
				end
				if active(flow.external) then
					out.inputs[#out.inputs + 1] = { key = key, name = name, rate = flow.external }
				end
			end
		end
	end
	for _, step in ipairs(result.steps) do
		local recipe = step.recipe and prototypes.recipe[step.recipe]
		if recipe then
			local n = 0
			for _, product in ipairs(recipe.products) do
				if product.type == "fluid" then n = n + 1 end
			end
			if n > 1 then
				local facing, boxes = separated_boxes(prototypes.entity[step.machine], #recipe.ingredients, n)
				if not facing or #recipe.products ~= n then return nil, "unsupported-fluid-collector", step.recipe, step.flow_id end
				local spec = { kind = "fluid", output = {}, input = {}, facing = facing, boxes = boxes }
				for _, ing in ipairs(recipe.ingredients) do
					if ing.type ~= "fluid" or spec.input[ing.name] then return nil, "unsupported-fluid-collector", step.recipe, step.flow_id end
					spec.input[ing.name] = true
				end
				for _, product in ipairs(recipe.products) do
					local key = "fluid/" .. product.name
					local f = result.material_flows[key]
					if not f or spec.input[product.name] or spec.output[product.name]
						or active(f.external) or (active(f.internal) and active(f.target + f.surplus)) then
						local why = f and f.cold_start_blocked and "material-cold-start"
							or f and #f.producers > 1 and "unsupported-shared-fluid-allocation"
							or "unsupported-fluid-allocation"
						return nil, why, key, step.flow_id
					end
					if #f.producers == 1 then
						if f.producers[1].step ~= step.flow_id then
							return nil, "unsupported-fluid-allocation", key, step.flow_id
						end
					elseif #f.producers > 1 then
						local network = out.fluid_networks[product.name] or shared_fluid(f, product.name, steps)
						if not network or not network.output[step.recipe] then
							return nil, "unsupported-shared-fluid-allocation", key, step.flow_id
						end
						out.fluid_networks[product.name] = network
						out.shared = true
					else
						return nil, "unsupported-fluid-allocation", key, step.flow_id
					end
					spec.output[product.name] = true
					if active(f.target + f.surplus) then
						out.fluid_exports[product.name] = { rate = f.target + f.surplus,
							role = active(f.target) and "target" or "surplus" }
					end
				end
				out.by_step[step.flow_id] = spec
				out.liquids = true
			end
		end
	end
	if out.shared then
		for _, key in ipairs(keys) do
			local f = result.material_flows[key]
			if key:sub(1, 6) == "fluid/" and active(f.internal)
				and (#f.producers ~= 1 or active(f.external) or active(f.target + f.surplus))
				and not out.fluid_networks[key:sub(7)] then
				local why = f.cold_start_blocked and "material-cold-start" or "unsupported-shared-fluid-allocation"
				return nil, why, key
			end
		end
	end
	if not next(out.by_step) then return nil end
	table.sort(out.inputs, function(a, b) return a.key < b.key end)
	return out
end

function material.check_inlets(projection, belt_set)
	for _, inlet in ipairs(projection and projection.inputs or {}) do
		if inlet.rate > belt_set.items_per_sec / 2 + EPS then
			return nil, "unsupported-item-inlet-capacity", inlet.key
		end
	end
	return true
end

function material.externals(result, projection)
	local out = {}
	for k, v in pairs(result.missing) do out[k] = v end
	if projection then
		-- The rated inlet feeds the existing consumer sockets, whether it
		-- supplements internal supply or provides the whole feed.
		for key in pairs(projection.items) do out[key] = nil end
	end
	return out
end

local function source(plan, key, cells, rate, dir)
	local f = plan.flows[key] or { sources = {} }
	plan.flows[key] = f
	f.sources[#f.sources + 1] = { cells = cells, head = cells[#cells], rate = rate, dir = dir }
end

-- The producer's mixed belt feeds the filter directly, before any primary
-- output can leave. For an east-facing splitter: left is north, right is south.
function material.split_item_row(surface, force, area, plan, belt_set, spec, x, y, ratio, block, single_row)
	local E = defines.direction.east
	local function put(name, cx, cy, direction)
		assert(cx >= area.left_top.x and cy >= area.left_top.y and cx < area.right_bottom.x
			and cy < area.right_bottom.y, "material collector outside reserved area: " .. spec.key)
		local e = assert(surface.create_entity{ name = name, position = { cx, cy },
			direction = direction, force = force }, "material collector blocked: " .. spec.key)
		plan.placed = plan.placed + 1
		return e
	end
	local function belt(tx, ty)
		local e = put(belt_set.belt, tx + 0.5, ty + 0.5, E)
		block(tx, ty)
		return e
	end
	local filter = put(belt_set.splitter, x + 0.5, y + 1, E)
	block(x, y); block(x, y + 1)
	filter.splitter_output_priority = "right"
	filter.splitter_filter = { name = spec.name }
	plan.material_sorters = plan.material_sorters or {}
	plan.material_sorters[#plan.material_sorters + 1] = { x = x, y = y, name = spec.name,
		main = { x = x + 1, y = y }, filtered = { x = x + 1, y = y + 1 } }
	if single_row then
		block(x + 3, y); block(x + 4, y)
	end
	local primary = {}
	for col = x + 1, x + 2 do
		belt(col, y)
		primary[#primary + 1] = { x = col, y = y, port = col == x + 1 }
	end
	local side_x = x + 1
	if not active(spec.internal) then
		-- An explicit outside feed is the whole supply to the consumers.
		-- Do not reconnect this row's filtered co-product to that belt.
		local port = { x = side_x, y = y + 1, direction = defines.direction.west,
			type = "item", name = spec.name, role = "surplus", rate = spec.surplus * ratio }
		belt(port.x, port.y)
		block(port.x + 1, port.y); block(port.x + 2, port.y)
		plan.material_item_exports = plan.material_item_exports or {}
		plan.material_item_exports[#plan.material_item_exports + 1] = port
		return primary
	end
	if active(spec.surplus) then
		belt(side_x, y + 1)
		local priority = put(belt_set.splitter, x + 2.5, y + 2, E)
		block(x + 2, y + 1); block(x + 2, y + 2)
		priority.splitter_output_priority = "left"
		local port = { x = x + 3, y = y + 2, direction = defines.direction.west,
			type = "item", name = spec.name, role = "surplus", rate = spec.surplus * ratio }
		belt(port.x, port.y)
		-- Leave the two player-side continuation tiles vacant.
		block(port.x + 1, port.y); block(port.x + 2, port.y)
		plan.material_item_exports = plan.material_item_exports or {}
		plan.material_item_exports[#plan.material_item_exports + 1] = port
		side_x = x + 3
	end
	local side = {}
	for col = side_x, side_x + 1 do
		belt(col, y + 1)
		side[#side + 1] = { x = col, y = y + 1, port = col == side_x }
	end
	source(plan, spec.key, side, spec.internal * ratio, E)
	return primary
end

function material.item_inlet(surface, force, plan, belt_set, inlet, x, y)
	local direction = defines.direction.south
	local cells = {}
	for row = y, y + 1 do
		assert(surface.create_entity{ name = belt_set.belt, position = { x + 0.5, row + 0.5 },
			direction = direction, force = force }, "material inlet blocked: " .. inlet.key)
		plan.placed = plan.placed + 1
		plan.blocked[#plan.blocked + 1] = { x = x, y = row }
		cells[#cells + 1] = { x = x, y = row, port = row == y }
	end
	plan.supply_ports[#plan.supply_ports + 1] = { x = x, y = y, direction = direction,
		type = "item", name = inlet.name, rate = inlet.rate, role = "supplement" }
	source(plan, inlet.key, cells, inlet.rate, direction)
end

-- Bind stubs to the placed machine's actual box filters and connections.
-- An open connection is not enough if it belongs to a different box.
function material.connect_fluid_boxes(machine, spec, left, top, put, block, fluid_supply, plan)
	assert(machine and machine.direction == spec.facing, "fluid collector has no correctly placed machine")
	local boxes = spec.boxes
	local counts = { input = 0, output = 0 }
	local seen = {}
	for i = 1, machine.fluids_count do
		local fb = machine.get_fluid_box_prototype(i)
		local role = fb and fb.production_type
		if boxes[role] then
			counts[role] = counts[role] + 1
			local off = boxes[role][counts[role]]
			local filter = machine.get_fluid_filter(i)
			local name = type(filter) == "string" and filter or filter and filter.name
			if name and type(name) ~= "string" then name = name.name end
			assert(off and name and spec[role][name] and not seen[role .. name]
				and (role == "output" and off.edge == "north" or role == "input" and off.edge == "south"),
				"unsupported fluid box connection")
			seen[role .. name] = true
			local x = left + off.dx
			local y = top + off.dy + (role == "output" and -1 or 1)
			local pipe
			if role == "input" then
				pipe = fluid_supply(name, x, y)
			else
				pipe = put("pipe", x + 0.5, y + 0.5)
				block(x, y)
				plan.pipe_sources[#plan.pipe_sources + 1] = { fluid = name, x = x, y = y }
				plan.pipes = plan.pipes + 1
			end
			assert(pipe, "fluid collector port blocked: " .. name)
			local connected = false
			for _, c in ipairs(machine.get_fluid_box_pipe_connections(i)) do
				if c.target == pipe then connected = true; break end
			end
			assert(connected, "fluid collector port bound to the wrong box: " .. name)
		end
	end
	assert(counts.input == #boxes.input and counts.output == #boxes.output, "incomplete fluid collectors")
end

return material
