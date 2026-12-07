-- Prototype helpers shared by the solver, layout and router.

local protos = {}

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

-- crafting_speed became quality-dependent in 2.0; tolerate both shapes.
function protos.machine_speed(proto)
	local ok, speed = pcall(function() return proto.get_crafting_speed() end)
	if ok and speed then return speed end
	return proto.crafting_speed or 1
end

-- Set of item names the force can currently obtain via an enabled recipe.
-- Used to keep the planner from picking machines/belts the player can't
-- actually build (editor super-machines, locked tiers, scenario stuff).
function protos.buildable_items(force)
	local items = {}
	for _, recipe in pairs(force.recipes) do
		if recipe.enabled and not recipe.hidden then
			for _, product in pairs(recipe.prototype.products) do
				if product.type == "item" then items[product.name] = true end
			end
		end
	end
	return items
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

-- Tile footprint. tile_width/height when present, else derived from the
-- collision box (some prototypes lie about one or the other; take the max).
function protos.footprint(proto)
	local box = proto.collision_box
	local w = math.max(1, math.ceil(box.right_bottom.x - box.left_top.x))
	local h = math.max(1, math.ceil(box.right_bottom.y - box.left_top.y))
	if proto.tile_width and proto.tile_width > 0 then w = math.max(w, proto.tile_width) end
	if proto.tile_height and proto.tile_height > 0 then h = math.max(h, proto.tile_height) end
	return w, h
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
	-- the ONLY runtime source for an inserter's swing speed is the METHOD
	-- get_inserter_rotation_speed(quality). Two traps already sprung: the
	-- rotation_speed ATTRIBUTE exists on LuaEntityPrototype but belongs
	-- to the Car subclass (nil for inserters), and inserter_rotation_speed
	-- is the data-stage field name — either wrong read nils every
	-- inserter cap in real games while the mock-driven suite stays green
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

-- Buildable, surface-legal crafting machines per category, fastest first —
-- the pool for the GUI's per-recipe machine dropdown. Unlike the solver's
-- automatic pick there is no burner de-preference: the player is choosing
-- deliberately.
function protos.machine_choices(surface, force)
	local buildable = protos.buildable_items(force)
	local by_cat = {}
	for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "crafting-machine" } }) do
		if not proto.hidden
			and protos.conditions_ok(proto.surface_conditions, surface)
			and protos.is_buildable(proto, buildable) then
			for category in pairs(proto.crafting_categories) do
				by_cat[category] = by_cat[category] or {}
				table.insert(by_cat[category], proto)
			end
		end
	end
	local names = {}
	for category, list in pairs(by_cat) do
		table.sort(list, function(a, b)
			local sa, sb = protos.machine_speed(a), protos.machine_speed(b)
			if sa ~= sb then return sa > sb end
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

-- One fluid name out of whatever shape a prototype filter arrives in
-- (plain string, fluid prototype, or a { filter = ... } wrapper as the
-- 2.1 `.filters` entries carry); nil/"" means "no filter".
local function filter_name(f)
	if f == nil then return nil end
	local t = type(f)
	if t == "string" then
		if f == "" then return nil end
		return f
	end
	if t == "table" or t == "userdata" then
		local ok, n = pcall(function() return f.name end)
		if ok and type(n) == "string" and n ~= "" then return n end
		local ok2, inner = pcall(function() return f.filter end)
		if ok2 and inner ~= nil and inner ~= f then
			return filter_name(inner)
		end
	end
	return nil
end

-- The fluids one fluidbox prototype ACCEPTS: false (unfiltered: accepts
-- anything) or a set { [fluid_name] = true }. Both shapes 2.1 exposes
-- are read under pcall - `.filter` (one fluid) and `.filters` (a list)
-- - the fields error on builds without them.
local function accept_set(fb)
	local set
	local okf, f = pcall(function() return fb.filter end)
	local n = okf and filter_name(f) or nil
	if n then
		set = { [n] = true }
	else
		local okl, fs = pcall(function() return fb.filters end)
		if okl and type(fs) == "table" then
			for _, fl in pairs(fs) do
				local fn = filter_name(fl)
				if fn then
					set = set or {}
					set[fn] = true
				end
			end
		end
	end
	return set or false
end
-- Connection offsets (cells within the footprint, {dx,dy} from the
-- top-left tile) of every `ptype` fluidbox landing on `edge` at `facing`.
local function conns_at_facing(proto, facing, edge, ptype)
	local ok, fbs = pcall(function() return proto.fluidbox_prototypes end)
	if not ok or not fbs or not fbs[1] then return nil end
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
local function fluid_conns(proto, edge, ptype)
	local ok, fbs = pcall(function() return proto.fluidbox_prototypes end)
	if not ok or not fbs or not fbs[1] then return nil end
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
	return conns_at_facing(proto, facing, edge, ptype)
end

function protos.fluid_inputs(proto, edge)
	return fluid_conns(proto, edge, "input")
end

-- Per-BOX placement at a fixed `facing`: for every `ptype` fluidbox, the
-- edge its first normal connection lands on and the connection cell
-- {dx,dy} from the top-left tile — in BOX ORDER, matching the game's
-- i-th-fluid-ingredient ↔ i-th-input-box pairing. Unlike conns_at_facing
-- this keeps boxes landing on DIFFERENT edges indexable (the
-- electromagnetic plant's two inputs sit on opposite edges at every
-- rotation).
function protos.conns_by_box(proto, facing, ptype)
	local ok, fbs = pcall(function() return proto.fluidbox_prototypes end)
	if not ok or not fbs or not fbs[1] then return nil end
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

-- 0.2.2 round 6: which input BOXES each fluid ingredient really binds to
-- at `facing` (probed live, 2.1): filtered boxes take their filter's
-- fluid (protos.pair_fluid_boxes, one box each); otherwise the recipe's
-- fluids take the input boxes IN ORDER and a machine with more boxes than
-- fluids hands the extras to the FIRST fluids - the cryogenic plant's
-- sulfur binds water to its boxes 1 AND 2 and petroleum gas to box 3, a
-- one-fluid recipe binds every box. Returns { [i] = { conns_by_box
-- entries } } or nil.
function protos.fluid_box_groups(proto, facing, fluid_names)
	local boxes = protos.conns_by_box(proto, facing, "input")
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

-- Filter-driven ingredient <-> input-box assignment: ingredient i feeds
-- the box whose prototype filter ACCEPTS its fluid (defect 3: crude-oil
-- enters the refinery's FIRST box - the LAST-n box-order guess piped
-- the SECOND one and left every refinery unconnected). Uniquely-matched
-- ingredients are placed first (a bipartite matching: if A accepts
-- {1,2} and B only {2}, A takes 1), remaining ingredients fill the
-- leftover boxes they accept in order. Returns { [i] = boxIndex } or
-- nil when the filters cannot serve every ingredient or say nothing
-- (no box filtered) - the caller then keeps its order-based pairing.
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
function protos.fluid_outputs(proto, edge)
	return fluid_conns(proto, edge, "output")
end

-- A recipe can forbid productivity modules and still receive built-in
-- productivity and the force's recipe productivity research.
function protos.prod_bonus(recipe_proto, machine_proto, force)
	if not (recipe_proto and machine_proto) then return 0 end
	local receiver = machine_proto.effect_receiver
	local base = receiver and receiver.base_effect and receiver.base_effect.productivity or 0
	local recipe = force and force.recipes[recipe_proto.name]
	return math.min(recipe_proto.maximum_productivity or math.huge,
		base + (recipe and recipe.productivity_bonus or 0))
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

-- The item a burner crafting machine eats (biochambers: nutrients).
-- Name-sorted first match for determinism; nil when the machine isn't a
-- burner or its fuel categories have no item (mock steel-furnace's bare {}).
function protos.fuel_for(machine_proto)
	local ok, burner = pcall(function() return machine_proto.burner_prototype end)
	if not ok or not burner then return nil end
	local cats = burner.fuel_categories
	if not (cats and next(cats)) then return nil end
	-- rank, best first: no hatching (biter eggs), no spoiling (fruit,
	-- nutrients rot on the belt), MINED (coal: one supply chest, no
	-- production chain), then the densest. Picking alphabetically chose
	-- biter-egg over coal and grew spawners, bioflux and fish breeding
	-- under a steel furnace.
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

-- Items that are MINED on this surface (ore patches): the solver ships them
-- in instead of crafting them, even when a recipe exists (Space Age added
-- coal-synthesis; building coal from burnt spoilage on Nauvis is absurd).
-- Space (gravity 0) mines nothing — crushing IS the ore source there. A
-- planet lists its own resources in its map gen settings (no iron-ore
-- patches on Gleba: bacteria stay the source); other surfaces (editor
-- labs, mod surfaces) count every resource as mined.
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
				if p.type == "item" and not out[p.name] then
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
function protos.drill_choices(resource_name, surface, force)
	local res = prototypes.entity[resource_name]
	local mp = res and res.mineable_properties
	if not (mp and mp.minable) or mp.required_fluid then return {} end
	local buildable = protos.buildable_items(force)
	local list = {}
	for _, d in pairs(prototypes.get_entity_filtered{
			{ filter = "type", type = "mining-drill" } }) do
		local cats = d.resource_categories
		if not d.hidden and not d.burner_prototype
			and cats and cats[res.resource_category]
			and protos.conditions_ok(d.surface_conditions, surface)
			and protos.is_buildable(d, buildable) then
			list[#list + 1] = d
		end
	end
	table.sort(list, function(a, b)
		if a.mining_speed ~= b.mining_speed then
			return a.mining_speed > b.mining_speed
		end
		return a.name < b.name
	end)
	local names = {}
	for i, d in ipairs(list) do names[i] = d.name end
	return names
end

-- Items/s one drill yields on `resource_name`: mining speed over the
-- resource's mining time, times (1 + research bonus + the drill's own
-- built-in productivity).
function protos.drill_rate(drill_name, resource_name, force)
	local d = prototypes.entity[drill_name]
	local res = prototypes.entity[resource_name]
	local mp = res and res.mineable_properties
	if not (d and mp) then return 0 end
	local amount = 0
	for _, p in ipairs(mp.products or {}) do
		if p.type == "item" then
			amount = amount + (p.amount
				or ((p.amount_min or 1) + (p.amount_max or 1)) / 2)
				* protos.product_probability(p)
		end
	end
	local base = 0
	pcall(function()
		local er = d.effect_receiver
		base = er and er.base_effect and er.base_effect.productivity or 0
	end)
	local bonus = force.mining_drill_productivity_bonus or 0
	return d.mining_speed / (mp.mining_time or 1) * amount
		* (1 + bonus + base)
end

-- Joules one craft consumes: power draw × craft duration. Runtime
-- energy_usage is J/tick.
function protos.energy_per_craft(recipe_proto, machine_proto)
	local ok, eu = pcall(function() return machine_proto.energy_usage end)
	if not ok or not eu or eu <= 0 then return 0 end
	return eu * 60 * (recipe_proto.energy / protos.machine_speed(machine_proto))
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
-- FULL catalysts (back >= amount) self-sustain: the item never rides an
-- input belt and a seeder primes the loop. PARTIAL catalysts (asteroid
-- crushing: 1 chunk in, 0.2 expected back) can NOT self-sustain — the item
-- still rides the input belt at the NET rate while the re-pickup recovers
-- the returns. The recovery is not optional: the solver banks the returned
-- share against demand (surplus banking), so without it the belts
-- undersupply by exactly the banked fraction. `back` is the expected
-- return per craft, `repick` what the re-pickup inserter moves.
function protos.catalyst_of(recipe_proto)
	for _, ing in pairs(recipe_proto.ingredients) do
		if ing.type == "item" then
			for _, p in pairs(recipe_proto.products) do
				if p.type == "item" and p.name == ing.name then
					local amount = p.amount
						or ((p.amount_min or 0) + (p.amount_max or 0)) / 2
					local back = amount * protos.product_probability(p)
					return { name = ing.name, amount = ing.amount,
						back = back,
						repick = math.min(ing.amount, back),
						partial = (back < ing.amount - 1e-9) or nil }
				end
			end
		end
	end
	return nil
end

-- Make `to` condition-identical to `from` by copying every surface
-- property (pressure, gravity, ...). The blueprint scratch surface needs
-- this before stamping: surface-locked recipes (Gleba's pressure-2000
-- bacteria chain) silently FAIL to assign on a surface that doesn't meet
-- their conditions, leaving machines without recipes.
function protos.copy_surface_properties(from, to)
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

-- items/sec one inserter of this type sustains (one full swing per item
-- stack; hand size assumed 1 — conservative without stack research).
-- planning items/s: swings/s (rotation_speed is turns/tick; a pick-and-
-- drop round trip is one full turn) x researched hand size
function protos.inserter_throughput(name, force)
	local proto = name and prototypes.entity[name]
	if not proto then return nil end
	local speed = rotation_speed(proto)
	if speed <= 0 then return nil end
	return speed * 60 * hand_size(proto, force)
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
	local swing_ticks = 2 * math.floor(0.5 / speed)
	local lane_ips = belt_ips / 2
	-- The first two drops can use the free space at the landing point.
	-- Subsequent drops wait for the lane to move by one item spacing.
	local drop_ticks = math.max(drops - 1, math.ceil((drops - 2) * 60 / lane_ips))
	return math.min(lane_ips * stack, 60 * hand / math.max(1, swing_ticks + drop_ticks))
end

-- S12 (DESIGN 4.7 hardware): the bulk inserter class. Reach-1, electric,
-- buildable and present, or nil (an absent/unbuildable class simply never
-- qualifies anywhere — the caller keeps the configured inserter). The name
-- is vanilla-fixed; the model rate comes from inserter_throughput, which
-- prices the SAME researched hand the stamp's entity will get at build
-- time (hand_size reads the force's bulk_inserter_capacity_bonus).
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

-- the researched hand the bulk class will carry on `force` (recorded with
-- every bulk price: the contract's "record the assumed bonus")
function protos.bulk_hand(force)
	local proto = prototypes.entity[BULK]
	if not proto then return nil end
	return hand_size(proto, force)
end

-- The bulk class's stamp-ready facts, or nil when the class cannot be
-- built here: { name, ips = modelled items/s (researched hand), bonus =
-- the force's bulk_inserter_capacity_bonus, hand }. pipeline computes it
-- once per job (static) and threads it through the ctx; every consumer
-- treats nil as "the bulk class does not exist" and stamps configured.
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
