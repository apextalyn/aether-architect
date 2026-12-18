-- A second factory with different prototype names, rotated connections,
-- and two rather than three outlets. No production code refers to these.
local original = "oil-refinery"
local name = "aa-ports-rotated-machine"
local category = "aa-ports-separated-fluids"
local feed, surplus, item = "aa-ports-feed", "aa-ports-spill", "aa-ports-sheet"
local machine = table.deepcopy(data.raw["assembling-machine"][original])
machine.name, machine.crafting_categories, machine.fast_replaceable_group = name, {category}, nil
machine.minable.result = name
-- Remove one output box (keep two separated ports), then turn the local
-- basis 90 degrees. An unrotated factory row cannot use this variant.
table.remove(machine.fluid_boxes, #machine.fluid_boxes)
for _, box in ipairs(machine.fluid_boxes) do
	for _, c in ipairs(box.pipe_connections) do
		local p = c.position
		c.position = { -p[2], p[1] }
		c.direction = (c.direction + 4) % 16
	end
end
local placable = table.deepcopy(data.raw.item[original])
placable.name, placable.place_result = name, name
local target = table.deepcopy(data.raw.item["plastic-bar"])
target.name = item
local feed_fluid = table.deepcopy(data.raw.fluid["petroleum-gas"])
feed_fluid.name = feed
local surplus_fluid = table.deepcopy(data.raw.fluid["light-oil"])
surplus_fluid.name = surplus
local function liquid(n,x) return { type="fluid", name=n, amount=x } end
local function solid(n,x) return { type="item", name=n, amount=x } end

data:extend{
	{ type="recipe-category", name=category }, machine, placable, target, feed_fluid, surplus_fluid,
	{ type="recipe", name=name, enabled=true, energy_required=1,
		ingredients={solid("iron-plate",1)}, results={solid(name,1)} },
	{ type="recipe", name="aa-ports-separate", enabled=true, energy_required=5, categories={category},
		icon=data.raw.recipe["advanced-oil-processing"].icon,
		ingredients={liquid("water",40),liquid("crude-oil",80)},
		results={liquid(feed,50),liquid(surplus,30)} },
	{ type="recipe", name=item, enabled=true, energy_required=1, categories={"chemistry"},
		ingredients={liquid(feed,10),solid("coal",1)}, results={solid(item,2)} },
}
