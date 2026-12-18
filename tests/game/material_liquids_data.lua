-- Distinct recipes both produce a shared fluid while meeting an independent
-- target. Raw feeds and target outlets are all separate from the shared net.
local function fluid(n,a) return {type="fluid",name=n,amount=a} end
local function item(n,a) return {type="item",name=n,amount=a} end
for _, set in ipairs({
	{p="aa-fluid-merge-", supplies={"water","crude-oil","petroleum-gas","heavy-oil"}},
	{p="aa-liquid-folio-", supplies={"water","crude-oil","light-oil","lubricant"}, rotated=true},
}) do
	local p, raw=set.p,set.supplies
	local machine=table.deepcopy(data.raw["assembling-machine"]["oil-refinery"])
	local name, category=p.."machine",p.."category"
	machine.name,machine.minable.result,machine.crafting_categories,machine.fast_replaceable_group =
		name,name,{category},nil
	table.remove(machine.fluid_boxes,#machine.fluid_boxes)
	if set.rotated then
		for _, box in ipairs(machine.fluid_boxes) do
			for _, c in ipairs(box.pipe_connections) do
				local pos=c.position
				c.position={-pos[2],pos[1]}
				c.direction=(c.direction+4)%16
			end
		end
	end
	local placable=table.deepcopy(data.raw.item["oil-refinery"])
	placable.name,placable.place_result=name,name
	data:extend{
		{type="recipe-category",name=category},machine,placable,
		{type="recipe",name=name,categories={"crafting"},enabled=true,energy_required=1,
			ingredients={item("iron-plate",1)},results={item(name,1)}},
	}
	for _, suffix in ipairs({"out-a","out-b","shared"}) do
		local proto=table.deepcopy(data.raw.fluid.lubricant)
		proto.name=p..suffix
		data:extend{proto}
	end
	for _, suffix in ipairs({"end-a","end-b"}) do
		local proto=table.deepcopy(data.raw.item["plastic-bar"])
		proto.name=p..suffix
		data:extend{proto}
	end
	local function recipe(suffix, cat, inputs, outputs, time, main)
		return {type="recipe",name=p..suffix,categories={cat},enabled=true,energy_required=time,
			ingredients=inputs,results=outputs,main_product=main,
			icon=data.raw.item["plastic-bar"].icon}
	end
	data:extend{
		recipe("make-a",category,{fluid(raw[1],8),fluid(raw[2],10)},
			{fluid(p.."out-a",12),fluid(p.."shared",18)},1,p.."out-a"),
		recipe("make-b",category,{fluid(raw[3],6),fluid(raw[4],11)},
			{fluid(p.."out-b",14),fluid(p.."shared",22)},1,p.."out-b"),
		recipe("end-a","chemistry",{fluid(p.."shared",10),item("coal",1)},
			{item(p.."end-a",1)},0.2,p.."end-a"),
		recipe("end-b","chemistry",{fluid(p.."shared",5),item("iron-plate",1)},
			{item(p.."end-b",1)},0.2,p.."end-b"),
	}
end
