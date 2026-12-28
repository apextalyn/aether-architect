-- Model the item paths, inserters, and rates of a stamped production block.
-- The near and far belts, side spur, output, catalyst pickup, and direct
-- insertion slots carry the item assignments and inserter rates used by
-- Compact pricing and verification.
--
-- A chest pair may use the configured inserter on the far slot if it
-- matches the required rate. A full catalyst recirculates through a pickup
-- inserter. A partial catalyst still needs belt delivery for the net amount.
-- Burner fuel uses the first free ingredient slot.
--
-- The solver estimates rates here. verify.lua checks the placed slots against this model.

local protos = require("scripts.protos")

local anatomy = {}

local INSERTER = protos.DEFAULT_INSERTER
local LONG_INSERTER = "long-handed-inserter"

-- List belted ingredients in order of demand. Subtract the catalyst's
-- return, move external ingredients to belt rows, and add burner fuel.
-- `ext` identifies external ingredients. A missing lookup treats all
-- ingredients as produced in the plan.
local function belt_items(proto, catalyst, ext, prime_input)
	local items = {}
	for _, ing in pairs(proto.ingredients) do
		if ing.type == "item" then
			if not (catalyst and ing.name == catalyst.name) then
				items[#items + 1] = { name = ing.name, amount = ing.amount }
			elseif catalyst.partial or ing.name == prime_input or (ext and ext(ing.name)) then
				items[#items + 1] = { name = ing.name,
					amount = ing.amount - catalyst.repick }
			end
		end
	end
	table.sort(items, function(a, b)
		if a.amount ~= b.amount then return a.amount > b.amount end
		return a.name < b.name
	end)
	-- Prefer a belt row over a spur chest for external ingredients.
	if #items >= 3 and ext then
		local function ext3(i)
			return items[i].name == prime_input or ext(items[i].name)
		end
		if ext3(3) then
			if not ext3(2) then
				items[2], items[3] = items[3], items[2]
			elseif not ext3(1) then
				items[1], items[3] = items[3], items[1]
			end
		end
	end
	return items
end

-- Burner fuel as a belt item: one craft's share of fuel, or nil. `fuel` is
-- the step's { name, per_craft } when the caller has a stamped step; a
-- bare (proto, machine) caller (pricing) derives the same numbers here.
local function fuel_item(step, proto, machine, fuel_of, global)
	local fuel = step and step.fuel
	if fuel then
		if fuel.per_craft and fuel.per_craft > 0 then
			return { name = fuel.name, amount = fuel.per_craft }
		end
		return nil
	end
	if not fuel_of then return nil end
	local f = fuel_of(machine)
	if not f then return nil end
	return { name = f.name,
		amount = protos.energy_per_craft(proto, machine, global) / f.fuel_value }
end

-- Placement and the slot model must agree on which ingredient each arm feeds.
function anatomy.feed_items(step, proto, catalyst, externals)
	local ext = externals and function(name) return externals["item/" .. name] ~= nil end
	local items = belt_items(proto, catalyst, ext, step.prime_input)
	local fuel = fuel_item(step, proto)
	if fuel then items[#items + 1] = fuel end
	return items, fuel
end

-- A fluid product leaves through a pipe. Add an output inserter only
-- when the same step also makes an item for a belt.
local function demands_fluid(step, proto)
	if step.kind == "spoil" then return false end
	for _, p in pairs(proto.products) do
		if p.type == "fluid" and step.item == "fluid/" .. p.name then
			return true
		end
	end
	return false
end

-- The slot model for one stamped step.
--   step  a solver result step (recipe/machine/count/crafts_per_sec/item,
--         optional fuel/seeder/kind) — the shape layout.stamp stamps
--   ctx   { inserter, ins_ips, long_ips, externals } — the configured
--         inserter name and the solver's prices; externals (optional) the
--         outside-the-plan item keys, for the raw-third swap
-- -> { near, far, spur, out, di, repick }, each { items = { {name, amount},
--    ... }, inserter = <name>, ips = <items/sec> } or nil. Mine steps have
-- no block anatomy (miner.lua stamps them): nil.
function anatomy.slots(step, ctx)
	if step.kind == "mine" then return nil end
	local proto = protos.step_recipe(step)
	if not proto then return nil end
	ctx = ctx or {}
	local inserter = ctx.inserter or INSERTER
	local ips = ctx.ins_ips
	local long_ips = ctx.long_ips or ips
	local catalyst = protos.return_pickup(proto, step)
	local items, fuel = anatomy.feed_items(step, proto, catalyst, ctx.externals)
	-- Mixed and shared feeds can change the order after the solver runs.
	if ctx.ings_order then
		local by, re = {}, {}
		for _, it in ipairs(items) do by[it.name] = it end
		for _, name in ipairs(ctx.ings_order) do
			if by[name] then re[#re + 1] = by[name] end
		end
		if #re == #items then items = re end
	end

	local mw, mh = 1, 1
	local mproto = step.machine and prototypes.entity[step.machine]
	if mproto then mw, mh = protos.footprint(mproto) end
	local two = #items >= 2 and mw >= 2 and mh >= 2
	-- A fluid-only product needs the outer column for its pipe, so it leaves
	-- no output inserter or space for a side feed.
	local fluid_out = demands_fluid(step, proto) and not ctx.co_step
	local spur = two and #items >= 3 and not fluid_out
	-- A shared far belt carries one ingredient per lane. Its inserter must
	-- cover the combined demand. A fourth ingredient can still use the side feed.
	local four = #items == 4 and not protos.spoil_closure(items[4].name)[1]
		and not protos.spoils_to_trigger(items[4].name)
	local lane2 = ctx.lane2 and spur and (#items == 3 or four)
		and not catalyst and not fuel and two
		and not protos.spoil_closure(items[3].name)[1]
		and not protos.spoils_to_trigger(items[3].name)
		and not protos.spoils_to_trigger(items[2].name)
	if lane2 and #items == 3 then spur = false end
	-- A direct-insertion block records both steps under the consumer's index.
	-- The producer has no output belt. The consumer's direct-insertion slot
	-- replaces the feed for the item it receives from the producer.
	local di_slot
	if ctx.di_role == "P" then
		items = {}
		two, spur, lane2 = false, false, false
	elseif ctx.di_role == "C" and ctx.di_item then
		local kept = {}
		for _, it in ipairs(items) do
			if it.name ~= ctx.di_item then kept[#kept + 1] = it end
		end
		items = kept
		two = #items >= 2 and mw >= 2 and mh >= 2
		spur = two and #items >= 3 and not fluid_out
		di_slot = { items = { { name = ctx.di_item,
			amount = ctx.di_amount or 1 } },
			inserter = inserter, ips = ips }
	end

	local out_items
	for i, p in ipairs(proto.products) do
		if p.type == "item" then
			out_items = out_items or {}
			out_items[#out_items + 1] = { name = p.name,
				amount = protos.product_amount(proto, i, p, step.productivity) }
		end
	end
	-- S11: the fused P's product leaves through the d-column stacks -
	-- no out slot; a fused C whose every ingredient is absorbed still
	-- carries P's near-row inserter under its si (the band stamps the
	-- whole group under the consumer), so the near slot models that
	-- feed when the kept list is empty.
	if ctx.di_role == "P" then
		out_items = nil
	elseif ctx.di_role == "C" and #items == 0 and ctx.di_p_ing then
		items = { { name = ctx.di_p_ing.name,
			amount = ctx.di_p_ing.amount or 1 } }
	end
	local model = {
		near = items[1] and { items = { items[1] },
			inserter = inserter, ips = ips } or nil,
		far = two and items[2] and {
			items = lane2 and { items[2], items[3] } or { items[2] },
			inserter = LONG_INSERTER, ips = long_ips,
			pack = lane2 and (items[2].amount + items[3].amount) or nil }
			or nil,
		spur = spur and items[(lane2 and 4) or 3]
			and { items = { items[(lane2 and 4) or 3] },
			inserter = inserter, ips = ips } or nil,
		out = (out_items and not fluid_out)
			and { items = out_items, inserter = inserter, ips = ips } or nil,
		di = di_slot, -- S11 (direct insertion): the d-column stacks
		repick = catalyst and { items = { { name = catalyst.name,
			amount = catalyst.repick } }, inserter = inserter,
			ips = ips } or nil,
	}
	if ctx.extended then
		model.spur = nil
		model.rear = { items = { items[3] }, inserter = LONG_INSERTER, ips = long_ips }
		for i = 4, ctx.extended.supported do
			model["flank" .. i] = { items = { items[i] }, inserter = inserter, ips = ips }
		end
	end
	return model
end

-- Keep the live external-input lookup. The solver can discover new inputs
-- while it works. Require inserter rates so a missing estimate cannot
-- silently skip the throughput limit.
function anatomy.context(params)
	local ips = params.inserter_ips
	if not ips then
		error("anatomy.context: inserter_ips missing — the delegation path "
			.. "prices through the twin, not silently uncapped (S9 F5)", 2)
	end
	return {
		ips = ips,
		output_ips = params.output_ips or ips,
		output_swings = params.output_swings,
		long_ips = params.long_ips or ips,
		outside = params.outside,
		fuel_of = params.fuel_of,
		force = params.force,
		global = params.global,
		belt_input = params.belt_input,
		-- The layout decides whether each candidate can share the far belt.
		-- Keep the same solver estimates for candidates that share it and those
		-- that keep separate feeds.
	}
end

-- Estimate one machine's sustainable crafts per second from the slot model.
function anatomy.eff_crafts(proto, machine, anat, step)
	local cap = protos.machine_speed(machine, anat.global) / proto.energy
	local ips = anat.ips
	if not ips then return cap end
	local long_ips = anat.long_ips or ips
	local productivity = protos.prod_bonus(proto, machine, anat.force, anat.global)
	local catalyst
	if step then catalyst = protos.return_pickup(proto, step)
	else catalyst = protos.catalyst_of(proto, productivity) end
	if catalyst then cap = math.min(cap, ips / catalyst.repick) end
	local items = belt_items(proto, catalyst, anat.outside, step and step.prime_input)
	local fuel = fuel_item(nil, proto, machine, anat.fuel_of, anat.global)
	if fuel then items[#items + 1] = fuel end
	local extended = not catalyst and not fuel and protos.extended_feeds(proto, machine, items, anat.outside)
	-- Use per-ingredient caps in the solver. The layout and verifier check the
	-- combined demand separately if they put both ingredients on the far belt.
	-- ingredient 1: near belt (configured inserter); 2: far belt
	-- (long-handed); 3: side spur (configured inserter again)
	for i, ing in ipairs(items) do
		if i > (extended or 3) then break end
		local long = i == 2 or (extended and i == 3)
		local through = long and long_ips or ips
		through = anat.belt_input(through, (extended and i == 3) and 2 or i, ing.name)
		if ing.amount > 0 then cap = math.min(cap, through / ing.amount) end
	end
	if catalyst and anat.output_swings and #proto.products > 1 then
		-- A loop must return its ingredient before the next cycle can rely on
		-- it. One swing cannot carry both the return and a different product.
		local time = 0
		for i, product in ipairs(proto.products) do
			if product.type == "item" then
				local amount = protos.product_amount(proto, i, product, productivity)
				local swings = math.min(amount, protos.product_probability(product))
				time = time + math.max(amount / anat.output_ips, swings / anat.output_swings)
			end
		end
		if time > 0 then cap = math.min(cap, 1 / time) end
	else
		local out_items = protos.item_output(proto, productivity)
		if out_items > 0 then cap = math.min(cap, anat.output_ips / out_items) end
	end
	return cap
end

return anatomy
