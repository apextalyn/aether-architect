-- Prototype helpers shared by the solver, layout and router.

local protos = { DEFAULT_INSERTER = "inserter" }

-- A spoilage chest has no recipe prototype. Model its input and result like a recipe.
function protos.step_recipe(step)
	if step.kind == "spoil" then
		local result = step.item and step.item:match("^item/(.+)$")
			or step.source_item
		local products = { { type = "item", name = result, amount = 1 } }
		return { name = step.recipe, energy = 0,
			ingredients = { { type = "item", name = step.source_item, amount = 1 } },
			products = products, main_product = products[1] }
	end
	return prototypes.recipe[step.recipe]
end

-- Factorio coordinates range from -1,000,000 to +1,000,000. Pack integer
-- tile coordinates without allocating a string for every map lookup.
function protos.tile_key(x, y)
	return x * 4194304 + y
end

function protos.box_tiles(bb)
	local x0 = math.floor(bb.left_top.x + 0.01)
	local y0 = math.floor(bb.left_top.y + 0.01)
	local x1 = math.ceil(bb.right_bottom.x - 0.01) - 1
	local y1 = math.ceil(bb.right_bottom.y - 0.01) - 1
	return x0, y0, x1, y1
end

function protos.is_consumer(e)
	if e.type == "electric-pole" or e.type == "electric-energy-interface" then
		return false
	end
	local ok, src = pcall(function() return e.prototype.electric_energy_source_prototype end)
	return ok and src ~= nil
end

-- Static verification and layout metrics work on the same factory entities.
local IGNORED = {
	["resource"] = true, ["item-entity"] = true, ["character"] = true,
	["corpse"] = true, ["character-corpse"] = true, ["highlight-box"] = true,
	["item-request-proxy"] = true, ["tile-ghost"] = true, ["explosion"] = true,
	["particle-source"] = true, ["smoke-with-trigger"] = true,
	["deconstructible-tile-proxy"] = true, ["fire"] = true, ["sticker"] = true,
	["projectile"] = true, ["speech-bubble"] = true, ["asteroid"] = true,
	["asteroid-chunk"] = true,
}
protos.IGNORED = IGNORED

function protos.scan_ents(s, area)
	local ents = {}
	for _, e in pairs(s.find_entities_filtered{ area = area }) do
		if e.valid and not IGNORED[e.type] then ents[#ents + 1] = e end
	end
	return ents
end

-- Only rows within the supply square can overlap a consumer. Count a
-- multi-tile box once, at its first row inside the square.
function protos.pole_coverage(poles, consumers)
	local rows = {}
	for i, c in ipairs(consumers) do
		for y = c.y0, c.y1 do
			local row = rows[y] or {}
			row[#row + 1] = i
			rows[y] = row
		end
	end
	local count, of = {}, {}
	for i, p in ipairs(poles) do
		local served, s = {}, p.supply
		local first = p.y - s
		for y = first, p.y + s do
			for _, j in ipairs(rows[y] or {}) do
				local c = consumers[j]
				if (y == first or y == c.y0) and p.x >= c.x0 - s and p.x <= c.x1 + s then
					served[#served + 1] = j
					count[j] = (count[j] or 0) + 1
				end
			end
		end
		of[i] = served
	end
	return count, of
end

-- each pole's neighbours within wire reach (bucketed), ascending index
function protos.pole_graph(poles)
	local B = 1
	for _, p in ipairs(poles) do B = math.max(B, math.ceil(p.reach)) end
	local bucket = {}
	for i, p in ipairs(poles) do
		local k = protos.tile_key(math.floor(p.x / B), math.floor(p.y / B))
		bucket[k] = bucket[k] or {}
		table.insert(bucket[k], i)
	end
	local adj = {}
	for i, p in ipairs(poles) do
		local a = {}
		local cx, cy = math.floor(p.x / B), math.floor(p.y / B)
		for by = cy - 1, cy + 1 do
			for bx = cx - 1, cx + 1 do
				for _, j in ipairs(bucket[protos.tile_key(bx, by)] or {}) do
					if j ~= i then
						local q = poles[j]
						local dx, dy = p.x - q.x, p.y - q.y
						local r = math.min(p.reach, q.reach)
						if dx * dx + dy * dy <= r * r then a[#a + 1] = j end
					end
				end
			end
		end
		table.sort(a)
		adj[i] = a
	end
	return adj
end

-- surface_conditions check (pressure, gravity, magnetic-field, ...).
function protos.conditions_ok(conditions, surface)
	if not conditions then return true end
	for _, c in pairs(conditions) do
		local value = surface.get_property(c.property)
		if (c.min and value < c.min) or (c.max and value > c.max) then
			return false, c, value
		end
	end
	return true
end

-- The receiver clamps machine and surface effects before research is added.
local function effect(proto, kind, global)
	local receiver = proto.effect_receiver
	if not receiver then return 0 end
	local bonus = receiver.base_effect[kind] or 0
	if global and receiver.uses_surface_effects then bonus = bonus + (global[kind] or 0) end
	local limits = receiver[kind .. "_limits"]
	return math.max(limits.low, math.min(limits.high, bonus))
end

function protos.machine_speed(proto, global)
	return proto.get_crafting_speed() * (1 + effect(proto, "speed", global))
end

-- Set of item names the force can currently obtain via an enabled recipe.
-- Used to keep the planner from picking machines/belts the player can't
-- actually build (editor super-machines, locked tiers, scenario stuff).
-- When planning, index local recipes in the same pass. Equipment can be
-- imported, so surface restrictions apply only to the recipe index.
function protos.buildable_items(force, surface)
	local items = {}
	local by_product = surface and {}
	for _, recipe in pairs(force.recipes) do
		if recipe.enabled and not recipe.hidden then
			local proto = recipe.prototype
			local eligible = surface and protos.conditions_ok(proto.surface_conditions, surface)
			for _, product in pairs(proto.products) do
				if product.type == "item" then items[product.name] = true end
				if eligible then
					local k = product.type .. "/" .. product.name
					local list = by_product[k] or {}
					list[#list + 1] = proto
					by_product[k] = list
				end
			end
		end
	end
	if by_product then
		local function by_name(a, b) return a.name < b.name end
		for _, list in pairs(by_product) do
			if list[2] then table.sort(list, by_name) end
		end
	end
	return items, by_product
end

-- Can this entity be placed using some buildable item?
function protos.is_buildable(proto, buildable)
	local items = proto.items_to_place_this
	if not items or #items == 0 then return false end
	for _, stack in pairs(items) do
		local name = type(stack) == "table" and stack.name or stack
		if buildable[name] then return true end
	end
	return false
end

-- Crafting categories of a recipe prototype. 2.1 gives every recipe a LIST
-- (`categories`; the old merged ones like chemistry-or-cryogenics are gone and
-- a battery is simply {chemistry, cryogenics}); 2.0 had a single `category`.
-- Reading an attribute a LuaObject doesn't have raises, hence the pcalls.
function protos.recipe_categories(proto)
	local ok, cats = pcall(function() return proto.categories end)
	if ok and cats then return cats end
	local ok2, cat = pcall(function() return proto.category end)
	return (ok2 and cat) and { cat } or {}
end

-- Fuel categories of an item: 2.1 `fuel_categories` (array, only present when
-- non-empty), 2.0 `fuel_category` (single string).
function protos.fuel_categories(item)
	local ok, cats = pcall(function() return item.fuel_categories end)
	if ok and cats then return cats end
	local ok2, cat = pcall(function() return item.fuel_category end)
	return (ok2 and cat) and { cat } or {}
end

-- Does a burner accepting `burner_cats` ({ [category] = true }) burn `item`?
function protos.burns(item, burner_cats)
	for _, c in ipairs(protos.fuel_categories(item)) do
		if burner_cats[c] then return true end
	end
	return false
end

-- Chance a recipe product is actually given, per craft. 2.1 replaced
-- `probability` with `independent_probability` (its own roll, default 1) and
-- `shared_probability` ({min, max}: one roll shared by the recipe's products
-- — uranium-235/238, asteroid reprocessing — given when min <= roll < max).
-- 2.0 had only `probability`.
function protos.product_probability(p)
	local prob = p.independent_probability or p.probability or 1
	local sp = p.shared_probability
	if type(sp) == "table" then
		prob = prob * ((sp.max or 1) - (sp.min or 0))
	end
	return prob
end

-- Use the larger of the declared footprint and collision box.
function protos.footprint(proto)
	local box = proto.collision_box
	local w = math.max(1, math.ceil(box.right_bottom.x - box.left_top.x))
	local h = math.max(1, math.ceil(box.right_bottom.y - box.left_top.y))
	if proto.tile_width and proto.tile_width > 0 then w = math.max(w, proto.tile_width) end
	if proto.tile_height and proto.tile_height > 0 then h = math.max(h, proto.tile_height) end
	return w, h
end

-- A dedicated rear belt avoids feeding the third ingredient through a gap
-- at every machine. Further ingredients use the exposed flanks of the row.
function protos.extended_feeds(recipe, machine, items, external)
	if #items < 3 then return end
	local w, h = protos.footprint(machine)
	if w < 2 or h < 2 then return end
	local fluids = 0
	for _, ing in ipairs(recipe.ingredients) do
		if ing.type == "fluid" then fluids = fluids + 1 end
	end
	if fluids > 1 or (fluids == 1 and w < 3) then return end
	for _, product in ipairs(recipe.products) do
		if product.type == "fluid" then return end
	end
	if #items == 3 then
		if fluids == 0 then
			-- With two external belts, the remaining internal flow can reach all
			-- pickups without crossing either inlet at every machine.
			if w < 4 then return end
			local supplied = 0
			for _, item in ipairs(items) do if external(item.name) then supplied = supplied + 1 end end
			if supplied ~= 2 then return end
		else
			for _, item in ipairs(items) do if external(item.name) then return end end
		end
	end
	if external(items[3].name) then
		if not external(items[2].name) then
			items[2], items[3] = items[3], items[2]
		elseif not external(items[1].name) then
			items[1], items[3] = items[3], items[1]
		end
	end
	-- Keep perishable inputs on a full belt, where the normal drain can run.
	local function perishable(item)
		return protos.spoils_to_trigger(item.name) or protos.spoil_closure(item.name)[1]
	end
	for i = 4, #items do
		if perishable(items[i]) then
			for _, j in ipairs({1, 2, 3}) do
				if not perishable(items[j]) then
					items[i], items[j] = items[j], items[i]
					break
				end
			end
		end
	end
	-- A far external belt walls off the near approach between the flank
	-- pickups. Break equal-demand ties without changing inserter sizing.
	if #items > 3 and items[1].amount == items[2].amount
		and not external(items[1].name) and external(items[2].name) then
		items[1], items[2] = items[2], items[1]
	end
	local supported = 3
	for i = 4, #items do
		if supported == 3 + 2 * h then break end
		if not perishable(items[i]) then
			supported = supported + 1
			items[i], items[supported] = items[supported], items[i]
		end
	end
	return supported
end

-- Buildable belt tiers, slowest -> fastest (names, for the chooser GUI).
function protos.belt_choices(buildable)
	local list = {}
	for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "type", type = "transport-belt" } }) do
		if not proto.hidden and protos.is_buildable(proto, buildable) then
			list[#list + 1] = proto
		end
	end
	table.sort(list, function(a, b)
		if a.belt_speed ~= b.belt_speed then return a.belt_speed < b.belt_speed end
		return a.name < b.name
	end)
	local names = {}
	for i, p in ipairs(list) do names[i] = p.name end
	return names
end

local function inserter_reach(proto)
	local ok, pos = pcall(function() return proto.inserter_pickup_position end)
	if not ok or not pos then return nil end
	local x = pos.x or pos[1] or 0
	local y = pos.y or pos[2] or 0
	return math.floor(math.max(math.abs(x), math.abs(y)) + 0.5)
end

local function rotation_speed(proto)
	-- Use the runtime getter for inserter speed. `rotation_speed` belongs
	-- to vehicles and `inserter_rotation_speed` is a data-stage field.
	local ok, s = pcall(function()
		return proto.get_inserter_rotation_speed()
	end)
	return (ok and s) or 0
end

-- items per swing: 1 + the prototype's own bonus + the force's researched
-- capacity (bulk inserters use the bulk bonus, everything else the regular
-- inserter stack bonus)
local function hand_size(proto, force)
	local hand = 1
	pcall(function()
		hand = hand + (proto.inserter_stack_size_bonus or 0)
		if force then
			if proto.bulk then
				hand = hand + (force.bulk_inserter_capacity_bonus or 0)
			else
				hand = hand + (force.inserter_stack_size_bonus or 0)
			end
		end
	end)
	return hand
end

-- Buildable reach-1 electric inserters, slowest -> fastest rotation (names).
-- Reach-2 (long-handed) is excluded: the far input belt needs it specifically.
function protos.inserter_choices(buildable)
	local list = {}
	for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "type", type = "inserter" } }) do
		if not proto.hidden and protos.is_buildable(proto, buildable)
			and not proto.burner_prototype and inserter_reach(proto) == 1 then
			list[#list + 1] = proto
		end
	end
	table.sort(list, function(a, b)
		local ra, rb = rotation_speed(a), rotation_speed(b)
		if ra ~= rb then return ra < rb end
		return a.name < b.name
	end)
	local names = {}
	for i, p in ipairs(list) do names[i] = p.name end
	return names
end

-- Belt set for the chosen tier (or fastest buildable when no choice), with
-- its matching underground and splitter. max_span is the entrance->exit
-- distance we allow, kept one tile conservative so an off-by-one in
-- max_underground_distance can never emit unpaired ends.
function protos.belt_set(buildable, choice)
	local best = choice and prototypes.entity[choice] or nil
	if not best then
		for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "type", type = "transport-belt" } }) do
			if not proto.hidden and protos.is_buildable(proto, buildable) then
				if not best or proto.belt_speed > best.belt_speed then best = proto end
			end
		end
	end
	best = best or prototypes.entity["transport-belt"]

	local underground = best.related_underground_belt
	local splitter
	for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "type", type = "splitter" } }) do
		if not proto.hidden and proto.belt_speed == best.belt_speed
			and protos.is_buildable(proto, buildable) then
			splitter = proto
			break
		end
	end

	return {
		belt = best.name,
		items_per_sec = best.belt_speed * 60 * 8,
		shared_supply = splitter ~= nil and underground ~= nil
			and underground.belt_speed == best.belt_speed and protos.is_buildable(underground, buildable),
		underground = underground and underground.name or "underground-belt",
		max_span = math.max(2, (underground and underground.max_underground_distance or 5) - 1),
		splitter = splitter and splitter.name or "splitter",
	}
end

-- List buildable machines allowed on this surface, fastest first. The
-- player can choose a burner machine here even when automation prefers
-- electric machines.
function protos.machine_choices(surface, force, buildable)
	buildable = buildable or protos.buildable_items(force)
	local global = surface.global_effect
	local by_cat, speeds = {}, {}
	for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "crafting-machine" } }) do
		if not proto.hidden
			and protos.conditions_ok(proto.surface_conditions, surface)
			and protos.is_buildable(proto, buildable) then
			speeds[proto] = protos.machine_speed(proto, global)
			for category in pairs(proto.crafting_categories) do
				by_cat[category] = by_cat[category] or {}
				table.insert(by_cat[category], proto)
			end
		end
	end
	local names = {}
	for category, list in pairs(by_cat) do
		table.sort(list, function(a, b)
			if speeds[a] ~= speeds[b] then return speeds[a] > speeds[b] end
			return a.name < b.name
		end)
		local n = {}
		for i, p in ipairs(list) do n[i] = p.name end
		names[category] = n
	end
	return names
end

function protos.pole_name(buildable)
	return buildable["medium-electric-pole"] and "medium-electric-pole" or "small-electric-pole"
end

-- Fluid INPUT connections of a crafting machine, oriented so they point at
-- a chosen edge ("south" or "east"). 2.0 runtime shape: fluidbox_prototypes
-- -> pipe_connections with `positions` = the 4 cardinal rotations (N/E/S/W)
-- and the UNROTATED prototype `direction`. Most machines put fluid inputs
-- on their facing side, but not all — the cryogenic plant's inputs are on
-- the side OPPOSITE its facing — so the facing that lands input #1 on the
-- wanted edge must be derived from the data, never assumed.
-- Returns nil (no data / no fluid input boxes) or:
--   { facing = game direction for the machine,
--     offsets = { { dx, dy } per input fluidbox } }
-- where dx/dy locate the connection cell in tiles from the machine's
-- top-left tile (the adjoining pipe goes one tile further, off that edge).
local EDGE_DIR = { north = 0, east = 4, south = 8, west = 12 }

-- Assembling machines bind their boxes to the recipe and ignore prototype filters.
local function accept_set(fb)
	local filter = fb.entity.type ~= "assembling-machine" and fb.filter
	return filter and { [filter.name] = true } or false
end

-- A recipe either pins all boxes on a side or lets the game distribute its
-- fluids. Indices count inputs and outputs separately, in prototype order.
function protos.indexed_boxes(proto, side, entries)
	local indexed, selected
	for _, entry in ipairs(entries) do
		if (entry.fluidbox_index or 0) > 0 then
			if not indexed then
				indexed, selected = {}, {}
				for _, fb in ipairs(proto.fluidbox_prototypes or {}) do
					if fb.production_type == side then indexed[#indexed + 1] = fb end
				end
			end
			local box = indexed[entry.fluidbox_index]
			if not box then return {} end
			selected[#selected + 1] = box
		end
	end
	return selected
end

-- Connection offsets (cells within the footprint, {dx,dy} from the
-- top-left tile) of every `ptype` fluidbox landing on `edge` at `facing`.
local function conns_at_facing(proto, facing, edge, ptype, boxes)
	local fbs = boxes or proto.fluidbox_prototypes
	if not fbs or not fbs[1] then return nil end
	local w, h = protos.footprint(proto)
	local want = EDGE_DIR[edge]
	local rot = math.floor(facing / 4) + 1
	local offsets = {}
	for _, fb in ipairs(fbs) do
		if fb.production_type == ptype then
			for _, c in ipairs(fb.pipe_connections or {}) do
				if (c.connection_type or "normal") == "normal"
					and ((c.direction or 0) + facing) % 16 == want then
					local pos = c.positions[rot]
					offsets[#offsets + 1] = {
						dx = math.floor(w / 2 + (pos.x or pos[1])),
						dy = math.floor(h / 2 + (pos.y or pos[2])),
						accepts = accept_set(fb),
					}
					break
				end
			end
		end
	end
	if not offsets[1] then return nil end
	return { facing = facing, offsets = offsets }
end
protos.conns_at_facing = conns_at_facing

-- Facing that lands the FIRST `ptype` connection on `edge`, plus the
-- offsets of every `ptype` fluidbox there (nil when some box has none).
local function fluid_conns(proto, edge, ptype, boxes)
	local fbs = boxes or proto.fluidbox_prototypes
	if not fbs or not fbs[1] then return nil end
	local first
	for _, fb in ipairs(fbs) do
		if fb.production_type == ptype then
			for _, c in ipairs(fb.pipe_connections or {}) do
				if (c.connection_type or "normal") == "normal" then
					first = c
					break
				end
			end
			break
		end
	end
	if not first then return nil end
	local facing = (EDGE_DIR[edge] - (first.direction or 0)) % 16
	return conns_at_facing(proto, facing, edge, ptype, fbs)
end

function protos.fluid_inputs(proto, edge, boxes)
	return fluid_conns(proto, edge, "input", boxes)
end

-- Per-BOX placement at a fixed `facing`: for every `ptype` fluidbox, the
-- edge its first normal connection lands on and the connection cell
-- {dx,dy} from the top-left tile — in BOX ORDER, matching the game's
-- i-th-fluid-ingredient ↔ i-th-input-box pairing. Unlike conns_at_facing
-- this keeps boxes landing on DIFFERENT edges indexable (the
-- electromagnetic plant's two inputs sit on opposite edges at every
-- rotation).
function protos.conns_by_box(proto, facing, ptype, selected)
	local fbs = selected or proto.fluidbox_prototypes
	if not fbs or not fbs[1] then return nil end
	local w, h = protos.footprint(proto)
	local rot = math.floor(facing / 4) + 1
	local DIR_EDGE = { [0] = "north", [4] = "east",
		[8] = "south", [12] = "west" }
	local out = {}
	for _, fb in ipairs(fbs) do
		if fb.production_type == ptype then
			for _, c in ipairs(fb.pipe_connections or {}) do
				if (c.connection_type or "normal") == "normal" then
					local pos = c.positions[rot]
					out[#out + 1] = {
						edge = DIR_EDGE[((c.direction or 0) + facing) % 16],
						dx = math.floor(w / 2 + (pos.x or pos[1])),
						dy = math.floor(h / 2 + (pos.y or pos[2])),
						accepts = accept_set(fb),
					}
					break
				end
			end
		end
	end
	if not out[1] then return nil end
	return out
end

-- Determine which input boxes each fluid ingredient binds to
-- at `facing` (probed live, 2.1): filtered boxes take their filter's
-- fluid (protos.pair_fluid_boxes, one box each); otherwise the recipe's
-- fluids take the input boxes IN ORDER and a machine with more boxes than
-- fluids hands the extras to the FIRST fluids - the cryogenic plant's
-- sulfur binds water to its boxes 1 AND 2 and petroleum gas to box 3, a
-- one-fluid recipe binds every box. Returns { [i] = { conns_by_box
-- entries } } or nil.
function protos.fluid_box_groups(proto, facing, fluid_names, selected)
	local boxes = protos.conns_by_box(proto, facing, "input", selected)
	local n = #fluid_names
	if not boxes or n == 0 or #boxes < n then return nil end
	local acc, any_filter = {}, false
	for bi = 1, #boxes do
		acc[bi] = boxes[bi].accepts
		if acc[bi] then any_filter = true end
	end
	local groups = {}
	if any_filter then
		local pair = protos.pair_fluid_boxes(fluid_names, acc)
		if not pair then return nil end
		for i = 1, n do
			if not boxes[pair[i]] then return nil end
			groups[i] = { boxes[pair[i]] }
		end
		return groups
	end
	local k = #boxes
	local base, extra = math.floor(k / n), k % n
	local idx = 1
	for i = 1, n do
		groups[i] = {}
		for _ = 1, base + ((i <= extra) and 1 or 0) do
			groups[i][#groups[i] + 1] = boxes[idx]
			idx = idx + 1
		end
	end
	return groups
end

-- Match each ingredient to a fluid box whose filter accepts it. Give
-- unique matches priority when allocating shared boxes. Return nil when
-- no box is filtered or the filtered boxes cannot serve every ingredient.
function protos.pair_fluid_boxes(fluid_names, accepts, allowed)
	local n = #fluid_names
	if not accepts or n == 0 or #accepts < n then return nil end
	local cands, any_filter = {}, false
	for i = 1, n do
		local list = {}
		for b = 1, #accepts do
			if not allowed or allowed[b] then
				local set = accepts[b]
				if set then
					any_filter = true
					if set[fluid_names[i]] then list[#list + 1] = b end
				else
					list[#list + 1] = b
				end
			end
		end
		if not list[1] then return nil end
		cands[i] = list
	end
	if not any_filter then return nil end
	local taken, pair = {}, {}
	local left = n
	while left > 0 do
		local progressed = false
		for i = 1, n do
			if not pair[i] then
				local avail, cnt = nil, 0
				for _, b in ipairs(cands[i]) do
					if not taken[b] then
						cnt = cnt + 1
						avail = avail or b
					end
				end
				if cnt == 0 then return nil end
				if cnt == 1 and avail then
					pair[i] = avail
					taken[avail] = true
					left = left - 1
					progressed = true
				end
			end
		end
		if not progressed then
			for i = 1, n do
				if not pair[i] then
					for _, b in ipairs(cands[i]) do
						if not taken[b] then
							pair[i] = b
							taken[b] = true
							left = left - 1
							break
						end
					end
					break
				end
			end
		end
	end
	return pair
end

-- Every OUTSIDE tile ({dx,dy} from the top-left tile) where any of
-- `proto`'s fluidboxes connects at `facing` — a plain pipe on such a tile
-- joins the machine's fluid system instantly, so the piper must treat
-- them as walls (its routes pass foreign machines all the time)
function protos.conn_tiles(proto, facing)
	local ok, fbs = pcall(function() return proto.fluidbox_prototypes end)
	if not ok or not fbs or not fbs[1] then return nil end
	local w, h = protos.footprint(proto)
	local rot = math.floor((facing or 0) / 4) + 1
	local STEP = { [0] = { 0, -1 }, [4] = { 1, 0 },
		[8] = { 0, 1 }, [12] = { -1, 0 } }
	local out = {}
	for _, fb in ipairs(fbs) do
		for _, c in ipairs(fb.pipe_connections or {}) do
			if (c.connection_type or "normal") == "normal" then
				local pos = c.positions[rot]
				local d = ((c.direction or 0) + (facing or 0)) % 16
				local s = STEP[d]
				if s and pos then
					out[#out + 1] = {
						dx = math.floor(w / 2 + (pos.x or pos[1])) + s[1],
						dy = math.floor(h / 2 + (pos.y or pos[2])) + s[2],
					}
				end
			end
		end
	end
	return out[1] and out or nil
end

-- Where a machine's fluid OUTPUTS land — the export side of fluid-product
-- steps (thruster fuel): the layout faces the machine so its outputs meet
-- the east riser, and serves the inputs wherever that facing puts them.
function protos.fluid_outputs(proto, edge, boxes)
	return fluid_conns(proto, edge, "output", boxes)
end

-- A recipe can forbid productivity modules and still receive built-in
-- productivity and the force's recipe productivity research.
function protos.prod_bonus(recipe_proto, machine_proto, force, global)
	if not (recipe_proto and machine_proto) then return 0 end
	local recipe = force and force.recipes[recipe_proto.name]
	local bonus = effect(machine_proto, "productivity", global) + (recipe and recipe.productivity_bonus or 0)
	return math.max(0, math.min(recipe_proto.maximum_productivity or math.huge, bonus))
end

function protos.product_amount(recipe, index, product, productivity)
	if recipe.get_product_amount then
		return recipe.get_product_amount(index, productivity or 0)
	end
	-- Spoiling in a chest uses a synthetic recipe with a fixed output.
	return product.amount
end

function protos.item_output(recipe, productivity)
	local amount = 0
	for i, product in ipairs(recipe.products) do
		if product.type == "item" then
			amount = amount + protos.product_amount(recipe, i, product, productivity)
		end
	end
	return amount
end

-- Choose suitable fuel by spoilage risk, whether it can be mined, and energy
-- per item. Use the item name to break ties. Return nil without suitable fuel.
function protos.fuel_for(machine_proto)
	local ok, burner = pcall(function() return machine_proto.burner_prototype end)
	if not ok or not burner then return nil end
	local cats = burner.fuel_categories
	if not (cats and next(cats)) then return nil end
	local mined = {}
	local ok_r, resources = pcall(prototypes.get_entity_filtered,
		{ { filter = "type", type = "resource" } })
	for _, r in pairs(ok_r and resources or {}) do
		local mp = r.mineable_properties
		for _, p in ipairs(mp and mp.products or {}) do
			if p.type == "item" then mined[p.name] = true end
		end
	end
	local function rank(item)
		local spoils = (item.get_spoil_ticks and item.get_spoil_ticks() or 0) > 0
		return {
			protos.spoils_to_trigger(item.name) and 1 or 0,
			spoils and 1 or 0,
			mined[item.name] and 0 or 1,
			-item.fuel_value,
		}
	end
	local function better(a, ra, b, rb)
		for i = 1, #ra do
			if ra[i] ~= rb[i] then return ra[i] < rb[i] end
		end
		return a.name < b.name
	end
	local best, best_rank
	for _, item in pairs(prototypes.item or {}) do
		if (item.fuel_value or 0) > 0 and protos.burns(item, cats) then
			local r = rank(item)
			if not best or better(item, r, best, best_rank) then
				best, best_rank = item, r
			end
		end
	end
	return best
end

local function mined_amount(p, ignored)
	local low, high = p.amount or p.amount_min, p.amount or p.amount_max
	local extra = p.extra_count_fraction or 0
	-- Apply exclusions to each possible roll before taking the mean.
	ignored = ignored or 0
	local first = math.max(low, ignored)
	if first > high then return 0, 0 end
	local eligible = (high - first + 1) / (high - low + 1)
	local amount = eligible * ((first + high) / 2 - ignored + extra)
	local probability = protos.product_probability(p)
	local fixed = probability == 1 and low == high and (extra == 0 or extra == 1) and amount or nil
	return amount * probability, fixed
end

-- Treat resources mined on this surface as external inputs. On a space
-- platform, use production recipes such as asteroid crushing. On planets,
-- use the map's resource list. Labs and custom surfaces can use any deposit.
function protos.mined_items(surface)
	local out = {}
	local okg, gravity = pcall(surface.get_property, "gravity")
	if okg and gravity == 0 then return out end
	local ok_r, resources = pcall(prototypes.get_entity_filtered,
		{ { filter = "type", type = "resource" } })
	if not ok_r or not resources then return out end
	local placed
	pcall(function()
		-- only PLANETS are trusted to list their patches; a lab or mod
		-- surface with ore generation off still mines whatever it's given
		if not surface.planet then return end
		local mgs = surface.map_gen_settings
		local s = mgs and mgs.autoplace_settings
			and mgs.autoplace_settings.entity
			and mgs.autoplace_settings.entity.settings
		if not (s and next(s)) and surface.planet then
			mgs = surface.planet.prototype.map_gen_settings
			s = mgs and mgs.autoplace_settings
				and mgs.autoplace_settings.entity
				and mgs.autoplace_settings.entity.settings
		end
		if s and next(s) then placed = s end
	end)
	-- item -> resource entity name (name-sorted: deterministic when two
	-- resources yield the same item)
	local names = {}
	for name in pairs(resources) do names[#names + 1] = name end
	table.sort(names)
	for _, name in ipairs(names) do
		local r = resources[name]
		if not placed or placed[name] then
			local mp = r.mineable_properties
			for _, p in ipairs(mp and mp.products or {}) do
				if p.type == "item" and not out[p.name] and mined_amount(p) > 0 then
					out[p.name] = name
				end
			end
		end
	end
	return out
end

-- Keys ("item/x", "fluid/y") NATIVE to this surface: the mineable products
-- of every entity the PLANET autoplaces (ore patches, plants, trees, rocks,
-- fish, fluid wells and vents) and the fluid of every autoplaced tile
-- (offshore water, lava, heavy oil, ammoniacal ocean). nil when the
-- surface is not a planet with a known autoplace list (platforms, labs, mod
-- surfaces): the solver's "obtainable here" tier is then neutral.
function protos.native_items(surface)
	local placed, tiles
	pcall(function()
		if not surface.planet then return end
		local okg, gravity = pcall(surface.get_property, "gravity")
		if okg and gravity == 0 then return end
		local function lists(mgs)
			local ap = mgs and mgs.autoplace_settings
			return ap and ap.entity and ap.entity.settings,
				ap and ap.tile and ap.tile.settings
		end
		local s, t = lists(surface.map_gen_settings)
		if not (s and next(s)) then
			s, t = lists(surface.planet.prototype.map_gen_settings)
		end
		if s and next(s) then placed, tiles = s, t end
	end)
	if not placed then return nil end
	local out = {}
	for name in pairs(placed) do
		local e = prototypes.entity[name]
		local mp = e and e.mineable_properties
		for _, p in ipairs(mp and mp.products or {}) do
			if p.type == "item" or p.type == "fluid" then
				out[p.type .. "/" .. p.name] = true
			end
		end
	end
	for name in pairs(tiles or {}) do
		local tp = prototypes.tile[name]
		local ok, fl = pcall(function() return tp and tp.fluid end)
		if ok and fl then out["fluid/" .. fl.name] = true end
	end
	return out
end

-- Electric mining drills that can mine `resource_name` here, best first
-- (fastest; then name). Burner drills are left out — fuel is a logistics
-- chain of its own — and so are resources needing a mining fluid
-- (uranium wants sulfuric acid piped to every drill; not supported yet).
function protos.drill_choices(resource_name, surface, force, buildable)
	local res = prototypes.entity[resource_name]
	local mp = res and res.mineable_properties
	if not (mp and mp.minable) or mp.required_fluid then return {} end
	buildable = buildable or protos.buildable_items(force)
	local list, speeds = {}, {}
	local global = surface.global_effect
	for _, d in pairs(prototypes.get_entity_filtered{
			{ filter = "type", type = "mining-drill" } }) do
		local cats = d.resource_categories
		if not d.hidden and not d.burner_prototype
			and cats and cats[res.resource_category]
			and protos.conditions_ok(d.surface_conditions, surface)
			and protos.is_buildable(d, buildable) then
			list[#list + 1] = d
			speeds[d] = d.mining_speed * (1 + effect(d, "speed", global))
		end
	end
	table.sort(list, function(a, b)
		if speeds[a] ~= speeds[b] then return speeds[a] > speeds[b] end
		return a.name < b.name
	end)
	local names = {}
	for i, d in ipairs(list) do names[i] = d.name end
	return names
end

-- Two items fit at the drop. Beyond that the expected wait is linear
-- in the batch size. Only empty, single and same-stack pairs need their
-- own probabilities. Condition on the shared roll before combining stacks.
local function small_drops(products, bonus)
	local cuts = {0, 1}
	for _, p in ipairs(products) do
		local sp = p.shared_probability
		if sp and (sp.min or 0) > 0 then cuts[#cuts + 1] = sp.min end
		if sp and (sp.max or 1) < 1 then cuts[#cuts + 1] = sp.max end
	end
	table.sort(cuts)
	local zero, one, pair = 0, 0, 0
	for i = 2, #cuts do
		local roll, weight = cuts[i - 1], cuts[i] - cuts[i - 1]
		if weight > 0 then
			local z, s, d = 1, 0, 0
			for _, p in ipairs(products) do
				local sp = p.shared_probability
				if p.type == "item" and (not sp or (roll >= (sp.min or 0) and roll < (sp.max or 1))) then
					local low, high = p.amount or p.amount_min, p.amount or p.amount_max
					local prob = p.independent_probability or p.probability or 1
					local top = high + (p.extra_count_fraction or 0) - (bonus and p.ignored_by_productivity or 0)
					local function cdf(n)
						return 1 - prob * math.max(0, math.min(1, (top - n) / (high - low + 1)))
					end
					local a, b, c = cdf(0), cdf(1), cdf(2)
					d, s, z = d * a + z * (c - b), s * a + z * (b - a), z * a
				end
			end
			zero, one, pair = zero + z * weight, one + s * weight, pair + d * weight
		end
	end
	return zero, one, pair
end

local function mine_batch(products, item_name, bonus, lane)
	local batch = {size = 0, target = 0, stack = 0}
	for _, p in ipairs(products) do
		if p.type == "item" then
			local amount, fixed = mined_amount(p, bonus and p.ignored_by_productivity or 0)
			batch.size = batch.size + amount
			batch.stack = fixed and batch.stack and math.max(batch.stack, fixed)
			if not item_name or p.name == item_name then batch.target = batch.target + amount end
		end
	end
	if lane and not batch.stack then
		batch.zero, batch.one, batch.pair = small_drops(products, bonus)
		-- E[max(0, N - 2)] differs from max(0, E[N] - 2).
		batch.excess = math.max(0, batch.size - 2 + 2 * batch.zero + batch.one)
	end
	return batch
end

-- A drill pauses mining while unloading a batch. Each product stack
-- releases one item per tick. The lane advances one slot in 60/lane ticks.
local function unloading_time(period, lane, batch, bonus, productivity)
	local slot, paused = 60 / lane, 0
	local previous, last, busy = nil, 0, 0
	local function drop(tick, items, count)
		local gap = tick - last
		local backlog = math.max(0, busy - gap)
		if previous and not previous.stack then
			-- Average the remaining occupancy after the lane has advanced.
			local z, s, d = previous.zero, previous.one, previous.pair
			local full = math.max(0, 2 * slot - gap)
			backlog = z * backlog + s * math.min(full, math.max(0, busy + slot - gap))
				+ d * math.min(full, math.max(0, busy + 2 * slot - 1 - gap)) + (1 - z - s - d) * full
		end
		local delay
		if items.stack then
			delay = math.max(0, items.stack - 1, math.floor(backlog + (items.size - 2) * slot + 1e-9))
			busy = backlog + items.size * slot - delay
		else
			delay = items.excess * slot + items.pair * math.max(0, 1 - backlog)
				+ items.one * math.max(0, backlog - slot) + (1 - items.zero - items.one) * backlog
			busy = backlog
		end
		paused = paused + count * delay
		previous, last = items, tick
	end
	if not bonus or bonus.size == 0 then
		drop(0, batch, 1)
		return paused
	end
	-- Whole-percent bonuses repeat within 100 cycles. The bonus pulse
	-- precedes the regular drop by one tick when both fall due together.
	local previous_bonus, burst = 0, 10
	for i = 1, 100 do
		local earned = math.floor(i * productivity + 1e-9)
		-- Bound work even for extreme research. Fold interior pulses
		-- after the initial burst and retain the final pulse separately.
		local pulses = earned - previous_bonus
		for j = 1, math.min(pulses, burst + 1) do
			local index = j > burst and earned or previous_bonus + j
			local count = j == burst and math.max(1, pulses - burst) or 1
			drop(math.ceil(index * period / productivity - 1e-9) - 1, bonus, count)
			if count > 1 then last = math.ceil((earned - 1) * period / productivity - 1e-9) - 1 end
		end
		drop(math.ceil(i * period - 1e-9), batch, 1)
		previous_bonus = earned
	end
	return paused / 100
end

-- Return nominal item and total rates, plus the rate after belt unloading pauses.
function protos.drill_rate(drill_name, resource_name, force, item_name, global, lane)
	local d = prototypes.entity[drill_name]
	local res = prototypes.entity[resource_name]
	local mp = res and res.mineable_properties
	if not (d and mp) then return 0, 0 end
	local research = d.uses_force_mining_productivity_bonus and force.mining_drill_productivity_bonus or 0
	local productivity = math.max(0, research + effect(d, "productivity", global))
	local batch = mine_batch(mp.products or {}, item_name, false, lane)
	local bonus = productivity > 0 and mine_batch(mp.products or {}, item_name, true, lane) or nil
	local target = batch.target + productivity * (bonus and bonus.target or 0)
	local total = batch.size + productivity * (bonus and bonus.size or 0)
	local cycles = d.mining_speed * (1 + effect(d, "speed", global)) / mp.mining_time
	local unload
	if lane and (not batch.stack or batch.size > 1) then
		local ticks = 60 / cycles
		local delay = unloading_time(ticks, lane, batch, bonus, productivity)
		if delay > 0 then unload = 60 * total / (ticks + delay) end
	end
	return cycles * target, cycles * total, unload
end

-- Burner fuel supplies the machine's draw divided by the burner's efficiency.
function protos.energy_per_craft(recipe_proto, machine_proto, global)
	local joules_per_tick = machine_proto.energy_usage or 0
	local seconds = recipe_proto.energy / protos.machine_speed(machine_proto, global)
	local burner = machine_proto.burner_prototype
	return joules_per_tick * 60 * seconds * (1 + effect(machine_proto, "consumption", global))
		/ (burner and burner.effectivity or 1)
end

-- Ordered chain of what an item spoils into (jelly -> spoilage). Empty for
-- non-spoiling items. Drives the spoilage drain taps.
function protos.spoil_closure(item_name)
	local out = {}
	local ok, p = pcall(function()
		return prototypes.item and prototypes.item[item_name]
	end)
	if not ok then return out end
	local guard = 0
	while p and p.spoil_result and guard < 10 do
		out[#out + 1] = p.spoil_result.name
		p = prototypes.item[p.spoil_result.name]
		guard = guard + 1
	end
	return out
end

-- Items that do something DANGEROUS when they spoil (biter eggs hatch a
-- big biter): no item comes out, so spoilage drains can't catch it. Such
-- ingredients are avoided by the auto-pick and their belts guarded with
-- spoiled-first taps.
function protos.spoils_to_trigger(item_name)
	local ok, p = pcall(function()
		return prototypes.item and prototypes.item[item_name]
	end)
	if not ok or not p then return false end
	local ok2, t = pcall(function() return p.spoil_to_trigger_result end)
	return ok2 and t ~= nil
end

-- The ingredient a recipe also produces (bacteria cultivation: 1 in, 4
-- out). Catalysts are served by a dedicated REVERSE inserter picking them
-- back off the machine's own output belt — a long belt loop through the
-- input belts would let them spoil in transit (bacteria live 60 s).
-- FULL catalysts (back >= amount) need a seeder or an outside starting
-- batch. PARTIAL catalysts cannot self-sustain. The item
-- still rides the input belt at the NET rate while the re-pickup recovers
-- the returns. The recovery is not optional: the solver banks the returned
-- share against demand (surplus banking), so without it the belts
-- undersupply by exactly the banked fraction. `back` is the expected
-- return per craft, `repick` what the re-pickup inserter moves.
function protos.catalyst_of(recipe_proto, productivity)
	local products = recipe_proto.products
	for _, ing in ipairs(recipe_proto.ingredients) do
		if ing.type == "item" then
			local back = 0
			for i, p in ipairs(products) do
				if p.type == "item" and p.name == ing.name then
					back = back + protos.product_amount(recipe_proto, i, p, productivity)
				end
			end
			if back > 0 then
				return { name = ing.name, amount = ing.amount, back = back,
					repick = math.min(ing.amount, back),
					partial = (back < ing.amount - 1e-9) or nil }
			end
		end
	end
	return nil
end

-- A dedicated outside feed leaves the full return available for export.
function protos.return_pickup(recipe, step)
	if step.kind == "spoil" or (step.return_outlet and step.return_outlet.external) then return nil end
	return protos.catalyst_of(recipe, step.productivity)
end

-- Make `to` condition-identical to `from` by copying every surface
-- property (pressure, gravity, ...). The blueprint scratch surface needs
-- this before stamping: surface-locked recipes (Gleba's pressure-2000
-- bacteria chain) silently FAIL to assign on a surface that doesn't meet
-- their conditions, leaving machines without recipes.
function protos.copy_surface_properties(from, to)
	to.global_effect = from.global_effect
	for name in pairs(prototypes.surface_property or {}) do
		pcall(function() to.set_property(name, from.get_property(name)) end)
	end
end

-- Plain (non-infinity) chest for spoilage buffers — an infinity chest
-- would fabricate items instead of letting them spoil. Surface-aware:
-- Space Age gravity-locks EVERY plain/logistic chest (min 0.1), so on a
-- space platform there is no legal container at all — returns nil, and
-- the solver must not emit spoil-buffer steps there.
function protos.chest_name(buildable, surface)
	local function legal(proto)
		return proto and not proto.hidden
			and protos.is_buildable(proto, buildable)
			and (not surface
				or protos.conditions_ok(proto.surface_conditions, surface))
	end
	if legal(prototypes.entity["steel-chest"]) then
		return "steel-chest"
	end
	local best
	for name, proto in pairs(prototypes.get_entity_filtered{
		{ filter = "type", type = "container" } }) do
		if legal(proto) and (not best or name < best) then
			best = name
		end
	end
	return best
end

-- Calculate items per second from full swings per second times researched
-- hand size. The prototype reports turns per tick.
local function swing_ticks(speed)
	return 2 * math.max(1, math.ceil(0.5 / speed) - 1)
end

function protos.inserter_throughput(name, force, belt_ips)
	local proto = name and prototypes.entity[name]
	if not proto then return nil end
	local speed = rotation_speed(proto)
	if speed <= 0 then return nil end
	local hand = hand_size(proto, force)
	if belt_ips and hand > 1 then
		-- Picking successive items off a moving belt takes time between swings.
		local pickup = (hand - 1) * 2
		return math.min(belt_ips, 60 * hand / (swing_ticks(speed) + pickup))
	end
	return speed * 60 * hand
end

function protos.inserter_belt_output(name, force, belt_ips)
	local proto = name and prototypes.entity[name]
	if not proto then return nil end
	local speed = rotation_speed(proto)
	if speed <= 0 then return nil end
	local hand = hand_size(proto, force)
	local stack = math.min(proto.inserter_max_belt_stack_size or 1,
		1 + (force and force.belt_stack_size_bonus or 0))
	if proto.grab_less_to_match_belt_stack and hand > stack then
		hand = hand - hand % stack
	end
	local drops = math.ceil(hand / stack)
	local lane_ips = belt_ips / 2
	-- The first two drops can use the free space at the landing point.
	-- Subsequent drops wait for the lane to move by one item spacing.
	local drop_ticks = math.max(drops - 1, math.floor((drops - 2) * 60 / lane_ips))
	-- A mixed output can need a separate swing for each different item.
	local swing = swing_ticks(speed)
	return math.min(lane_ips * stack, 60 * hand / (swing + drop_ticks)), 60 / swing
end

-- Return the standard bulk inserter if the force can build it and it can
-- reach one tile. Measure its throughput with the researched stack size.
local BULK = "bulk-inserter"
function protos.bulk_name(buildable)
	local proto = prototypes.entity[BULK]
	if not proto or proto.hidden then return nil end
	if proto.burner_prototype then return nil end
	if inserter_reach(proto) ~= 1 then return nil end
	if buildable and not protos.is_buildable(proto, buildable) then
		return nil
	end
	return BULK
end

-- Record the capacity research bonus used to estimate bulk throughput.
function protos.bulk_hand(force)
	local proto = prototypes.entity[BULK]
	if not proto then return nil end
	return hand_size(proto, force)
end

-- Return bulk inserter details once per build so placement and verification
-- use the same throughput and researched capacity.
function protos.bulk_info(buildable, force)
	local name = protos.bulk_name(buildable)
	if not name then return nil end
	local ips = protos.inserter_throughput(name, force)
	if not ips then return nil end
	local bonus = 0
	pcall(function() bonus = force and force.bulk_inserter_capacity_bonus or 0 end)
	return { name = name, ips = ips, bonus = bonus, hand = protos.bulk_hand(force) }
end

return protos
