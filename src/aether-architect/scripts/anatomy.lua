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
-- The solver uses this model when an anatomy context is supplied. The audit
-- checks the stamped slots against the model and checks throughput when the
-- caller supplies inserter rates.

local protos = require("scripts.protos")

local anatomy = {}

local INSERTER = protos.DEFAULT_INSERTER
local LONG_INSERTER = "long-handed-inserter"

local function key(kind, name)
	return kind .. "/" .. name
end

-- Give chest spoilage a synthetic recipe so the slot model can treat it
-- like an ordinary step with one input and one output.
local function step_recipe(step)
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
	-- raw third ingredients swap onto a belt row (mirrors the layout's
	-- step_geometry — raw items get loader-fed belts, not spur chests)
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
	return items, catalyst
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
	local proto = step_recipe(step)
	if not proto then return nil end
	ctx = ctx or {}
	local inserter = ctx.inserter or INSERTER
	local ips = ctx.ins_ips
	local long_ips = ctx.long_ips or ips
	local catalyst = protos.return_pickup(proto, step)
	local ext = ctx.externals and function(name)
		return ctx.externals[key("item", name)] ~= nil
	end or nil
	local items = belt_items(proto, catalyst, ext, step.prime_input)
	local fuel = fuel_item(step, proto, prototypes.entity[step.machine], nil)
	if fuel then items[#items + 1] = fuel end
	-- a packed row the stamp re-ordered (junction.ings_order)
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

-- Check the recorded inserter's name and throughput. Without an entity map,
-- check the record alone.
local function audit_record(sl, ctx, ents_by_tile)
	local price = (sl.kind == "far" or sl.kind == "rear") and ctx.long_ips or ctx.ins_ips
	if sl.bulk then
		-- Use the bulk inserter's own recorded demand and calibrated throughput.
		-- Only near and direct-insertion slots can use bulk inserters.
		if sl.kind ~= "near" and sl.kind ~= "di" then
			return "bulk class outside near/di"
		end
		price = nil
		-- Reject a bulk slot when the plan has no matching bulk inserter record.
		if not ctx.plan or not ctx.plan.bulk_info then
			return "bulk class not the planned one"
		end
		if ents_by_tile then
			local e = ents_by_tile[protos.tile_key(sl.x, sl.y)]
			if e and e.name ~= ctx.plan.bulk_info.name then
				return "bulk class not the planned one"
			end
		end
		local bips = protos.inserter_throughput(sl.name, ctx.force)
		if not bips or bips * (sl.bulk_derate or 1) + 1e-9
				< (sl.bulk_need or 0) then
			return "bulk slower than certified"
		end
	end
	if ents_by_tile then
		local e = ents_by_tile[protos.tile_key(sl.x, sl.y)]
		if not e then return "missing" end
		if e.name ~= sl.name then return "wrong inserter " .. e.name end
	end
	if price then
		local ips = protos.inserter_throughput(sl.name, ctx.force)
		if not ips or ips + 1e-9 < price then return "slower than priced" end
	end
	return nil
end

-- Check the inserter slots for the solver step at `ctx.si` against
-- `plan.slots`. With `surface` and `area`, also check the placed entities.
-- With inserter rates, check throughput. Use `externals` to apply the same
-- ingredient order as the layout.
--
-- The configured inserter can replace the long-handed inserter on a far
-- slot only for a chest pair. When rates are available, it must be at
-- least as fast as the long-handed inserter.
--
-- Check positions relative to each block's feed row and machine footprint.
-- A block moved as a whole can still pass this check. Direct-insertion
-- blocks use their own column check. Return the number of checks and the
-- failed slots with their positions and reasons.
function anatomy.audit(step, ctx)
	local out = { checked = 0, positions_checked = 0, failures = {} }
	local plan = ctx.plan
	-- Classic does not record inserter slots.
	if not plan or not plan.slots then
		out.skipped = "no plan.slots"
		return out
	end
	local rec = {}
	local si = ctx.si
	for _, sl in ipairs(plan.slots) do
		if sl.si == si then
			rec[#rec + 1] = sl
		end
	end
	-- Use the recorded junction to compare both far-belt lanes with the model.
	local junction
	for _, j in ipairs(plan.junctions or {}) do
		if j.si == si then junction = j break end
	end
	local co_step = plan.co_steps and plan.co_steps[si] or nil
	local extended = plan.extended_feeds and plan.extended_feeds[si]
	local mctx = (junction or co_step or extended) and { lane2 = junction and true or nil } or nil
	if mctx then
		for k, v in pairs(ctx) do mctx[k] = v end
		if junction then mctx.ings_order = junction.ings_order end
		if extended then mctx.extended, mctx.ings_order = extended, extended.order end
		mctx.co_step = co_step
	end
	local model = anatomy.slots(step, mctx or ctx) or {}
	-- Check a direct-insertion block from its recorded producer and consumer
	-- indices. Those steps can be apart in the solver's order.
	local digrp, di_role, digrps
	for _, g in ipairs(plan.di_groups or {}) do
		if g.si_c == si then
			digrp, di_role = g, "C"
			digrps = digrps or {}
			digrps[#digrps + 1] = g
		elseif g.si_p == si then
			digrp, di_role = g, "P"
			digrps = digrps or {}
			digrps[#digrps + 1] = g
		end
	end
	if digrp then
		mctx = { di_role = di_role, di_item = digrp.item,
			di_amount = digrp.amount, di_p_ing = digrp.p_ing }
		for k, v in pairs(ctx) do
			if mctx[k] == nil then mctx[k] = v end
		end
		model = anatomy.slots(step, mctx) or {}
	end
	local modelled = {}
	for kind in pairs(model) do
		if model[kind] then modelled[kind] = true end
	end
	local seen = {}
	local ents_by_tile
	if ctx.surface and ctx.area then
		ents_by_tile = {}
		for _, e in ipairs(ctx.surface.find_entities_filtered{
			area = ctx.area, type = "inserter" }) do
			ents_by_tile[protos.tile_key(math.floor(e.position.x), math.floor(e.position.y))] = e
		end
	end
	local configured = ctx.inserter or INSERTER
	local far = model.far
	local far_exempt = ctx.ins_ips == nil or ctx.long_ips == nil
		or ctx.ins_ips >= ctx.long_ips
	for _, sl in ipairs(rec) do
		out.checked = out.checked + 1
		seen[sl.kind] = true
		local why = audit_record(sl, ctx, ents_by_tile)
		if not why and not modelled[sl.kind] then
			why = "recorded slot not modelled"
		elseif not why and sl.kind == "far"
			and sl.name ~= LONG_INSERTER then
			if sl.name ~= configured then
				why = "wrong inserter " .. sl.name
			elseif not (sl.cp and far_exempt) then
				why = "configured inserter on far without A8 exemption"
			end
		end
		-- The far inserter must move both ingredients at their combined rate.
		if not why and sl.kind == "far" and far and far.pack
			and ctx.ins_ips then
			local ips = protos.inserter_throughput(sl.name, ctx.force)
			local need = far.pack
				* (step.crafts_per_sec or 0)
				/ math.max(1, step.count or 1)
			if not ips or ips + 1e-9 < need then
				why = "packed far slower than both items' demand"
			end
		end
		if why then
			out.failures[#out.failures + 1] = { kind = sl.kind, why = why,
				x = sl.x, y = sl.y, name = sl.name, blk = sl.blk }
		end
	end
	for kind in pairs(modelled) do
		if not seen[kind] then
			out.failures[#out.failures + 1] = { kind = kind,
				why = "modelled slot not recorded" }
		end
	end
	-- Check that junction lanes carry the model's items in the same order.
	if junction then
		local mf = model.far
		if not mf or not mf.pack or #mf.items ~= 2 then
			out.failures[#out.failures + 1] = { kind = "far",
				why = "junction recorded, model did not pack" }
		else
			out.checked = out.checked + 1
			if mf.items[1].name ~= junction.a2
				or mf.items[2].name ~= junction.a3 then
				out.failures[#out.failures + 1] = { kind = "far",
					why = "junction lanes mismatch the model ("
						.. tostring(junction.a2) .. "+"
						.. tostring(junction.a3) .. " vs "
						.. mf.items[1].name .. "+" .. mf.items[2].name
						.. ")",
					x = junction.a.x, y = junction.a.y }
			else
				out.positions_checked = out.positions_checked + 1
			end
		end
	end
	-- row/column cross-check of the recorded positions (see the header of
	-- this function). The feed row r_ins is the anchor: every near/far
	-- record of a machine block stands on it (upper and lower half of a
	-- mirrored pair on their own r_ins), so feed rows are exactly the y
	-- values carrying near or far records. The spur stands one row from
	-- its block's feed row (upper row / mirrored lower row both land at
	-- r_ins +/- 1), the out and repick inserters on the output row,
	-- 1 + mh rows from the feed row. Columns: uniform pitch along the
	-- near row, near_x - far_x == floor(mw/2) per machine column, the
	-- spur at the machine's east flank (far_x + mw, or near_x -
	-- floor(mw/2) + mw where no far row was stamped).
	local mproto = step.machine and prototypes.entity[step.machine]
	if mproto and #rec > 0 then
		local mw, mh = protos.footprint(mproto)
		-- group the records by row y (upper and lower half of a mirrored
		-- pair are separate rows); feed rows are exactly the rows that
		-- carry a near or far record
		local rows = {}
		local function row(y)
			local r = rows[y]
			if not r then
				r = { y = y, feed = false, near = {}, far = {}, spur = {},
					out = {}, repick = {} }
				rows[y] = r
			end
			return r
		end
		for _, sl in ipairs(rec) do
			local r = row(sl.y)
			local l = r[sl.kind]
			if l then
				l[#l + 1] = sl
				if sl.kind == "near" or sl.kind == "far" then r.feed = true end
			end
		end
		local function fail_pos(sl, why)
			out.failures[#out.failures + 1] = { kind = "positions",
				why = why, x = sl.x, y = sl.y, name = sl.name, blk = sl.blk }
		end
		-- S11: a fused step's records ride the group band, not the
		-- classic block anatomy (P's feed and C's lower feeds share
		-- one near-row scan); the band gets its own cross-check below.
		if digrp then
			out.positions_checked = out.positions_checked + 1
			local ok = true
			for _, sl in ipairs(rec) do
				if sl.kind == "di" then
					-- A direct-insertion slot must sit on a recorded column of a group this
					-- step belongs to. One consumer can take part in several block rows.
					local found, fband
					for _, g in ipairs(digrps or { digrp }) do
						for _, dc in ipairs(g.dcols or {}) do
							if dc.x == sl.x and sl.y >= dc.y0
								and sl.y < dc.y0 + dc.k then
								found = true
								fband = g
							end
						end
					end
					if not found then
						fail_pos(sl, "di inserter off the d columns")
						ok = false
					elseif fband.filters_ok == false then
						-- Reject unfiltered inserters. They could move the wrong item from
						-- producer to consumer.
						fail_pos(sl, "di inserter filters not applied")
						ok = false
					end
				end
			end
			if ok and di_role == "C" then
				-- the model's di slot must carry the absorbed item
				-- (the producer models NO di slot: its product leaves
				-- through the d stacks, checked via the consumer)
				local md = model.di
				if not md or not md.items or #md.items ~= 1
					or md.items[1].name ~= digrp.item then
					fail_pos(rec[1], "di model does not match the band")
					ok = false
				end
			end
			if ok then return out end
		end
		local function sorted_x(l)
			local xs = {}
			for _, sl in ipairs(l) do xs[#xs + 1] = sl.x end
			table.sort(xs)
			return xs
		end
		-- every feed row: uniform pitch, far under near
		local any_feed = false
		for _, r in pairs(rows) do
			if r.feed then
				any_feed = true
				local near_x = sorted_x(r.near)
				local far_x = sorted_x(r.far)
				if #near_x >= 2 then
					-- one block's machines stand on one uniform pitch
					out.positions_checked = out.positions_checked + 1
					local d = near_x[2] - near_x[1]
					if d <= 0 then
						fail_pos(r.near[2], "near row not ordered")
					else
						for i = 3, #near_x do
							if near_x[i] - near_x[i - 1] ~= d then
								fail_pos(r.near[i], "near row pitch breaks")
								break
							end
						end
					end
				end
				if #near_x > 0 and #far_x > 0 then
					out.positions_checked = out.positions_checked + 1
					if #far_x ~= #near_x then
						fail_pos(r.far[1], "far/near machine counts differ")
					else
						for i = 1, #far_x do
							if near_x[i] - far_x[i] ~= math.floor(mw / 2) then
								fail_pos(r.near[i],
									"near x - far x != floor(mw/2)")
								break
							end
						end
					end
				end
			end
		end
		-- spur / out / repick rows are anchored on the feed rows; with no
		-- feed row at all (a sushi-loop step feeds its machine from the
		-- mixed loop) there is no row relation to check
		if any_feed then
			local feed_ys = {}
			for _, r in pairs(rows) do
				if r.feed then feed_ys[#feed_ys + 1] = r.y end
			end
			local function row_near(y, dy)
				for _, fy in ipairs(feed_ys) do
					if math.abs(y - fy) == dy then return true end
				end
				return false
			end
			for _, sl in ipairs(rec) do
				if sl.kind == "spur" then
					out.positions_checked = out.positions_checked + 1
					local okx = false
					for _, r in pairs(rows) do
						for _, fx in ipairs(sorted_x(r.far)) do
							if sl.x - fx == mw then okx = true end
						end
						if not okx then
							for _, nx in ipairs(sorted_x(r.near)) do
								if sl.x - nx == mw - math.floor(mw / 2) then
									okx = true
								end
							end
						end
					end
					if not row_near(sl.y, 1) then
						fail_pos(sl, "spur row is not beside the feed row")
					elseif not okx then
						fail_pos(sl, "spur column outside the block")
					end
				elseif sl.kind == "out" or sl.kind == "repick" then
					out.positions_checked = out.positions_checked + 1
					if not row_near(sl.y, 1 + mh) then
						fail_pos(sl,
							sl.kind .. " row is not the output-inserter row")
					end
				end
			end
		end
	end
	return out
end

return anatomy
