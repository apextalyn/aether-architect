-- Regulate product output and report estimates or limiting conditions.
local protos = require("scripts.protos")
local supply = require("scripts.supply")
local rate = {}

local MAX_PERIOD = 36000
local CLOCK = { type = "virtual", name = "signal-T" }
local wire = defines.wire_connector_id
local direction = defines.direction
local vectors = {
	[direction.north] = {0, -1}, [direction.east] = {1, 0},
	[direction.south] = {0, 1}, [direction.west] = {-1, 0},
}

local function connect(a, from, b, to)
	local output, input = a.get_wire_connector(from, true), b.get_wire_connector(to, true)
	return output and input and output.connect_to(input, true, defines.wire_origin.player)
end

local function slots(area, position, name, offset, free)
	for radius = 0, 7 do
		for dx = -radius, radius do
			for dy = -radius, radius do
				if math.max(math.abs(dx), math.abs(dy)) == radius then
					local x, y = math.floor(position.x) + dx, math.floor(position.y) + dy
					local p = { x = x + offset, y = y + 0.5 }
					if p.x > area.left_top.x and p.x < area.right_bottom.x
						and p.y > area.left_top.y and p.y < area.right_bottom.y
						and free({ name = name, position = p, direction = defines.direction.east }) then
						return true
					end
				end
			end
		end
	end
end

local function protected_cells(plan, route_outputs, skip_output)
	local cells = {}
	for _, c in ipairs(supply.approach_cells(plan, route_outputs, skip_output)) do
		cells[c.x .. ":" .. c.y] = true
	end
	for _, c in ipairs(plan.heat_reserved or {}) do cells[c.x .. ":" .. c.y] = true end
	return cells
end

local function hits_protected(e, cells)
	local b = e.bounding_box
	for x = math.floor(b.left_top.x + 0.01), math.ceil(b.right_bottom.x - 0.01) - 1 do
		for y = math.floor(b.left_top.y + 0.01), math.ceil(b.right_bottom.y - 0.01) - 1 do
			if cells[x .. ":" .. y] then return true end
		end
	end
	return false
end

-- Round the period down so tick quantization never underprovisions a target.
local function clock_cycle(duty)
	local on = math.max(1, math.floor(MAX_PERIOD * duty + 1e-9))
	return math.min(MAX_PERIOD, math.floor(on / duty + 1e-9)), on
end

local function enable_clock(machine, reset, on_ticks)
	---@type LuaGenericOnOffControlBehavior
	local control = machine.get_or_create_control_behavior()
	control.circuit_condition = { first_signal = CLOCK, comparator = ">", constant = reset - on_ticks - 1 }
	control.circuit_enable_disable = true
end

local function add_clock(surface, create, area, force, machine, period, on_ticks, global_power, protected, phase)
	if machine.type ~= "assembling-machine" and machine.type ~= "furnace" then return end
	local poles = not global_power and surface.find_entities_filtered{
		position = machine.position, radius = 20, type = "electric-pole", force = force,
	}
	local clock, one
	slots(area, machine.position, "decider-combinator", 0, function(spec)
		spec.force = force
		if not surface.can_place_entity(spec) then return end
		clock = surface.create_entity(spec)
		if not clock then return end
		if hits_protected(clock, protected) then clock.destroy(); clock = nil; return end
		local powered = global_power
		local box = clock.bounding_box
		for _, pole in ipairs(poles or {}) do
			local p, reach = pole.position, pole.prototype.get_supply_area_distance()
			if box.left_top.x < p.x + reach and box.right_bottom.x > p.x - reach
				and box.left_top.y < p.y + reach and box.right_bottom.y > p.y - reach then
				powered = true
				break
			end
		end
		if powered
			and connect(clock, wire.combinator_output_green, machine, wire.circuit_green)
			and connect(clock, wire.combinator_output_green, clock, wire.combinator_input_green) then
			local found = slots(area, clock.position, "constant-combinator", 0.5, function(input)
				input.force = force
				if not surface.can_place_entity(input) then return end
				one = surface.create_entity(input)
				if not one then return end
				if not hits_protected(one, protected)
					and connect(one, wire.circuit_red, clock, wire.combinator_input_red) then return true end
				one.destroy()
			end)
			if found then return true end
		end
		clock.destroy()
		clock = nil
	end)
	if not clock then return end

	---@type LuaConstantCombinatorControlBehavior
	local constant = one.get_or_create_control_behavior()
	local section = assert(constant.get_section(1) or constant.add_section())
	section.set_slot(1, { value = { type = CLOCK.type, name = CLOCK.name, quality = "normal", comparator = "=" },
		min = phase and 1 or on_ticks })
	---@type LuaDeciderCombinatorControlBehavior
	local decider = clock.get_or_create_control_behavior()
	-- Normally spread the active ticks across the period. For slow batches
	-- count one tick at a time and shift both ends of the active window.
	local reset = period - (phase or 0)
	decider.parameters = {
		conditions = {{ first_signal = CLOCK, comparator = "<", constant = reset }},
		outputs = {{ signal = CLOCK, copy_count_from_input = true }},
		else_outputs = {{ signal = CLOCK, copy_count_from_input = true },
			{ signal = CLOCK, copy_count_from_input = false, constant = -period }},
	}
	enable_clock(machine, reset, on_ticks)
	if create then
		create[#create + 1] = clock
		create[#create + 1] = one
	end
	return reset
end

local function split_outlet(args, surface, area, plan, belt_set, head, filter, output_ports)
	local belt = surface.find_entities_filtered{
		position = {head.x + 0.5, head.y + 0.5}, type = "transport-belt", force = args.force,
	}[1]
	if not belt or not vectors[belt.direction] then return end
	local inputs, outputs = #belt.belt_neighbours.inputs, #belt.belt_neighbours.outputs
	local terminal = outputs == 0
	if terminal ~= (filter ~= nil) then return end
	local facing, position, belt_name = belt.direction, belt.position, belt.name
	-- A filtered replacement advances its own terminal, not a neighbouring approach.
	local protected = protected_cells(plan, output_ports, filter and head)
	local dx, dy = table.unpack(vectors[facing])
	local function entity_spec(name, forward, side)
		local x = position.x + dx * forward - dy * side
		local y = position.y + dy * forward + dx * side
		return {name = name, position = {x = x, y = y}, direction = facing, force = args.force}
	end
	local function free(spec)
		local p = spec.position
		return p.x >= area.left_top.x and p.x < area.right_bottom.x
			and p.y >= area.left_top.y and p.y < area.right_bottom.y
			and not protected[math.floor(p.x) .. ":" .. math.floor(p.y)]
			and surface.can_place_entity(spec)
	end
	for _, side in ipairs{1, -1} do
		local overflow = entity_spec(belt_set.belt, 1, side)
		local output = filter and entity_spec(belt_set.belt, 1, 0)
		if free(overflow) and (not output or free(output))
			and free(entity_spec(belt_set.belt, 0, side)) then
			belt.destroy()
			local spec = entity_spec(belt_set.splitter, 0, side * 0.5)
			local split = surface.can_place_entity(spec) and surface.create_entity(spec)
			if split and hits_protected(split, protected) then split.destroy(); split = nil end
			if split then
				local exit = assert(surface.create_entity(overflow))
				local product = output and assert(surface.create_entity(output))
				-- A waste connector must end freely and take no foreign feed.
				if #split.belt_neighbours.inputs == inputs
					and #split.belt_neighbours.outputs == (output and 2 or outputs + 1)
					and not next(exit.belt_neighbours.outputs) and #exit.belt_neighbours.inputs == 1
					and (not product or not next(product.belt_neighbours.outputs)
						and #product.belt_neighbours.inputs == 1) then
					split.splitter_output_priority = side == 1 and "left" or "right"
					if filter then split.splitter_filter = {name = filter} end
					if args.created then
						args.created[#args.created + 1] = split
						args.created[#args.created + 1] = exit
						if product then args.created[#args.created + 1] = product end
					end
					plan.placed = plan.placed + (product and 2 or 1)
					return {x = math.floor(exit.position.x), y = math.floor(exit.position.y),
						direction = (facing + 8) % 16}, product and {
						x = math.floor(product.position.x), y = math.floor(product.position.y),
						direction = (facing + 8) % 16, type = "item", name = filter,
					}
				end
				if product then product.destroy() end
				exit.destroy()
				split.destroy()
			end
			belt = assert(surface.create_entity(entity_spec(belt_name, 0, 0)))
			if args.created then args.created[#args.created + 1] = belt end
		end
	end
end

local function overflow_sites(surface, force, plan, key, sources)
	local function tile(x, y) return x .. ":" .. y end
	local sinks, candidates = {}, {}
	for _, sink in ipairs(plan.sinks) do
		for _, cell in ipairs(sink.cells) do
			if sink.item == key then sinks[tile(cell.x, cell.y)] = true end
		end
	end
	for _, source in ipairs(sources) do
		local head = source.overflow or source.head
		local start = head and surface.find_entities_filtered{
			position = {head.x + 0.5, head.y + 0.5},
			type = {"transport-belt", "underground-belt", "splitter"}, force = force,
		}[1]
		local queue, seen = {start}, {}
		local i = 1
		while i <= #queue do
			local belt = queue[i]
			i = i + 1
			local x, y = math.floor(belt.position.x), math.floor(belt.position.y)
			local k = tile(x, y)
			if not seen[belt.unit_number] and not sinks[k] then
				seen[belt.unit_number] = true
				local outputs = belt.belt_neighbours.outputs
				if belt.type == "transport-belt" and #outputs == 1 then
					local site = candidates[k] or {x = x, y = y, sources = 0, distance = 0}
					candidates[k] = site
					site.sources = site.sources + 1
					site.distance = site.distance + i
				end
				-- Taking surplus after a fork can starve the other branch.
				if not source.overflow or #outputs == 1 then
					for _, next_belt in ipairs(outputs) do queue[#queue + 1] = next_belt end
				end
			end
		end
	end
	local sites = {}
	for _, site in pairs(candidates) do sites[#sites + 1] = site end
	table.sort(sites, function(a, b)
		if a.sources ~= b.sources then return a.sources > b.sources end
		if a.distance ~= b.distance then
			if #sources == 1 and sources[1].overflow then return a.distance < b.distance end
			return a.distance > b.distance
		end
		if a.y ~= b.y then return a.y < b.y end
		return a.x < b.x
	end)
	return sites
end

local function waste_outlets(args, surface, area, plan, belt_set, output_ports)
	local requested = args.result.requested or {}
	local edges = args.result.edges or {}
	local warnings = {}
	local outlets, recovered = {}, {}
	plan.waste_ports = {}
	plan.item_exports = {}
	for _, step in ipairs(args.result.steps) do
		local recipe = step.recipe and prototypes.recipe[step.recipe]
		if recipe then
			local perishable = step.rate_perishable
			local mixed = #recipe.products > 1
			-- A full input buffer can let returned ingredients escape the pickup.
			local separate = step.return_outlet
			for i, product in ipairs(recipe.products) do
				if product.type == "item" then
					local key = "item/" .. product.name
					if separate and key == step.item then
						outlets[key], recovered[key] = product.name, separate.name
					elseif step.rate_target and perishable and requested[key] and not edges[key] and not mixed then
						outlets[key] = product.name
					elseif step.rate_target and requested[key] and edges[key] then
						outlets[key] = false
					elseif mixed and not separate and edges[key] and not requested[key]
					and not (plan.material_items and plan.material_items[key]) then
						local demand = 0
						for _, amount in pairs(edges[key]) do demand = demand + amount end
						local yield = protos.product_amount(recipe, i, product, step.productivity)
						if step.crafts_per_sec * yield > demand * 1.05 then outlets[key] = false end
					end
				end
			end
		end
	end
	local keys = {}
	for key in pairs(outlets) do keys[#keys + 1] = key end
	table.sort(keys)
	for _, key in ipairs(keys) do
		local flow = plan.flows[key]
		local filter = outlets[key] or nil
		local sources = flow and flow.sources or {}
		local sites = {}
		if filter then
			for _, source in ipairs(sources) do sites[#sites + 1] = source.head end
		else
			sites = overflow_sites(surface, args.force, plan, key, sources)
		end
		local added = 0
		for _, site in ipairs(sites) do
			if not filter and site.sources < #sources then break end
			local exit, product = split_outlet(args, surface, area, plan, belt_set, site, filter, output_ports)
			if exit then
				if product then plan.item_exports[#plan.item_exports + 1] = product end
				if requested[key] and edges[key] then
					exit.name = key:sub(6)
					plan.item_exports[#plan.item_exports + 1] = exit
				else
					local products = filter and protos.spoil_closure(filter) or {}
					exit.name = recovered[key] or products[1] or key:sub(6)
					plan.waste_ports[#plan.waste_ports + 1] = exit
				end
				added = added + 1
				if not filter then break end
			end
		end
		if added == 0 or (filter and added < #sources) then
			warnings[key] = filter and "mixed-outlet"
				or (requested[key] and "shared-output" or "coupled-output")
		end
	end
	return warnings
end

function rate.apply(args, surface, area, plan, belt_set, output_ports)
	local rows = plan.rate_machines
	plan.rate_machines = nil
	plan.production = {}
	local warnings = waste_outlets(args, surface, area, plan, belt_set, output_ports)
	local protected = protected_cells(plan, output_ports)
	for si, step in ipairs(args.result.steps) do
		local machines = rows[si]
		if machines then
			local physical = step.crafting_capacity
			local capacity = #machines * step.crafts_per_machine
			-- Perishable intermediates cannot use a full belt as a reserve.
			-- Give them a small replenishment margin for spoilage and bursts.
			local target_crafts = step.rate_target and (step.base_crafts or step.crafts_per_sec)
			local desired = target_crafts or step.crafts_per_sec * 1.15
			local threshold = target_crafts and target_crafts + 1e-9 or step.crafts_per_sec * 1.20
			local reason = "machine-count"
			local trimmed = 0
			local per_machine = step.crafts_per_machine
			local transport_limited = per_machine < physical * 0.999
			if capacity > threshold then
				if args.result.rate_control_unavailable then
					reason = "circuit-unavailable"
				else
					-- Belts and inserters can fill buffers during the off part of a cycle.
					-- Size the on interval using crafting speed, capped by sustained logistics.
					local excess = capacity - desired
					local clocks = math.min(#machines, math.ceil(excess / (0.95 * per_machine)))
					-- Independent feeds and return loops cannot borrow another machine's share.
					local local_feed = transport_limited or step.return_outlet
					if target_crafts and local_feed then clocks = #machines end
					local duty = (per_machine - excess / clocks) / physical
					local period, on = clock_cycle(duty)
					-- Below one craft per minute per machine, a shared signal can
					-- synchronize entire batches. Phase one craft per window instead.
					local stagger = false
					if target_crafts and clocks > 1 and transport_limited and per_machine < 1 / 60
						and not step.return_outlet and not step.rate_perishable then
						local active = math.ceil(60 / physical - 1e-9)
						if active / duty <= MAX_PERIOD then
							period, on, stagger = math.floor(active / duty + 1e-9), active, true
						end
					end
					-- Throttle the downstream machine so full-speed inserters get a clear lane.
					local flow = transport_limited and plan.flows[step.item]
					local west = flow and #flow.sources == 1 and flow.sources[1].dir == direction.west
					local added, previous, reset = 0, nil, period
					for j = 1, #machines do
						if added == clocks or on == period then break end
						local i = west and j or #machines - j + 1
						local machine = machines[i]
						local phase = stagger and math.floor(added * period / clocks) or nil
						local linked = not stagger and previous and connect(previous, wire.circuit_green, machine, wire.circuit_green)
						local counter = not linked and add_clock(surface, args.created, area, args.force, machine,
							period, on, args.result.global_power, protected, phase)
						if counter then
							reset = counter
							plan.placed = plan.placed + 2
						elseif linked or (stagger and previous and connect(previous, wire.circuit_green, machine, wire.circuit_green)) then
							-- Sharing also keeps the rate when an independent clock will not fit.
							enable_clock(machine, reset, on)
						else
							goto continue
						end
						added, previous = added + 1, machine
						::continue::
					end
					trimmed = added * (per_machine - math.min(per_machine, physical * on / period))
					reason = added == clocks and "circuit" or "circuit-placement"
				end
			elseif transport_limited and capacity + 1e-9 < (target_crafts or step.crafts_per_sec * 0.80) then
				reason = "transport"
			end
			plan.production[step.recipe] = {
				crafts_per_sec = capacity - trimmed, reason = reason,
				uncertain = transport_limited and reason ~= "circuit",
			}
		end
	end

	for _, port in ipairs(plan.material_item_exports or {}) do
		plan.item_exports[#plan.item_exports + 1] = port
	end
	for _, port in ipairs(output_ports or {}) do
		local e = surface.find_entities_filtered{
			position = {port.x + 0.5, port.y + 0.5}, force = args.force,
			type = {"transport-belt", "underground-belt"},
		}[1]
		if e and #e.belt_neighbours.outputs == 0 then
			plan.item_exports[#plan.item_exports + 1] = {
				x = port.x, y = port.y, direction = port.direction, type = port.type, name = port.name,
			}
		end
	end
	plan.rate_outlet_issues = 0
	local backpressure = false
	for _, warning in pairs(warnings) do
		plan.rate_outlet_issues = plan.rate_outlet_issues + 1
		if warning == "coupled-output" then backpressure = true end
	end
	local targets, internal_fuel_share = {}, {}
	local uncertain_fuel_targets
	local flows = args.result.material_flows or {}
	for key, requested in pairs(args.result.requested or {}) do
		targets[key] = { requested = requested, expected = 0, reasons = {} }
		local headroom = args.result.rate_headroom
		if headroom and headroom ~= 0 then targets[key].reasons.headroom = true end
		-- An outside feed pays its own bill. Only the fuel actually booked
		-- to this factory's output reduces the net export estimate.
		for _, consumer in ipairs(flows[key] and flows[key].consumers or {}) do
			if consumer.kind == "fuel" and consumer.rate > 0 then
				internal_fuel_share[consumer.step] = consumer.internal / consumer.rate
			end
		end
	end
	for _, step in ipairs(args.result.steps) do
		local recipe = step.recipe and prototypes.recipe[step.recipe]
		if recipe then
			local row = plan.production[step.recipe]
			local crafts = row and step.rate_target and row.crafts_per_sec or step.base_crafts or step.crafts_per_sec
			for i, product in ipairs(recipe.products) do
				local key = product.type .. "/" .. product.name
				local target = targets[key]
				if target then
					target.expected = target.expected + crafts * protos.product_amount(recipe, i, product, step.productivity)
					if row then
						target.reasons[row.reason] = true
						if row.uncertain then target.reasons.transport = true end
					end
					if warnings[key] then target.reasons[warnings[key]] = true end
				end
			end
			for _, ingredient in ipairs(recipe.ingredients) do
				local target = targets[ingredient.type .. "/" .. ingredient.name]
				if target then target.expected = target.expected - crafts * ingredient.amount end
			end
			if step.fuel then
				local key = "item/" .. step.fuel.name
				local target = targets[key]
				if target then
					if flows[key] then
						local share = internal_fuel_share[step.flow_id] or 0
						target.expected = target.expected - crafts * step.fuel.per_craft * share
					elseif (args.result.missing or {})[key] or (args.result.raw or {})[key] then
						-- Legacy totals do not identify which fuel consumers
						-- are covered by outside supply.
						target.reasons["shared-output"] = true
						uncertain_fuel_targets = uncertain_fuel_targets or {}
						uncertain_fuel_targets[key] = { also_shared_output = warnings[key] == "shared-output" }
					else
						target.expected = target.expected - crafts * step.fuel.per_craft
					end
				end
			end
		elseif targets[step.item] then
			targets[step.item].expected = targets[step.item].expected + step.crafts_per_sec
		end
	end
	for _, target in pairs(targets) do
		if backpressure then target.reasons["coupled-output"] = true end
		if target.reasons.transport or target.reasons["shared-output"] or target.reasons["coupled-output"] then
			target.expected = nil
		end
	end
	plan.target_rates = targets
	-- Keep the existing public reason codes; the more specific diagnosis is for blueprint text.
	plan.uncertain_fuel_targets = uncertain_fuel_targets
end

return rate
