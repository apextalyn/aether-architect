-- Shared slot model (stage S9, DESIGN.md 4.7): the one definition of what
-- slots a crafting block has, what rides each one, which inserter serves
-- it and at what items/sec the solver prices it. Both sides that mirror
-- this today (solver.lua effective_crafts 349-408 and layout.lua's stamp
-- rows, whose comments at 212/227/3203/4031 say "mirrors the solver's
-- effective_crafts") are meant to call THIS module once their pricing
-- flips (S10+). Until then the solver keeps its verbatim classic copy for
-- anat == nil (G-HASH: classic is frozen), and this module is the audit
-- oracle: anatomy.audit cross-checks the model against the built geometry,
-- the same two checks verify.lua's V13 runs on plan.slots (every recorded
-- slot holds an inserter of the recorded name, at least as fast as the
-- solver priced it) plus a model-vs-record cross-check.
--
-- Slots (DESIGN.md 4.7): near, far, spur, out, di — each { items, inserter,
-- ips } or nil when the anatomy does not have it. `repick` is the sixth:
-- the catalyst re-pickup inserter layout stamps beside the output drop
-- (layout.lua 4008-4032, priced at ips / catalyst.repick); plan.slots
-- records it and V13 audits it, so the model carries it too. `di` is the
-- S11 direct-insertion slot: nil until S11 adds the anatomy.
--
-- Slot assignment (identical on both sides today):
--   * ingredient 1 rides the NEAR belt, served by the configured inserter;
--   * ingredient 2 rides the FAR belt, served by the long-handed inserter
--     (A8 chest_pair candidates stamp the configured inserter there
--     instead — layout.lua 672-686; the audit accepts the configured
--     name on far only when the exemption actually applied: the record
--     carries the stamp's chest_pair marker (plan.slots cp) AND
--     ins_ips >= long_ips — S9 review F2);
--   * ingredient 3 rides the side SPUR, served by the configured inserter;
--   * the item PRODUCTS leave through the OUT inserter (configured), unless
--     the demanded product is a fluid (east riser, no out inserter);
--   * a FULL catalyst never rides an input belt (re-pickup inserter);
--     a PARTIAL one rides with its amount netted by what the re-pickup
--     recovers;
--   * burner FUEL rides the slot after the real item ingredients;
--   * a RAW third ingredient swaps onto a belt row with a produced one
--     (loaders cannot feed a single spur cell) — the same swap the solver
--     prices and the layout stamps (solver 373-386, layout 209-224).
-- far exists only with two rows (>= 2 item ingredients and a machine at
-- least 2x2), spur only with a third ingredient on a two-row block — the
-- layout's stamping guards (layout.lua 231-232, 3476-3510).
--
-- eff_crafts is the pricing twin of the solver's verbatim copy (solver.lua
-- 349-408): same expressions, same order, driven from the anatomy context
-- anatomy.context builds. solver.effective_crafts(proto, machine, anat)
-- delegates here ONLY when anat ~= nil; the classic path never touches
-- this file. params.anatomy is an OPT-IN flag and its only caller today
-- is the S9 probe kind "compact-anatprobe" (compact.MODES), whose solve
-- runs every effective_crafts through eff_crafts (S9 review F6: there is
-- no compact preview solve).
--
-- Audit price semantics (S9 review F5): the price half of audit_record
-- runs only when the caller passes ctx.ins_ips / ctx.long_ips (the stamp
-- prices from pipeline.summary). ctx without prices audits entities,
-- names and the model cross-check only — the check is SKIPPED, never
-- silently passed as priced.
--
-- No globals; requires only scripts.protos.

local protos = require("scripts.protos")

local anatomy = {}

local INSERTER = "inserter"
local LONG_INSERTER = "long-handed-inserter"

local function key(kind, name)
	return kind .. "/" .. name
end

-- Expected items per craft for one product entry — the same arithmetic the
-- solver uses (solver.lua 132-139); duplicated deliberately until the
-- pricing flip lets both sides call one copy (DESIGN.md 4.7).
local function expected_amount(product)
	local amount = product.amount or ((product.amount_min + product.amount_max) / 2)
	amount = amount * protos.product_probability(product)
	if product.extra_count_fraction then
		amount = amount + product.extra_count_fraction
	end
	return amount
end

-- The recipe a step runs, as a plain one-in/one-out proto for spoil steps
-- — the synthesis layout.lua's step_recipe (134-144) uses, so a spoil
-- "block" (buffer chest) models like any other step.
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

-- The belt-riding item ingredient list, highest-volume first: catalyst
-- netting, the (amount desc, name asc) sort, the raw-third swap and the
-- fuel tail — the single definition both mirrors copy (solver 352-393,
-- layout 191-230). ext(name) answers "does this item come from outside the
-- plan?" — solver passes its live `missing` lookup, layout passes
-- ctx.externals; nil behaves like "nothing external" (classic pricing).
-- Returns items, catalyst (protos.catalyst_of or nil).
local function belt_items(proto, catalyst, ext)
	local items = {}
	for _, ing in pairs(proto.ingredients) do
		if ing.type == "item" then
			if not (catalyst and ing.name == catalyst.name) then
				items[#items + 1] = { name = ing.name, amount = ing.amount }
			elseif catalyst.partial then
				items[#items + 1] = { name = ing.name,
					amount = ing.amount - catalyst.back }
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
			return ext(items[i].name) ~= nil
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
local function fuel_item(step, proto, machine, fuel_of)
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
		amount = protos.energy_per_craft(proto, machine) / f.fuel_value }
end

-- The demanded product is a fluid (thruster fuel): the product leaves
-- through the east riser and the block has no OUT inserter — the same
-- fluid_out test layout's step_geometry makes (245-251).
local function demands_fluid(step, proto)
	if step.kind == "spoil" then return false end
	for _, p in pairs(proto.products) do
		if p.type == "fluid" and step.item == "fluid/" .. p.name then
			return true
		end
	end
	return false
end

-- The slot model for one stamped step (DESIGN.md 4.7).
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
	local catalyst = step.kind ~= "spoil" and protos.catalyst_of(proto) or nil
	local ext = ctx.externals and function(name)
		return ctx.externals[key("item", name)] ~= nil
	end or nil
	local items = belt_items(proto, catalyst, ext)
	local fuel = fuel_item(step, proto, prototypes.entity[step.machine], nil)
	if fuel then items[#items + 1] = fuel end
	-- 0.2.2 round 8: a packed row the stamp re-ordered (junction.ings_order)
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
	-- a fluid product leaves through the east riser: the out inserter is
	-- gone and the spur too — the east gap belongs to the riser (layout
	-- step_geometry 245-251, spur = false at 422)
	-- round 9: a co-product row leaves on a belt (layout co_item)
	local fluid_out = demands_fluid(step, proto) and not ctx.co_step
	local spur = two and #items >= 3 and not fluid_out
	-- S10 (DESIGN 4.7): the lane2-packed step - ingredients 2 AND 3 ride
	-- one lane each of the far belt and the far (long-handed) inserter
	-- picks up both, priced long_ips/(a2+a3); the spur slot disappears.
	-- ctx.lane2 is set by anatomy.audit when the plan carries a junction
	-- record for this step (layout.stamp registers one per packed row);
	-- the mirrors below repeat layout.step_geometry's own guards so the
	-- model can only pack where the stamp could have.
	-- 0.2.2 round 5: four items - the packed far row (2, 3) plus the
	-- spur (4), layout.step_geometry's `four`
	local four = #items == 4 and not protos.spoil_closure(items[4].name)[1]
		and not protos.spoils_to_trigger(items[4].name)
	local lane2 = ctx.lane2 and spur and (#items == 3 or four)
		and not catalyst and not fuel and two
		and not protos.spoil_closure(items[3].name)[1]
		and not protos.spoils_to_trigger(items[3].name)
		and not protos.spoils_to_trigger(items[2].name)
	if lane2 and #items == 3 then spur = false end
	-- S11 (DESIGN 4.7, C5): the fused DI pair. ctx.di_role is set by
	-- anatomy.audit when the plan carries a di_groups record for this
	-- step (layout.stamp registers one per fused block, keyed by the
	-- CONSUMER's si; the producer's index is the record's si_p, located
	-- from the solve's marks via layout.di_ppos - NO adjacency to the
	-- consumer is guaranteed, e021f3e). A fused P has
	-- no output hardware (its product leaves through the d-column
	-- stacks; full_output on P is expected, DESIGN 8 S11 gate) and no
	-- near row of its own (the band stamps P's feed inserter under the
	-- CONSUMER's si, like every other band record) - so the model
	-- prices no slots for it. A fused C loses the absorbed ingredient
	-- from its belted list (it rides no belt, sink or trunk: fuse_di
	-- deleted the cable/belt blocks between the steps) and gains the
	-- di slot: k = mh machine-adjacent inserters per flank, the
	-- configured inserter, filtered to the absorbed item, priced at
	-- the configured ips (the probe-calibrated DERATE.di tightens the
	-- eligibility gate in layout.di_pair, not this price).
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
	for _, p in pairs(proto.products) do
		if p.type == "item" then
			out_items = out_items or {}
			out_items[#out_items + 1] = { name = p.name,
				amount = expected_amount(p) }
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
	return {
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
end

-- Build the pricing context solver.effective_crafts hands to eff_crafts
-- when anat ~= nil: the inserter prices, the live `missing` table
-- (the raw-third swap reads it as solve progresses, exactly as the solver's
-- closure does) and the cached burner-fuel lookup.
-- S9 review F5: a missing inserter_ips would leave eff_crafts silently
-- UNCAPPED (its `if not ips then return cap end` early-out), so the
-- delegation path must not be able to build such a context by accident —
-- error instead. The audit's price half keeps its own skip semantics
-- (ctx without prices audits entities/names/model only; HARNESS.md).
function anatomy.context(params)
	local ips = params.inserter_ips
	if not ips then
		error("anatomy.context: inserter_ips missing — the delegation path "
			.. "prices through the twin, not silently uncapped (S9 F5)", 2)
	end
	return {
		ips = ips,
		output_ips = params.output_ips or ips,
		long_ips = params.long_ips or ips,
		missing = params.missing or {},
		fuel_of = params.fuel_of,
		-- S10 fix12 (s10v-eswp additivity): the solve NEVER packs.
		-- params.lane2 arrives from prefs.lane2 (the harness's
		-- compact-anatprobe-lane2 kind) and used to switch eff_crafts
		-- to the packed far cap long_ips/(a2+a3) - but the solve runs
		-- ONCE and its result.steps feed the classic reference, the
		-- facts/widths and EVERY L0 arm, so a packed price that
		-- raised a step's cap changed machine counts (sw-steam-engine-1
		-- count 2 -> 3, sw-fast-inserter-10 5 -> 7, sw-radar-1 2 -> 3
		-- ...) and re-stamped the whole plan: the classic winner's
		-- blueprint was no longer byte-identical to the plain-compact
		-- kind's. Packing is a STAMP-side decision (layout
		-- .step_geometry gates cand.lane2 on the real per-machine
		-- demand vs long_ips; anatomy.audit re-prices the packed far
		-- row from protos); the plan the search runs stays the
		-- lane2-off plan byte-for-byte. params.lane2 is accepted and
		-- dropped here so pipeline/solver keep their plumbing.
	}
end

-- Effective crafts/sec one machine of `machine` running `proto` sustains
-- under the anatomy `anat` — the pricing twin of solver.lua 349-408: same
-- expressions in the same order (cap, catalyst repick cap, per-slot caps,
-- output cap), so with the same inputs it is numerically identical to the
-- solver's verbatim copy. anat: anatomy.context's shape.
function anatomy.eff_crafts(proto, machine, anat)
	local cap = protos.machine_speed(machine) / proto.energy
	local ips = anat.ips
	if not ips then return cap end
	local long_ips = anat.long_ips or ips
	local catalyst = protos.catalyst_of(proto)
	if catalyst then cap = math.min(cap, ips / catalyst.repick) end
	local ext = anat.missing and function(name)
		return anat.missing[key("item", name)] ~= nil
	end or nil
	local items = belt_items(proto, catalyst, ext)
	local fuel = fuel_item(nil, proto, machine, anat.fuel_of)
	if fuel then items[#items + 1] = fuel end
	-- S10 fix12 (s10v-eswp additivity): the packed-far pricing lives on
	-- the STAMP side only. Layout.step_geometry decides packing per
	-- candidate (cand.lane2, its own eligibility list, and the
	-- per-machine demand vs long_ips check) and anatomy.audit re-prices
	-- the packed far row from protos.inserter_throughput; eff_crafts is
	-- the solver's numeric twin, and the solver's classic body prices
	-- every slot per-item, so this twin must too - a packed cap here
	-- (long_ips/(a2+a3)) raised step caps in the ONE shared solve,
	-- changed machine counts, and re-stamped the classic reference
	-- (the four s10v-eswp additivity violations). anat.lane2 no longer
	-- arrives (anatomy.context drops it); the per-item caps below are
	-- the solver's verbatim order.
	-- ingredient 1: near belt (configured inserter); 2: far belt
	-- (long-handed); 3: side spur (configured inserter again)
	for i, ing in ipairs(items) do
		if i > 3 then break end
		local through = (i == 2) and long_ips or ips
		cap = math.min(cap, through / ing.amount)
	end
	local out_items = 0
	for _, p in pairs(proto.products) do
		if p.type == "item" then out_items = out_items + expected_amount(p) end
	end
	out_items = out_items * (1 + protos.prod_bonus(proto, machine))
	if out_items > 0 then cap = math.min(cap, anat.output_ips / out_items) end
	return cap
end

-- The two V13 halves on one recorded slot (verify.lua 1829-1855): the
-- entity at the recorded cell is an inserter of the recorded name, and it
-- moves at least what the solver priced the slot at. ents_by_tile: tile
-- key -> entity, or nil to skip the entity half (record-only audit).
local function audit_record(sl, ctx, ents_by_tile)
	local price = (sl.kind == "far") and ctx.long_ips or ctx.ins_ips
	if sl.bulk then
		-- S12 (DESIGN 4.7 hardware): a bulk-class stamp is certified
		-- against its OWN recorded demand (bulk_need x the calibrated
		-- derate the stamp qualified it at), never the configured
		-- class's price; the record's class must be the plan's one.
		-- near and DI slots ONLY (the V13 mirror of that invariant)
		if sl.kind ~= "near" and sl.kind ~= "di" then
			return "bulk class outside near/di"
		end
		price = nil
		-- S12 fix round: parity with verify V13 (:1894-1897) - a
		-- bulk slot with NO recorded class facts fails here too;
		-- the mirror used to pass whenever plan.bulk_info was nil,
		-- so an offline record could pass anatomy and fail verify.
		-- Classic records are unaffected: sl.bulk is nil there,
		-- this branch never runs.
		if not ctx.plan or not ctx.plan.bulk_info then
			return "bulk class not the planned one"
		end
		if ents_by_tile then
			local e = ents_by_tile[sl.x .. ":" .. sl.y]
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
		local e = ents_by_tile[sl.x .. ":" .. sl.y]
		if not e then return "missing" end
		if e.name ~= sl.name then return "wrong inserter " .. e.name end
	end
	if price then
		local ips = protos.inserter_throughput(sl.name, ctx.force)
		if not ips or ips + 1e-9 < price then return "slower than priced" end
	end
	return nil
end

-- Cross-check the slot model against the built geometry for one step
-- (DESIGN.md 4.7 "audit"; the gate's "V13 through anatomy.audit").
--   step  the result step at index ctx.si of result.steps
--   ctx   { si, plan, force, surface, area, inserter, ins_ips, long_ips,
--         externals } — plan.slots as recorded by layout.stamp
--         ({kind,name,x,y,si,blk[,cp]}); surface+area given, the audit
--         also resolves every recorded cell to a real inserter (the V13
--         entity half); nil runs the record/pricing half only. externals
--         (result.missing) drives the raw-third swap in the model — the
--         harness passes it through (S9 review F3: omitting it made a
--         swapped third ingredient model the pre-swap order).
-- -> { checked, positions_checked, failures = { {kind, why, x, y, name,
--    blk}, ... } }.
-- Per-record checks mirror V13 exactly. The model cross-check requires
-- every modelled slot kind to be recorded for this step and every recorded
-- kind to be modelled (per-machine counts belong to the geometry check,
-- plan.geometry_mismatch — this compares KINDS and NAMES, not tallies).
-- The far slot accepts the long-handed inserter always, and the CONFIGURED
-- one only when the A8 exemption actually applied (S9 review F2): the
-- record carries the stamp's chest_pair marker (plan.slots cp, set at
-- layout.lua 3481-3484) AND ins_ips >= long_ips, the exemption's own
-- precondition (layout.lua 672-686). Without prices in ctx the ips half
-- is skipped (the cp marker alone is accepted: name/entity/model checks
-- still run); a NON-chest_pair far stamped with the configured inserter
-- while ins_ips < long_ips fails.
-- Positions (S9 review F2b): per machine block the recorded rows must be
-- the stamp's rows, derived from the block's own records + the machine
-- footprint — every near/far row of a block shares one y (the inserter
-- row r_ins), near_x - far_x == floor(mw/2) per machine column, spur x -
-- far_x == mw with |y - r_ins| in {1, mh} (upper row / mirrored lower
-- row), out and repick |y - r_ins| == 1 + mh. Mirrored pairs cluster by
-- y (upper and lower half each form one cluster); steps without a machine
-- prototype (spoil buffers) skip the row math. This is a row/column
-- cross-check from the recorded block rects, not a full per-tile model:
-- the exact cell of a stamp that misplaced a WHOLE block (records and
-- entities moved together) stays a documented blind spot (header,
-- HARNESS.md); positions_checked counts the checks that ran.
function anatomy.audit(step, ctx)
	local out = { checked = 0, positions_checked = 0, failures = {} }
	local plan = ctx.plan
	-- classic builds record no slots (layout.stamp 2792-2795 gates
	-- plan.slots on compact): the audit runs where V13 runs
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
	-- S10: a packed (lane2) step records its junction in plan.junctions
	-- (layout.stamp); the model then packs the far slot exactly like the
	-- stamp did, and the junction's two sink items are cross-checked
	-- against the model's packed far items below.
	local junction
	for _, j in ipairs(plan.junctions or {}) do
		if j.si == si then junction = j break end
	end
	local co_step = plan.co_steps and plan.co_steps[si] or nil
	local mctx = (junction or co_step) and { lane2 = junction and true or nil } or nil
	if mctx then
		for k, v in pairs(ctx) do mctx[k] = v end
		if junction then mctx.ings_order = junction.ings_order end
		mctx.co_step = co_step
	end
	local model = anatomy.slots(step, mctx or ctx) or {}
	-- S11: a fused pair records its band in plan.di_groups (keyed by
	-- the CONSUMER's si; the producer's index rides the record's si_p,
	-- resolved from the marks by layout.di_ppos - no adjacency between
	-- the two steps is guaranteed). The model then
	-- prices exactly the band's inserters, and the d columns are
	-- cross-checked below (the generic row math is skipped for fused
	-- steps: the band is not the classic block anatomy).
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
			ents_by_tile[math.floor(e.position.x) .. ":"
				.. math.floor(e.position.y)] = e
		end
	end
	local configured = ctx.inserter or INSERTER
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
		-- S10: a packed far slot's price covers BOTH items - the
		-- recorded long-handed inserter must move the far row's whole
		-- combined demand (a2+a3) x crafts_per_machine, not just the
		-- long_ips floor a single-item far row is priced at.
		if not why and sl.kind == "far" and model.far and model.far.pack
			and ctx.ins_ips then
			local ips = protos.inserter_throughput(sl.name, ctx.force)
			local need = model.far.pack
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
	-- S10: the junction's two sink items are the packed far row's two
	-- lanes - they must be exactly the model's packed far items, in the
	-- model's order (a swapped/renamed lane buries the wrong inserter).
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
					-- every di record sits on a recorded d column of
					-- ANY band this step belongs to (one consumer can
					-- carry several group rows - sw-display-panel-10
					-- ships three), k rows from that band's y0, on
					-- the configured inserter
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
						-- S11 fix round (MINOR-4): the stamp records
						-- whether every d stack's use_filters/set_filter
						-- applied (layout.stamp di branch); a band
						-- whose filters never landed moves whatever
						-- reaches the pickup side - the audit fails it
						-- like the dcols/k/configured-inserter checks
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
