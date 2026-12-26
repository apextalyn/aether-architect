-- Two isomorphic graphs expose early (import first) and late (produce first)
-- deterministic worklist orders. Independent synthetic rates are intentional.
local definitions, effects = {}, {}

local function item(name)
	local proto = table.deepcopy(data.raw.item["iron-plate"])
	proto.name = name
	definitions[#definitions + 1] = proto
end

local function slot(name, amount)
	return { type = "item", name = name, amount = amount }
end

local function recipe(name, ingredients, results, productivity)
	definitions[#definitions + 1] = {
		type = "recipe", name = name, energy_required = 1,
		ingredients = ingredients, results = results,
		main_product = name, enabled = true, allow_productivity = productivity or false,
	}
end

for _, variant in ipairs{"early", "late"} do
	local prefix = "aether-solver-" .. variant .. "-"
	local consumer = prefix .. (variant == "early" and "a-consumer" or "z-consumer")
	local producer = prefix .. (variant == "early" and "z-main" or "a-main")
	local side, shared = prefix .. "b-side", prefix .. "c-shared"
	for _, name in ipairs{consumer, producer, side, shared} do item(name) end
	recipe(consumer, {slot(side, 1), slot(shared, 2)}, {slot(consumer, 1)})
	recipe(producer, {slot(shared, 1)}, {slot(producer, 1), slot(side, 2)})
	recipe(shared, {slot("iron-plate", 3)}, {slot(shared, 2)}, true)
	effects[#effects + 1] = {type = "change-recipe-productivity", recipe = shared, change = 0.25}
end

-- A deliberately non-converging pair for public pipeline rejection tests.
local loop_a, loop_b = "aether-solver-loop-a", "aether-solver-loop-b"
item(loop_a); item(loop_b)
recipe(loop_a, {slot(loop_b, 1)}, {slot(loop_a, 1)})
recipe(loop_b, {slot(loop_a, 1)}, {slot(loop_b, 1)})

local cycle = "aether-solver-cycle-"
local ca, cb, cd, cz = cycle .. "a-consumer", cycle .. "b-side",
	cycle .. "d-prerequisite", cycle .. "z-main"
for _, name in ipairs{ca, cb, cd, cz} do item(name) end
recipe(ca, {slot(cb, 1)}, {slot(ca, 1)})
recipe(cd, {slot(cb, 1)}, {slot(cd, 1)})
recipe(cz, {slot(cd, 1)}, {slot(cz, 1), slot(cb, 2)})

local recovered = "aether-solver-recovery"
item(recovered)
recipe(recovered, {slot("copper-ore", 2)}, {slot(recovered, 1), slot("copper-ore", 1)})
definitions[#definitions + 1] = {
	type = "recipe", name = recovered .. "-seed", energy_required = 1, enabled = false,
	ingredients = {slot("iron-ore", 1)}, results = {slot("copper-ore", 1)}, main_product = "copper-ore",
}

local ore, side = "aether-solver-ore", "aether-solver-ore-side"
item(ore); item(side)
local deposit = table.deepcopy(data.raw.resource["iron-ore"])
deposit.name, deposit.autoplace = ore, nil
deposit.minable = {mining_time = 1, results = {slot(ore, 1), slot(side, 3)}}
definitions[#definitions + 1] = deposit

local varied, fixed = ore .. "-varied", ore .. "-fixed"
item(varied); item(fixed)
local mixed = table.deepcopy(deposit)
mixed.name = varied
mixed.minable.results = {
	{type = "item", name = varied, amount_min = 0, amount_max = 2,
		extra_count_fraction = 0.5, ignored_by_productivity = 1},
	{type = "item", name = fixed, amount = 0, extra_count_fraction = 1, ignored_by_productivity = 1},
}
definitions[#definitions + 1] = mixed

local drill_name = "aether-solver-rectangular-drill"
local drill = table.deepcopy(data.raw["mining-drill"]["electric-mining-drill"])
drill.name, drill.minable.result, drill.mining_speed = drill_name, drill_name, 0.25
drill.collision_box, drill.selection_box = {{-1.4, -2.4}, {1.4, 2.4}}, {{-1.5, -2.5}, {1.5, 2.5}}
drill.vector_to_place_result, drill.input_fluid_box = {0.8, -2.85}, nil
local drill_item = table.deepcopy(data.raw.item["electric-mining-drill"])
drill_item.name, drill_item.place_result = drill_name, drill_name
definitions[#definitions + 1] = drill
definitions[#definitions + 1] = drill_item
recipe(drill_name, {slot("iron-plate", 1)}, {slot(drill_name, 1)})

-- The more attractive item-only route just moves the same fluid in a loop.
local fluid_name = "aether-solver-cycle-tonic"
local charged, empty = "aether-solver-full-cell", "aether-solver-empty-cell"
item(charged)
item(empty)
local fluid_proto = table.deepcopy(data.raw.fluid.lubricant)
fluid_proto.name, fluid_proto.auto_barrel = fluid_name, false
definitions[#definitions + 1] = fluid_proto
local fluid = {type = "fluid", name = fluid_name, amount = 2}
for _, row in ipairs{
	{"aether-solver-open-cell", {slot(charged, 1)}, {fluid, slot(empty, 1)}, fluid_name},
	{charged, {fluid, slot(empty, 1)}, {slot(charged, 1)}, charged},
	{"aether-solver-brew-tonic", {{type = "fluid", name = "water", amount = 4}}, {fluid}, fluid_name},
} do
	definitions[#definitions + 1] = {type = "recipe", name = row[1],
		categories = {"chemistry"}, energy_required = 1, ingredients = row[2],
		results = row[3], main_product = row[4], enabled = true}
end

-- Two independent co-product rows and two downstream users of both a
-- common side item and a separate single-product fluid branch.
local function add_recipe(name, main, ingredients, products, liquid)
	definitions[#definitions + 1] = {
		type = "recipe", name = name, main_product = main, energy_required = 1,
		ingredients = ingredients, results = products, enabled = true,
		icon = not main and data.raw.item["iron-plate"].icon or nil,
		categories = liquid and {"chemistry"} or nil,
	}
end

add_recipe(loop_a .. "-alternate", loop_a, {slot("copper-plate", 1)}, {slot(loop_a, 1)})

for _, variant in ipairs{"early", "late"} do
	local p = "aether-solver-branch-" .. variant .. "-"
	local c = p .. (variant == "early" and "a-" or "z-")
	local s = p .. (variant == "early" and "z-" or "a-")
	local branch_tonic, coproduct = p .. "tonic", p .. "side"
	for _, name in ipairs{c .. "a", c .. "b", s .. "a", s .. "b", coproduct} do item(name) end
	local proto = table.deepcopy(fluid_proto)
	proto.name = branch_tonic
	definitions[#definitions + 1] = proto
	local function liquid(name, amount) return {type = "fluid", name = name, amount = amount} end
	add_recipe(branch_tonic, branch_tonic, {liquid("water", 2)}, {liquid(branch_tonic, 1)}, true)
	-- No main_product: both are legally selectable for the co-product,
	-- so demand ordering can provoke overproduction unless roots are reserved.
	add_recipe(s .. "a", nil, {slot("iron-plate", 1)}, {slot(s .. "a", 1), slot(coproduct, 7)})
	add_recipe(s .. "b", nil, {slot("copper-plate", 1)}, {slot(s .. "b", 1), slot(coproduct, 3)})
	add_recipe(c .. "a", c .. "a", {slot(coproduct, 1), liquid(branch_tonic, 2)}, {slot(c .. "a", 1)}, true)
	add_recipe(c .. "b", c .. "b", {slot(coproduct, 1), liquid(branch_tonic, 1)}, {slot(c .. "b", 1)}, true)
end

for _, variant in ipairs{"same", "more", "new"} do
	local p = "aether-solver-retry-" .. variant
	item(p)
	add_recipe(p .. "-a", p, {slot("iron-plate", 1)}, {slot(p, 1)})
	local alt = variant == "more" and slot("iron-plate", 2)
		or variant == "new" and slot("copper-plate", 1) or slot("iron-plate", 1)
	add_recipe(p .. "-z", p, {alt}, {slot(p, 1)})
end

local function new_fluid(name)
	local proto = table.deepcopy(fluid_proto)
	proto.name = name
	definitions[#definitions + 1] = proto
end

local function liquid(name, amount) return {type = "fluid", name = name, amount = amount} end

local function refinery(name, main, ingredients, products)
	definitions[#definitions + 1] = {
		type = "recipe", name = name, main_product = main, energy_required = 1,
		ingredients = ingredients, results = products, enabled = true, categories = {"oil-processing"},
	}
end

-- Two name orders, with distinct mandatory primary exports and external
-- reagents. Both producers and both consumers need the common liquid.
for _, variant in ipairs{"early", "late"} do
	local p = "aether-solver-liquid-" .. variant .. "-"
	local c = p .. (variant == "early" and "a-" or "z-")
	local s = p .. (variant == "early" and "z-" or "a-")
	local shared = p .. "shared"
	for _, name in ipairs{shared, s .. "a", s .. "b"} do new_fluid(name) end
	for _, name in ipairs{c .. "a", c .. "b"} do item(name) end
	refinery(s .. "a", s .. "a", {liquid("water", 2)}, {liquid(s .. "a", 1), liquid(shared, 7)})
	refinery(s .. "b", s .. "b", {liquid("crude-oil", 3)}, {liquid(s .. "b", 1), liquid(shared, 3)})
	add_recipe(c .. "a", c .. "a", {liquid(shared, 1)}, {slot(c .. "a", 1)}, true)
	add_recipe(c .. "b", c .. "b", {liquid(shared, 1)}, {slot(c .. "b", 1)}, true)
end

local au = "aether-solver-intermediate-"
local feed, spare = au .. "feed", au .. "spare"
new_fluid(feed)
new_fluid(spare)
item(au .. "consumer")
item(au .. "temperature-sensitive")
refinery(au .. "source", feed, {liquid("water", 4)}, {liquid(feed, 2), liquid(spare, 1)})
add_recipe(au .. "consumer", au .. "consumer", {liquid(feed, 2)}, {slot(au .. "consumer", 1)}, true)
local temp = liquid(feed, 2)
temp.minimum_temperature = 15
add_recipe(au .. "temperature-sensitive", au .. "temperature-sensitive",
	{temp}, {slot(au .. "temperature-sensitive", 1)}, true)

local function assembly(name, category, speed, slots, fixed, burner)
	local clone = table.deepcopy(data.raw["assembling-machine"]["assembling-machine-3"])
	clone.name, clone.minable.result = name, name
	clone.next_upgrade, clone.fast_replaceable_group = nil, nil
	clone.crafting_categories, clone.crafting_speed = {category}, speed
	clone.ingredient_count, clone.fixed_recipe = slots, fixed
	if burner then
		clone.energy_source = {
			type = "burner", fuel_categories = {burner}, effectivity = 1, fuel_inventory_size = 1,
		}
		clone.energy_usage = "500kW"
	end
	local placing = table.deepcopy(data.raw.item["assembling-machine-3"])
	placing.name, placing.place_result = name, name
	definitions[#definitions + 1] = clone
	definitions[#definitions + 1] = placing
	recipe(name, {slot("iron-plate", 1)}, {slot(name, 1)})
	return clone
end

for _, p in ipairs{"aether-solver-capacity-", "aether-solver-different-"} do
	definitions[#definitions + 1] = {type = "recipe-category", name = p .. "category"}
	for _, name in ipairs{p .. "work", p .. "only", p .. "small-job"} do item(name) end
	for _, row in ipairs{
		{p .. "work", {slot("iron-plate", 1), slot("copper-plate", 1)}},
		{p .. "only", {slot("iron-plate", 1)}}, {p .. "small-job", {slot("iron-plate", 1)}},
	} do
		definitions[#definitions + 1] = {type = "recipe", name = row[1], enabled = true,
			energy_required = 1, categories = {p .. "category"}, ingredients = row[2],
			results = {slot(row[1], 1)}}
	end
	assembly(p .. "fixed", p .. "category", 12, 4, p .. "only")
	assembly(p .. "narrow", p .. "category", 8, 1)
	-- The former test-name filter must not affect a real capability decision.
	assembly("ap-calib-" .. p .. "wide", p .. "category", 2, 2)
end

local boxes = "aether-solver-capacity-"
local wet = assembly(boxes .. "wet", boxes .. "category", 1, 1)
wet.fluid_boxes = table.deepcopy(data.raw["assembling-machine"]["chemical-plant"].fluid_boxes)
local indexed = liquid("water", 2)
indexed.fluidbox_index = 2
for _, spec in ipairs{
	{"inputs", {liquid("water", 2), liquid("crude-oil", 1)}, {}},
	{"indexed", {indexed}, {}},
	{"outputs", {slot("iron-plate", 1)}, {liquid("water", 1), liquid("steam", 1)}},
} do
	local name = boxes .. spec[1]
	item(name)
	table.insert(spec[3], slot(name, 1))
	definitions[#definitions + 1] = {type = "recipe", name = name, main_product = name, enabled = true,
		categories = {boxes .. "category"}, ingredients = spec[2], results = spec[3]}
end

local burn = "aether-solver-burn-"
local fuel = table.deepcopy(data.raw.item.coal)
fuel.name, fuel.fuel_value, fuel.fuel_categories = burn .. "fuel", "1MJ", {burn .. "category"}
fuel.fuel_category = nil
definitions[#definitions + 1] = {type = "fuel-category", name = burn .. "category"}
definitions[#definitions + 1] = {type = "recipe-category", name = burn .. "crafting"}
definitions[#definitions + 1] = fuel
item(burn .. "product")
recipe(burn .. "fuel", {slot("iron-plate", 1)}, {slot(burn .. "fuel", 1)})
definitions[#definitions + 1] = {type = "recipe", name = burn .. "product", enabled = true,
	energy_required = 1, categories = {burn .. "crafting"},
	ingredients = {slot("copper-plate", 1)}, results = {slot(burn .. "product", 1)}}
assembly(burn .. "machine", burn .. "crafting", 1, 2, nil, burn .. "category")
local bounded = assembly(burn .. "bounded", burn .. "crafting", 0.5, 2, nil, burn .. "category")
bounded.energy_source.effectivity = 0.5
bounded.effect_receiver = {base_effect = {speed = -0.25, consumption = -0.5, productivity = 0.25},
	speed_limits = {low = -0.5}, productivity_limits = {high = 0.5}}
effects[#effects + 1] = {type = "change-recipe-productivity", recipe = burn .. "product", change = 0.25}

local research = table.deepcopy(data.raw.technology.automation)
research.name = "aether-solver-productivity"
research.effects = effects
research.prerequisites = nil
definitions[#definitions + 1] = research
data:extend(definitions)
