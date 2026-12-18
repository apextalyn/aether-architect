-- One shared item network (two co-producers, two consumers), with a
-- distinct liquid producer that reaches both mixed-feed consumers.
local function item(n,a) return {type="item",name=n,amount=a} end
local function fluid(n,a) return {type="fluid",name=n,amount=a} end
local function recipe(n,c,inputs,outputs,art)
	return {type="recipe",name=n,categories={c},enabled=true,energy_required=1,
		ingredients=inputs,results=outputs,icon=data.raw.item[art].icon or "__base__/graphics/icons/iron-plate.png"}
end

for _, set in ipairs({
	{prefix="aa-network-", mains={"main-1","main-2"}, consumers={"end-1","end-2"},
		raw={"iron-plate","steel-plate"}},
	{prefix="aa-branch-rename-", mains={"z-major","a-major"}, consumers={"a-final","z-final"},
		raw={"copper-plate","stone-brick"}},
}) do
	local p,m,c=set.prefix,set.mains,set.consumers
	local shared=p.."shared"
	local liquid=p.."liquid"
	local fluid_proto=table.deepcopy(data.raw.fluid.lubricant)
	fluid_proto.name=liquid
	data:extend{fluid_proto}
	for _, n in ipairs({m[1],m[2],c[1],c[2],"shared"}) do
		local proto=table.deepcopy(data.raw.item["iron-plate"])
		proto.name=p..n
		data:extend{proto}
	end
	local r=recipe(liquid,"chemistry",{fluid("water",4)},{fluid(liquid,4)},"iron-plate")
	-- A single produced-fluid source for the shared branch, with a
	-- single external water cap independent of the planner's labels.
	r.energy_required=0.1
	data:extend{r}
	for i=1,2 do
		data:extend{
			recipe(p..m[i],"crafting",{item(set.raw[i],1)},{item(p..m[i],1),item(shared,1)},set.raw[i]),
			recipe(p..c[i],"chemistry",{item(shared,1),fluid(liquid,4)},{item(p..c[i],1)},set.raw[i]),
		}
	end
end

-- The faster variant has three output boxes for a two-output recipe.
-- Its extra box makes the conservative row geometry reject it. The
-- second variant has the same rates and compatible, separated boxes.
local p="aa-replay-"
local feed, drain, target=p.."feed",p.."drain",p.."target"
for _, name in ipairs({feed,drain}) do
	local proto=table.deepcopy(data.raw.fluid.lubricant)
	proto.name=name
	data:extend{proto}
end
local goal=table.deepcopy(data.raw.item["plastic-bar"])
goal.name=target
data:extend{goal,recipe(target,"chemistry",{fluid(feed,10),item("coal",1)},{item(target,1)},"plastic-bar")}
for _, kind in ipairs({"invalid","viable"}) do
	local name, category = p..kind.."-machine",p..kind
	local machine=table.deepcopy(data.raw["assembling-machine"]["oil-refinery"])
	machine.name,machine.minable.result,machine.crafting_categories,machine.fast_replaceable_group =
		name,name,{category},nil
	if kind=="viable" then table.remove(machine.fluid_boxes,#machine.fluid_boxes) end
	local placable=table.deepcopy(data.raw.item["oil-refinery"])
	placable.name,placable.place_result=name,name
	local r=recipe(p..kind.."-recipe",category,{fluid("water",10),fluid("crude-oil",20)},
		{fluid(feed,20),fluid(drain,10)},"plastic-bar")
	r.energy_required=kind=="invalid" and 0.5 or 1
	r.main_product=feed
	data:extend{{type="recipe-category",name=category},machine,placable,r,
		recipe(name,"crafting",{item("iron-plate",1)},{item(name,1)},"oil-refinery")}
end
