-- Layout engine, phase 2: flow-aware row blocks + routing metadata.
--
-- One horizontal block per solver step (wrapped into sub-rows if it doesn't
-- fit), stamped top-to-bottom with the DEEPEST ingredients first so material
-- flows downward. Block anatomy (rows, top to bottom):
--
--   far input belt      ingredient 2, fed by long-handed inserters  (2-ing only)
--   near input belt     ingredient 1, fed by normal inserters
--   feed inserter row   normal at machine center column, long-handed at left column
--   machine rows        recipe preset on the ghost
--   output inserter row (plus a power pole every other machine)
--   output belt         flows east; its east head is the net's growth point
--
-- All belts face EAST. The router (scripts/router.lua) connects output heads
-- to input belt tails: head-on into the west tail, or side-loading the far
-- belt from the channel row above the block.
--
-- Margins are the router's workspace: MARGIN_X columns on both sides for
-- vertical runs, CHANNEL rows between blocks for horizontal runs. Power poles
-- go in the upper channel row and down the far-left column so the whole plan
-- is one connected grid (medium-pole wire reach 9 > all our gaps) — placed
-- GENEROUSLY because the router's merge inserters aren't known yet, then
-- taken back by layout.prune_poles after routing (a pole stays only if it
-- powers something or relays between poles that do).
--
-- Deliberate gaps, still: no pipes for fluid ingredients; recipes with >2 item
-- ingredients only get their first two belted; multi-product recipes register
-- their output belt under the main product only (byproducts share the belt
-- unrouted — filter splitting is phase 3+).

local protos = require("scripts.protos")

local layout = {}

local INSERTER = "inserter"
local LONG_INSERTER = "long-handed-inserter"
local PIPE = "pipe"
local PIPE_UG = "pipe-to-ground"

local MARGIN_X = 4 -- vertical routing corridors, both sides
local CHANNEL = 2 -- horizontal routing rows between blocks
local POLE_SPACING = 7
-- catalyst tails carry only the seeder's PRIMING trickle (each machine
-- re-picks its own catalyst from its drop); a full-rate tail would push
-- flows into parallel trunks for traffic that never flows at steady state
local PRIME_RATE = 0.02

-- Inserter direction points at the PICKUP side (confirmed in-game on 2.0 —
-- inserters are the one entity whose direction is opposite to the way they
-- move items). All our inserters pick up from the north (belt or machine
-- above) and drop to the south.
local INSERTER_DIR = defines.direction.north

-- build = "real" places actual entities (used on the hidden blueprint
-- surface — blueprints capture real entities' recipes and chest filters
-- reliably); default places ghosts. belt_type: "input"/"output" for
-- undergrounds and loaders.
local function place(surface, force, name, x, y, direction, recipe, real, belt_type)
	local args
	if real then
		args = {
			name = name,
			position = { x, y },
			direction = direction,
			force = force,
			recipe = recipe,
			type = belt_type,
		}
	else
		args = {
			name = "entity-ghost",
			inner_name = name,
			position = { x, y },
			direction = direction,
			force = force,
			recipe = recipe,
			type = belt_type,
			raise_built = true,
		}
	end
	local ok, ent = pcall(surface.create_entity, args)
	if (not ok or not ent) and recipe then
		-- Some machine types reject a preset recipe (e.g. furnaces); retry bare.
		args.recipe = nil
		ok, ent = pcall(surface.create_entity, args)
	end
	return (ok and ent) or nil
end

-- Hard cap on a single row's span in tiles — belts could often feed more,
-- but blueprints shouldn't become absurd ribbons.
local MAX_ROW_TILES = 90

-- Compact & tidy (autoprint_fork/DESIGN.md 3.1-3.2): the layout constants
-- as one table. Classic code keeps reading the module upvalues above and
-- never reads K; consts(ctx) returns CLASSIC_K when ctx.cand == nil (the
-- classic path), else a copy flagged compact that carries the candidate.
local CLASSIC_K = { compact = false, MARGIN_X = MARGIN_X, CHANNEL = CHANNEL,
	POLE_SPACING = POLE_SPACING, MAX_ROW_TILES = MAX_ROW_TILES }
layout.CLASSIC_K = CLASSIC_K
function layout.consts(ctx)
	local cand = ctx and ctx.cand
	if not cand then return CLASSIC_K end
	local K = {}
	for k, v in pairs(CLASSIC_K) do K[k] = v end
	K.compact = true
	K.cand = cand
	return K
end

-- Trunk-bin capacity (invariant 5: producer rows never straddle trunk
-- bins). row_plan and the router both open a new bin past cap * 1.02, and
-- classic bins at cap = belt. A compact candidate with lane slack u
-- (DESIGN.md 4.1) bins at belt * u, so its cap is belt * u / 1.02. ONE
-- function: the row planner sizes the compact rows with it, stamp records
-- the value as plan.bin_cap, and the router (trunk bins), verify and the
-- harness (target exits per trunk) read plan.bin_cap, so none of them can
-- bin differently. Classic never calls it (no plan.bin_cap).
function layout.bin_cap(belt_ips, cand)
	if belt_ips and cand and cand.u then return belt_ips * cand.u / 1.02 end
	return belt_ips
end

-- Everything the row math needs for a step, shared by stamp/measure/suggest.
-- row_cap is the real wrapping driver: how many machines the belts can feed
-- at this step's per-machine rate. Loader-fed raw input belts run fully
-- compressed; internal flows conservatively ride a single lane (inserters
-- drop on one side of the belt), as does the output belt; chest-fed
-- externals have no belt at all. So a faster belt tier means longer rows.
-- ctx: { belt_ips = items/s of the chosen belt, externals, loader = bool }
-- Spoil steps (bacteria aging into ore in buffer chests) have no recipe
-- prototype; hand them a recipe-shaped stand-in so geometry, row plans and
-- stamping treat them as ordinary one-in-one-out steps with 1x1 "machines".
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

-- built-in machine productivity scales this step's PRODUCT rates; must
-- match the solver's provisioning or belts over/under-supply
local function step_prod(step, recipe)
	return step.productivity or protos.prod_bonus(recipe, prototypes.entity[step.machine])
end

-- The product a step's output belt carries: the step's DEMANDED item (the
-- solver keys steps by it), with main_product/products[1] only as a
-- fallback. Real recipes exist with NO main_product and a probabilistic
-- byproduct listed FIRST (yumako/jellynut processing put their 2% seed at
-- products[1]) — keying the belt off that filed the whole mash flow under
-- the seed and starved every downstream consumer.
-- A fluid with an item co-product needs both a belt and pipe sources.
local function co_item(step, recipe, ctx)
	if not (ctx and ctx.targets) or step.kind == "spoil" or not step.item
		or step.item:sub(1, 6) ~= "fluid/" then
		return nil
	end
	local exported = ctx.fluid_exports and ctx.fluid_exports[step.item:sub(7)]
	local first, used
	for _, p in ipairs(recipe.products) do
		if p.type == "item" then
			if ctx.cand and not exported then return p end
			local key = "item/" .. p.name
			for _, target in ipairs(ctx.targets) do
				if target == key then return p end
			end
			if not used and ctx.edges and ctx.edges[key] and not (ctx.externals or {})[key] then used = p end
			first = first or p
		end
	end
	return used or first
end

-- round 10: must this row's output inserter be filtered to its products?
-- Yes when something the machine holds spoils and no product does.
local function clean_out_items(step, recipe, out_product)
	if step.kind == "spoil" or step.seeder or not out_product
		or out_product.type ~= "item" then
		return false
	end
	local spoily = step.fuel and protos.spoil_closure(step.fuel.name)[1] ~= nil
	for _, ing in pairs(recipe.ingredients) do
		if (ing.type or "item") == "item" and protos.spoil_closure(ing.name)[1] then
			spoily = true
		end
	end
	if not spoily then return false end
	local n = 0
	for _, p in pairs(recipe.products) do
		if p.type == "item" then
			n = n + 1
			if protos.spoil_closure(p.name)[1] then return false end
		end
	end
	return n > 0 and n <= 5
end

local function step_out_product(step, recipe, ctx)
	local co = co_item(step, recipe, ctx)
	if co then return co end
	if step.item then
		for _, p in pairs(recipe.products) do
			if (p.type or "item") .. "/" .. p.name == step.item then
				return p
			end
		end
	end
	return recipe.main_product or recipe.products[1]
end

-- The row cap for one step's stamped rows: how many machines one row may
-- hold (row wrapping AND the per-row belt sizing). Extracted verbatim from
-- step_geometry for S11: the DI group's fused members recompute it with
-- the absorbed product's OUTPUT cap dropped (absorbed_out: the product
-- leaves through the DI inserters, never onto the output belt, so the
-- out_items block below must not size the row). Every other caller passes
-- nil and gets the byte-for-byte original math.
local function row_cap_for(step, recipe, ings, catalyst, ctx, cand,
		belted, pitch, absorbed_out)
	local row_cap = math.max(1, math.floor(MAX_ROW_TILES / pitch))
	local belt_ips = ctx and ctx.belt_ips
	-- lane slack (compact, DESIGN.md 4.1): every ROUTED internal belt is
	-- planned at capacity x u (near belt x u, far/spur lane x u, output
	-- lane x u); loader- and chest-fed externals are exempt. nil: classic
	local u = cand and cand.u
	if belt_ips and step.count and step.count > 0 then
		local crafts = step.crafts_per_sec / step.count -- per machine
		for i = 1, belted do
			local rate = crafts * ings[i].amount
			local external = ctx.externals and ctx.externals["item/" .. ings[i].name]
			local cap
			if external then
				cap = ctx.loader and belt_ips or nil -- chests: no belt involved
			elseif i == 1 then
				-- near belt: tail-fed head-on by the trunk, which carries BOTH
				-- lanes after lane-group merging — full belt capacity
				cap = belt_ips
			else
				-- far/spur deliveries often side-load: one lane
				cap = belt_ips / 2
			end
			if u and cap and not external then cap = cap * u end
			if cap and rate > 0 then
				row_cap = math.min(row_cap, math.max(1, math.floor(cap / rate)))
			end
		end
		if not absorbed_out then
		local out_items = protos.item_output(recipe, step_prod(step, recipe))
		-- inserter drops land on ONE lane, so the row is sized by GROSS
		-- output against half a belt — but the trunk beyond the row only
		-- carries NET (the re-picked share stays at the machine), so
		-- the parallel-trunk decision uses net
		local net_out = out_items - (catalyst and catalyst.repick or 0)
		if out_items > 0 then
			local gross_rate = crafts * out_items
			local net_rate = crafts * net_out
			local flow = step.count and step.crafts_per_sec * net_out or 0
			local cap_rows
			if u then
				-- the same two cases at u: a flow wider than one lane at u
				-- (multi-trunk flows bin at belt x u, layout.bin_cap, so
				-- they are wider than a lane too) gets quarter-belt rows
				if flow > belt_ips / 2 * u then
					cap_rows = math.floor((belt_ips / 4) * u / net_rate)
				else
					cap_rows = math.floor((belt_ips / 2) * u / gross_rate)
				end
			elseif flow > belt_ips * 1.02 or flow > belt_ips / 2 then
				-- multi-trunk flows: quarter-belt rows halve the packing
				-- overshoot. Single-trunk flows needing BOTH lanes: rows
				-- alternate lanes at the merge, so each row must fit a
				-- quarter belt or one lane carries more than half
				cap_rows = math.floor((belt_ips / 4) / net_rate)
			else
				cap_rows = math.floor((belt_ips / 2) / gross_rate)
			end
			row_cap = math.min(row_cap, math.max(1, cap_rows))
		end
		end
	end
	return row_cap
end

-- Compact candidates (ctx.cand, DESIGN.md 4.1) change three things here,
-- each in its own branch (classic: cand == nil runs the original lines):
--   A9  platform_pitch on global power: no pole column per spoil chest
--       and no gap column per 2-wide catalyst machine (no poles exist)
--   A8  chest_pair: both belted ingredients chest-fed (no loader) and the
--       configured inserter at least as fast as the long-handed one the
--       solver priced slot 2 at -> no far row; geo.chest_pair. `si` (the
--       step's index) lets cand.demote[si].chest_pair switch it off
--   u   lane slack: routed internal belts sized at capacity x u
local function step_geometry(step, ctx, si)
	local mw, mh = protos.footprint(prototypes.entity[step.machine])
	local recipe = step_recipe(step)
	local cand = ctx and ctx.cand
	local a9 = (cand and cand.platform_pitch and ctx.global_power) and true or false
	-- a FULL catalyst ingredient (returns cover consumption) never rides an
	-- input belt: a dedicated reverse inserter re-picks it from the
	-- machine's own output belt right after the drop, closing the loop AT
	-- the machine (spoiling catalysts like bacteria wouldn't survive a long
	-- belt loop). A PARTIAL catalyst (asteroid crushing returns 0.2 chunks
	-- per 1 consumed) keeps its input belt, sized to the NET share the
	-- re-pickup can't recover — which is exactly what the solver charged to
	-- raw after banking the returns.
	local catalyst = step.kind ~= "spoil" and protos.catalyst_of(recipe) or nil
	local ings, fluid_names = {}, {}
	for _, ing in ipairs(recipe.ingredients) do
		if ing.type == "item" then
			if not (catalyst and ing.name == catalyst.name) then
				ings[#ings + 1] = { name = ing.name, amount = ing.amount }
			elseif catalyst.partial then
				ings[#ings + 1] = { name = ing.name,
					amount = ing.amount - catalyst.back }
			end
		else
			fluid_names[#fluid_names + 1] = ing.name
		end
	end
	table.sort(ings, function(a, b)
		if a.amount ~= b.amount then return a.amount > b.amount end
		return a.name < b.name
	end)
	-- A raw ingredient in the spur slot would get a supply chest (loaders
	-- can't feed a single cell); swap it onto a belt row instead and let a
	-- produced ingredient — which the router can deliver anywhere — take the
	-- spur. Mirrored in the solver's effective_crafts.
	if #ings >= 3 and ctx and ctx.externals then
		local function ext(i)
			return ctx.externals["item/" .. ings[i].name] ~= nil
		end
		if ext(3) then
			if not ext(2) then
				ings[2], ings[3] = ings[3], ings[2]
			elseif not ext(1) then
				ings[1], ings[3] = ings[3], ings[1]
			end
		end
	end
	-- burner fuel rides the lowest-priority slot (far belt / spur): an
	-- inserter dropping fuel into a burner machine fills its fuel slot.
	-- Mirrors the solver's effective_crafts exactly.
	if step.fuel and step.fuel.per_craft > 0 then
		ings[#ings + 1] = { name = step.fuel.name, amount = step.fuel.per_craft }
	end
	local two = #ings >= 2 and mw >= 2 and mh >= 2
	local spur = two and #ings >= 3
	-- A FLUID PRODUCT leaves through pipes, not belts (thruster fuel):
	-- the machine faces so its output connections meet a per-machine east
	-- riser, all risers joined by an export pipe header along the
	-- belt-less output row, dead-ending in the margin as the player's
	-- hookup. Fluid INGREDIENTS then get per-machine filtered infinity
	-- pipes wherever that facing lands the inputs (chemical plant: the
	-- west edge) — the header/flank input modes don't apply.
	-- keyed on the DEMANDED product, not "any fluid product": a step
	-- scavenged for an item byproduct of a fluid-main recipe (stone via
	-- molten-copper-from-lava) is a normal ITEM block — its unwanted
	-- fluid products become JUNK, voided at each machine's output
	-- connection (or the fluidbox fills and the machine jams)
	local fluid_out, fluid_junk
	if step.kind ~= "spoil" then
		local co = co_item(step, recipe, ctx)
		for _, p in pairs(recipe.products) do
			if not co and p.type == "fluid" and step.item == "fluid/" .. p.name then
				fluid_out = { name = p.name }
			end
		end
		if not fluid_out then
			for _, p in pairs(recipe.products) do
				if p.type == "fluid" then
					fluid_junk = fluid_junk or {}
					fluid_junk[#fluid_junk + 1] = p.name
				end
			end
		end
	end
	if fluid_out then
		local mproto = prototypes.entity[step.machine]
		-- S8b (DESIGN.md 4.6 B3, compact only): the manifold mode pairs
		-- the i-th fluid ingredient with the i-th INPUT BOX (the game's
		-- own pairing, protos.conns_by_box) instead of the facing's west
		-- matches in list order (defect 3: the refinery drinks crude at
		-- its SECOND box - first-match piping left 6/9 refineries dry),
		-- and serves every box from the margin main.
		local fm = cand and cand.fluid_manifold and true or false
		fluid_out.fout = protos.fluid_outputs(mproto, "east")
		if fluid_out.fout then
			fluid_out.fin = protos.conns_at_facing(mproto,
				fluid_out.fout.facing, "west", "input")
		end
		-- machines whose inputs DON'T land on the west edge at the
		-- east-riser facing (the electromagnetic plant's two inputs sit
		-- on OPPOSITE edges at every rotation): face the demanded output
		-- box SOUTH instead — it drops straight into the export header
		-- below — and serve each input at whichever SIDE edge it lands
		-- on (west formula for west boxes, the east gap column for east
		-- boxes). Engaged only when it serves every fluid ingredient.
		if not (fluid_out.fout and fluid_out.fin
			and #fluid_out.fin.offsets >= #fluid_names) then
			local drop = protos.fluid_outputs(mproto, "south")
			local boxes = drop
				and protos.conns_by_box(mproto, drop.facing, "input")
			local ok2 = boxes ~= nil and #boxes >= #fluid_names
			-- filter-driven pairing (conns_by_box carries each box's
			-- prototype `accepts` filter set): the recipe's fluid
			-- ingredients feed the boxes whose FILTER accepts them
			-- (defect 3: crude-oil enters the refinery's FIRST box;
			-- the LAST-n box-order guess fed the SECOND and left every
			-- refinery unconnected). Behind the manifold flag: when
			-- filters say nothing (nil) the order-based fallback below
			-- (LAST-n for manifold candidates, first-match otherwise,
			-- byte-equal to the G-HASH corpus) still decides.
			local fpair
			if ok2 and fm then
				local acc = {}
				for bi = 1, #boxes do acc[bi] = boxes[bi].accepts end
				fpair = protos.pair_fluid_boxes(fluid_names, acc)
			end
			local pick
			if ok2 then
				pick = {}
				for fi = 1, #fluid_names do
					local b = fpair and boxes[fpair[fi]]
						or boxes[(fm and (#boxes - #fluid_names) or 0) + fi]
					if not b or (b.edge ~= "west" and b.edge ~= "east") then
						ok2 = false break
					end
					pick[fi] = b
				end
			end
			if ok2 then
				fluid_out.fout = nil
				fluid_out.fin = nil
				fluid_out.drop = drop
				if fm or fpair then
					fluid_out.fin_boxes = pick
				else
					fluid_out.fin_boxes = boxes
				end
			end
		end
		-- manifold eligibility: the classic mode selection above served
		-- every ingredient; try the PAIRED variant - box fi's connection
		-- at the riser facing must be west-edge for the main-side taps.
		-- A machine whose inputs sit opposite its outputs (cryogenic:
		-- inputs north at every output-facing rotation) rotates the whole
		-- machine so one output box meets the riser edge and its inputs
		-- land west - the rotation is stored as fluid_out.rot and stamp
		-- faces every machine with it.
		if fm and not (cand.demote and cand.demote[si]
			and cand.demote[si].fluid_manifold) then
			local function boxfin(facing, need)
				local boxes = protos.conns_by_box(mproto, facing, "input")
				if not boxes or #boxes < need then return nil end
				local acc = {}
				for bi = 1, #boxes do acc[bi] = boxes[bi].accepts end
				local fpair = protos.pair_fluid_boxes(fluid_names, acc)
				local offsets = {}
				for fi = 1, need do
					-- no filters -> the game's box order (live entity
					-- declares the recipe fluid at box 1)
					local b = (fpair and boxes[fpair[fi]]) or boxes[fi]
					if not b or b.edge ~= "west" then return nil end
					-- connection cell of the box (tap pipe one west of
					-- it, stamped by the manifold tap pass)
					offsets[fi] = { edge = "west", dx = b.dx, dy = b.dy }
				end
				return { facing = facing, offsets = offsets, paired = true }
			end
			local fout = protos.fluid_outputs(mproto, "east")
			local fin = fout and boxfin(fout.facing, #fluid_names) or nil
			if fout and not fin then
				-- every rotation that still lands a fluid output on the
				-- east riser edge, ranked from the data-derived one
				for _, e in ipairs({ "south", "west", "north" }) do
					fout = protos.fluid_outputs(mproto, e)
					fin = fout and boxfin(fout.facing, #fluid_names) or nil
					if fin then break end
				end
			end
			if fin then
				-- the riser only exists for an output box ON the riser
				-- edge at the chosen rotation; a rotation that pairs the
				-- inputs but strands every fluid output elsewhere would
				-- create an undrained product (defect 4 shape)
				local outs = protos.conns_by_box(mproto, fout.facing, "output")
				local riser_ok = outs ~= nil
				if riser_ok then
					local seen = false
					for _, b in ipairs(outs) do
						if b.edge == "east" then
							seen = true break
						end
					end
					riser_ok = seen
				end
				if riser_ok then
					fluid_out.fout, fluid_out.fin = fout, fin
					fluid_out.rot = true
				else
					fin = nil
				end
			else
				-- the drop variant with paired west boxes (the EM plant's
				-- opposite-edge inputs stay served through the gap column)
				local drop = fluid_out.drop
					or protos.fluid_outputs(mproto, "east")
						or protos.fluid_outputs(mproto, "south")
				if drop then
					local boxes = protos.conns_by_box(mproto,
						drop.facing, "input")
					if boxes and #boxes >= #fluid_names then
						local base = #boxes - #fluid_names
						local taps, ok = {}, true
						for fi = 1, #fluid_names do
							local b = boxes[base + fi]
							if not b or b.edge ~= "west" then
								ok = false break
							end
							taps[fi] = { edge = "west", dx = b.dx,
								dy = b.dy }
						end
						if ok then
							fluid_out.fout = nil
							fluid_out.drop = drop
							fluid_out.fin = { facing = drop.facing,
								offsets = taps, paired = true }
							fluid_out.fin_boxes = nil
							fluid_out.rot = true
						end
					end
				end
			end
			fluid_out.manifold = (fluid_out.fin
				and fluid_out.fin.paired) ~= nil
				or (fluid_out.fin_boxes ~= nil) or false
		end
		spur = false -- the east gap belongs to the riser
	end
	-- One fluid: a horizontal pipe HEADER below the output belt, vertical
	-- pipe-to-ground drops from each machine's bottom connection, one supply
	-- point for the whole row (adds 2 rows, no extra columns — coexists with
	-- the spur). Two fluids: fall back to east-flank infinity pipes on a
	-- widened gap column (mutually exclusive with the spur).
	local header = #fluid_names == 1 and not fluid_out
	local flank = #fluid_names >= 2 and not spur and not fluid_out
		and (ctx and ctx.pipe) or false
	-- 0.2.2 round 6 (compact only): TWO-FLUID HEADER. Two fluid inputs had
	-- no real-game anatomy: the east flank needs infinity pipes, so both
	-- fluids were skipped in the real config (57 fallback case-configs,
	-- 410k tiles; classic ships them broken too - sulfur, explosives,
	-- rockets, cannon shells, lithium). Both input boxes on the SOUTH edge
	-- at some facing, >= 2 columns apart: A (the west box) drops one
	-- pipe-to-ground under the output belt into a plain header row
	-- (r_out+2) that tunnels past each B drop; B drops one row deeper,
	-- surfacing INSIDE that tunnel, into a header row (r_out+3) built of
	-- pipe-to-ground pairs with one plain tap per machine. Underground
	-- ends connect only through their open end, so the two rows never
	-- touch. One gap column per machine (pitch mw+1). Supplies: A at
	-- (bx-1, r_out+2), B at (bx-2, r_out+3) - diagonal, never adjacent.
	local header2
	-- Under-belt drops seal the inserter row. On cold surfaces the flank
	-- anatomy keeps the fluid connections and inserters reachable by heat.
	if cand and not ctx.heating and #fluid_names == 2 and not fluid_out and not fluid_junk
		and not catalyst and not spur and mw == mh and mw >= 3
		and step.kind ~= "spoil" then
		local mproto = prototypes.entity[step.machine]
		for _, rot in ipairs({ defines.direction.north,
			defines.direction.east, defines.direction.south,
			defines.direction.west }) do
			-- the boxes each fluid REALLY binds to (protos.fluid_box_groups:
			-- the cryogenic plant hands sulfur's water two of its three
			-- inputs) - one south connection per fluid, >= 2 apart
			local groups = protos.fluid_box_groups(mproto, rot, fluid_names)
			local b1, b2
			for _, g1 in ipairs(groups and groups[1] or {}) do
				for _, g2 in ipairs(groups and groups[2] or {}) do
					if g1.edge == "south" and g2.edge == "south"
						and math.abs(g1.dx - g2.dx) >= 2
						and not (b1 and math.abs(b1.dx - b2.dx)
							<= math.abs(g1.dx - g2.dx)) then
						b1, b2 = g1, g2
					end
				end
			end
			do
				if b1 and b2 then
					local fa, fb, da, db = fluid_names[1], fluid_names[2],
						b1.dx, b2.dx
					if da > db then
						fa, fb, da, db = fb, fa, db, da
					end
					-- the output inserter: the free column nearest the
					-- gap-column pole (a 5-wide cryogenic plant left an
					-- inserter at column 1 four tiles from it - unpowered)
					local oc
					for c = mw - 1, 0, -1 do
						if c ~= da and c ~= db then
							oc = c
							break
						end
					end
					if oc then
						header2 = { facing = rot, a = da, b = db,
							fa = fa, fb = fb, oc = oc }
						break
					end
				end
			end
		end
	end
	if header2 then flank = false end
	-- S10 (DESIGN 4.7): LANE-PACKED THIRD INGREDIENT (C3) - with the
	-- lane2 knob on, a plain three-item-ingredient two-row step drops
	-- the east-flank spur entirely: ingredients 2 AND 3 ride one lane
	-- each of the far belt and the far (long-handed) inserter picks up
	-- both, so the far slot is priced long_ips/(a2+a3) (modelled in
	-- scripts/anatomy.lua; the engine's solve keeps the classic caps and
	-- the probe below additionally demands the packed far inserter can
	-- sustain both items at the planned crafts - classic pricing then
	-- stays a valid upper bound, G-HASH untouched). The junction lives
	-- entirely in the west margin (DESIGN 4.7's ASCII: A/B one-cell
	-- router sinks at bx-4/bx-2 on the inserter row, the north-facing
	-- Z column at bx-3 feeding the far belt's extended tail head-on);
	-- it needs the full four-column margin, so layout.geometry raises a
	-- candidate's planned west margin to 4 wherever a step packs (the
	-- enumeration pins west from the margin seeds; a floor in this gate
	-- would diverge probe from stamp - s10-esw finding 1); conservative
	-- spur_pairable's list: item-only rows, no fluid/hardware
	-- complications, neither ing3 spoils nor hazards AND ing2 never
	-- hazards (the far-row tap filters closure(A) u closure(B) u
	-- fellows, never A/B themselves - invariant 19 - so a hatching
	-- A could never be drained), both belted ingredients produced
	-- (an external has no router source for its margin sink), no
	-- burner fuel (fuel rides the far slot after the real items: four
	-- items over two lanes - the g2 fuel lesson), mh >= 2.
	local lane2 = false
	-- 0.2.2 round 5: FOUR item ingredients - near (1) + the packed far
	-- row (2, 3) + the east spur (4). Without it the fourth was simply
	-- skipped in both modes (plan.skipped_ingredients: 34 sweep
	-- case-configs, 385k tiles shipped classic AND broken - bulk
	-- inserter, pumpjack, chemical plant, flying robot frame). The spur
	-- item must not spoil or hazard (no spur drain row beside a packed
	-- far row)
	local four = #ings == 4 and not protos.spoil_closure(ings[4].name)[1]
		and not protos.spoils_to_trigger(ings[4].name)
	if cand and cand.lane2 and two and (#ings == 3 or four)
		and not (si and cand.demote and cand.demote[si]
			and cand.demote[si].lane2) then
		if not (header or flank or fluid_out or fluid_junk
			or catalyst or step.seeder or step.kind == "spoil"
			or step.loop_seeded or step.stack_target)
			and #(fluid_names or {}) == 0
			and not (step.fuel and step.fuel.per_craft > 0)
			and mh >= 2 then
			local e2 = ctx and ctx.externals
				and ctx.externals["item/" .. ings[2].name]
			local e3 = ctx and ctx.externals
				and ctx.externals["item/" .. ings[3].name]
			local mo = ctx and ctx.multi_out
			if not e2 and not e3
				and not (mo and (mo["item/" .. ings[2].name]
					or mo["item/" .. ings[3].name]))
				and not protos.spoil_closure(ings[3].name)[1]
				and not protos.spoils_to_trigger(ings[3].name)
				and not protos.spoils_to_trigger(ings[2].name) then
				-- packed-far-inserter feasibility at the classic
				-- planned rate (see the header): the long-handed
				-- inserter must lift BOTH items' per-machine demand
				lane2 = true
				local lipsc = ctx and ctx.long_ips
				if lipsc and step.count and step.count > 0 then
					local cpm = step.crafts_per_sec / step.count
					if cpm * (ings[2].amount + ings[3].amount)
						> lipsc + 1e-9 then lane2 = false end
				end
			end
		end
	end
	-- 0.2.2 round 8: four items in another ORDER, and four items beside a
	-- one-fluid header. Largest-first puts the two heaviest belted items
	-- after the near one on the far row, and one long-handed inserter
	-- often cannot lift them (train stop 5.5/s, limit 4.8) or one is a raw
	-- with no router source (combat shotgun's wood) - the step then lost
	-- an ingredient outright. Any two items may share the far row: take
	-- the lightest pair that qualifies, a raw rides the near belt (the
	-- spur only takes a produced item). The header sits south of the
	-- output belt, the far row north of the machines, so a one-fluid row
	-- can pack too (supercapacitor, tesla ammo). Only steps the default
	-- order refused get here, so every packed row keeps its order.
	local ings_order
	if not lane2 and cand and cand.lane2 and two and #ings == 4
		and not (si and cand.demote and cand.demote[si]
			and cand.demote[si].lane2)
		and not (flank or fluid_out or fluid_junk or catalyst
			or step.seeder or step.kind == "spoil" or step.loop_seeded
			or step.stack_target)
		and (#fluid_names == 0 or (header and #fluid_names == 1))
		and not (step.fuel and step.fuel.per_craft > 0)
		and mh >= 2 and spur then
		local ext = ctx and ctx.externals or {}
		local mo = ctx and ctx.multi_out or {}
		local function raw(g) return ext["item/" .. g.name] ~= nil end
		local function shared(g) return mo["item/" .. g.name] ~= nil end
		local function spoils(g) return protos.spoil_closure(g.name)[1] ~= nil end
		local function hazard(g) return protos.spoils_to_trigger(g.name) and true or false end
		local lipsc = ctx and ctx.long_ips
		local cpm = (lipsc and step.count and step.count > 0)
			and step.crafts_per_sec / step.count or nil
		local best, best_sum
		for i = 1, 4 do
			for j = 1, 4 do
				if i ~= j then
					local g2, g3 = ings[i], ings[j]
					local rest = {}
					for k = 1, 4 do
						if k ~= i and k ~= j then rest[#rest + 1] = ings[k] end
					end
					local n, s = rest[1], rest[2]
					if raw(s) or (not raw(n) and s.amount > n.amount) then
						n, s = s, n
					end
					local sum = g2.amount + g3.amount
					if not raw(g2) and not raw(g3) and not shared(g2)
						and not shared(g3) and not raw(s)
						and not spoils(g3) and not hazard(g3) and not hazard(g2)
						and not spoils(s) and not hazard(s)
						and not (cpm and cpm * sum > lipsc + 1e-9)
						and (not best_sum or sum < best_sum) then
						best, best_sum = { n, g2, g3, s }, sum
					end
				end
			end
		end
		if best then
			ings = best
			lane2 = true
			ings_order = {}
			for i, g in ipairs(ings) do ings_order[i] = g.name end
		end
	end
	if lane2 and #ings == 3 then spur = false end
	-- the spur's ingredient: 3, or 4 beside a packed far row
	local spur_i = (spur and lane2) and 4 or 3
	-- S8b same-side manifold (compact only): a belted-input row fed by a
	-- single-fluid margin main, or any multi-fluid row served by paired
	-- taps from the west margin. Both replace the per-block header
	-- under-belt / flank-column feeds with margin mains in ONE band;
	-- classic (no cand flag) keeps the anatomy above untouched. The
	-- paired geometry needs every input box on the WEST edge at some
	-- facing; rows that fail it (beltless rows, east-edge boxes) stay on
	-- the old anatomy.
	local fm = cand and cand.fluid_manifold and true or false
	local header_facing
	local header_manifold = false
	local header_drop = false
	local manifold_taps = nil
	if header and fm and (two or #fluid_names == 1)
		and not (cand.demote and cand.demote[si]
			and cand.demote[si].fluid_manifold) then
		local mproto = prototypes.entity[step.machine]
		local function westboxes(facing)
			local boxes = protos.conns_by_box(mproto, facing, "input")
			if not boxes then return nil end
			local n = #fluid_names
			local function fin_edge(b)
				return b.edge == "west" or b.edge == "fin"
			end
			if #boxes >= n then
				-- pairing: prototype filters when present, else the
				-- game's own box order (the LIVE entity declares
				-- crude-oil at box 1 for basic-oil-processing - the
				-- LAST-n guess fed box 2 and left box 1 dry)
				local acc = {}
				for bi = 1, #boxes do acc[bi] = boxes[bi].accepts end
				local fpair = protos.pair_fluid_boxes(fluid_names, acc)
				local out = {}
				for i = 1, n do
					local b = (fpair and boxes[fpair[i]]) or boxes[i]
					if not fin_edge(b) then return nil end
					out[#out + 1] = b
				end
				return out
			end
			-- fewer real boxes than fluids (a refinery takes ONE input
			-- box, the game fills fluid ingredient 1 there): pair each
			-- fluid with the single matching-edge box's tap
			local out = {}
			for _ = 1, n do
				local b = boxes[1]
				if not b or not fin_edge(b) then return nil end
				out[#out + 1] = { edge = b.edge, dx = b.dx, dy = b.dy }
			end
			return out
		end
		local fluid_prod = false
		for _, p in pairs(recipe.products or {}) do
			if (p.type or "item") == "fluid" then fluid_prod = true break end
		end
		local rot0 = defines.direction.north
		local cands = { rot0 }
		for _, e in ipairs({ "east", "south", "west", "north" }) do
			local f = protos.fluid_inputs(mproto, e)
			if f and f.facing ~= rot0 then cands[#cands + 1] = f.facing end
		end
		-- paired rotations: every input box on the WEST edge; a machine
		-- that produces fluid only qualifies where the product has an
		-- EAST-edge box (the riser path drains it) OR the rotation faces
		-- SOUTH with a south product drop into the under-belt header
		-- (cryogenic-plant defect: its petroleum input needs the west
		-- margin while its oxygen product box faces SOUTH at rot 90)
		local rots, fin_boxes_rots = {}, {}
		for _, rot in ipairs(cands) do
			local wb = westboxes(rot)
			if wb then
				local fbx, fb
				if fluid_prod then
					fbx = protos.conns_by_box(mproto, rot, "input")
					fb = fbx and #fbx == #fluid_names and fbx or nil
					if not fb then
						-- a fluid-output connection at this rotation on
						-- the EAST edge keeps the classic riser drain
						-- path eligible
						local outs = protos.conns_at_facing(
							mproto, rot, "east", "output")
						fb = outs and #outs > 0 or nil
					end
				end
				local drop
				if fluid_prod and not fb then
					local south = protos.conns_by_box(mproto, rot, "output")
					if south then
						for _, b in ipairs(south) do
							if b.edge == "south" then drop = true break end
						end
					end
				end
				if fb or drop then
					rots[#rots + 1] = rot
					fin_boxes_rots[rot] = fbx or nil
					if drop then
						drop_facing = rot
					end
				end
			end
		end
		-- a rotation whose paired input boxes each sit on a SIDE edge
		-- (west: tapped one west, in the pitch gap; east: tapped one
		-- east - the riser-side gap the fluid_out anatomy keeps free)
		-- with every fluid on its OWN box row ships the paired
		-- manifold; stacked boxes (refinery: two west boxes above/
		-- below centre) keep distinct tap rows, so per-machine taps
		-- never share a cell
		local function paired_taps(rot)
			local boxes = westboxes(rot)
			if not boxes then return nil end
			local taps, used = {}, {}
			for fi, b in ipairs(boxes) do
				if b.edge ~= "west" and b.edge ~= "east" then return nil end
				local k = b.edge .. ":" .. b.dy
				if used[k] then return nil end
				used[k] = true
				taps[fi] = { edge = b.edge, dx = b.dx, dy = b.dy }
			end
			-- pipes connect ORTHOGONALLY too: two taps in the same
			-- outside column on adjacent rows would merge their nets
			-- (fluids.lua 'mixed'); stacked boxes (the refinery's two
			-- west boxes above/below centre) sit in one column, so the
			-- paired form needs a row gap between same-column taps
			for a = 1, #taps do
				for b2 = a + 1, #taps do
					local ta, tb = taps[a], taps[b2]
					if ta.dx == tb.dx and math.abs(ta.dy - tb.dy) == 1 then
						return nil
					end
				end
			end
			return taps
		end
		local taps_rot
		for _, rot in ipairs(rots) do
			local taps = paired_taps(rot)
			if taps then
				taps_rot = rot
				fin_boxes_rots[rot] = taps
				break
			end
		end
		if rots[1] then
			header_manifold = taps_rot ~= nil
			if header_manifold then
				-- every input rides its own paired-box supply at the
				-- machine row: the under-belt header UG and its two
				-- extra rows disappear
				header = false
				header_facing = taps_rot
			end
			manifold_taps = taps_rot and fin_boxes_rots[taps_rot] or nil
		elseif drop_facing and fluid_prod then
			-- the SOUTH-DROP variant - pair inputs west at a rotation
			-- whose products have a SOUTH-edge box, drop them into a
			-- pipe header below the belt (cryogenic plant: petroleum
			-- needs the west margin, its oxygen product exits south)
			header = false
			header_manifold = true
			header_drop = drop_facing
			header_facing = drop_facing
			local taps = paired_taps(drop_facing)
			if taps then
				for _, t in ipairs(taps) do
					if t.edge ~= "west" then taps = nil break end
				end
			end
			manifold_taps = taps
			if not manifold_taps then
				header = true
				header_manifold = false
				header_drop = false
				header_facing = nil
			end
		else
			-- no fluid product but inputs never land west (classic south
			-- header stays eligible): the paired tap still applies at the
			-- rotation whose inputs face SOUTH... those boxes sit on the
			-- machine's south edge, reachable by the classic under-belt
			-- UG from the margin header - pairing then comes from the fin
			-- offsets, not west taps
			header_manifold = false
		end
	end
	-- a spoilable/hazardous spur item needs the drain collection belt row
	local spur_drain = spur and not header and ings[spur_i]
		and (protos.spoil_closure(ings[spur_i].name)[1]
			or protos.spoils_to_trigger(ings[spur_i].name)) or false
	local pitch = (spur or flank) and (mw + 2) or mw
	if header2 and pitch < mw + 1 then pitch = mw + 1 end
	-- spoil buffer chests are 1x1: leave a spare column per chest so the
	-- inserter rows keep a place for power poles (A9: none on global power)
	if step.kind == "spoil" and not a9 then pitch = math.max(pitch, 2) end
	-- seeder machines reserve an east flank column pair for the byproduct
	-- trash chest (probabilistic bootstrap junk must not reach the belt)
	if step.seeder and not (spur or flank) then pitch = mw + 2 end
	-- multi-machine SEEDER rows: each machine's byproduct-junk stub sits
	-- in the inter-machine gap and its drain head needs a free column to
	-- route from — one extra pitch keeps interior stubs routable
	if step.seeder and (step.count or 1) > 1 then pitch = pitch + 1 end
	-- catalyst re-pickups fill the second machine column on the output row
	-- of 2-wide machines (the crusher): drop + re-pickup use both columns,
	-- so a gap column per machine keeps room for output-row poles (A9: no
	-- poles on global power, so no gap)
	if catalyst and mw <= 2 and pitch <= mw and not a9 then pitch = mw + 1 end
	-- S8b margin manifold taps need one pitch gap column per machine:
	-- deeper machines tap the gap west of their body (machine 0 taps
	-- the margin main); without a gap the tap collides with the
	-- previous machine's body
	if header_manifold then
		if pitch <= mw then pitch = mw + 1 end
	elseif fluid_out and fluid_out.manifold and (#fluid_names == 1
		or fluid_out.fin) then
		-- riser variant: the western tap row runs the pitch gaps too
		-- (the riser itself keeps two gap columns for the product
		-- header separation)
		if fluid_out.fin.offsets[1] and pitch < mw + 3 then
			pitch = mw + 3
		end
	end
	-- fluid-product rows: one gap column for the riser, and one more of
	-- separation when west-side input pipes exist — the next machine's
	-- input pipe must never touch this machine's riser (the nets would
	-- join and the export would flood the supply)
	if fluid_out then
		if fluid_out.manifold then
			-- the margin main serves the row from the west: taps ride the
			-- lane between machines; a south-drop output lands in the
			-- export header (one free column per machine, or the machine
			-- body column for a 1-wide drop machine)
			pitch = (fluid_out.drop and mw == 1) and math.max(pitch, mw + 1)
				or math.max(pitch, mw + 2)
		else
			pitch = math.max(pitch, mw + (fluid_names[1] and 3 or 2))
		end
	end
	local extra_rows = (header and 2 or 0) + (spur_drain and 1 or 0)
		+ (header2 and 3 or 0)
		+ (fluid_out and fluid_out.manifold and fluid_out.drop and 1 or 0)
		+ (header_drop and 2 or 0)
	-- A8 chest pair (compact): with both belted ingredients chest-fed, the
	-- ing-2 chest sits beside the ing-1 chest on the near row and the
	-- CONFIGURED inserter feeds from it, so the far row disappears. Only
	-- when that inserter is at least as fast as the long-handed one the
	-- solver priced the slot at (ins_ips >= long_ips: false for the yellow
	-- inserter), so the priced capacity stays a lower bound
	local chest_pair = false
	if cand and cand.chest_pair and two and not spur
		and not (ctx.loader) and ctx.externals
		and ctx.ins_ips and ctx.long_ips and ctx.ins_ips >= ctx.long_ips
		and not (si and cand.demote and cand.demote[si]
			and cand.demote[si].chest_pair) then
		chest_pair = ctx.externals["item/" .. ings[1].name] ~= nil
			and ctx.externals["item/" .. ings[2].name] ~= nil
	end
	-- where the machine's fluid INPUT connections actually are, and which
	-- facing lands them on the edge we pipe from — from prototype data,
	-- because not every machine has inputs on its facing side (the
	-- cryogenic plant's are on the side opposite)
	local fin
	if header then
		-- header_manifold / fin_boxes / manifold_taps (TILES west of
		-- each paired input box, from protos.conn_tiles) were already
		-- selected in the eligibility gate; a rotation whose taps
		-- collapsed fell back to the classic south-below UG anatomy
		if not header_manifold then
			fin = protos.fluid_inputs(prototypes.entity[step.machine], "south")
			if fm and fluid_names[1] and mw == mh then
				-- defect 3: the classic facing lands the FIRST input
				-- box south, but the recipe drinks its fluid through
				-- the box whose PROTOTYPE FILTER accepts it (crude-oil
				-- fills the refinery's FIRST box, and the first-match
				-- facing left it dry: unconnected=6). Rotate to a
				-- facing where every filter-paired ingredient box sits
				-- south so the under-belt UG dives into the right box;
				-- square footprints only (rotation swaps w/h otherwise)
				local mproto = prototypes.entity[step.machine]
				for _, rot in ipairs({ defines.direction.north,
					defines.direction.east, defines.direction.south,
					defines.direction.west }) do
					local boxes = protos.conns_by_box(mproto, rot, "input")
					if boxes and #boxes >= #fluid_names then
						local acc = {}
						for bi = 1, #boxes do
							acc[bi] = boxes[bi].accepts
						end
						local fpair = protos.pair_fluid_boxes(
							fluid_names, acc)
						if fpair then
							local offs, okf = {}, true
							for fi = 1, #fluid_names do
								local b = boxes[fpair[fi]]
								if not b or b.edge ~= "south" then
									okf = false break
								end
								offs[fi] = { dx = b.dx, dy = b.dy }
							end
							if okf then
								fin = { facing = rot, offsets = offs }
								break
							end
						end
					end
				end
			end
		end
	elseif header_drop then
		if not manifold_taps then header_drop = false end
	elseif flank then
		local mproto = prototypes.entity[step.machine]
		fin = protos.fluid_inputs(mproto, "east")
		-- A single edge can miss one box when the inputs face opposite sides.
		if #fluid_names == 2 and mw == mh and (not fin or #fin.offsets < 2) then
			for _, facing in ipairs({defines.direction.north, defines.direction.south}) do
				local groups = protos.fluid_box_groups(mproto, facing, fluid_names)
				local a, b = groups and groups[1][1], groups and groups[2][1]
				if a and b and ((a.edge == "west" and b.edge == "east")
					or (a.edge == "east" and b.edge == "west")) then
					fin = { facing = facing, offsets = { a, b }, opposite_edges = true }
					pitch = math.max(pitch, mw + 3)
					break
				end
			end
		end
	end

	-- Give heat a passage between bodies and access to the inserter rows.
	if ctx and ctx.heating then pitch = math.max(pitch, mw + 2) end
	local row_cap = row_cap_for(step, recipe, ings, catalyst, ctx, cand,
		(spur and lane2) and 4
			or ((spur or lane2) and 3 or (two and 2 or math.min(#ings, 1))),
		pitch)


	local out_items, out_names = 0, {}
	for _, p in pairs(recipe.products) do
		if p.type == "item" then
			local amount = p.amount or ((p.amount_min + p.amount_max) / 2)
			out_items = out_items + amount * protos.product_probability(p)
			out_names[#out_names + 1] = "item/" .. p.name
		end
	end
	return { mw = mw, mh = mh, two = two, spur = spur, lane2 = lane2,
		spur_i = spur_i, header2 = header2, ings_order = ings_order,
		header = header,
		flank = flank, fluid_out = fluid_out, fluid_junk = fluid_junk,
		pitch = pitch, extra_rows = extra_rows, fin = fin,
		header_manifold = header_manifold, header_facing = header_facing,
		header_drop = header_drop,
		manifold_taps = manifold_taps,
		row_cap = row_cap, ings = ings, fluid_names = fluid_names,
		seeder = step.seeder or false, catalyst = catalyst,
		spur_drain = spur_drain, chest_pair = chest_pair,
		out_items = out_items, out_names = out_names }
end

-- Item flow totals (items/s per item name) the margins are sized for
local function item_flows(steps)
	local flows = {}
	for _, step in ipairs(steps) do
		local recipe = step_recipe(step)
		local prod = step_prod(step, recipe)
		-- FULL catalysts never travel between blocks (re-picked at the
		-- machine): neither their demand nor their gross supply loads the
		-- margins. PARTIAL catalysts load them with the belted NET share.
		local cat = step.kind ~= "spoil" and protos.catalyst_of(recipe) or nil
		for _, ing in pairs(recipe.ingredients) do
			if ing.type == "item" then
				local amt = ing.amount
				if cat and ing.name == cat.name then
					amt = cat.partial and (ing.amount - cat.back) or nil
				end
				if amt then
					flows[ing.name] = (flows[ing.name] or 0)
						+ step.crafts_per_sec * amt
				end
			end
		end
		if step.fuel and step.fuel.per_craft > 0 then
			flows[step.fuel.name] = (flows[step.fuel.name] or 0)
				+ step.crafts_per_sec * step.fuel.per_craft
		end
		for i, p in ipairs(recipe.products) do
			if p.type == "item" then
				local amount = protos.product_amount(recipe, i, p, prod)
				if cat and p.name == cat.name then
					amount = amount - cat.amount
				end
				flows[p.name] = (flows[p.name] or 0)
					+ step.crafts_per_sec * amount
			end
		end
	end
	return flows
end

-- Routing margin scales with parallel trunks: each extra belt-width of a
-- flow needs another vertical trunk (plus its join approaches) in the
-- margins. Deterministic: max over flows.
local function plan_margin(steps, ctx)
	if not (ctx and ctx.belt_ips) then return MARGIN_X end
	local flows = item_flows(steps)
	local extra = 0
	for _, f in pairs(flows) do
		local t = math.ceil(f / (ctx.belt_ips * 1.02)) - 1
		if t > extra then extra = t end
	end
	local m = math.min(MARGIN_X + 2 * extra, 12)
	-- the twin drain columns (exit + gap + east collector) permanently
	-- occupy the three outermost east columns, and their feeder hops
	-- cross the margin: extra working corridors. Spoilage-class drains
	-- only — low-rate fellow stubs don't warrant reshaping the plan
	if layout.needs_drain_spoily(steps, ctx) then m = m + 4 end
	-- a FUEL seeder's kick-start flow joins the fuel item's normal net:
	-- one more producer threading VERTICALLY through the margin (bottom
	-- block to fuel spurs spread over the whole map). Without its own
	-- corridor that flow walls off the producer-row merges (found:
	-- bacteria rows unmerged under the nutrients-from-bioflux override).
	-- Catalyst seeders don't count — their priming trickle was part of
	-- every arrangement the base margins were tuned on
	for _, step in ipairs(steps) do
		if step.seeder and not step.prime then
			m = m + 1 + math.max(0, (step.count or 1) - 1)
		end
	end
	return m
end
layout.plan_margin = plan_margin

-- Inner width needed by the widest step, plus routing margins. The floor of
-- 12 keeps single-machine chains from starving the router of corridor space.
-- MIXED INPUT LOOP (real platforms): the chunk supply is one sushi belt
-- from the collectors, not a dedicated belt per chunk type. When the plan
-- is for a global-power surface (= a real platform) and at least TWO
-- belt-fed external items exist, they arrive on ONE closed loop at the
-- top of the plan: filtered inserters lift each type onto its own stub
-- belt — a flow source the router serves consumers from like any produced
-- item — while the loop keeps circulating (no dead end to bury; a mix
-- ratio the factory can't eat just backs the player's supply up, exactly
-- like a hand-built sushi platform). Sandbox loaders merge in via splitter.
-- Returns the set of item names, or nil when the loop doesn't apply.
function layout.mixed_inputs(steps, ctx)
	if not (ctx and ctx.global_power) then return nil end
	local set, count = {}, 0
	for _, step in ipairs(steps) do
		if step.kind ~= "spoil" and not step.seeder then
			local geo = step_geometry(step, ctx)
			local belted = (geo.spur and geo.lane2) and 4 or (geo.spur or geo.lane2) and 3
				or (geo.two and 2 or math.min(#geo.ings, 1))
			for i = 1, belted do
				local name = geo.ings[i].name
				if ctx.externals and ctx.externals["item/" .. name]
					and not set[name] then
					set[name] = true
					count = count + 1
				end
			end
		end
	end
	return count >= 2 and set or nil
end

-- Entry points treat mixed-loop items as INTERNAL (routed flows): strip
-- them from the externals map so every downstream decision — input rows
-- register sinks, virtual sinks get planned, belts price as routed —
-- falls out naturally. Geometry choices are made against the ORIGINAL
-- map first (mixed_inputs itself), then everything re-derives.
-- Count the producers whose OUTPUT rides an outside-fed (externally
-- supplied or sushi-looped) input: those steps run at belt limit and
-- flood the shared lane, and a merge into a saturated lane starves the
-- other producer. Public: layout.geometry gates B1 on it,
-- compact.seeds_begin forces classic router costs and skips the tidy
-- band for the same plans, and layout.stamp marks their sources for
-- the router's per-source trunk split.
function layout.flood_count(steps, ctx)
	local ext = (ctx and ctx.externals) or {}
	local mixed = layout.mixed_inputs(steps, ctx)
	local pcnt, kfed = {}, 1
	for _, step in ipairs(steps) do
		if step.kind ~= "spoil" then
			local geo = step_geometry(step, ctx)
			local flood = false
			for _, ing in ipairs(geo.ings) do
				local k = "item/" .. ing.name
				if ext[k] or (mixed and mixed[ing.name]) then
					flood = true
					break
				end
			end
			if flood then
				local recipe = step_recipe(step)
				local seen = {}
				for _, p in ipairs(recipe and recipe.products or {}) do
					if p.type == "item" and p.name and not seen[p.name] then
						seen[p.name] = true
						pcnt[p.name] = (pcnt[p.name] or 0) + 1
						if pcnt[p.name] > kfed then kfed = pcnt[p.name] end
					end
				end
			end
		end
	end
	return kfed
end

local strip_mixed
function layout.strip_mixed_ctx(steps, ctx)
	return strip_mixed(steps, ctx)
end
function strip_mixed(steps, ctx)
	local mixed = layout.mixed_inputs(steps, ctx)
	if not mixed then return nil, ctx end
	local ext = {}
	for k, v in pairs(ctx.externals or {}) do
		local name = k:match("^item/(.+)$")
		if not (name and mixed[name]) then ext[k] = v end
	end
	local c2 = {}
	for k, v in pairs(ctx) do c2[k] = v end
	c2.externals = ext
	return mixed, c2
end

-- a compact ctx's geometry: the one pipeline.build_begin already computed
-- for this candidate (ctx.G, set only while it sizes the area), else a
-- fresh one (pure, so both are the same)
function layout.geometry_of(steps, ctx)
	if ctx.G and ctx.G_cand == ctx.cand then return ctx.G end
	return layout.geometry(steps, ctx)
end

function layout.suggest_width(steps, ctx)
	-- compact candidates: the one geometry (DESIGN.md 3.3)
	if ctx and ctx.cand then return layout.geometry_of(steps, ctx).W end
	local mixed, ctx2 = strip_mixed(steps, ctx)
	ctx = ctx2
	local inner = 12
	if mixed then
		local n = 0
		for _ in pairs(mixed) do n = n + 1 end
		inner = math.max(inner, (n - 1) * 7 + 6) -- sorter stubs + loop
	end
	for _, step in ipairs(steps) do
		local geo = step_geometry(step, ctx)
		local w = geo.pitch * math.min(step.count, geo.row_cap)
		if w > inner then inner = w end
	end
	return inner + 2 * plan_margin(steps, ctx)
end

-- Height the plan will use at this width (mirrors stamp()'s row math), plus
-- a little routing slack at the bottom.
-- Row sizes for a step, BIN-ALIGNED. When this step's output splits into
-- parallel trunks, the router covers each trunk's demand bin with whole
-- rows — a row can never straddle two trunks. Uniform rows overfill early
-- bins and starve the last one (rows of 14.96 vs bins {52.8,52.8,14.4}:
-- four rows = 59.9 into each 52.8 bin leaves 7.5 for a 14.4 bin). So rows
-- break at bin boundaries. `rate_list` = downstream sink rates for this
-- step's output, in registration order (consumers stamp first).
-- free_row (compact only: the real row length when per_row is unbounded,
-- A4): a PURE TARGET's equal router bins only spread its exits, nothing
-- consumes them, so its rows need not break at them as long as the
-- router's whole-row assignment (rows until a bin's share is reached) can
-- overshoot a bin by one row and stay within the cap. Breaking there cut
-- odd remainder rows (a 9-machine bin at 2 per row: 2,2,2,2,1), whose
-- consumers' odd demands then miss the PRODUCER's machine granularity
-- upstream (green-45's cable trunks: verify V14)
-- cpm_cap (0.2.2): one machine's full-speed crafts/s when the step is
-- unlimited-fed: bins are cut at CAPACITY, so the router's capacity-aware
-- assignment gives every bin enough machines (purple 1/s: 31+47 furnaces
-- left trunk 2 short at full speed; 30+48 covers both)
-- lane (0.2.2 round 4, compact only): one belt lane's budget (half the
-- belt x u). A row drops its whole output on ONE lane of its belt and a
-- side-load keeps it on one trunk lane, so a trunk bin is two LANE GROUPS
-- of whole machines, each within `lane` (sweep r022m: 129 of 179
-- fallbacks died on route.unmerged - iron rows of 4.95/s into 25/s bins
-- packed 3 rows on one 14.25/s lane; three 8.89/s cable machines on one
-- trunk can never split two lanes). Rows break at the lane boundary as
-- well as at bin boundaries; the 3rd return is each row's lane group
-- (1, 2 within its bin; 3+ = the bin does not fit two lanes)
-- f_out (with lane, compact): one machine's FULL-SPEED net output (items/s).
-- When the step's output feeds consumers that bin it (rate_list), each bin
-- is sized ON ITS OWN: ceil(bin / f_out) machines, more until they split
-- into two lane groups, and every row of the bin runs at the bin's real
-- share (bin / machines). The uniform per-machine rate cannot match
-- uneven bins with whole machines (speed-module-1: 4 cable machines at
-- 9.17/s for bins 13.33 + 23.33 left trunk 2 at 18.33 - V14). The 4th
-- return is each row's crafts/s PER MACHINE (nil on the uniform path);
-- the plan may hold more machines than step.count, never fewer.
local function row_plan(step, geo, per_row, cap, rate_list, free_row, cpm_cap,
	lane, f_out)
	local recipe = step_recipe(step)
	local out_items = protos.item_output(recipe, step_prod(step, recipe))
	-- the re-picked share never leaves the row (recovered at the machine):
	-- rows cover trunk bins with NET output only
	local cat = step.kind ~= "spoil" and protos.catalyst_of(recipe) or nil
	if cat then out_items = out_items - cat.repick end
	local marks -- cumulative craft counts where a row must break
	local cbins -- consumer bins (items/s), when consumers bin the output
	if cap and out_items > 0 then
		local bins = { 0 }
		for _, r in ipairs(rate_list or {}) do
			if r > 0 then
				if bins[#bins] > 0 and bins[#bins] + r > cap * 1.02 then
					bins[#bins + 1] = 0
				end
				bins[#bins] = bins[#bins] + r
			end
		end
		if bins[1] > 0 then cbins = bins end
		if bins[1] > 0 and #bins > 1 then
			marks = {}
			for i = 1, #bins do marks[i] = bins[i] / out_items end
		elseif bins[1] == 0
			and step.crafts_per_sec * out_items > cap * 1.02 then
			-- pure target: the router splits supply into equal bins
			local nb = math.max(1,
				math.ceil(step.crafts_per_sec * out_items / cap - 0.02))
			local free = false
			if free_row then
				local row_rate = math.min(free_row, step.count)
					* step.crafts_per_sec / math.max(1, step.count) * out_items
				free = step.crafts_per_sec * out_items / nb + row_rate
					<= cap * 1.02 + 1e-9
			end
			if nb > 1 and not free then
				marks = {}
				for i = 1, nb do
					marks[i] = step.crafts_per_sec / nb
				end
			end
		end
	end
	-- marks are PER-BIN demands, and each boundary re-anchors at the actual
	-- cumulative production when the previous bin completed: the router
	-- credits a bin's row-granularity overshoot to THAT bin, so a
	-- cumulative boundary would drift short of the real coverage points
	local rows = {}
	local segid = {}
	if lane and f_out and f_out > 0 and cbins then
		local tot = 0
		for _, b in ipairs(cbins) do tot = tot + b end
		local D = step.crafts_per_sec * out_items
		local ok = math.abs(tot - D) <= 1e-6 * math.max(1, D)
		local lanes, rpm, nm = {}, {}, 0
		for bi, b in ipairs(cbins) do
			if not ok then break end
			local kb = math.max(1, math.ceil(b / f_out - 1e-9))
			local m
			for _ = 1, 64 do
				m = math.floor(lane / (b / kb) + 1e-9)
				if m >= 1 and kb <= 2 * m then break end
				kb = kb + 1
			end
			if not (m >= 1 and kb <= 2 * m) then ok = false break end
			local l1 = math.min(kb, m)
			for li, sz in ipairs({ l1, kb - l1 }) do
				while sz > 0 do
					local n = math.min(per_row, sz)
					rows[#rows + 1] = n
					segid[#segid + 1] = bi
					lanes[#rows] = li
					rpm[#rows] = b / kb / out_items
					sz = sz - n
				end
			end
			nm = nm + kb
		end
		local room = math.max(2, math.ceil(step.count * 0.5))
		if ok and nm >= step.count and nm - step.count <= room then
			local segs = {}
			for i = 1, #segid do
				local sg = segs[#segs]
				if sg and segid[i] == segid[i - 1] then
					sg.count = sg.count + 1
				else
					segs[#segs + 1] = { start_row_idx = i, count = 1 }
				end
			end
			return rows, segs, lanes, rpm
		end
		rows, segid = {}, {}
	end
	local remaining = step.count
	local cpm = cpm_cap or (step.crafts_per_sec / math.max(1, step.count))
	local lane_m -- machines per lane group (planned rate, the router's)
	local lanes
	if lane and out_items > 0 and step.count > 0 then
		local r_plan = step.crafts_per_sec / step.count * out_items
		if r_plan > 0 then
			lane_m = math.floor(lane / r_plan + 1e-9)
			if lane_m < 1 then lane_m = nil end
		end
		if lane_m then lanes = {} end
	end
	local lane_id, lane_used = 1, 0
	local done, mi = 0, 1
	local boundary = marks and marks[1]
	while remaining > 0 do
		local n = math.min(per_row, remaining)
		if boundary then
			local mi0 = mi
			while boundary and done >= boundary - 1e-9 do
				mi = mi + 1
				boundary = marks[mi] and (done + marks[mi]) or nil
			end
			if mi ~= mi0 then lane_id, lane_used = 1, 0 end
			if boundary then
				local to_mark = math.ceil((boundary - done) / cpm - 1e-9)
				if to_mark >= 1 and to_mark < n then n = to_mark end
			end
		end
		if lane_m then
			if lane_used >= lane_m then
				lane_id, lane_used = lane_id + 1, 0
			end
			if n > lane_m - lane_used then n = lane_m - lane_used end
			lanes[#rows + 1] = lane_id
			lane_used = lane_used + n
		end
		rows[#rows + 1] = n
		segid[#segid + 1] = mi
		done = done + n * cpm
		remaining = remaining - n
	end
	-- S6b (DESIGN 4.4): the segment boundaries this walk crossed - rows
	-- between two bin boundaries cover one router bin, and only rows of
	-- one segment may share a mirrored pair's output belt
	local segs = {}
	for i = 1, #segid do
		local s = segs[#segs]
		if s and segid[i] == segid[i - 1] then
			s.count = s.count + 1
		else
			segs[#segs + 1] = { start_row_idx = i, count = 1 }
		end
	end
	return rows, segs, lanes
end

-- Steps run consumer -> producer, so walking them FORWARD visits every
-- consumer before its producer: each step's row demands become virtual
-- sinks that shape the producer's bins. Stamp (which walks the list
-- backward, producers first) and measure both use these plans, so
-- geometry and heights agree exactly with the router's later binning.
-- balanced (compact A4, DESIGN.md 4.1): the same SEGMENTS (row_plan with an
-- unbounded row: rows still break exactly at the bin boundaries, which do
-- not depend on the row length; pure targets do not break at their equal
-- exit bins, see row_plan's free_row), each split into ceil(s / per_row)
-- rows differing by at most one machine, largest first. Row count, bins
-- and coverage points are those of the greedy plan; only the remainder
-- row disappears (4,4,4,1 -> 4,3,3,3). cand.demote[si].balanced cuts that
-- step's segments greedily instead (per_row, remainder last): the repair
-- for verify V14, since odd consumer rows can make demands the producer's
-- machine granularity cannot cover bin by bin.
-- Compact plans also return `short`: { [item key] = true } for every
-- producer whose rows, assigned to its consumer bins the router's way
-- (whole rows, a bin until its demand is met), leave a bin short: the
-- pure-geometry forecast of verify V14.

-- V14's forecast for one producer: the router's consumer bins over `rates`
-- (consumer-first sink rates) and its whole-row source assignment
-- cap_rate (0.2.2, optional): one machine-row unit's FULL-SPEED net rate
-- when every input of the step is an unlimited supply - a bin its planned
-- rows leave short still covers when the rows' capacity does (the extra
-- crafts come from the chests, the other bins back off)
local function cover_short(rows, row_rate, rates, cap, cap_rate)
	local bins, total = { 0 }, 0
	for _, r in ipairs(rates or {}) do
		if bins[#bins] > 0 and bins[#bins] + r > cap * 1.02 then
			bins[#bins + 1] = 0
		end
		bins[#bins] = bins[#bins] + r
		total = total + r
	end
	if total <= cap * 1.02 then return false end -- one trunk
	local sup, capsup, gi = {}, {}, 1
	for _, n in ipairs(rows) do
		if gi < #bins and ((cap_rate and capsup[gi] or sup[gi]) or 0) + 1e-9
				>= bins[gi] then
			gi = gi + 1
		end
		sup[gi] = (sup[gi] or 0) + n * row_rate
		capsup[gi] = (capsup[gi] or 0) + n * (cap_rate or row_rate)
	end
	for i, d in ipairs(bins) do
		if (sup[i] or 0) < d * (1 - 1e-6) - 1e-9
				and (capsup[i] or 0) < d * (1 - 1e-6) - 1e-9 then
			return true
		end
	end
	return false
end

-- net items per craft a step's rows put on their trunk (row_plan's)
local net_out_items
-- 0.2.2: one machine's full-speed NET output rate when every item input of
-- the step is an unlimited supply (chest/loader-fed externals), else nil.
-- Compact only (ctx.cand); never for spoil/seeder/catalyst rows.
function layout.unlimited_cap_rate(step, recipe, geo, ctx)
	if not (ctx and ctx.cand and ctx.externals) then return nil end
	if step.kind == "spoil" or step.seeder or not step.crafts_per_machine then
		return nil
	end
	local ings = geo and geo.ings or {}
	if #ings == 0 then return nil end
	for _, ing in ipairs(ings) do
		if not ctx.externals["item/" .. ing.name] then return nil end
	end
	return step.crafts_per_machine * net_out_items(step, recipe)
end
function net_out_items(step, recipe)
	local out_items = protos.item_output(recipe, step_prod(step, recipe))
	local cat = step.kind ~= "spoil" and protos.catalyst_of(recipe) or nil
	if cat then out_items = out_items - cat.repick end
	return out_items
end

-- S6b (DESIGN 4.4): MIRRORED ROW PAIRS - two rows of one step share the
-- step's single output belt (upper row classic anatomy, lower row mirrored
-- below the shared belt, its drop inserters facing south). Conservative
-- eligibility (DESIGN 4.4's list): plain single-ingredient item-output
-- rows only - no far row, spur, header, flank, any fluid ingredient or
-- junk fluid, fluid out, catalyst, seeder, chest pair, spoil rows, and
-- not a rigid step (a chest loop or a target stack pins its rows to
-- hardware the mirrored half would duplicate).
-- S8a (DESIGN 4.6): SPUR PAIRS - with the flag on (spur_ok), a step whose
-- third ingredient rides the east-flank spur joins the mirrored pairing
-- when the spur is plain belt-fed anatomy: exactly three item ingredients
-- (two belts + spur; burner fuel riding the spur stays unpaired - the g2
-- fuel-starvation lesson), the spur item neither spoils nor hazards (no
-- drain row, no taps: the same protos predicates the spur stamp checks),
-- no fluid/hardware complications, mh >= 2. The lower pass stamps its
-- spur belt/sink FACING NORTH, fed from the channel below (the mirrored
-- comb at the same x); channels() raises both boundary sides to 2 rows
-- for it (DESIGN 4.6 C=2).
local function spur_pairable(geo, step)
	if not geo.spur then return false end
	if geo.header or geo.flank or geo.fluid_out or geo.fluid_junk then
		return false
	end
	if geo.catalyst or geo.seeder or geo.chest_pair then return false end
	-- spur_drain is the stamp's own drain-hardware predicate; a paired
	-- spur must not need it (and the drain row would hang below the
	-- mirrored half). Checked together with the raw spoil predicates the
	-- spur stamp uses so the two can never disagree.
	if geo.spur_drain then return false end
	if #geo.ings ~= 3 or #(geo.fluid_names or {}) ~= 0 then return false end
	if step.fuel and step.fuel.per_craft > 0 then return false end
	if step.kind == "spoil" or step.loop_seeded or step.stack_target then
		return false
	end
	local ing3 = geo.ings[3]
	if not ing3 then return false end
	if protos.spoil_closure(ing3.name)[1] then return false end
	if protos.spoils_to_trigger(ing3.name) then return false end
	return geo.mh >= 2
end
layout.spur_pairable = spur_pairable

local function pairable(geo, step, spur_ok)
	if geo.spur then
		return (spur_ok and spur_pairable(geo, step)) or false
	end
	return geo.mh >= 2 and not geo.two and not geo.spur and not geo.header
		and not geo.flank and not geo.fluid_out and not geo.fluid_junk
		and not geo.catalyst and not geo.seeder
		and not geo.chest_pair and #geo.ings == 1
		and #(geo.fluid_names or {}) == 0
		and (step.kind ~= "spoil")
		and not step.loop_seeded and not step.stack_target
end
layout.pairable = pairable

-- S7b (DESIGN 4.5): WEST-FLOWING OUTPUTS - the block's output belt runs
-- west behind the machines (head at bx-2, run-out bx-1/bx-2), so its
-- consumers are fed from the west margin. Conservative eligibility
-- (DESIGN 4.5's list): an item-output step only - not fluid_out, no
-- catalyst, not a seeder, not a spoil step, not rigid (a chest loop or
-- target stack pins its rows to hardware). Catalyst/seeder/spoil/fluid
-- steps keep classic east geometry byte-for-byte (invariant 16: the
-- re-pickup one cell downstream and the priming tail at the west end).
-- Not spur-fed and not burner-fuelled either: those consumers sit on the
-- machine's EAST flank spur sink (layout's spur slot / burner fuel rides
-- it), so a west head turns their feed into a cross-map crawl that live
-- delivery cannot sustain - g2-spur-drain's bioflux burner starved on
-- fuel (no_fuel 620/789 ticks, crafts 0.575/0.466 vs classic 0.84) while
-- every static group passed; the west-off ladder never sees it (winner
-- selection is static-only). Spur/burner steps stay east.
local function flow_reason(geo, step, internal_demanded, tracked)
	if geo.out_items <= 0 then return "no_item_output" end
	if geo.fluid_out then return "fluid_out" end
	if geo.catalyst then return "catalyst" end
	if geo.seeder then return "seeder" end
	if step.kind == "spoil" then return "spoil" end
	if geo.spur then return "spur" end
	-- 0.2.2: a lane2-packed block stays east too. Its junction (A/Z/B
	-- and the near feeder n) fills the west margin bx-4..bx-1 on the
	-- feed rows, so the feeds for B and n climb from the channel BELOW
	-- through the margin beside the machines; a west output belt's
	-- run-out (bx-2/bx-1, front bx-3) seals exactly that pocket (r022h
	-- sweep: 1254 of 1306 lane2 arms failed route.unrouted, all fW)
	if geo.lane2 then return "lane2" end
	if step.fuel and step.fuel.per_craft > 0 then return "burner_fuel" end
	if step.loop_seeded then return "loop_seeded" end
	if step.stack_target then return "stack_target" end
	-- S7b review (green-45 sandbox rate 0.976; g2 deficit growth):
	-- a step whose product another step of the plan consumes (input rows
	-- and the spur slot are east anatomy) would have to U-turn its belt
	-- across the whole map with no track to ride; live delivery cannot
	-- sustain it (copper-circuit chain 0.976 with the cable row west,
	-- 1.000 east; nutrients -> burner fuel 0.53). S7c (DESIGN 4.5
	-- Tracks): with cand.tracks on, exactly the internally-consumed
	-- products whose every producer is west-eligible ride a west-margin
	-- track column (head -> west -> own track -> east -> tail) and are
	-- passed in `tracked`, lifting this clause for them.
	if internal_demanded and geo.out_names then
		for _, nm in ipairs(geo.out_names) do
			if internal_demanded[nm] and not (tracked and tracked[nm]) then
				return "internal_untracked"
			end
		end
	end
	return nil
end
local function flowable(geo, step, internal_demanded, tracked)
	return flow_reason(geo, step, internal_demanded, tracked) == nil
end
layout.flowable = flowable
layout.flow_reason = flow_reason

-- S7b (DESIGN 4.5): which transport line an inserter drop fills, given
-- the belt's flow direction and which side of it the inserter stands on.
-- Q9 probe (harness scripts/probe.lua, s7a-probe13, both configs): an
-- inserter drops onto the line FAR from it - east belts: north drop ->
-- line 2, south drop -> line 1 (reproduces a81b38f); west belts mirror:
-- north drop -> line 1, south drop -> line 2. Labels are physical:
-- L = line 1, R = line 2 (verify.lua V5 default {L=0, R=rate}).
local function drop_lane(belt_dir, inserter_side)
	-- only horizontal belts with a north/south inserter are measured (Q9);
	-- anything else must not silently fall through to the east answer
	assert((belt_dir == "east" or belt_dir == "west")
		and (inserter_side == "north" or inserter_side == "south"),
		"drop_lane: unmeasured " .. tostring(belt_dir) .. "/"
		.. tostring(inserter_side))
	if belt_dir == "west" then
		return (inserter_side == "north") and "L" or "R"
	end
	return (inserter_side == "north") and "R" or "L"
end
layout.drop_lane = drop_lane

-- S11 (DESIGN 4.7, C5): DIRECT INSERTION GROUPS. fuse_di (solver.lua)
-- marks the eligible pairs on the STEP RECORDS (st.di = "P"/"C",
-- di_into/di_from/di_item, result.di_groups); the CANDIDATE decides
-- whether a marked pair actually fuses (cand.di knob, probe-gated in
-- compact.seeds_begin exactly like lane2's cross2 - a plan whose probe
-- finds no fusible pair enumerates the pre-S11 candidate set
-- byte-for-byte). A fused pair stamps as ONE block (fuse_di emitted P
-- immediately after C, so the pair is adjacent in stamp order): the
-- group pattern `P d C d P` is the group's machine row, producer and
-- consumer machines alternating (equal mh is eligibility), the d
-- columns between them carrying k = mh machine-adjacent inserters per
-- side - each faces its P (pickup = P's output buffer, invariant 1:
-- direction = pickup side) and drops behind itself into the
-- neighbouring C's input buffer - so P has no output belt and C's
-- absorbed ingredient has no belt, sink or trunk at all: the
-- cable/belt blocks between the two steps are deleted (DESIGN 11).
-- The band stacks P's input rows, ONE shared inserter row, the shared
-- machine rows, then C's input rows and C's output rows; P's output
-- inserter row and output belt disappear.
--
-- Eligibility beyond fuse_di's flow-edge test (all re-checked here,
-- the stamp-side authority like step_geometry's lane2 gate):
--   * cand.di on, neither member demote[si].di
--   * counts equal (the alternating band is 1:1), same machine
--     footprint height, both steps plain (fuse_di excluded fuel/
--     catalyst/seeder/spoil/cluster/fluid; this gate adds: neither
--     member packs a lane2 far row, neither chest_pairs, neither
--     needs a spur drain row, headers/flanks stay impossible since
--     fuse_di dropped every fluid)
--   * per-C-machine absorbed demand cpm_C * a_abs <= 2*k inserters x
--     DERATE.di x the configured inserter's modelled rate (k = mh per
--     side; the DERATE is the calibration probe's measured/modelled
--     factor - scripts/calib.lua on the harness, recorded in
--     bench/HARNESS.md; 1.0 until measured, conservative direction:
--     DERATE <= 1 shrinks what DI may absorb)
--   * the joint row pitch mwp + 1 + mwc + 1 fits at least one unit
--     inside the candidate's inner width
-- The group never touches cluster members (fuse_di excluded
-- loop_seeded/stack_target/seeder); only marked steps move, only when
-- params.di was set, so every un-marked solve keeps its step order
-- byte-for-byte (the S10 additivity bar).
-- 0.2.1: the derate overrides live in storage.autoprint_derate, not in
-- module locals. A module local is not in the save, so a remote
-- set_di_derate/set_bulk_derate before a remote di/bulk job left a
-- player who joined later pricing with the default = desync. Unset =
-- the default below (every GUI build, every classic build).
local DI_DERATE_DEFAULT = 1.0 -- overwritten by scripts/calib.lua's measurement
                      -- through compact (report.di.calibrated); 1.0 =
                      -- trust protos.inserter_throughput
local function derate_store(create)
	local d = storage.autoprint_derate
	if not d and create then
		d = {}
		storage.autoprint_derate = d
	end
	return d
end
local function di_derate()
	local d = derate_store(false)
	return (d and d.di) or DI_DERATE_DEFAULT
end
function layout.set_di_derate(v)
	if type(v) == "number" and v > 0 and v <= 1 then derate_store(true).di = v end
end
layout.di_derate = di_derate

-- S12 (DESIGN 4.7 hardware): BULK INSERTERS on near and DI slots only.
-- The bulk class (protos.bulk_name) is stamped where its calibrated rate
-- covers the slot demand: demand <= rate x DERATE.bulk, the same
-- unknown-rate-rejects discipline as the DI capacity gate (an unknown
-- bulk rate simply never qualifies; the configured inserter stays).
-- DERATE.bulk is the belt-pickup calibration probe's measured/modelled
-- factor (scripts/calib.lua on the harness, recorded under
-- bench/results/<probe label>/ + bench/HARNESS.md); the harness forwards
-- it through layout.set_bulk_derate for the bulk kinds. Pricing side:
-- the solve never changes for the bulk knob (the solve prices the
-- configured class; the STAMP qualifies every bulk stamp against its
-- calibrated rate below, layout.bulk_covers), so a bulk stamp NEVER
-- relies on the raw model - unknown or slow class keeps the configured.
-- S12 fix round: the DEFAULT is the calibrated conservative value, so
-- a build that never routed through the harness's set_bulk_derate still
-- prices at the probe's measured factor (the harness forwards the same
-- number; an override stays possible via set_bulk_derate). Source: the
-- s12-calibA probe record on n9950 - bulk-inserter belt-pickup measured
-- 22.5705 ips vs modelled 28.8 (researched hand 12) = 0.7836990595611286.
local BULK_DERATE_DEFAULT = 0.7836990595611286 -- s12-calibA: 22.5705 / 28.8
local function bulk_derate()
	local d = derate_store(false)
	return (d and d.bulk) or BULK_DERATE_DEFAULT
end
function layout.set_bulk_derate(v)
	if type(v) == "number" and v > 0 and v <= 1 then derate_store(true).bulk = v end
end
layout.bulk_derate = bulk_derate

-- 0.2.2: bus stubs for external inputs (one loader-1x1 + infinity chest per
-- ROW instead of a chest per machine, compact real-game config only).
-- Off: see the stub_loader note in layout.stamp.
layout.BUS_STUBS = false

-- Can one bulk inserter certified at `need` items/s cover the demand?
-- Unknown bulk rate => reject (never assume). `bulk_ips` is the modelled
-- rate (protos.inserter_throughput of the bulk class, researched hand).
local function bulk_covers(need, bulk_ips)
	if not bulk_ips or bulk_ips <= 0 then return false end
	return need <= bulk_ips * bulk_derate() + 1e-9
end
-- (S12 fix round: the layout.bulk_covers export dropped - no external
-- reader; compact.lua mentions it in comments only. The local function
-- stays: bulk_for and di_pair's re-gate price every bulk stamp with it.)

-- The marked pair for a step pair (si_c, si_p) under the candidate;
-- nil when the candidate does not fuse it. Reads ONLY cand.di + the
-- solve's marks: with cand.di off this returns nil for every pair and
-- the whole engine behaves as pre-S11. The producer's index comes
-- from the marks (di_scan resolves it via di_from - fuse_di does NOT
-- reorder the demand list, the S10 additivity bar): the fused pair
-- stamps as ONE block at C's position, wherever P sat in the order
-- (the group pattern is HORIZONTAL - the band owns both members'
-- machines, feeds and the d columns, so the demand-list order never
-- entered the band's geometry).
-- The producer index for a marked consumer, or nil (marks only; no
-- reorder dependency).
function layout.di_ppos(steps, si_c)
	local C = steps[si_c]
	if not (C and C.di == "C" and C.di_from) then return nil end
	for si = 1, #steps do
		local st = steps[si]
		if st ~= C and st.di == "P" and st.recipe == C.di_from then
			return si
		end
	end
	return nil
end
-- The group pattern `P d C d P` is HORIZONTAL: within the block's mh
-- machine rows the units repeat
--   [P machines mwp cols][d col][C machines mwc cols][d col]
-- at pitch mwp+1+mwc+1. Each d column carries k = mh machine-adjacent
-- inserters stacked one per machine row, each FACING ITS P (invariant
-- 1: direction = pickup side - P's output buffer through the shared
-- machine border), dropping behind itself into the neighbouring C's
-- input buffer, filtered to the absorbed item; a C has 2k of them
-- (both flanks). The band is the classic anatomy with both steps
-- interleaved horizontally - one far-belt row (P's far over P's cols,
-- C's far over C's), one near-belt row (each member's near over its
-- own cols, head-on tail at its own bx), the inserter row, the
-- machine rows, then C's output inserter row and C's output belt.
-- P has NO output inserter row and NO output belt (its product leaves
-- through the d columns; P may then legitimately show full_output -
-- DESIGN 8 S11 gate); C's absorbed ingredient rides no belt, sink or
-- trunk at all: the cable/belt blocks between the two steps are
-- deleted (DESIGN 11). Pricing stays classic (S10 fix12): the
-- solver's per-slot caps remain a valid upper bound for this anatomy
-- (conservative both ways), and the probe-calibrated capacity check
-- below only ever makes eligibility stricter.
local function di_pair(steps, geos, cand, ctx, si_c, si_p, why)
	if not cand or not cand.di then return nil end
	local P, C = steps[si_p], steps[si_c]
	if not (P and C and P.di == "P" and C.di == "C"
		and P.di_into == C.recipe and C.di_from == P.recipe) then
		if why then why.why = "marks" end
		return nil
	end
	if (cand.demote and cand.demote[si_p] and cand.demote[si_p].di)
		or (cand.demote and cand.demote[si_c] and cand.demote[si_c].di) then
		if why then why.why = "demote" end
		return nil
	end
	local gp, gc = geos[si_p], geos[si_c]
	if not (gp and gc) then
		if why then why.why = "no-geo" end
		return nil
	end
	-- 0.2.2: C's 3-ingredient anatomy (east spur, or the lane2-packed far
	-- belt) exists only for its THIRD belted ingredient. When the absorbed
	-- item is one of the three, the band lays C out from the remaining two
	-- (cings) and neither the spur nor the packing is stamped - so those
	-- two specials do not block C (S11 tally: special:spur 280 of 532
	-- rejections). P keeps the strict check.
	local c_reduced = false
	if gc.ings and #gc.ings == 3 and (gc.spur or gc.lane2) and not gc.spur_drain then
		for _, ing in ipairs(gc.ings) do
			if ing.name == C.di_item then c_reduced = true end
		end
	end
	-- plain anatomy on both sides (fuse_di's exclusions, re-checked
	-- against the geometry the stamp will lay out)
	for _, g in ipairs({ gp, gc }) do
		local spur_ok = (g == gc) and c_reduced
		if (g.lane2 and not spur_ok) or g.chest_pair or (g.spur and not spur_ok)
			or g.spur_drain or g.header
			or g.flank or g.fluid_out or g.fluid_junk or g.catalyst
			or g.seeder then
			if why then
				why.why = "special:" .. tostring(g.lane2 and "lane2"
					or g.chest_pair and "chest_pair" or g.spur and "spur"
					or g.spur_drain and "spur_drain" or g.header and "header"
					or g.flank and "flank" or g.fluid_out and "fluid_out"
					or g.fluid_junk and "fluid_junk" or g.catalyst
					and "catalyst" or "seeder")
			end
			return nil
		end
	end
	-- S11 stamp-side: P's far row does not exist in the band (the row
	-- skeleton is C's classic lower half), so a two-ingredient P cannot
	-- fuse; one unit per group row (di_scan's row_cap = 1) keeps P's
	-- near belt and C's output belt disjoint runs on the shared row -
	-- a second unit would butt P's near run into the next C's output
	-- segment and leak items across the boundary (n=1 in di_groups).
	if gp.two then
		if why then why.why = "P-two" end
		return nil
	end
	if P.count ~= C.count or P.count < 1 then
		if why then why.why = "count:" .. tostring(P.count)
			.. "~" .. tostring(C.count) end
		return nil
	end
	if gp.mh ~= gc.mh or gp.mw ~= gc.mw then
		if why then why.why = "footprint:" .. tostring(gp.mw) .. "x"
			.. tostring(gp.mh) .. "~" .. tostring(gc.mw) .. "x"
			.. tostring(gc.mh) end
		return nil
	end
	-- the absorbed ingredient rides no belt: C's belted list is its
	-- ingredients minus the absorbed one, re-sorted exactly as
	-- step_geometry sorts (amount desc, name asc)
	local cings = {}
	local a_abs
	for _, ing in ipairs(gc.ings) do
		if ing.name == C.di_item then
			a_abs = ing.amount
		else
			cings[#cings + 1] = ing
		end
	end
	if not a_abs then
		if why then why.why = "no-absorbed" end
		return nil
	end
	table.sort(cings, function(a, b)
		if a.amount ~= b.amount then return a.amount > b.amount end
		return a.name < b.name
	end)
	-- no external-fed member belt: a chest per machine would break the
	-- band (loaders are exotic enough to exclude outright)
	local ext = ctx and ctx.externals
	if ext then
		for _, ing in ipairs(gp.ings) do
			if ext["item/" .. ing.name] then
				if why then why.why = "external-P:" .. ing.name end
				return nil
			end
		end
		for _, ing in ipairs(cings) do
			if ext["item/" .. ing.name] then
				if why then why.why = "external-C:" .. ing.name end
				return nil
			end
		end
	end
	if #gp.ings > 2 or #cings > 2 then
		if why then why.why = "ings" end
		return nil
	end
	-- machine-adjacent inserter capacity (DESIGN 6's DI group formula,
	-- side = k*ips_di*DERATE.di per pair): the row pattern is P d C d
	-- P d C d ... - the last C's EAST d column has no facing P at the
	-- row end, so every C is GUARANTEED only its west d column's
	-- k = mh inserters. At DERATE x the configured inserter's modelled
	-- rate those must cover one C machine's absorbed demand (the
	-- probe-calibrated factor only ever makes this stricter; the
	-- harness C-working-fraction gate is the live backstop)
	local k = gp.mh
	local ips = ctx and ctx.ins_ips
	local through = ips and (ips * di_derate())
	local cpm_c = C.crafts_per_sec / math.max(1, C.count)
	-- S11 fix round (MAJOR-3): an UNKNOWN inserter rate REJECTS the
	-- group - the gate certifies "rate <= one inserter" (ARCH.md 610)
	-- or says nothing at all; silently accepting on a nil price was
	-- the silent-accept hole (ctx.ins_ips nil meant EVERY pair passed)
	if not through then
		if why then why.why = "inserter rate unknown" end
		return nil
	end
	local need_c = cpm_c * a_abs
	local bulk_d = false
	if need_c > k * through + 1e-9 then
		-- S12 (DESIGN 4.7 hardware): the configured class is too slow
		-- for the absorbed demand - with the bulk knob on, the d
		-- stacks may carry the bulk class instead, and THAT rate
		-- (x DERATE.bulk, the probe-calibrated factor) must cover the
		-- same k-inserters guarantee. Unknown bulk rate => the group
		-- stays rejected exactly as pre-S12 (never assume).
		-- S12 fix round: the per-step bulk rung strips the d-stack
		-- bulk (the stamp site consults demote[cur_si].bulk, and
		-- the band stamps under the CONSUMER's si - the same index
		-- di_pair owns here). A demoted band therefore may NOT be
		-- rescued by the bulk rate: the configured class must cover
		-- it or the group stays rejected, exactly as pre-S12.
		if not (cand.bulk and not (cand.demote
				and cand.demote[si_c]
				and cand.demote[si_c].bulk)
				and ctx.bulk and ctx.bulk.ips
				and bulk_covers(need_c / k, ctx.bulk.ips)) then
			if why then why.why = "capacity:" .. tostring(need_c)
				.. ">" .. tostring(k * through) end
			return nil
		end
		bulk_d = true
	end
	local p_two = gp.two
	local c_two = #cings >= 2 and gc.mw >= 2 and gc.mh >= 2
	local pitch = gp.mw + 1 + gc.mw + 1
	-- band height: far-belt row (either member two), near-belt row,
	-- inserter row, the mh machine rows, C's output inserter row,
	-- C's output belt.
	local h = gp.mh + 4 + ((p_two or c_two) and 1 or 0)
	return {
		si_c = si_c, si_p = si_p,
		pitch = pitch, mh = gp.mh, k = k, mw = gp.mw,
		cpm_c = cpm_c, a_abs = a_abs,
		item = C.di_item,
		cings = cings,
		p_two = p_two, c_two = c_two,
		h = h,
		-- S12: the d stacks must carry the bulk class (the configured
		-- class failed the k-inserters capacity gate; the bulk rate x
		-- DERATE.bulk covered it in the re-gate above)
		bulk = bulk_d or nil,
	}
end
layout.di_pair = di_pair

-- every fusable pair under the candidate, keyed by the CONSUMER's si
-- (the producer's index comes from the marks, di_ppos - demand-list
-- adjacency is NOT required, the S10 additivity bar). The single
-- source of truth for measure (all_row_plans, geometry) AND stamp:
-- identical inputs give the identical map, invariant 3.
function layout.di_scan(steps, geos, cand, ctx, usable)
	if not cand or not cand.di then return nil end
	local di_of
	for si = 1, #steps do
		local si_p = layout.di_ppos(steps, si)
		if si_p and not ((cand.demote and cand.demote[si]
				and cand.demote[si].di)
			or (cand.demote and cand.demote[si_p]
				and cand.demote[si_p].di)) then
			local g = di_pair(steps, geos, cand, ctx, si, si_p,
				ctx and ctx.di_why)
			-- ONE unit per group row: the shared top row carries P's
			-- near belt and C's output belt as disjoint runs; a second
			-- unit would butt P's near run into the next C's output
			-- segment (items leak across the boundary), so the row cap
			-- is 1 and the row math wraps units exactly like machines
			-- (di_groups records carry n = 1)
			if g and usable then
				if g.pitch > usable then
					if ctx and ctx.di_why and not ctx.di_why.why then
						ctx.di_why.why = "pitch:" .. g.pitch .. ">"
							.. usable
					end
					g = nil
				else
					g.row_cap = 1
				end
			end
			if g then
				di_of = di_of or {}
				di_of[si] = g
			end
		end
	end
	return di_of
end


-- S6b (DESIGN 4.4): greedy consecutive pairing inside one router bin
-- (rows of DIFFERENT segments never share a belt: each segment covers
-- its own bin and the router assigns whole rows per bin). Deterministic:
-- left to right. A pair (i,i+1) needs the two rows of one segment,
-- upper >= lower (the upper belt must span every lower drop), and ONE
-- of DESIGN 4.4's two rules:
--   rule 1 (pair-trunk): the segment is EXACTLY these two rows and each
--     row's own output is at most half a lane at u - the pair is then
--     the bin's only source, so no merge ever funnels it (live gate:
--     funneling singles onto a pair trunk jammed one physical line:
--     copper-cable #1:L load 20 vs cap 22.5, output_full 0.057);
--   rule 2 (light segment): the segment's TOTAL output fits half a lane
--     at u, so all its lanes fit one lane and every side-load merge
--     passes the router budget (DESIGN 4.4 rule 2).
-- The cap test uses net items; pairable excludes catalyst, so net ==
-- gross there (inserters drop gross - sizing on net would silently
-- overload if that exclusion ever loosens).
local function pair_rows(rows, segids, cpm, out_items_net, cap)
	if not cap or out_items_net <= 0 then return nil end
	local half = cap * 1.02 / 2 -- (belt/2)*u
	-- segment extents over the row list: for EVERY index, the first and
	-- last row of its segment
	local seg_start, seg_end = {}, {}
	local j = 1
	while j <= #rows do
		local k = j
		while k < #rows and segids[k + 1] == segids[j] do k = k + 1 end
		for t = j, k do seg_start[t], seg_end[t] = j, k end
		j = k + 1
	end
	local pm
	local i = 1
	while i < #rows do
		local ok
		if segids[i] == segids[i + 1] and rows[i] >= rows[i + 1] then
			if seg_start[i] == i and seg_end[i + 1] == i + 1 then
				ok = rows[i] * cpm * out_items_net <= half
					and rows[i + 1] * cpm * out_items_net <= half
			else
				local machines = 0
				for k = seg_start[i], seg_end[i] do
					machines = machines + rows[k]
				end
				ok = machines * cpm * out_items_net <= half
			end
		end
		if ok then
			pm = pm or {}
			pm[i] = { a = rows[i], b = rows[i + 1],
				-- S6c (DESIGN 4.4, review): rule 1 (pair-trunk, the
				-- segment is exactly these two rows) reserves an
				-- exclusive trunk bin in the router; rule 2 (light
				-- segment) may side-load-share, its whole output
				-- already fits one lane's budget
				rule = (seg_start[i] == i and seg_end[i + 1] == i + 1)
					and 1 or 2 }
			i = i + 2
		else
			i = i + 1
		end
	end
	return pm
end
layout.pair_rows = pair_rows

local function all_row_plans(steps, width, ctx, margin, balanced)
	local vsinks = {} -- item key -> ordered downstream sink rates
	local plans = {}
	-- 0.2.2 round 4 (row_plan's lane): one lane's budget, compact only
	local lane = ctx and ctx.cand and ctx.cand.u
		and ctx.belt_ips and ctx.belt_ips * ctx.cand.u / 2 or nil
	-- every step lane-planned (the repair rung), else only the steps
	-- lane_forecast_bad flags
	local lanes_all = ctx and ctx.cand and ctx.cand.lanes
	local classic_extra = ctx and ctx.classic_extra
	local lanes_of -- si -> { row lane group }
	local rpm_of -- si -> { row crafts/s per machine } (per-bin sizing)
	local extras -- si -> machines added so every bin fits two lanes
	local short = (ctx and ctx.cand) and {} or nil
	-- S6b: per-step mirrored-pair plans ({[row_i] = {a,b}} on the paired
	-- first rows); only when the candidate enables pairs. Pair geometry
	-- rides the ALIGNED candidate only (costs tidy2 + aligned heads +
	-- aligned branches): the only configuration whose pair belts route
	-- tap-free on both configs (live gates: green-45 real s6g, sandbox
	-- s6k/s6n all-group passes); free branches place mid-belt splitter
	-- taps on the shared belt that drain one transport line and jam the
	-- other (sandbox free/free: copper-cable full_output 93/1674, crafts
	-- x0.943 - the live gate is the backstop, the repair ladder's
	-- pairs-off rung is the fallback). sw-barrel-10 keeps its no-pair
	-- compact winner (A 4284 vs 10573 classic): its pairs ride free/free
	-- candidates and lose the 29-tile bonus, honest scope cut
	-- S8a (review, engine.sandbox): with spur_pair on, a SPUR step's pair
	-- geometry is enumerated under ANY costs/heads/branch, not only the
	-- aligned configuration: P2 seeds (tidy/free/free) then carry the
	-- spur pair and the repair ladder can widen the comb corridor for it
	-- - P3's injected tidy2 variants carry no ladder, and the sandbox
	-- engine's spur pair (A 765) died on route.unmerged + extra_exits as
	-- a P3-only candidate with no repairs. Non-spur steps keep the S6b
	-- aligned-only gate byte-for-byte (the free-branches mid-belt-tap
	-- lesson above); with the flag off this whole block is the old gate.
	local aligned = ctx and ctx.cand and ctx.cand.costs == "tidy2"
		and ctx.cand.heads == "aligned" and ctx.cand.branch == "aligned"
	local pair_plans = (ctx and ctx.cand and ctx.cand.pairs
		and (aligned or ctx.cand.spur_pair)) and {} or nil
	-- S11 (DESIGN 4.7): the fusable pairs under this candidate. A
	-- fused pair plans ONE block at the consumer's position (the group
	-- pattern P d C d P); the producer plans no rows of its own. The
	-- classic per-step row math below stays UNTOUCHED (its trunk bins
	-- are what the fused block reuses: fuse_di only marks edges whose
	-- product never splits into trunk bins, guarded here).
	local di_of
	if ctx and ctx.cand and ctx.cand.di then
		local geos_all = {}
		for si = 1, #steps do
			geos_all[si] = step_geometry(steps[si], ctx, si)
		end
		di_of = layout.di_scan(steps, geos_all, ctx.cand, ctx,
			width - 2 * margin)
	end
	local di_skip = {} -- producer si -> true (its rows live in the band)
	if di_of then
		for _, g in pairs(di_of) do di_skip[g.si_p] = true end
	end
	for si = 1, #steps do
		local step = steps[si]
		if di_skip[si] then
			plans[si] = {}
		else
		local geo = step_geometry(step, ctx, si)
		-- S11 fused consumer: rows are GROUP UNITS (one P + one C pair
		-- per row - equal counts is eligibility), sized at the group
		-- pitch; the bin-aligned walk below runs unchanged on C's own
		-- trunk-bin demands.
		local dg = di_of and di_of[si]
		local per_row = math.max(1, math.min(
			math.floor((width - 2 * margin)
				/ (dg and dg.pitch or geo.pitch)),
			dg and dg.row_cap or geo.row_cap))
		local recipe = step_recipe(step)
		local out = step_out_product(step, recipe, ctx)
		local out_key = out and (out.type .. "/" .. out.name)
		-- the seeder's output is the PRIMING network, not the main flow
		if step.seeder and out_key then
			out_key = "prime/" .. out.name
		end
		-- trunk bins: classic at the belt; a compact candidate at its
		-- layout.bin_cap, the cap the router reads back (plan.bin_cap)
		local cap = ctx and ctx.belt_ips
		if ctx and ctx.cand then cap = layout.bin_cap(cap, ctx.cand) end
		local cpm_cap = layout.unlimited_cap_rate(step, recipe, geo, ctx)
			and step.crafts_per_machine or nil
		-- lane cuts only where rows feed an item trunk of their own
		local lane_ok = (lane and not dg and out_key
			and out_key:sub(1, 5) == "item/") and lane or nil
		local s_lane -- set below when this step is lane-planned
		-- per-bin machine sizing (row_plan's f_out): plain item steps
		local plain = not step.seeder and step.kind ~= "spoil"
			and not geo.catalyst and not step.loop_seeded
			and not step.stack_target
			and not (step.fuel and step.fuel.per_craft
				and step.fuel.per_craft > 0)
		local classic_lanes = classic_extra ~= nil and cap and plain
			and out_key and out_key:sub(1, 5) == "item/" and vsinks[out_key]
		if classic_lanes then lane_ok = cap / 2 end
		local f_out_v = (lane_ok and plain and step.crafts_per_machine
			and step.crafts_per_machine > 0)
			and step.crafts_per_machine * net_out_items(step, recipe) or nil
		local f_out
		local function plan_rows(st)
			local rows, segids, lrows, rrows
			if balanced then
				-- demoted (V14's repair): the same segments, cut greedily
				local dem = ctx.cand.demote and ctx.cand.demote[si]
				local greedy = dem and dem.balanced
				rows = {}
				segids = {}
				local segs_b, _, lsegs, rsegs = row_plan(st, geo, math.huge,
					cap, out_key and vsinks[out_key], per_row, cpm_cap, s_lane,
					f_out)
				if lsegs then lrows = {} end
				if rsegs then rrows = {} end
				for sg, s in ipairs(segs_b) do
					if greedy then
						while s > 0 do
							rows[#rows + 1] = math.min(per_row, s)
							segids[#segids + 1] = sg
							if lrows then lrows[#rows] = lsegs[sg] end
							if rrows then rrows[#rows] = rsegs[sg] end
							s = s - per_row
						end
					else
						local k = math.ceil(s / per_row)
						local base = math.floor(s / k)
						local extra = s - base * k
						for j = 1, k do
							rows[#rows + 1] = base + ((j <= extra) and 1 or 0)
							segids[#segids + 1] = sg
							if lrows then lrows[#rows] = lsegs[sg] end
							if rrows then rrows[#rows] = rsegs[sg] end
						end
					end
				end
			else
				local segs
				rows, segs, lrows, rrows = row_plan(st, geo, per_row,
					cap, out_key and vsinks[out_key], nil, cpm_cap, s_lane,
					f_out)
				segids = {}
				for sg, s in ipairs(segs or {}) do
					for _ = 1, s.count do segids[#segids + 1] = sg end
				end
			end
			return rows, segids, lrows, rrows
		end
		local function lanes_bad(lr)
			for _, l in ipairs(lr or {}) do
				if l > 2 then return true end
			end
			return false
		end
		local rows, segids, lrows, rrows = plan_rows(step)
		-- 0.2.2 round 4: the router's view of these uniform rows - the
		-- consumer bins (greedy at the cap), whole rows assigned in order
		-- until a bin's demand is met, then each bin's rows packed into
		-- two lanes (first-fit decreasing, optimistic: the router's
		-- order can only do worse). A bin left short or that no packing
		-- fits marks the step for lane planning; steps whose uniform
		-- rows pass keep them byte-for-byte (lane planning everywhere
		-- grew 124 sweep winners by up to 29 %, r022n)
		local function lane_forecast_bad()
			local out_n = net_out_items(step, recipe)
			local rl = vsinks[out_key]
			if out_n <= 0 or not rl or not rl[1] then return false end
			local r1 = step.crafts_per_sec / math.max(1, step.count) * out_n
			local bins = { 0 }
			for _, r in ipairs(rl) do
				if r > 0 then
					if bins[#bins] > 0 and bins[#bins] + r > cap * 1.02 then
						bins[#bins + 1] = 0
					end
					bins[#bins] = bins[#bins] + r
				end
			end
			if classic_lanes and #bins == 1 then return false end
			local got, gi = { {} }, 1
			local sup = { 0 }
			for _, n in ipairs(rows) do
				while gi < #bins and sup[gi] + 1e-9 >= bins[gi] do
					gi = gi + 1
					got[gi], sup[gi] = {}, 0
				end
				got[gi][#got[gi] + 1] = n * r1
				sup[gi] = sup[gi] + n * r1
			end
			for b = 1, #bins do
				if not cpm_cap and (sup[b] or 0) < bins[b] * (1 - 1e-6) - 1e-9 then
					return true
				end
				local rs = got[b] or {}
				table.sort(rs, function(a, c) return a > c end)
				local la, lb = 0, 0
				for _, r in ipairs(rs) do
					if la <= lb and la + r <= lane_ok + 1e-9 then la = la + r
					elseif lb + r <= lane_ok + 1e-9 then lb = lb + r
					elseif la + r <= lane_ok + 1e-9 then la = la + r
					else return true end
				end
			end
			return false
		end
		if lane_ok and (lanes_all or lane_forecast_bad()) then
			s_lane, f_out = lane_ok, f_out_v
			local r, s, l, rpm = plan_rows(step)
			if not classic_lanes then
				rows, segids, lrows, rrows = r, s, l, rpm
			elseif rpm then
				local added = -step.count
				for _, n in ipairs(r) do added = added + n end
				if added <= classic_extra then
					classic_extra = classic_extra - added
					rows, segids, lrows, rrows = r, s, l, rpm
				end
			end
		end
		-- a bin that needs a third lane group: coarse machines (three
		-- 8.89/s cable machines on one 26.7/s trunk) - spread the same
		-- output over a few more machines until every bin splits into two
		-- lanes (four at 6.67/s: 2 + 2). Plain item steps only, at most a
		-- quarter more machines (at least one)
		local eff_count = step.count
		if rrows then
			-- per-bin sizing: the plan's own machine count
			local nm = 0
			for _, n in ipairs(rows) do nm = nm + n end
			eff_count = nm
			if nm > step.count then
				extras = extras or {}
				extras[si] = nm - step.count
			end
			rpm_of = rpm_of or {}
			rpm_of[si] = rrows
		elseif lrows and lanes_bad(lrows) and not step.seeder
			and step.kind ~= "spoil" and not geo.catalyst
			and not step.loop_seeded and not step.stack_target
			and not (step.fuel and step.fuel.per_craft
				and step.fuel.per_craft > 0) then
			local room = math.max(1, math.ceil(step.count * 0.25))
			for add = 1, room do
				local st2 = setmetatable({ count = step.count + add },
					{ __index = step })
				local r2, s2, l2 = plan_rows(st2)
				if l2 and not lanes_bad(l2) then
					rows, segids, lrows = r2, s2, l2
					eff_count = step.count + add
					extras = extras or {}
					extras[si] = add
					break
				end
			end
		end
		if lrows then
			lanes_of = lanes_of or {}
			lanes_of[si] = lrows
		end
		plans[si] = rows
		if pair_plans and (geo.spur or aligned) and not rrows
			and pairable(geo, step,
				ctx.cand.spur_pair and not (ctx.cand.demote
					and ctx.cand.demote[si]
					and ctx.cand.demote[si].spur_pair))
			and not (ctx.cand.demote and ctx.cand.demote[si]
				and ctx.cand.demote[si].pairs) then
			local pm = pair_rows(rows, segids,
				step.crafts_per_sec / math.max(1, eff_count),
				net_out_items(step, recipe), cap)
			if pm then pair_plans[si] = pm end
		end
		if short and out_key and vsinks[out_key] and cap and not rrows then
			local row_rate = step.crafts_per_sec / math.max(1, eff_count)
				* net_out_items(step, recipe)
			local cap_rate = layout.unlimited_cap_rate(step, recipe, geo, ctx)
			if cover_short(rows, row_rate, vsinks[out_key], cap, cap_rate) then
				short[out_key] = true
			end
		end
		local belted = (geo.spur and geo.lane2) and 4 or (geo.spur or geo.lane2) and 3
			or (geo.two and 2 or math.min(#geo.ings, 1))
		if dg then belted = #dg.cings end
		local cpm0 = step.crafts_per_sec / math.max(1, eff_count)
		for ri, n in ipairs(rows) do
			local cpm = rrows and rrows[ri] or cpm0
			for i = 1, belted do
				local ing = dg and dg.cings[i] or geo.ings[i]
				if not (ctx and ctx.externals
					and ctx.externals["item/" .. ing.name]) then
					local k = "item/" .. ing.name
					vsinks[k] = vsinks[k] or {}
					if geo.spur and i == (geo.spur_i or 3) then
						-- the spur registers one sink per machine; a lane2
						-- step's third ingredient rides the far row's ONE
						-- west-margin junction sink (row-level rate below)
						for _ = 1, n do
							table.insert(vsinks[k], cpm * ing.amount)
						end
					else
						table.insert(vsinks[k], n * cpm * ing.amount)
					end
				end
			end
			-- FULL-catalyst steps sink PRIMING at their own output-belt
			-- tail — a separate low-rate network fed by the seeder, never
			-- mixed with the main flow's trunk (counter-flows don't merge).
			-- Partial catalysts have no seeder: the input belt primes them.
			if geo.catalyst and not geo.catalyst.partial then
				local k = "prime/" .. geo.catalyst.name
				vsinks[k] = vsinks[k] or {}
				table.insert(vsinks[k], PRIME_RATE)
			end
		end
		end
	end
	return plans, short, pair_plans, di_of, extras, lanes_of, rpm_of
end
layout.all_row_plans = all_row_plans

-- Will stamp place any spoilage drain taps (and thus the exit belt)?
-- Mirrors input_row's tap condition so measured heights stay exact: a
-- belted near/far ingredient whose item spoils, on a non-spoil step, with
-- an actual belt (externals fall back to chests only without a loader).
-- Spoilage-CLASS drains only (spoilable belted items, seeder junk):
-- these come in numbers, and their feeder hops crossing the margin need
-- the +4 corridor bump in plan_margin. Fellow stubs (see needs_drain)
-- are few and low-rate — bumping margins for them reshaped every
-- crushing-chain layout and broke pinned-green piper geometry.
function layout.needs_drain_spoily(steps, ctx)
	for _, step in ipairs(steps) do
		-- seeder byproduct junk always drains to the exit belt
		if step.seeder then
			local recipe = step_recipe(step)
			local n = 0
			for _, p in pairs(recipe.products) do
				if p.type == "item" then n = n + 1 end
			end
			if n > 1 then return true end
		end
		if step.kind ~= "spoil" then
			local geo = step_geometry(step, ctx)
			local belted = (geo.spur and geo.lane2) and 4 or (geo.spur or geo.lane2) and 3
				or (geo.two and 2 or math.min(#geo.ings, 1))
			for i = 1, belted do
				local ing = geo.ings[i]
				local ext = ctx and ctx.externals
					and ctx.externals["item/" .. ing.name]
				if not (ext and not (ctx and ctx.loader))
					and (protos.spoil_closure(ing.name)[1]
						or protos.spoils_to_trigger(ing.name)) then
					return true
				end
			end
		end
	end
	return false
end

-- Will stamp place ANY drain hardware (and thus the exit columns)?
-- Beyond the spoilage-class drains: FELLOWS — a step's extra item
-- products ride its output flow and get tapped at the consumer rows (a
-- relay stub counts as a tap too), so more than one item product means
-- drain hardware somewhere. Over-eager is safe (two measured rows and
-- a shorter output run-out); a miss stamps the drain columns straight
-- through full-width rows sized without them (sweep find: the
-- water-barrel chain's chunk-return fellows on iron-ore and ice flows)
function layout.needs_drain(steps, ctx)
	if layout.needs_drain_spoily(steps, ctx) then return true end
	for _, step in ipairs(steps) do
		if step.kind ~= "spoil" then
			local recipe = step_recipe(step)
			if co_item(step, recipe, ctx) then return true end
			local n = 0
			for _, p in pairs(recipe.products) do
				if p.type == "item" then n = n + 1 end
			end
			if n > 1 then return true end
		end
	end
	return false
end

-- A block's height exactly as stamp lays it out (bottom - r0 + 1). The
-- classic extra_rows counts a spur-drain block one row short when the
-- drain is stamped (UG exit + collector are 2 rows) and one row too many
-- when it is not (seeders; a chest-fed external spur) — defect G2.
local function exact_block_h(geo, ctx)
	local h = geo.mh + (geo.two and 5 or 4) + (geo.header and 2 or 0)
		+ (geo.header2 and 3 or 0)
	-- A8 chest pair (compact): no far row
	if geo.chest_pair then h = h - 1 end
	if geo.spur_drain and not geo.seeder then
		-- stamp's own condition: an EXTERNAL third ingredient is chest-fed
		-- at the spur cell and gets no drain hardware
		local i3 = geo.ings[geo.spur_i or 3]
		local ext = ctx and ctx.externals and i3
			and ctx.externals["item/" .. i3.name]
		if not ext then h = h + 2 end
	end
	return h
end

-- How far stamp will reach, rows from the area's top edge (one past the
-- last row it uses: the last block's bottom, or the drain exit's end two
-- rows below it), for these row plans. stamp's overflow is exactly
-- max(0, extent - area height). needs_drain over-approximates the taps,
-- which only ever errs toward a larger extent.
local function spur_channel(geo, externals, machines, rows)
	local spur = geo.spur and geo.ings[geo.spur_i or 3]
	-- Adjacent underground drops need room to turn and branch above the input belts.
	if rows > 1 and machines > 1 and geo.two and spur
		and not (externals or {})["item/" .. spur.name] then return 2 end
	return 0
end

local function stamp_extent(steps, width, ctx, margin, mixed)
	local plans, _, _, di_of = all_row_plans(steps, width, ctx, margin)
	local body = CHANNEL
	local channel = CHANNEL + ((ctx and ctx.heating) and 2 or 0)
	if mixed then body = body + 5 + CHANNEL end
	for si, step in ipairs(steps) do
		-- S11: a fused consumer's block is the group band (dg.h rows);
		-- the producer's plan is empty (its machines ride the band).
		local dg = di_of and di_of[si]
		local geo = step_geometry(step, ctx)
		local h = (dg and dg.h or exact_block_h(geo, ctx)) + channel
		for _, n in ipairs(plans[si]) do
			body = body + h + spur_channel(geo, ctx and ctx.externals, n, #plans[si])
		end
	end
	return body - CHANNEL + (layout.needs_drain(steps, ctx) and 2 or 0), body
end

function layout.measure(steps, width, ctx)
	-- compact candidates: the one geometry (DESIGN.md 3.3)
	if ctx and ctx.cand then return layout.geometry_of(steps, ctx).H end
	local mixed, ctx2 = strip_mixed(steps, ctx)
	ctx = ctx2
	local h = CHANNEL
	local channel = CHANNEL + ((ctx and ctx.heating) and 2 or 0)
	if mixed then h = h + 5 + CHANNEL end -- sorter: stubs/ins/loop/gap/loop
	local margin = plan_margin(steps, ctx)
	local plans = all_row_plans(steps, width, ctx, margin)
	for si, step in ipairs(steps) do
		local geo = step_geometry(step, ctx)
		local block_h = geo.mh + (geo.two and 5 or 4) + geo.extra_rows
		for _, n in ipairs(plans[si]) do
			h = h + block_h + channel + spur_channel(geo, ctx and ctx.externals, n, #plans[si])
		end
	end
	-- spoily drains only: fellow-stub exits fit inside the generic +2
	-- padding below (every pre-fellows green case proves it), and
	-- growing the measured area for them reshuffles routing on plans
	-- whose geometry is pinned by passing cases (thruster-fuel-big's
	-- piper corner)
	local spoily = layout.needs_drain_spoily(steps, ctx)
	if spoily then h = h + 2 end
	-- G2 (DESIGN.md decision 13.4, classic): when the blocks as actually
	-- stamped would run past this height, size the area from the exact
	-- block heights instead, with the same padding. Only plans whose stamp
	-- overflowed change; every plan that fit keeps its height (and its
	-- blueprint) byte for byte — the rows extra_rows over- or under-counts
	-- there are absorbed by the padding and change nothing but routing room
	local extent, body = stamp_extent(steps, width, ctx, margin, mixed)
	if extent > h + 2 then
		return body + (spoily and 2 or 0) + 2
	end
	return h + 2
end

-- COMPACT GEOMETRY (DESIGN.md 3.3): the single, pure source of truth for a
-- compact candidate (ctx.cand). suggest_width, measure and stamp all read
-- it, so measure mirrors stamp by construction (invariant 3), and stamp
-- asserts it block by block (plan.geometry_mismatch). Classic (cand ==
-- nil) never calls this.
--
--   G = { W, H, west, east, inner,
--         top, after_mixed,       -- channel rows above the first block /
--                                 -- after the sushi loop (nil: no loop)
--         bottom, pad,            -- channel rows below the last block /
--                                 -- rows from y_end to the area's end
--         y_end,                  -- y offset after the last block's channel
--         blocks = { { si, k, kind = "single", rows = { n }, flow = "east",
--                      y, h, c_above, c_below, geo, key } },  -- stamp
--                                 -- order, y relative to the area's top
--                                 -- edge; key = "si.k" (cand.chan.over)
--         rows = { [si] = { n, ... } },                  -- per step
--         tracks = {}, margin, g1, g2, pred_area }
--
-- Channel rows (cand.chan.profile; B1, DESIGN.md 4.2, stage S4): "classic"
-- (or none) puts K.CHANNEL above every block and classic's padding below
-- the last; "auto", "one" and "two" size every boundary from the blocks on
-- either side (layout.channels), and the area ends at the last boundary.
--
-- The compact-identity candidate (every knob nil) reproduces the classic
-- sizing exactly, except for the two defects classic sizing has (ARCH
-- 4.3), which compact never inherits:
--   G1  stamp's margin ctx lacks externals/loader; here ONE ctx sizes the
--       margin, the rows and the heights
--   G2  spur-drain blocks: exact height, +2 rows when the drain is stamped
--       (UG exit + collector), +0 when it is not (seeders, chest-fed spur)
-- G.g1 / G.g2 flag the plans where that makes the classic sizing differ.
function layout.geometry(steps, ctx)
	local cand = (ctx and ctx.cand) or {}
	-- compact test modes only (cand.fault, set by scripts/compact.lua's
	-- "compact-repairerror"; never on a real candidate): a Lua error here
	if cand.fault == "geometry-error" then
		error("compact-repairerror: injected Lua error in layout.geometry", 0)
	end
	local K = layout.consts(ctx)
	local mixed, sctx = strip_mixed(steps, ctx)
	local margin = plan_margin(steps, sctx)
	-- classic inner basis (suggest_width's): the widest step's row
	local inner_classic = 12
	if mixed then
		local n = 0
		for _ in pairs(mixed) do n = n + 1 end
		inner_classic = math.max(inner_classic, (n - 1) * 7 + 6)
	end
	local geos, g2 = {}, false
	for si, step in ipairs(steps) do
		local geo = step_geometry(step, sctx, si)
		geos[si] = geo
		local w = geo.pitch * math.min(step.count, geo.row_cap)
		if w > inner_classic then inner_classic = w end
		if geo.spur_drain then g2 = true end
	end
	-- S11 (DESIGN 4.7): a fused pair plans ONE block at the consumer's
	-- position (group pattern P d C d P); the producer's rows vanish.
	-- The group pitch counts into the classic inner basis (pitch only:
	-- width-independent). The authoritative di_of - fit against the
	-- final inner, row-capped, demotions applied - is all_row_plans'
	-- 4th return (one ctx, one scan the stamp re-derives: invariant 3).
	if cand.di then
		for si = 1, #steps do
			local si_p = layout.di_ppos(steps, si)
			local g = si_p and di_pair(steps, geos, cand, sctx, si, si_p)
			if g and g.pitch > inner_classic then
				inner_classic = g.pitch
			end
		end
	end
	-- S10 (DESIGN 4.7): does any step pack its far row? (the junction
	-- needs the full four-column west margin; the raise below is applied
	-- to the FINAL west - not the margin seed - so the east side and the
	-- candidates without any packed step stay byte-for-byte)
	local packed_any = false
	if cand.lane2 then
		for _, geo in ipairs(geos) do
			if geo.lane2 then packed_any = true break end
		end
	end
	-- items any step consumes through an input row or its east-flank
	-- spur (S7b review): a producer of one of these must stay EAST -
	-- the consumer's feed belts are east anatomy, so a west head turns
	-- the delivery into a cross-map U-turn live cannot sustain
	-- (green-45 sandbox: copper-cable west -> electronic-circuit 0.976;
	-- g2: nutrients west -> bioflux burner fuel 0.84->0.53). S7c
	-- (DESIGN 4.5 Tracks) lifts the clause for exactly the products
	-- `tracked` below carries on a west-margin track column.
	local internal_demanded
	for _, step in ipairs(steps) do
		local recipe = step_recipe(step)
		for _, ing in pairs(recipe.ingredients) do
			if ing.type == "item" then
				internal_demanded = internal_demanded or {}
				internal_demanded["item/" .. ing.name] = true
			end
		end
		if step.fuel and step.fuel.per_craft > 0 then
			internal_demanded = internal_demanded or {}
			internal_demanded["item/" .. step.fuel.name] = true
		end
	end
	-- S7c (DESIGN 4.5 Tracks): the internally-consumed products that
	-- ride tracks. An item is tracked when (a) the candidate has
	-- tracks on and is not a flood plan (the flood anatomy ships the
	-- classic dedicated lanes; the merged outside feed has no head to
	-- put on a track), (b) no step consumes it through the spur slot
	-- or as burner fuel (the east-flank spur is east anatomy even with
	-- a track: g2's bioflux fuel starved at 0.53), and (c) EVERY step
	-- producing it passes flowable's other checks (a mixed east/west
	-- delivery of one item merges into one trunk anyway).
	local tracked
	if cand.flow == "west" and cand.tracks
		and layout.flood_count(steps, ctx) <= 1 then
		local spur_or_fuel = {}
		for _, step in ipairs(steps) do
			if step.fuel and step.fuel.per_craft > 0 then
				spur_or_fuel[step.fuel.name] = true
			end
		end
		for si2 = 1, #steps do
			local geo = geos[si2]
			if geo and geo.spur and geo.ings[geo.spur_i or 3] then
				spur_or_fuel[geo.ings[geo.spur_i or 3].name] = true
			end
		end
		local producers = {}
		for si2 = 1, #steps do
			local geo = geos[si2]
			if geo and geo.out_names then
				for _, nm in ipairs(geo.out_names) do
					producers[nm] = producers[nm] or {}
					producers[nm][#producers[nm] + 1] = si2
				end
			end
		end
		tracked = {}
		for k in pairs(internal_demanded or {}) do
			local base = k:match("^item/(.+)$")
			if base and not spur_or_fuel[base] and producers[k] then
				local all_ok = true
				for _, si2 in ipairs(producers[k]) do
					if not flowable(geos[si2], steps[si2])
						or (cand.demote and cand.demote[si2]
							and cand.demote[si2].flow) then
						-- a ladder-demoted producer ships east: the
						-- item is no longer a west-column ride
						all_ok = false break
					end
				end
				if all_ok then tracked[k] = true end
			end
		end
		if not next(tracked) then tracked = nil end
	end
	local inner = cand.inner or inner_classic
	local west = cand.west or margin
	local east = cand.east or margin
	-- S10 (DESIGN 4.7): a candidate with a packed far row gets the full
	-- four-column west margin (A stamps at bx-4 = x0): the enumeration
	-- pins cand.west from the margin seeds, so the raise belongs on the
	-- FINAL west, same as the west-flow floor below (s10-smoke2: A at
	-- x0-1 -> geometry.outside + route.unrouted on every L1 arm)
	if packed_any and west < 4 then west = 4 end
	-- S7b/S7c: the per-step west-flow decision (flowable with the
	-- tracked lift, minus the ladder's per-step demotions), computed
	-- once here: channels() reads it for the west channel-0 rule, the
	-- block list reads it for bflow, and the record exports the
	-- excluded steps (D-003: without the export the exclusion reasons
	-- are never verifiable to fire)
	local flow_of, west_excluded = {}, nil
	-- S11: the authoritative fused-pair map for THIS candidate at this
	-- inner width (the same di_scan all_row_plans below re-derives from
	-- identical inputs - one ctx, invariant 3; the block list mints
	-- the di entries the stamp matches, exactly like the pair blocks).
	local di_of
	if cand.di then
		di_of = layout.di_scan(steps, geos, cand, sctx, inner)
	end
	if cand.flow == "west" then
		for si2 = 1, #steps do
			local demoted = cand.demote and cand.demote[si2]
				and cand.demote[si2].flow
			local why = flow_reason(geos[si2], steps[si2],
				internal_demanded, tracked)
			-- S11: fused members ship east anatomy: the band's output
			-- row and input tails are classic east geometry (P has no
			-- output at all - nothing to flip west); the producer's
			-- index comes from the group record, not from adjacency
			local fused = di_of and (di_of[si2]
				or (function()
					for _, g in pairs(di_of) do
						if g.si_p == si2 then return g end
					end
				end)())
			if why == nil and not demoted and not fused then
				flow_of[si2] = true
			elseif demoted then
				west_excluded = west_excluded or {}
				west_excluded[#west_excluded + 1] = si2 .. ":demoted"
			else
				west_excluded = west_excluded or {}
				west_excluded[#west_excluded + 1] = si2 .. ":"
					.. (fused and "di" or why)
			end
		end
		local any_west = false
		for si2 in pairs(flow_of) do any_west = true break end
		if any_west and west < 3 then west = 3 end
	end
	-- rows: per_row = floor(inner / pitch) capped by row_cap, bin-aligned
	-- (all_row_plans with width = inner and no margin); A4 balances them
	local rows, short, pair_plans, _, extras, lanes_of, rpm_of =
		all_row_plans(steps, inner, sctx, 0, cand.balanced)
	-- V14's forecast: the items whose producer rows leave a consumer bin
	-- short, and the steps consuming them on a belt (whose row sizes made
	-- those bins: the engine keeps them greedy)
	local cover_short = {}
	for k in pairs(short or {}) do cover_short[#cover_short + 1] = k end
	table.sort(cover_short)
	local cover_consumers = layout.belt_consumers(geos, cover_short)
	local will_drain = layout.needs_drain(steps, sctx)
	local spoily = layout.needs_drain_spoily(steps, sctx)
	-- the blocks in stamp order (producers first)
	local list = {}
	for si = #steps, 1, -1 do
		local dg = di_of and di_of[si]
		local h = dg and dg.h or exact_block_h(geos[si], sctx)
		local pm = pair_plans and pair_plans[si]
		local k = 1
		while k <= #rows[si] do
			if dg then
				-- S11: one fused block per group row (kind "di"); the
				-- producer contributes no block of its own (its row
				-- list is empty) - its machines alternate inside this
				-- band at pitch dg.pitch (rows[si][k] GROUP UNITS, one
				-- P + one C each).
				list[#list + 1] = { si = si, k = k, n = rows[si][k],
					h = h, kind = "di", rows = { rows[si][k] }, di = dg }
				k = k + 1
			else
			local p = pm and pm[k]
			if p and p.b == rows[si][k + 1] then
				-- S6b (DESIGN 4.4): one mirrored pair block - the lower
				-- half mirrors below the SHARED output belt: its machines,
				-- drop row, feed inserter row and feed belt row add
				-- mh + 3 rows (r_outins..r_near = r_out+1 .. r_out+4+mh;
				-- pairable steps have one input, so no far row exists).
				-- S8a: a spur pair's lower half also carries the FAR
				-- input row (three ingredients) - one row more (r_far).
				list[#list + 1] = { si = si, k = k, n = p.a + p.b,
					h = h + geos[si].mh
						+ ((geos[si].two and spur_pairable(geos[si], steps[si]))
							and 4 or 3),
					pair = { p.a, p.b },
					kind = "pair", rows = { p.a, p.b }, rule = p.rule }
				k = k + 2
			else
				list[#list + 1] = { si = si, k = k, n = rows[si][k], h = h }
				k = k + 1
			end
			end
		end
	end
	-- B1 (S4): the channel rows above each block and below the last one.
	-- A flood plan (>=2 steps fed from outside the plan whose products
	-- merge downstream) ships the classic anatomy: the merged outside feed
	-- needs the router's splitter-fed dedicated lanes (a tidy straight
	-- lane races the pickup inserters and starves one producer; S4 G-NOREG
	-- platform thruster fuel) and the classic channel rows that give the
	-- feed zone its room.
	local floodk = layout.flood_count(steps, ctx)
	local profile = cand.chan and cand.chan.profile
	local b1 = profile ~= nil and profile ~= "classic" and floodk <= 1
	local chans, b1_bottom
	if b1 then
		chans, b1_bottom = layout.channels(steps, geos, rows, list, sctx,
			mixed, cand.chan, will_drain, ctx and ctx.externals, flow_of)
		-- a sushi loop that feeds straight in (no channel rows at all)
		-- has no boundary row for the block band: the B1 layout cannot
		-- be modelled, so this plan ships the classic rows
		if mixed and chans[1] == nil then b1 = false end
	end
	local top = K.CHANNEL
	local after_mixed = mixed and K.CHANNEL or nil
	if b1 then
		-- the sushi loop needs nothing above it: the first block's
		-- boundary is the loop's after_mixed then; a B1 plan with no
		-- channel rows (empty chans: the loop feeds straight in) has
		-- the boundary at row 0, and every consumer below (the y
		-- offset, the c_prev seed, the area prediction) reads the same
		-- zero so the model and the stamp agree
		if mixed then
			top, after_mixed = 0, chans[1] or 0
		else
			top = chans[1] or 0
		end
	end
	local y = top
	if mixed then y = y + 5 + after_mixed end
	local blocks = {}
	local c_prev = mixed and after_mixed or top
	for i, b in ipairs(list) do
		local si, k = b.si, b.k
		local geo = geos[si]
		local h = b.h
		local c_below = K.CHANNEL
		if b1 then c_below = chans[i + 1] or b1_bottom end
		if ctx.heating then c_below = c_below + 2 end
		local bflow = flow_of[si] and "west" or "east"
		blocks[#blocks + 1] = { si = si, k = k,
			-- S11: the fused group block keeps its kind and record -
			-- the stamp dispatches on kind == "di" (the band geometry
			-- is the GROUP's, not C's classic step geometry)
			kind = b.pair and "pair" or (b.di and "di" or "single"),
			rows = b.pair or { b.n }, flow = bflow, y = y, h = h,
			c_above = c_prev, c_below = c_below, geo = geo,
			rule = b.rule, di = b.di,
			key = si .. "." .. k }
		y = y + h + c_below
		c_prev = c_below
	end
	-- S7c (DESIGN 4.5 Tracks): one west-margin column per concurrent
	-- tracked flow. Each tracked item gets the interval from its first
	-- producer head row to its last consumer tail row (head -> west ->
	-- own track -> east -> tail); columns are assigned by left-edge
	-- first fit from bx-3 westward, a column reusable 2 rows after a
	-- flow's interval ends. Intervals are packed shortest-first so the
	-- longest spans land westmost (the main-bus order with fewest
	-- crossings). The router charges its off-track vertical steps
	-- outside a flow's own column (DESIGN 3.6 track), so the column
	-- here is the flow's free lane; a mispacked overlap costs the
	-- router +2 per step or fails the candidate to the ladder, never
	-- silently corrupts a build.
	local tracks, n_tracks, track_spans = nil, 0, nil
	if tracked then
		local ivals = {}
		for k in pairs(tracked) do
			local base = k:match("^item/(.+)$")
			local lo, hi
			for _, blk in ipairs(blocks) do
				local geo = geos[blk.si]
				local two = geo.two and not geo.chest_pair
				if flow_of[blk.si] then
					for _, nm in ipairs(geo.out_names or {}) do
						if nm == k then
							-- the block's output belt row: pairs share
							-- the upper r_out = y + mh + 3; singles at
							-- y + mh + (two and 5 or 4) - 1 (header and
							-- spur-drain rows sit BELOW it)
							local r = blk.kind == "pair"
								and blk.y + geo.mh + 3
								or (blk.y + geo.mh
									+ (two and 5 or 4) - 1)
							if not lo or r < lo then lo = r end
							if not hi or r > hi then hi = r end
						end
					end
				end
				-- a west-flowing step still CONSUMES tracked items on
				-- its input belts (the chained case): those rows are
				-- part of the flow's interval too (DESIGN 4.5: first
				-- head row to last tail row)
				if base then
					for idx = 1, 2 do
						local ing = geo.ings[idx]
						if ing and ing.name == base then
							local r = blk.y + (idx == 1 and two and 1 or 0)
							if not lo or r < lo then lo = r end
							if not hi or r > hi then hi = r end
							if blk.kind == "pair" then
								-- the lower half's mirrored feed belts
								-- carry ONLY their own row's item (S8i
								-- defect 2; 4e9a26b's intent, corrected
								-- condition): the near mirror row is
								-- yb + 3 + mh (ing 1 - reached from the
								-- idx-1 match), the far mirror row yb +
								-- 4 + mh exists only on a two-input
								-- (spur) pair and carries ing 2 (idx-2
								-- match). yb = blk.y + mh + (two and 4
								-- or 3). Non-spur pairs (one input, not
								-- two) keep the c9a4a00 near-row
								-- extension byte-for-byte.
								if idx == 1 then
									local r2 = blk.y + 2 * geo.mh
										+ (two and 7 or 6)
									if not lo or r2 < lo then lo = r2 end
									if not hi or r2 > hi then hi = r2 end
								elseif two then
									local r2 = blk.y + 2 * geo.mh + 8
									if not lo or r2 < lo then lo = r2 end
									if not hi or r2 > hi then hi = r2 end
								end
							end
						end
					end
					-- S8i defect 2 (under-extension): a spur pair's
					-- lower pass mirrors the SPUR belt too - the
					-- north-facing belt at the machine's bottom row,
						-- yb + mh + 1 = blk.y + 2*mh + (two and 5 or
						-- 4), carrying ing 3. Neither idx-1 nor idx-2
						-- ever matched it, so a tracked spur item got
						-- no column reserved for its lower feed rows.
						if blk.kind == "pair" and geo.spur then
							local ing3 = geo.ings[3]
							if ing3 and ing3.name == base then
								local r2 = blk.y + 2 * geo.mh
									+ (two and 5 or 4)
							if not lo or r2 < lo then lo = r2 end
							if not hi or r2 > hi then hi = r2 end
						end
					end
				end
			end
			if lo then
				ivals[#ivals + 1] = { item = k, lo = lo, hi = hi or lo }
			end
		end
		if ivals[1] then
			-- left-edge first fit (DESIGN 4.5): earliest-start order is
			-- optimal for interval graphs; shortest-first could spend a
			-- column the spec packing saves
			table.sort(ivals, function(a, b)
				if a.lo ~= b.lo then return a.lo < b.lo end
				if a.hi ~= b.hi then return a.hi < b.hi end
				return a.item < b.item
			end)
			tracks = {}
			local cols = {}
			for _, iv in ipairs(ivals) do
				local placed
				for ci = 1, #cols do
					local fits = true
					for _, s in ipairs(cols[ci]) do
						if not (iv.lo >= s.hi + 3 or iv.hi <= s.lo - 3) then
							fits = false break
						end
					end
					if fits then
						cols[ci][#cols[ci] + 1] = iv
						placed = ci break
					end
				end
				if not placed then
					cols[#cols + 1] = { iv }
					placed = #cols
				end
				tracks[iv.item] = placed
				track_spans = track_spans or {}
				track_spans[iv.item] = { lo = iv.lo, hi = iv.hi }
			end
			n_tracks = #cols
			if west < 3 + n_tracks then west = 3 + n_tracks end
		end
	end
	-- S8b (DESIGN 4.6 B3): the margin manifold reserves its tap band at
	-- the WEST margin edge (fluid 1 at bx-1, fluid 2 at bx-2, ...). A
	-- west-flow plan's track zone (tail/head/transition + one column
	-- per track) must sit WEST of the band, so the band is added on top
	-- of it; otherwise the band IS the reserve and the classic
	-- west_tail floor already carries it.
	local manifold_fluids = 0
	if cand.fluid_manifold then
		for _, geo in ipairs(geos) do
			if geo.header_manifold
				or (geo.fluid_out and geo.fluid_out.manifold) then
				if #geo.fluid_names > manifold_fluids then
					manifold_fluids = #geo.fluid_names
				end
			end
		end
		if manifold_fluids > 0 then
			local need = manifold_fluids
				+ ((tracks and n_tracks) and 3 + n_tracks or 0)
			if west < need then west = need end
		end
	end
	local y_end = y
	-- classic: two rows of routing slack (plus two for the spoilage exit's
	-- end); B1's bottom boundary already holds everything stamped or routed
	-- below the last block (target stub, drain exit end, fluid escape)
	local H = b1 and y_end or (y_end + (spoily and 2 or 0) + 2)
	local W = west + inner + east
	local last = blocks[#blocks]
	-- seed ranking only (S2): rows from the first stamped row (the sushi
	-- loop or the first block, both at `top`) to the last block's bottom
	local used_rows = last and (last.y + last.h - top) or H
	-- compact test mode "compact-faultgeom" only (cand.fault): G records its
	-- first block one row taller than stamp lays it out, so stamp's block
	-- assert must count a geometry mismatch (verify V2)
	if cand.fault == "geometry-offset" and blocks[1] then
		blocks[1].h = blocks[1].h + 1
	end
	return { W = W, H = H, west = west, east = east, inner = inner,
		top = top, after_mixed = after_mixed,
		manifold_fluids = manifold_fluids,
		bottom = last and last.c_below or 0, pad = H - y_end, y_end = y_end,
		blocks = blocks, rows = rows, tracks = tracks, margin = margin,
		west_excluded = west_excluded, track_spans = track_spans,
		spoily = spoily, mixed = mixed ~= nil,
		g1 = plan_margin(steps, { belt_ips = sctx and sctx.belt_ips }) ~= margin,
		g2 = g2, pred_area = W * used_rows,
		cover_short = cover_short, cover_consumers = cover_consumers,
		-- what stamp reads besides the block list: the per-step geometry
		-- (the very tables the heights came from) and the drain flag
		geos = geos, will_drain = will_drain, flood = floodk > 1,
		-- S11: the fused-pair map the block list was minted from (the
		-- stamp matches kind == "di" blocks against it; nil unless a
		-- candidate carried cand.di with a fusable pair)
		di = di_of,
		-- 0.2.2 round 4: machines a step gained so its bins fit two
		-- lanes, and every row's lane group (all_row_plans)
		extra = extras, lanes = lanes_of,
		-- per-bin sizing: each row's crafts/s per machine
		rpm = rpm_of }
end

-- B1 LEAN CHANNELS (DESIGN.md 4.2, stage S4): the rows each boundary needs,
-- from the blocks on either side. `list` = the blocks in stamp order
-- ({ si, k, n, h }); returns chans (chans[i] = rows above block i; for
-- i = 1 the top channel, or after_mixed below a sushi loop) and the rows
-- below the last block. Per block, what the routes and pipes need:
--   top        1 if the first block has a routed sink (or a seeder's junk
--              stubs, which climb out through their gap columns), 2 with
--              routed spur sinks, else 0; with a sushi loop 1 (after_mixed;
--              the loop needs nothing above it)
--   escape     2 below a fluid_out block whose internal fluid ingredient
--              escapes under its export header (pipes at r_out+1..+2)
--   spur       2 above a block with routed spur sinks (the comb runs in
--              the channel, undergrounds dive through the input rows)
--   stub       below the last sub-row of a multi-row TARGET step: the
--              router's south stub off the canonical head (2 rows under
--              the output belt, +1 for the voider loader with EE, less the
--              block's own rows under the belt: header, spur drain)
--   sub-rows   0 between two sub-rows of one step when the lower one has
--              no routed far, spur or priming sink, no internal flank fluid
--              and neither has seeder junk stubs (near tails are fed
--              head-on from bx - 1, in the west margin, so nothing needs a
--              row between the blocks)
--   otherwise  1
--   bottom     max of the stub (step 1 is the last block), 2 (the spoilage
--              exit's end, two rows below the last block), 2 (a fluid_out
--              escape below the last block), 0
-- Profiles: "auto" is the table; "one" never uses the zero rows; "two"
-- puts 2 rows at every interior boundary (and after a sushi loop) and 2
-- on top where the table gives 1. chan.over (the repair ladder's):
-- { ["si.k"] = rows above that block, bottom = rows below the last } --
-- an override only ever raises a boundary.
local function b1_facts(steps, si, geo, ctx, primed, targets, nrows,
	ext, mixed)
	local step = steps[si]
	local function routed(i)
		local ing = geo.ings[i]
		return ing ~= nil and ext["item/" .. ing.name] == nil
	end
	local f = {
		near = #geo.ings >= 1 and routed(1),
		far = geo.two and not geo.chest_pair and routed(2),
		spur = geo.spur and routed(geo.spur_i or 3),
		prime = (geo.catalyst and not geo.catalyst.partial
			and primed["item/" .. geo.catalyst.name]) and true or false,
	}
	-- fed from an UNLIMITED supply (sandbox asteroid fields, real-game
	-- top-ups, sushi-looped asteroid chunks): the step runs at belt
	-- limit, not at its planned rate, so every product lane it puts on
	-- a belt floods (S4 G-NOREG: two externally-fed crushers sharing one
	-- channel row starve the later merge and one craft per window is
	-- lost). Loop-keyed items arrive in `mixed` after strip_mixed
	-- emptied ctx.externals; plain externals stay in `ext`
	if step.kind ~= "spoil" then
		for _, ing in ipairs(geo.ings) do
			local k = "item/" .. ing.name
			if ext[k] or (mixed and mixed[ing.name]) then
				f.flood = true
				break
			end
		end
		if f.flood then
			-- every item the step puts on a belt: the flood lanes carry
			-- all products, not just the tracked one (advanced-oxide
			-- crushing yields ice AND calcite)
			local recipe = step_recipe(step)
			f.prods = {}
			for _, p in pairs(recipe and recipe.products or {}) do
				if p.type == "item" then
					f.prods[#f.prods + 1] = p.name
				end
			end
		end
	end
	-- internal fluids piped into the flank gap column (inside the machine
	-- rows: pipes reach them under the input rows or the output belt)
	if geo.flank then
		for _, fname in ipairs(geo.fluid_names) do
			if not ext["fluid/" .. fname] then f.flank = true end
		end
	end
	if geo.fluid_out then
		local fo = geo.fluid_out
		for fi, fname in ipairs(geo.fluid_names) do
			local served = (fo.fin and fo.fin.offsets[fi])
				or (fo.fin_boxes and fo.fin_boxes[fi])
			if served and not ext["fluid/" .. fname] then f.escape = true end
		end
	end
	-- a seeder's byproduct junk leaves each machine on a drain stub in its
	-- gap column, walled in by the input rows and the output belt: the
	-- route climbs or dives through them to a channel row
	if geo.seeder and step.kind ~= "spoil" then
		local recipe = step_recipe(step)
		local out = recipe and step_out_product(step, recipe, ctx)
		for _, p in pairs(recipe and recipe.products or {}) do
			if p.type == "item" and out and p.name ~= out.name then f.junk = true end
		end
	end
	-- a multi-row target: the router extends its canonical head into a
	-- south stub (router.lua "converge TARGET outputs")
	local target
	if targets then
		target = step.item ~= nil and targets[step.item] == true
	else
		target = si == 1
	end
	if target and nrows >= 2 and not geo.fluid_out then
		local under = geo.header and 2 or 0
		if geo.spur_drain and not geo.seeder
			and not (geo.ings[geo.spur_i or 3]
			and ext["item/" .. geo.ings[geo.spur_i or 3].name]) then
			under = 2
		end
		f.stub = math.max(0, 2 - under) + ((ctx and ctx.loader) and 1 or 0)
	end
	return f
end

function layout.channels(steps, geos, rows, list, ctx, mixed, chan, will_drain, ext_src, flow_of)
	local profile = chan.profile
	-- the flood flag needs the ORIGINAL externals: strip_mixed empties
	-- ctx.externals for sushi-looped items (layout.geometry passes sctx)
	local ext = ext_src or ((ctx and ctx.externals) or {})
	local over = chan.over or {}
	local primed = {}
	for _, s in ipairs(steps) do
		if s.seeder and s.item then primed[s.item] = true end
	end
	local targets
	if ctx and ctx.targets then
		targets = {}
		for _, t in ipairs(ctx.targets) do targets[t] = true end
	end
	local facts = {}
	local function F(si)
		if not facts[si] then
			facts[si] = b1_facts(steps, si, geos[si], ctx, primed, targets,
				#(rows[si] or {}), ext, mixed)
		end
		return facts[si]
	end
	-- the last sub-row of each step carries its stub
	local function stub_below(i)
		local b = list[i]
		local nxt = list[i + 1]
		if nxt and nxt.si == b.si then return 0 end
		return F(b.si).stub or 0
	end
	local chans = {}
	-- the channel rows carry one lane per flood producer of any single
	-- product: under an unlimited supply (asteroid fields, real top-ups,
	-- sushi-looped chunks) those steps run at belt limit and flood the
	-- lane, and a merge into a saturated lane starves the other producer
	-- (S4 G-NOREG: platform thruster fuel - the oxide crushers' ice lane
	-- blocked the advanced-oxide crusher's output at 7/8 crafts per
	-- window)
	local kfed = 1
	local pcnt = {}
	local flood_inputs = {}
	for si2 = 1, #steps do
		local f2 = F(si2)
		if f2.flood then
			for _, ing in ipairs(geos[si2].ings) do
				flood_inputs[ing.name] = true
			end
		end
		if f2.flood and f2.prods then
			local seen = {}
			for _, a in ipairs(f2.prods) do
				if not seen[a] then
					seen[a] = true
					pcnt[a] = (pcnt[a] or 0) + 1
					if pcnt[a] > kfed then kfed = pcnt[a] end
				end
			end
		end
	end
	if kfed > 1 then
		for si2 = 1, #steps do
			local f2 = F(si2)
			for _, ing in ipairs(geos[si2].ings) do
				if flood_inputs[ing.name] then
					f2.sfeed = true
					f2.split_feed = true
				end
			end
		end
	end
	for i, b in ipairs(list) do
		local f = F(b.si)
		local v
		if i == 1 then
			if mixed then
				v = (profile == "two") and 2 or 1
			else
				v = (f.near or f.far or f.prime or f.flank or f.junk) and 1 or 0
				if profile == "two" and v > 0 then v = 2 end
			end
		else
			local prev = list[i - 1]
			local pf = F(prev.si)
			v = 1
			if profile == "auto" and prev.si == b.si
				and not (f.far or f.spur or f.prime or f.flank
					or f.junk or pf.junk) then
				v = 0
			end
			if profile == "two" then v = 2 end
			if pf.escape then v = math.max(v, 2) end
			v = math.max(v, stub_below(i - 1))
			-- S7c west channel-0 rule (DESIGN 4.5, with tracks): a
			-- boundary between two WEST blocks carries no channel
			-- traffic at all - the west trunks run in the margin's
			-- track columns, the tails are fed head-on from bx - 1,
			-- and nothing else (far/spur/prime feeds, flank or junk
			-- stubs, an escape, a target stub) needs the row. C = 0
			-- is the green-45 expectation (DESIGN 8: "west flow with
			-- C=0"); the repair ladder can still raise it (over).
			if profile == "auto" and flow_of
				and flow_of[prev.si] and flow_of[b.si]
				and not (f.far or f.spur or f.prime or f.flank
					or f.junk or pf.junk or pf.escape)
				and stub_below(i - 1) == 0 then
				v = 0
			end
		end
		if f.spur and v < 2 then v = 2 end
		-- S8a (DESIGN 4.6): a mirrored pair whose step rides a spur feeds
		-- its LOWER spur sink (dir = north) from the channel BELOW the
		-- block by the mirrored comb at the same x - that boundary needs
		-- the same 2 rows as the one above (C = 2 on both sides). The
		-- spur must be router-fed (F.spur: not an external chest spur).
		local prevb = list[i - 1]
		if prevb and prevb.pair and F(prevb.si).spur and v < 2 then
			v = 2
		end
		local o = over[b.si .. "." .. b.k]
		if o and o > v then v = o end
		chans[i] = v
	end
	layout.last_flood_inputs = flood_inputs
	local bottom = 0
	local n = #list
	if n > 0 then
		bottom = stub_below(n)
		if will_drain and bottom < 2 then bottom = 2 end
		if F(list[n].si).escape and bottom < 2 then bottom = 2 end
		-- S8a (DESIGN 4.6): mirror of the f.spur rule for the LAST block -
		-- a spur pair's lower half is fed from the channel below, so the
		-- bottom boundary carries the comb's feed rows too.
		if list[n].pair and F(list[n].si).spur and bottom < 2 then
			bottom = 2
		end
		-- 0.2.2: a lane2-packed block's B sink and near feeder climb
		-- from the channel BELOW it (the junction walls the margin's
		-- feed rows off from above); the last block needs that row too
		local gl = geos[list[n].si]
		if gl and gl.lane2 and list[n].kind ~= "di" and bottom < 1 then
			bottom = 1
		end
		local o = over.bottom
		if o and o > bottom then bottom = o end
	end
	return chans, bottom
end

-- The steps (indices, ascending) that take one of `items` (item keys) on
-- a belt, from layout.geometry's per-step geometry G.geos
function layout.belt_consumers(geos, items)
	local want, out = {}, {}
	for _, k in ipairs(items or {}) do want[k] = true end
	if not next(want) then return out end
	for si, geo in ipairs(geos) do
		local belted = (geo.spur and geo.lane2) and 4 or (geo.spur or geo.lane2) and 3
			or (geo.two and 2 or math.min(#geo.ings, 1))
		for i = 1, belted do
			if want["item/" .. geo.ings[i].name] then
				out[#out + 1] = si
				break
			end
		end
	end
	return out
end

-- Facts the compact engine builds its seeds from (DESIGN.md 3.4 P1, 4.1
-- A2/A3), pure geometry from the compact ctx (ctx.cand: a probe candidate
-- carrying the stage's features, which set the pitches and row caps):
--   widths    candidate inner widths, ascending: every step's pitch x
--             ceil(count / r) (r = 1..count) within [the widest single
--             pitch (and the sushi loop's width), the compact classic
--             inner], plus that classic inner itself
--   inner_max the compact classic inner (layout.geometry's default)
--   margin    the classic margin (plan_margin, full ctx); extra = extra
--             trunks at the candidate's bin cap; machines; drains (any
--             drain hardware), spoily (spoilage-class drains), seeders
--             (the classic fuel-seeder margin bump), west_tail (something
--             sits at or is fed from bx - 1: an input row, a header
--             supply, a fluid-product inlet, a priming tail)
function layout.compact_facts(steps, ctx)
	local mixed, sctx = strip_mixed(steps, ctx)
	local cand = (ctx and ctx.cand) or {}
	local f = { margin = plan_margin(steps, sctx), machines = 0, seeders = 0,
		west_tail = false }
	local lo, hi = 1, 12
	if mixed then
		local n = 0
		for _ in pairs(mixed) do n = n + 1 end
		lo = (n - 1) * 7 + 6
		hi = math.max(hi, lo)
	end
	local set = {}
	local ext = sctx.externals or {}
	for si, step in ipairs(steps) do
		local geo = step_geometry(step, sctx, si)
		local c = math.max(1, step.count or 1)
		f.machines = f.machines + (step.count or 0)
		if geo.pitch > lo then lo = geo.pitch end
		local per = math.min(c, geo.row_cap)
		if geo.pitch * per > hi then hi = geo.pitch * per end
		for r = 1, c do
			local n = math.ceil(c / r)
			if n <= per then set[geo.pitch * n] = true end
		end
		local function belt_row(i)
			local ing = geo.ings[i]
			return ing and (not ext["item/" .. ing.name] or sctx.loader)
		end
		if belt_row(1) or (geo.two and not geo.chest_pair and belt_row(2))
			or geo.header or geo.fluid_out
			or (geo.catalyst and not geo.catalyst.partial) then
			f.west_tail = true
		end
		if step.seeder and not step.prime then
			f.seeders = f.seeders + 1 + math.max(0, (step.count or 1) - 1)
		end
	end
	local widths = {}
	for w in pairs(set) do
		if w >= lo and w <= hi then widths[#widths + 1] = w end
	end
	if not set[hi] then widths[#widths + 1] = hi end
	table.sort(widths)
	f.widths, f.inner_min, f.inner_max = widths, lo, hi
	-- extra trunks at the candidate's trunk-bin cap (bins open past
	-- cap * 1.02, layout.bin_cap)
	local cap = layout.bin_cap(sctx.belt_ips, cand.u and cand or nil) or 0
	f.extra = 0
	for _, v in pairs(item_flows(steps)) do
		local t = (cap > 0) and (math.ceil(v / (cap * 1.02)) - 1) or 0
		if t > f.extra then f.extra = t end
	end
	f.drains = layout.needs_drain(steps, sctx)
	f.spoily = layout.needs_drain_spoily(steps, sctx)
	return f
end

-- serialisable digest of G (no step_geometry tables) for build summaries
function layout.geometry_digest(G)
	if not G then return nil end
	local blocks = {}
	for i, b in ipairs(G.blocks) do
		blocks[i] = { si = b.si, k = b.k, kind = b.kind, rows = b.rows,
			flow = b.flow, y = b.y, h = b.h, c_above = b.c_above,
			c_below = b.c_below, rule = b.rule }
	end
	return { W = G.W, H = G.H, west = G.west, east = G.east, inner = G.inner,
		cover_short = G.cover_short,
		top = G.top, after_mixed = G.after_mixed, bottom = G.bottom,
		pad = G.pad, y_end = G.y_end, margin = G.margin, g1 = G.g1, g2 = G.g2,
		pred_area = G.pred_area, blocks = blocks,
		tracks = G.tracks, west_excluded = G.west_excluded }
end

-- POLE STATS of a pole prototype name: supply (tiles either side, floored
-- like prune_poles) and wire reach. 2.0 METHODS (quality-parameterized).
local function pole_stats(name)
	local proto = prototypes.entity[name]
	local ok_s, supply = pcall(function() return proto.get_supply_area_distance() end)
	local ok_w, reach = pcall(function() return proto.get_max_wire_distance() end)
	return math.floor(ok_s and supply or 3), (ok_w and reach or 9)
end

-- the electric consumers of an entity list (verify's rule, one prototype
-- read per name), as tile boxes sorted by position
local function consumer_boxes(ents)
	local is_cons, out = {}, {}
	for _, e in ipairs(ents) do
		if e.valid and e.type ~= "electric-pole"
			and e.type ~= "electric-energy-interface" then
			local c = is_cons[e.name]
			if c == nil then
				local ok, src = pcall(function()
					return e.prototype.electric_energy_source_prototype end)
				c = (ok and src ~= nil) and true or false
				is_cons[e.name] = c
			end
			if c then
				local bb = e.bounding_box
				out[#out + 1] = { name = e.name,
					x0 = math.floor(bb.left_top.x + 0.01),
					y0 = math.floor(bb.left_top.y + 0.01),
					x1 = math.ceil(bb.right_bottom.x - 0.01) - 1,
					y1 = math.ceil(bb.right_bottom.y - 0.01) - 1 }
			end
		end
	end
	table.sort(out, function(a, b)
		if a.y0 ~= b.y0 then return a.y0 < b.y0 end
		if a.x0 ~= b.x0 then return a.x0 < b.x0 end
		return a.name < b.name
	end)
	return out
end

-- EXACT POLES (DESIGN.md 4.2 A10, stage S4; compact candidates with
-- cand.poles == "exact" on pole plans). Router and piper place no powered
-- entity, so the grid is planned at stamp time, after the last block: the
-- block poles stamp placed (feed, output and tap poles, exactly as
-- classic places them), plus
--   fill-ins  one pole for every electric consumer no supply area reaches
--   relays    while the grid has more than one wire component, the two
--             closest are joined (one relay where a free cell reaches both,
--             else a relay stepping from the first toward the second)
-- New poles take free cells the router can spare, best first: inserter-row
-- cells inside the blocks, channel cells beside the blocks, then any other
-- cell; never a cell E.free refuses (routing approaches, heads' fronts,
-- spur and gap columns, pipe ends, the drain columns).
-- E = { surface, area, pole, free(x, y), cat(x, y) -> 0|1|2,
--       put(x, y) -> true when placed }
-- Returns { block, fills, relays, failed = reason or nil }.
local function exact_poles(E)
	local surface, area = E.surface, E.area
	local S, R = pole_stats(E.pole)
	local R2 = R * R
	local B = math.max(1, math.ceil(R))
	local list, poles = {}, {}
	for _, e in pairs(surface.find_entities_filtered{ area = area }) do
		list[#list + 1] = e
		if e.type == "electric-pole" then
			poles[#poles + 1] = { x = math.floor(e.position.x),
				y = math.floor(e.position.y) }
		end
	end
	table.sort(poles, function(a, b)
		if a.y ~= b.y then return a.y < b.y end
		return a.x < b.x
	end)
	local cons = consumer_boxes(list)
	local out = { block = #poles, fills = 0, relays = 0 }
	-- poles by bucket (B x B tiles); union-find over wire reach
	local bucket, parent = {}, {}
	local function bkey(bx, by) return bx .. ":" .. by end
	local function find(i)
		while parent[i] ~= i do
			parent[i] = parent[parent[i]]
			i = parent[i]
		end
		return i
	end
	local function union(i, j)
		i, j = find(i), find(j)
		if i == j then return end
		if i < j then parent[j] = i else parent[i] = j end
	end
	-- every pole index in the buckets within `r` tiles of (x, y)
	local function near_poles(x, y, r)
		local res = {}
		local rb = math.ceil(r / B)
		local cx, cy = math.floor(x / B), math.floor(y / B)
		for by = cy - rb, cy + rb do
			for bx = cx - rb, cx + rb do
				for _, j in ipairs(bucket[bkey(bx, by)] or {}) do res[#res + 1] = j end
			end
		end
		return res
	end
	local function within(p, x, y)
		local dx, dy = p.x - x, p.y - y
		return dx * dx + dy * dy <= R2
	end
	local function index(i)
		local p = poles[i]
		parent[i] = i
		for _, j in ipairs(near_poles(p.x, p.y, R)) do
			if within(poles[j], p.x, p.y) then union(i, j) end
		end
		local k = bkey(math.floor(p.x / B), math.floor(p.y / B))
		bucket[k] = bucket[k] or {}
		table.insert(bucket[k], i)
	end
	for i = 1, #poles do index(i) end
	local function add(x, y)
		if not E.put(x, y) then return nil end
		poles[#poles + 1] = { x = x, y = y }
		index(#poles)
		return #poles
	end
	local function covers(p, c)
		return p.x >= c.x0 - S and p.x <= c.x1 + S
			and p.y >= c.y0 - S and p.y <= c.y1 + S
	end
	local function covered(c)
		local mx, my = (c.x0 + c.x1) / 2, (c.y0 + c.y1) / 2
		local r = S + math.max(c.x1 - c.x0, c.y1 - c.y0) + 1
		for _, j in ipairs(near_poles(mx, my, r)) do
			if covers(poles[j], c) then return true end
		end
		return false
	end
	local function joins(x, y)
		for _, j in ipairs(near_poles(x, y, R)) do
			if within(poles[j], x, y) then return true end
		end
		return false
	end
	-- 1. fill-ins: every consumer inside some supply area
	for _, c in ipairs(cons) do
		if not covered(c) then
			local best, bs
			for y = c.y0 - S, c.y1 + S do
				for x = c.x0 - S, c.x1 + S do
					if E.free(x, y) then
						local dx = math.max(c.x0 - x, 0, x - c.x1)
						local dy = math.max(c.y0 - y, 0, y - c.y1)
						local s = (joins(x, y) and 0 or 1000) + E.cat(x, y) * 100
							+ dx + dy
						if not bs or s < bs then best, bs = { x, y }, s end
					end
				end
			end
			if not (best and add(best[1], best[2])) then
				out.failed = "uncovered " .. c.name .. " at " .. c.x0 .. "," .. c.y0
				return out
			end
			out.fills = out.fills + 1
		end
	end
	-- 2. relays: one wire component. Every round joins two components or
	-- places a relay strictly closer to the next one, so a few rounds per
	-- component bound the loop (big plans start with dozens of them)
	local comps = {}
	for i = 1, #poles do comps[find(i)] = true end
	local n_comps = 0
	for _ in pairs(comps) do n_comps = n_comps + 1 end
	for _ = 1, 16 + 8 * n_comps do
		local root, split = nil, false
		for i = 1, #poles do
			local r = find(i)
			if not root then root = r elseif r ~= root then split = true break end
		end
		if not split then return out end
		-- the closest pair of poles in different components: the search
		-- ring widens until one is found (the whole grid at worst)
		local pa, pb, d2
		local ring = 2 * R
		while not pa do
			for i = 1, #poles do
				local p = poles[i]
				local ri = find(i)
				for _, j in ipairs(near_poles(p.x, p.y, ring)) do
					if j > i and find(j) ~= ri then
						local q = poles[j]
						local dx, dy = p.x - q.x, p.y - q.y
						local dd = dx * dx + dy * dy
						if not d2 or dd < d2 or (dd == d2 and (i < pa
							or (i == pa and j < pb))) then
							pa, pb, d2 = i, j, dd
						end
					end
				end
			end
			ring = ring * 2
		end
		local a, b = poles[pa], poles[pb]
		-- one relay reaching both, else a step from a toward b
		local best, bs, step, ss
		local r = math.floor(R)
		for y = math.min(a.y, b.y) - r, math.max(a.y, b.y) + r do
			for x = math.min(a.x, b.x) - r, math.max(a.x, b.x) + r do
				if within(a, x, y) and E.free(x, y) then
					local cat = E.cat(x, y)
					local da = (a.x - x) * (a.x - x) + (a.y - y) * (a.y - y)
					local db = (b.x - x) * (b.x - x) + (b.y - y) * (b.y - y)
					if db <= R2 then
						local s = cat * 1000 + math.max(da, db)
						if not bs or s < bs then best, bs = { x, y }, s end
					elseif db < d2 then
						local s = db * 10 + cat
						if not ss or s < ss then step, ss = { x, y }, s end
					end
				end
			end
		end
		local cell = best or step
		if not (cell and add(cell[1], cell[2])) then
			out.failed = "relay " .. a.x .. "," .. a.y .. " -> " .. b.x .. "," .. b.y
			return out
		end
		out.relays = out.relays + 1
	end
	out.failed = "relays: too many components"
	return out
end
layout.exact_poles = exact_poles

-- params: { surface, force, area, steps, belt_set, pole,
--           global_power,        -- solve surface has a global electric
--                                -- network (space platform): plant no poles
--           externals = { [item_key] = rate } }  -- items with no producer
-- returns plan: {
--   placed, failed, overflow, skipped_fluids, skipped_ingredients, chest_fed,
--   blocked = { {x,y} ... },                    -- every planned tile
--   flows = { [item_key] = { sources = { {cells={{x,y,port}...}, head={x,y}} } } },
--   sinks = { { item = key, cells = {{x,y}...}, serve_x, satisfied } ... },
-- }
-- Compact candidates (DESIGN.md 3.1-3.3): params.cand (nil = classic, the
-- original statements), params.ctx = the ctx measure/suggest_width used,
-- params.geometry = layout.geometry(steps, ctx) (recomputed when absent).
-- They stamp from G: bx, row sizes, block positions and channel heights;
-- every block is checked against G (plan.geometry_mismatch counts the
-- misses), sinks carry slot/blk tags and plan.slots records every priced
-- inserter (verify V13).
function layout.stamp(params)
	local surface, force, area = params.surface, params.force, params.area
	local cand = params.cand
	local compact = cand ~= nil
	local channel = CHANNEL + ((params.ctx and params.ctx.heating) and 2 or 0)
	local G
	if compact then
		G = params.geometry or layout.geometry(params.steps, params.ctx or {
			belt_ips = params.belt_set.items_per_sec,
			externals = params.externals or {}, loader = params.loader ~= nil,
			pipe = params.pipe ~= nil, global_power = params.global_power,
			cand = cand })
	end
	local belt = params.belt_set.belt
	local pole = params.pole
	-- a surface with a GLOBAL electric network (a real space platform: the
	-- hub powers everything through the foundation) needs no poles at all.
	-- The flag comes from the SOLVE surface — the scratch lab this stamps
	-- on never has a global network itself.
	if params.global_power then pole = nil end
	local inserter = params.inserter or INSERTER
	local externals = params.externals or {}
	-- the PRE-strip externals: strip_mixed_ctx copies its ctx, so this
	-- table keeps the sushi-looped items; the extfed marking below reads
	-- it (a flood plan's loop-keyed inputs are exactly what the router
	-- must split per source; the stripped map would hide them)
	local raw_ext = externals
	-- mixed-loop items are ROUTED flows, not externals, from here on;
	-- their supply is the sorter loop stamped above the first block
	local mixed
	do
		local m, c2 = layout.strip_mixed_ctx(params.steps, {
			belt_ips = params.belt_set.items_per_sec,
			externals = externals, loader = params.loader ~= nil,
			pipe = params.pipe ~= nil, global_power = params.global_power,
		})
		mixed = m
		externals = c2.externals
	end
	local real = params.build == "real"
	-- S12: the bulk class's facts ride the compact ctx (pipeline
	-- compact_ctx/static); nil = the class cannot be built here
	local bulk_ctx = compact and params.ctx and params.ctx.bulk
	-- (S12 review): bulk_for below MOVED to after plan/cur_si/slot() —
	-- its closure reads all three, so declaring it up here bound them
	-- as GLOBALS (plan nil indexed, cur_si nil demote). The gate
	-- counters below bulk_for ride plan → summary.plan → the harness
	-- record (rec.bulk): where a bulk candidate's qualification died.
	local east = defines.direction.east
	local west_dir = defines.direction.west
	local chest = prototypes.entity["infinity-chest"] and "infinity-chest" or "steel-chest"
	local loader_name = params.loader

	local x0 = math.floor(area.left_top.x)
	local y0 = math.floor(area.left_top.y)
	local x1 = math.ceil(area.right_bottom.x)
	local y1 = math.ceil(area.right_bottom.y)
	local width = x1 - x0
	local margin, bx
	if compact then
		-- G's west margin, sized with the one full ctx (no G1)
		margin = G.west
		bx = x0 + G.west
	else
		margin = plan_margin(params.steps,
			{ belt_ips = params.belt_set.items_per_sec })
		-- G1 (DESIGN.md decision 13.4, classic): that margin ctx lacks the
		-- externals and the loader flag measure and suggest_width sized the
		-- area with, so a chest-fed spoilable external adds a +4 drain bump
		-- the area never got. When the rows stamped at that margin would
		-- run past the area, take the margin of the full ctx (the one the
		-- area was measured with); plans that fit keep theirs unchanged
		local mctx = { belt_ips = params.belt_set.items_per_sec,
			externals = externals, loader = loader_name ~= nil,
			pipe = params.pipe ~= nil, classic_extra = params.classic_extra, heating = params.ctx and params.ctx.heating,
			targets = params.ctx and params.ctx.targets, edges = params.ctx and params.ctx.edges }
		local full = plan_margin(params.steps, mctx)
		if full ~= margin and stamp_extent(params.steps, width, mctx,
			margin, mixed) > y1 - y0 then
			margin = full
		end
		bx = x0 + margin
	end
	-- the east routing margin (classic: the same `margin` on both sides)
	local east_margin = compact and G.east or margin

	local plan = {
		rate_machines = {},
		placed = 0, failed = 0,
		skipped_fluids = 0, skipped_ingredients = 0, chest_fed = 0, loaders = 0,
		pipes = 0, taps = 0,
		blocked = {}, flows = {}, sinks = {},
		-- inter-block plumbing jobs for the piper: internally-produced
		-- fluids leave their export header (sources) and must reach every
		-- consumer's supply pipe (sinks) — plain pipes until then
		pipe_sources = {}, pipe_sinks = {}, supply_ports = {},
	}
	if compact then
		plan.geometry_mismatch = 0
		plan.manual_supply = 0
		plan.slots = {}
		-- the trunk-bin cap G's rows were planned with (invariant 5)
		plan.bin_cap = layout.bin_cap((params.ctx and params.ctx.belt_ips)
			or params.belt_set.items_per_sec, cand)
		-- S7c (DESIGN 4.5 Tracks): the world columns of the flow's own
		-- track assignments (index 1 = bx - 4, westward: bx-1 tail,
		-- bx-2 head, bx-3 transition stay clear). The router exempts a
		-- flow's vertical steps inside its own column from the
		-- west-margin track charge. The charge boundary itself comes
		-- from the geometry (G.west), not cand.west (which margins()
		-- can pin below the raised floor).
		plan.west_x = x0 + G.west
		if G.tracks then
			plan.track_cols = {}
			plan.trackx = {}
			for k, i in pairs(G.tracks) do
				plan.track_cols[k] = x0 + G.west - 3 - i
				local sp = G.track_spans and G.track_spans[k]
				if sp then
					-- the rows the flow actually rides (block-local
					-- rows rebased to world); poles may stand on the
					-- column OUTSIDE the span
					plan.trackx[plan.track_cols[k]] =
						{ lo = y0 + sp.lo, hi = y0 + sp.hi }
				end
			end
		end
	end

	local function put(name, x, y, direction, recipe)
		local entity = place(surface, force, name, x, y, direction, recipe, real)
		if entity then
			plan.placed = plan.placed + 1
		else
			plan.failed = plan.failed + 1
		end
		return entity
	end
	local blocked_set = {}
	local function block(x, y)
		plan.blocked[#plan.blocked + 1] = { x = x, y = y }
		blocked_set[x .. ":" .. y] = true
	end
	-- columns pole rows must leave clear: spur deliveries descend the gap
	-- columns and need room beside them for their branch splitters
	local pole_avoid = {}
	-- compact exact poles (cand.poles == "exact", DESIGN.md 4.2 A10): no
	-- channel pole rows and no far-left column; exact_poles plans the grid
	-- after the last block. exact_rects: cells inside the blocks that
	-- routes and pipes need (seeder junk escapes, flank pipe columns), kept
	-- free of new poles; exact_blocks: each block's rows and span
	local exact = compact and pole ~= nil and cand.poles == "exact"
	local exact_rects, exact_blocks = {}, {}

	-- Auto-provisioned input: one filtered supply chest PER MACHINE, sitting
	-- where that ingredient's belt cell would be, so the machine's own feed
	-- inserter pulls from it directly. No belt, no shared-inserter bottleneck
	-- — throughput scales with machine count by construction.
	local function supply_chest(item_name, x, y, direction, rate)
		-- External spur: cross the existing input rows with one short underground pair.
		direction = direction or defines.direction.south
		local dy = direction == defines.direction.south and 1 or -1
		local function free(px, py, name)
			return not blocked_set[px .. ":" .. py] and surface.can_place_entity{
				name=name,position={px+0.5,py+0.5},direction=direction,force=force}
		end
		local inlet, turn
		for span = 4, params.belt_set.max_span do
			local iy = y - dy * span
			local a, b = iy-dy, iy-2*dy
			if free(x, iy, params.belt_set.underground) and free(x, a, belt) then
				if free(x, b, belt) then inlet, turn = iy, nil; break end
				if not inlet then
					for _, dx in ipairs({1, -1}) do
						if free(x+dx, a, belt) and free(x+2*dx, a, belt) and free(x+3*dx, a, belt) then
							inlet, turn = iy, dx; break
						end
					end
				end
			end
		end
		assert(inlet, "No external spur approach for " .. item_name)
		for _, endpoint in ipairs({{inlet,"input"},{y,"output"}}) do
			local e = place(surface,force,params.belt_set.underground,x+0.5,
				endpoint[1]+0.5,direction,nil,real,endpoint[2])
			assert(e, "External spur underground is occupied")
			plan.placed=plan.placed+1;block(x,endpoint[1])
		end
		-- The pickup terminates this supply. An adjacent route would also
		-- accept items from the underground exit, including by side-loading.
		block(x, y + dy)
		local port_x, port_y, port_direction = x, inlet, direction
		local approach = inlet - dy
		block(x,approach)
		if turn then
			port_x, port_y = x + turn, approach
			port_direction = turn == 1 and defines.direction.west or defines.direction.east
			put(belt,x+0.5,approach+0.5,direction)
			put(belt,port_x+0.5,port_y+0.5,port_direction)
			for i = 1, 3 do block(x + i*turn, approach) end
		else
			block(x,inlet-2*dy)
		end
		plan.supply_ports[#plan.supply_ports+1]={type="item",name=item_name,
			x=port_x,y=port_y,direction=port_direction,rate=rate}
	end

	-- Infinity loader (Editor Extensions) at a raw-input belt's west tail:
	-- feeds a fully compressed belt of the item from nothing.
	local function input_loader(item_name, r, right, rate)
		-- One local row input, extended only across the existing routing margin.
		for x=x0,bx-1 do
			put(belt,x+0.5,r+0.5,east);block(x,r)
		end
		block(right+1,r)
		plan.loaders=plan.loaders+1
		plan.supply_ports[#plan.supply_ports+1]={type="item",name=item_name,
			x=x0,y=r,direction=east,rate=rate,tail=math.min(bx+4,right-1)}
	end

	-- 0.2.2: BUS STUB for an external in the real-game config (no EE
	-- loader): the row gets a real input belt, fed at its west tail by a
	-- vanilla loader-1x1 pulling from an infinity chest one cell further
	-- west. In a player's game both are unbuildable ghosts marking "connect
	-- your bus here" - one per ROW instead of a chest per machine - and the
	-- bench runs them as a real 15/s supply. Compact candidates only (the
	-- classic layout is frozen); rows needing more than STUB_MAX/s keep
	-- the chest-per-machine feed.
	-- OFF by default (layout.BUS_STUBS): gate r022i - stubs cost one margin
	-- column (59 sweep plans larger, 7 lost compact, area +1.1 %) and the
	-- harness live feeds group does not model loader-fed rows yet; the
	-- per-machine chest is the smaller footprint
	local stub_loader = layout.BUS_STUBS and compact and not loader_name
		and prototypes.entity["loader-1x1"] and "loader-1x1" or nil
	local STUB_MAX = 13.5 -- loader-1x1 moves 15/s; 10 % headroom
	local function stub_ok(rate)
		return stub_loader ~= nil and rate <= STUB_MAX
	end
	local function input_stub(item_name, r, right)
		local e = place(surface, force, stub_loader, bx - 1 + 0.5, r + 0.5,
			east, nil, real, "output")
		if e then
			plan.placed = plan.placed + 1
			pcall(function() e.set_filter(1, { name = item_name }) end)
			pcall(function() e.set_filter(1, item_name) end)
		else
			plan.failed = plan.failed + 1
		end
		block(bx - 1, r)
		supply_chest(item_name, bx - 2, r)
		block(bx - 2, r)
		block(right + 1, r)
		plan.loaders = plan.loaders + 1
		plan.stubs = (plan.stubs or 0) + 1
	end
	-- Channel pole rows span only their adjacent blocks (right_limit), not
	-- the whole area — the widest step sets the area width, and poles
	-- marching across empty space beside narrow blocks serve nothing.
	local function pole_row(py, right_limit)
		if not pole then return end -- global-power surface: no poles anywhere
		-- stop short of the block's east edge: the cells beside the output
		-- run-out are where splitter merges and branches must approach
		for px = x0 + 2, math.min(x1 - 2, right_limit - 1), POLE_SPACING do
			-- spur drains tunnel through the pole rows, and spur delivery
			-- drops need their corridors clear; skip those cells. A pole
			-- on a track column inside the flow's ridden span blocks the
			-- vertical ride (DESIGN 4.2 keeps relays off the columns;
			-- stamp-time poles must too)
			local tr = plan.trackx and plan.trackx[px]
			if not (tr and py >= tr.lo and py <= tr.hi) then
				if not blocked_set[px .. ":" .. py]
					and not pole_avoid[px] then
					put(pole, px + 0.5, py + 0.5)
					block(px, py)
				end
			end
		end
	end

	local row_blocks = {} -- { right, channel_y } per stamped row-block
	-- catalyst tails are only registered when a seeder exists to feed them
	local primed = {}
	for _, s in ipairs(params.steps) do
		if s.seeder and s.item then primed[s.item] = true end
	end
	-- FELLOW BYPRODUCTS: multi-product outputs aren't filter-split yet
	-- (phase 4), so a producer's OTHER products ride the demanded item's
	-- belts to every consumer — and unlike spoilage they may never spoil
	-- away (yumako-processing ships a 2% seed with every mash flow; seeds
	-- drift past the feed pickups and bury the belt end forever). Consumer
	-- taps drain them to the spoilage exit like everything else. Seeders
	-- are excluded: their junk leaves via the flank inserter at the source.
	-- Riders that another step CONSUMES are different: the solver banked
	-- them against that demand (advanced oxide crushing's ice covers part
	-- of ice-melting's appetite), so trashing them starves the consumer —
	-- their tap stub registers as a SOURCE of the item's flow instead
	-- (the RELAY below) and the router merges it into the normal trunk.
	local fellows = {} -- produced item name -> { {name, rate} riders }
	local consumed = {} -- item name -> true when some step ingests it
	local fluid_consumed = {} -- fluid name -> true (piper routes these)
	local fluid_exports = params.fluid_exports or {}
	for fluid in pairs(fluid_exports) do fluid_consumed[fluid] = true end
	for _, s in ipairs(params.steps) do
		local rec = step_recipe(s)
		if rec and s.kind ~= "spoil" then
			for _, ing in pairs(rec.ingredients) do
				if (ing.type or "item") == "item"
					and not externals["item/" .. ing.name] then
					consumed[ing.name] = true
				elseif ing.type == "fluid"
					and not externals["fluid/" .. ing.name] then
					fluid_consumed[ing.name] = true
				end
			end
		end
		if not s.seeder and s.kind ~= "spoil" then
			local outp = rec and step_out_product(s, rec, params.ctx)
			if outp then
				for _, p in pairs(rec.products) do
					if p.type == "item" and p.name ~= outp.name then
						local t = fellows[outp.name] or {}
						local amount = p.amount
							or ((p.amount_min + p.amount_max) / 2)
						-- own = the producing step also EATS this item
						-- (catalyst returns): the escaping trickle is
						-- leakage the re-pickup missed, already netted
						-- at the source — it must drain, never relay
						-- back into supply accounting
						local own = false
						for _, ing in pairs(rec.ingredients) do
							if (ing.type or "item") == "item"
								and ing.name == p.name then
								own = true
							end
						end
						t[#t + 1] = { name = p.name, own = own,
							rate = s.crafts_per_sec * amount
								* protos.product_probability(p)
								* (1 + step_prod(s, rec)) }
						fellows[outp.name] = t
					end
				end
			end
		end
	end
	-- Fluid supply point: EXTERNAL fluids get a filtered infinity pipe
	-- (the sandbox stand-in for the player's plumbing); internally
	-- produced fluids get a plain pipe registered as a PIPE SINK — the
	-- piper connects it to the producer block's export header afterward
	local function fluid_supply(fname, x, y)
		if fluid_consumed[fname] then
			local pe = place(surface, force, PIPE, x + 0.5, y + 0.5, nil, nil, real)
			if pe then plan.placed = plan.placed + 1
			else plan.failed = plan.failed + 1 end
			plan.pipe_sinks[#plan.pipe_sinks + 1] =
				{ fluid = fname, x = x, y = y }
		elseif compact and not params.pipe then
			-- A1 no-EE (compact, DESIGN.md 4.1): no infinity pipe exists, so
			-- the cell is the player's own supply point; classic calls
			-- place(nil) here and counts the expected failure
			plan.manual_supply = plan.manual_supply + 1
		else
			local pe = place(surface, force, params.pipe,
				x + 0.5, y + 0.5, nil, nil, real)
			if pe then
				plan.placed = plan.placed + 1
				plan.supply_ports[#plan.supply_ports+1]={type="fluid",name=fname,x=x,y=y}
				pcall(function()
					pe.set_infinity_pipe_filter{
						name = fname, percentage = 1, mode = "at-least",
					}
				end)
			else
				plan.failed = plan.failed + 1
			end
		end
		block(x, y)
		plan.pipes = plan.pipes + 1
	end

	-- sinks carry a CONSUMER-FIRST order (steps list order, then row/slot
	-- sequence): stamp walks steps in reverse, so registration order would
	-- disagree with all_row_plans' consumer-first virtual sinks — and the
	-- router's trunk bins must partition sinks in exactly that order or
	-- producer row coverage misaligns (full-belt bacteria starved rows)
	local cur_si, sink_seq = 0, 0
	local function sink_order()
		sink_seq = sink_seq + 1
		return cur_si * 10000 + sink_seq
	end
	-- compact only: the G.blocks index of the block being stamped, sink
	-- tags (slot = near|far|spur|prime|drain, blk) for the repair ladder,
	-- and plan.slots, every priced inserter for the slot audit (V13)
	local blk_i = 0
	local function tag(sink, slot_kind, blk)
		if compact then
			sink.slot = slot_kind
			sink.blk = blk or blk_i
		end
	end
	local function slot(kind, name, x, y, cp, bulk_info)
		if compact then
			plan.slots[#plan.slots + 1] = { kind = kind, name = name,
				x = x, y = y, si = cur_si, blk = blk_i,
				-- S9 (review F2): the A8 chest_pair marker on the far
				-- record — anatomy.audit keys its configured-inserter
				-- tolerance on it (plus ins_ips >= long_ips), so a wrong
				-- plan cannot pass by stamping the configured inserter
				-- on a non-chest_pair far row
				cp = cp or nil,
				-- S12 (DESIGN 4.7 hardware): a bulk-class stamp carries
				-- the demand it was CERTIFIED against (items/s this
				-- inserter must move), the assumed researched bonus and
				-- the calibrated factor the price used - verify V13 and
				-- anatomy.audit re-check rate x derate >= bulk_need
				bulk = bulk_info and true or nil,
				bulk_need = bulk_info and bulk_info.need or nil,
				bulk_bonus = bulk_info and bulk_info.bonus or nil,
				bulk_derate = bulk_info and bulk_info.derate or nil }
			if bulk_info then plan.bulk_n = (plan.bulk_n or 0) + 1 end
		end
	end
	-- S12 (corrected by the fix round): this is the decision point
	-- for the CLASSIC row and the fused band's P/C feed slots; the
	-- d stacks qualify at a SECOND site, di_pair's capacity re-gate
	-- (its bulk_d mark), and the band's stamp site honours the same
	-- demote rung. Both sites share ONE primitive (bulk_covers, the
	-- rate x bulk_derate() check) and the audit mirror (verify V13 +
	-- anatomy.audit re-check every bulk record). `need` is this
	-- inserter's demand (items/s it must move); `blocked` marks the
	-- slots that keep the configured class by DESIGN (output/far/spur
	-- pass blocked=true or simply never call this). Returns the bulk
	-- class name + the record fields, or nil = keep configured.
	-- Unknown bulk rate rejects (bulk_covers), classic candidates
	-- (cand nil) never qualify, and the first qualifying stamp records
	-- plan.bulk_info once - the class facts V13 audits against.
	local function bulk_for(need, blocked)
		if blocked or not (cand and cand.bulk and bulk_ctx) then
			return nil
		end
		-- the ladder's per-step rung (compact.repair: "bulk off si")
		-- returns this step's slots to the configured class
		if cand.demote and cand.demote[cur_si]
				and cand.demote[cur_si].bulk then
			return nil
		end
		if not bulk_covers(need, bulk_ctx.ips) then return nil end
		plan.bulk_info = plan.bulk_info or { name = bulk_ctx.name,
			ips = bulk_ctx.ips, derate = bulk_derate(),
			bonus = bulk_ctx.bonus }
		return bulk_ctx.name, { need = need, bonus = bulk_ctx.bonus,
			derate = bulk_derate() }
	end
	local drain_rate = 0 -- total spoilage flowing to the exit belt
	-- each drain source gets its OWN flow key: drains never merge with each
	-- other (single-source flows skip the producer-merge machinery — the
	-- interior spur stubs could never converge into one net anyway); they
	-- all join the shared exit belt independently
	local drains = {} -- { {key, rate} }, sinks registered with the exit
	local function register_drain(x, y2, rate)
		local k = "drain/spoilage/" .. (#drains + 1)
		plan.flows[k] = { sources = { { cells = { { x = x, y = y2 } },
			head = { x = x, y = y2 }, rate = rate } } }
		drains[#drains + 1] = { key = k, rate = rate }
		if compact then drains[#drains].blk = blk_i end
		drain_rate = drain_rate + rate
		plan.taps = plan.taps + 1
	end
	local y = y0 + (compact and G.top or CHANNEL)

	-- MIXED INPUT LOOP + SORTER (see layout.mixed_inputs): one closed
	-- sushi loop the player feeds, filtered inserters lifting each type
	-- onto its own stub belt — a routed flow source, so the router serves
	-- every consumer below. The loop never dead-ends: unconsumed types
	-- circulate instead of burying a terminal, and a full loop backs the
	-- supply up. Sandbox loaders feed a stub that MERGES into the loop
	-- through a splitter — a side-injecting loader funnels both of its
	-- filtered lanes into ONE loop lane, and the nearer lane starves the
	-- other forever (user report: "ice + metal chunks only loads ice");
	-- a head-on splitter merge preserves both lanes.
	if mixed then
		local names = {}
		for n in pairs(mixed) do names[#names + 1] = n end
		table.sort(names)
		local n_loaders = loader_name and math.ceil(#names / 2) or 0
		-- loop on the block's TOP edge (user request: the sushi belt sits
		-- at the top, pickups hang BELOW it), stubs at the bottom — which
		-- also puts the per-type heads nearest their consumer blocks
		local r_top, r_gap, r_bot = y, y + 1, y + 2
		local r_ins2, r_stub = y + 3, y + 4
		local last_ix = bx + 2 + (#names - 1) * 7
		local lx1 = math.min(math.max(last_ix + 2, bx + 3 * n_loaders + 1),
			x1 - east_margin - 1)
		-- one splitter PER loader: items cannot pass THROUGH a loader,
		-- so a chained loader row starves every loader upstream of the
		-- last (sweep find: battery's copper plates + carbonic chunks
		-- died at the second loader). Loader at c, its splitter at c+1,
		-- stride 3 so no splitter's south output faces the next loader
		local spl_cols = {}
		for li = 1, n_loaders do
			spl_cols[bx + 2 + 3 * (li - 1)] = true
		end
		-- loop top (east) with turns spanning the gap row at both ends;
		-- the splitter replaces the loop cell at its column
		for x = bx, lx1 - 1 do
			if not spl_cols[x] then
				put(belt, x + 0.5, r_top + 0.5, east)
				block(x, r_top)
			end
		end
		put(belt, lx1 + 0.5, r_top + 0.5, defines.direction.south)
		block(lx1, r_top)
		put(belt, lx1 + 0.5, r_gap + 0.5, defines.direction.south)
		block(lx1, r_gap)
		for x = bx + 1, lx1 do
			put(belt, x + 0.5, r_bot + 0.5, defines.direction.west)
			block(x, r_bot)
		end
		put(belt, bx + 0.5, r_bot + 0.5, defines.direction.north)
		block(bx, r_bot)
		put(belt, bx + 0.5, r_gap + 0.5, defines.direction.north)
		block(bx, r_gap)
		for ti, name in ipairs(names) do
			local ix = bx + 2 + (ti - 1) * 7
			-- filtered pickup off the loop's bottom belt (direction =
			-- pickup side: north), dropping onto the stub below
			local e = place(surface, force, inserter,
				ix + 0.5, r_ins2 + 0.5, defines.direction.north, nil, real)
			if e then
				plan.placed = plan.placed + 1
				pcall(function() e.use_filters = true end)
				pcall(function() e.set_filter(1, { name = name }) end)
				pcall(function() e.set_filter(1, name) end)
			else
				plan.failed = plan.failed + 1
			end
			block(ix, r_ins2)
			local cells = {}
			for x = ix, ix + 3 do
				put(belt, x + 0.5, r_stub + 0.5, east)
				block(x, r_stub)
				cells[#cells + 1] = { x = x, y = r_stub }
			end
			local fk = "item/" .. name
			local fl = plan.flows[fk] or { sources = {} }
			plan.flows[fk] = fl
			fl.sources[#fl.sources + 1] = { cells = cells,
				head = { x = ix + 3, y = r_stub },
				rate = (params.externals or {})[fk] or 1 }
		end
		-- sandbox loaders on the gap row, each head-on into its OWN
		-- splitter's south half; the north half rides the loop. One
		-- output belt only: the splitter funnels everything back onto
		-- the loop, lanes intact. Never chain loaders in series —
		-- items don't pass through a loader, so a chain delivers only
		-- the LAST loader's two types
		if n_loaders > 0 then
			for li = 1, n_loaders do
				local lc = bx + 1 + 3 * (li - 1)
				local sc = lc + 1
				local e = place(surface, force, loader_name,
					lc + 0.5, r_gap + 0.5, east, nil, real, "output")
				if e then
					plan.placed = plan.placed + 1
					local a = names[li * 2 - 1]
					local b = names[li * 2] or a
					for _, name in ipairs(a == b and {a} or {a,b}) do
						plan.supply_ports[#plan.supply_ports+1]={type="item",name=name,
							x=lc,y=r_gap,direction=east,mixed=true}
					end
					pcall(function() e.set_filter(1, { name = a }) end)
					pcall(function() e.set_filter(1, a) end)
					pcall(function() e.set_filter(2, { name = b }) end)
					pcall(function() e.set_filter(2, b) end)
				else
					plan.failed = plan.failed + 1
				end
				block(lc, r_gap)
				plan.loaders = plan.loaders + 1
				local sp = place(surface, force, params.belt_set.splitter,
					sc + 0.5, r_top + 1, east, nil, real)
				if sp then plan.placed = plan.placed + 1
				else plan.failed = plan.failed + 1 end
				block(sc, r_top)
				block(sc, r_gap)
			end
		end
		y = y + 5 + (compact and G.after_mixed or CHANNEL)
	end

	-- Deepest-first: reverse of the solver's demand order.
	local geo_ctx = { belt_ips = params.belt_set.items_per_sec,
		externals = externals, loader = loader_name ~= nil,
		pipe = params.pipe ~= nil, classic_extra = params.classic_extra,
		heating = params.ctx and params.ctx.heating,
		targets = params.ctx and params.ctx.targets, edges = params.ctx and params.ctx.edges }
	-- drain columns will claim the three outermost east columns (plus
	-- the underground approach at x1-4): output-belt run-outs must stop
	-- west of them, exactly like the fluid headers and spur drains
	local will_drain = layout.needs_drain(params.steps, geo_ctx)
	if compact then will_drain = G.will_drain end
	-- compact: G's row plans (sized with G's inner width and one ctx)
	local row_plans, extras, lanes, rpm
	if compact then
		row_plans, extras, lanes, rpm = G.rows, G.extra, G.lanes, G.rpm
	else
		local plans, _, _, _, extra, lane_groups, rates =
			all_row_plans(params.steps, width, geo_ctx, margin)
		row_plans, extras, lanes, rpm = plans, extra, lane_groups, rates
	end
	local last_bottom -- compact: the last stamped block's bottom row
	for si = #params.steps, 1, -1 do
		local step = params.steps[si]
		cur_si, sink_seq = si, 0
		local recipe_proto = step_recipe(step)

		-- shared row math; ingredients come back highest-volume first (near
		-- belt gets the configured fast inserter, far belt the long-handed
		-- one, the third the side spur - must match solver effective_crafts)
		-- (compact: G's own step geometry, the one its heights came from)
		local geo = compact and G.geos[si] or step_geometry(step, geo_ctx)
		local mw, mh = geo.mw, geo.mh
		local two, spur, pitch = geo.two, geo.spur, geo.pitch
		-- S10 (DESIGN 4.7): the lane2 flag is the stamp's packed-far-row
		-- switch (step_geometry made the decision; spur is off there)
		local lane2 = geo.lane2
		local packed_tap = false -- set by input_row(packed3) on tap stamp
		local ing_items = {}
		for i, ing in ipairs(geo.ings) do ing_items[i] = ing.name end
		local fluids_served = geo.header and 1
			or (geo.flank and math.min(2, #geo.fluid_names) or 0)
			or 0
		if geo.header2 then fluids_served = 2 end
		if geo.fluid_out then
			fluids_served = 0
			for fi = 1, #geo.fluid_names do
				if (geo.fluid_out.fin and geo.fluid_out.fin.offsets[fi])
					or (geo.fluid_out.fin_boxes
						and geo.fluid_out.fin_boxes[fi]) then
					fluids_served = fluids_served + 1
				end
			end
		end
		if geo.header_manifold then
			-- S8b margin manifold: every fluid is served by its own tap
			-- column in the west margin band (tap cells stamped per row;
			-- the mains run the block's full height in the margin)
			fluids_served = math.max(fluids_served, #geo.fluid_names)
		end
		if #geo.fluid_names > fluids_served then
			plan.skipped_fluids = plan.skipped_fluids + (#geo.fluid_names - fluids_served)
		end
		local supported = (spur and lane2) and 4 or (spur or lane2) and 3
			or (two and 2 or math.min(#ing_items, 1))
		if #ing_items > supported then
			plan.skipped_ingredients = plan.skipped_ingredients + (#ing_items - supported)
		end

		local out_product = step_out_product(step, recipe_proto, params.ctx)
		local out_key = out_product and (out_product.type .. "/" .. out_product.name)
		-- round 9: a co-product row (co_item). Nothing in the plan eats
		-- the item: its belt drains like spoilage instead of being a source
		local co_p = co_item(step, recipe_proto, params.ctx)
		local co_drain = false
		if co_p then
			plan.co_steps = plan.co_steps or {}
			plan.co_steps[si] = true
			co_drain = not consumed[co_p.name]
			for _, t in ipairs(params.ctx.targets or {}) do
				if t == "item/" .. co_p.name then co_drain = false end
			end
		end
		local out_items = protos.item_output(recipe_proto, step_prod(step, recipe_proto))

		local per_row = math.max(1, math.min(
			math.floor((width - 2 * margin) / pitch), geo.row_cap))
		if compact then
			per_row = math.max(1, math.min(math.floor(G.inner / pitch),
				geo.row_cap))
		end
		-- S11: a fused producer stamps no rows of its own - its machines
		-- live inside the consumer's group band (G.di is keyed by the
		-- CONSUMER's si; the producer sits at g.si_p THERE, NOT at
		-- si-1: the demand list never reorders, so P and C can sit
		-- anywhere in it - sw-electronic-circuit-1 has C at si=1 and
		-- P at si=3, and the old si+1 test stamped phantom classic
		-- rows for the producer: geometry_mismatch/outside/overflow)
		local remaining = step.count
		-- 0.2.2 round 4: the machines G added so every trunk bin splits
		-- into two lanes (all_row_plans); the step's rate is unchanged,
		-- spread over eff_count machines
		local eff_count = step.count
		if extras and extras[si] then
			eff_count = step.count + extras[si]
			remaining = eff_count
		end
		if compact and G.di then
			for _, g in pairs(G.di) do
				if g.si_p == si then remaining = 0 break end
			end
		end

		-- bin-aligned rows, precomputed consumer-first (see all_row_plans)
		-- A11 aligned heads (S5, cand.heads == "aligned", east flow): every
		-- output belt of a step runs to the step's common head x - the
		-- longest row's classic run-out, clamped exactly as the classic line
		-- clamps it (DESIGN.md 4.3). The added cells are non-port run-out
		-- (the port test below excludes them); input belts never extend
		-- (invariant 7).
		local row_sizes = row_plans[si]
		local head_x
		if compact and cand.heads == "aligned" then
			local maxn = 0
			for _, n in ipairs(row_sizes) do
				if n > maxn then maxn = n end
			end
			if maxn > 0 then
				head_x = math.min(bx + maxn * pitch - 1 + 2,
					will_drain and (x1 - 5) or (x1 - 2))
			end
		end
		local row_i = 0
		-- 0.2.2 round 4: this row's crafts/s per machine - its trunk
		-- bin's share under per-bin sizing (G.rpm), else uniform
		local rpm_s = rpm and rpm[si]
		local cpm_u = step.crafts_per_sec / math.max(1, eff_count)
		local cpm_max = cpm_u
		for _, v in ipairs(rpm_s or {}) do
			if v > cpm_max then cpm_max = v end
		end
		local function row_cpm()
			return (rpm_s and rpm_s[row_i]) or cpm_u
		end
		-- S6a (DESIGN 4.4): the row body extracted verbatim so a mirrored pair
		-- can stamp part='upper' then part='lower'. 'single'/'upper' keep the
		-- classic coordinates; 'lower' mirrors them below r0 (S6b). IN_DIR is
		-- the feed/output inserter direction (classic: INSERTER_DIR).
		local function stamp_row(n, r0, part, IN_DIR, blk, ps_mark, PS)
			local span = n * pitch
			local right = bx + span - 1
			-- S8b margin manifold: the block-level drop header/manifold
			-- extras stamp once per row (machine 0's iteration), not per
			-- machine
			local header_dropped = false
			-- this row-block's craft rate, for trunk partitioning (parallel
			-- belts when a flow exceeds one belt's throughput)
			local row_crafts = row_cpm() * n
			local r_far = two and r0 or nil
			local r_near = two and r0 + 1 or r0
			-- A8 chest pair (compact): both chests on the near row, no far row
			local chest_pair = compact and geo.chest_pair
			if chest_pair then r_far, r_near = nil, r0 end
			local r_ins = r_near + 1
			local r_mach = r_ins + 1
			local r_outins = r_mach + mh
			local r_out = r_outins + 1
			if part == "lower" then
				-- DESIGN 4.4: mirrored rows below the upper block's r_out; mh >= 2
				-- (eligibility). Coordinates minted once here (rows_of role).
				local yb = r_out
				r_outins = yb + 1
				r_mach = yb + 2
				r_ins = yb + 2 + mh
				r_near = yb + 3 + mh
				r_far = yb + 4 + mh
				r_out = yb  -- drops land on the shared upper output belt
			end
			-- input belts + sink registration. serve_x = the westernmost pickup
			-- column: items flow east, so a delivery east of the first pickup
			-- would starve it — the router may only connect at or before it.
			-- External ingredients (nothing produces them) keep their belt but
			-- get an infinity loader at the tail instead of a router sink; if
			-- no loader mod is available, fall back to a supply chest per
			-- machine (placed in the machine loop below, no belt).
			local near_ext, far_ext
			local block_tapped = false
			local spur_drains = {} -- gap columns whose spur taps dive down
			-- input rows END at their LAST feed pickup: a run-out past it
			-- (under the pole gap) let fresh items drift beyond every feed
			-- and park on the tap's cell — the tap only lifts spoilage, so
			-- one parked bioflux stopped the belt for the two hours it
			-- takes to rot, freezing mid-belt spoilage on the feed pickups
			-- behind it (user report). Ending on the pickup means the
			-- terminal is always served: feed takes the fresh item, tap
			-- takes the spoilage, the belt always creeps.
			local function belt_with_heat_gap(x, y, crossing)
				if crossing == "gap" then
					plan.heat_reserved = plan.heat_reserved or {}
					plan.heat_reserved[#plan.heat_reserved + 1] = {x = x, y = y}
				elseif crossing then
					local e = place(surface, force, params.belt_set.underground,
						x + 0.5, y + 0.5, east, nil, real, crossing)
					if e then plan.placed = plan.placed + 1 else plan.failed = plan.failed + 1 end
				else
					put(belt, x + 0.5, y + 0.5, east)
				end
				block(x, y)
			end
			local function input_row(item_name, r, serve_x, headon, amount,
					last_pick, packed3)
				local item_key = "item/" .. item_name
				local stub = externals[item_key] and not loader_name and not packed3
					and stub_ok(row_crafts * (amount or 1))
				if externals[item_key] and not loader_name and not stub then
					return item_name -- chest-per-machine fallback
				end
				local cells = {}
				-- S10 packed far row: the row's west tail extends to the
				-- Z column at bx-3 (DESIGN 4.7); A/B side-load Z, which
				-- feeds the row head-on. The near row keeps its CLASSIC
				-- tail entry: with the verify exemptions in place the
				-- router reaches it fine (20/20 in s10-pdbg3).
				local x_from = packed3 and (bx - 3) or bx
				local heat_crossing = {}
				if geo_ctx.heating and mw >= 3 and pitch >= mw + 2 then
					for i = 0, n - 2 do
						local x = bx + i * pitch + mw
						if x + 1 < last_pick then
							heat_crossing[x - 1], heat_crossing[x], heat_crossing[x + 1] = "input", "gap", "output"
						end
					end
				end
				for x = x_from, last_pick do
					local crossing = heat_crossing[x]
					belt_with_heat_gap(x, r, crossing)
					if crossing ~= "gap" then cells[#cells + 1] = {x = x, y = r} end
				end
				if stub then
					input_stub(item_name, r, last_pick)
				elseif externals[item_key] then
					input_loader(item_name, r, last_pick, row_crafts * (amount or 1))
				elseif not packed3 then
					plan.sinks[#plan.sinks + 1] = { item = item_key,
						cells = cells, serve_x = serve_x,
						headon = headon or nil,
						order = sink_order(),
						rate = row_crafts * (amount or 1) }
					tag(plan.sinks[#plan.sinks], headon and "near" or "far")
				else
					-- the packed row still registers its row-end (the
					-- harness classifies terminals from it); passive =
					-- the router never routes to it (A/B feed it via Z)
					plan.sinks[#plan.sinks + 1] = { item = item_key,
						cells = cells, passive = true,
						order = sink_order(),
						rate = row_crafts * (amount or 1) }
					tag(plan.sinks[#plan.sinks], "far")
				end
				-- SPOILAGE DRAIN TAP: spoil products drift past the feed
				-- inserters and would accumulate backward from the belt's
				-- end until they bury the pickups. A filtered inserter at
				-- the terminal cell lifts them onto a drain stub, routed to
				-- the factory's spoilage exit belt. (Spoil-step rows are
				-- excluded elsewhere: their unfiltered chest feeds already
				-- lift everything, and a tap here would steal the product.)
				local closure = protos.spoil_closure(item_name)
				-- HAZARD tap: items that spoil into a TRIGGER (biter eggs
				-- hatch!) leave no item to drain — instead the tap takes
				-- the item ITSELF, spoiled-first, so the oldest stock
				-- leaves for the exit belt before it goes off
				local hazard = protos.spoils_to_trigger(item_name)
				if hazard then closure[#closure + 1] = item_name end
				-- fellow byproducts riding this flow drain here too —
				-- unless another step CONSUMES one (the solver banked it):
				-- that one's stub becomes a RELAY registered as a source
				-- of the item's own flow. Only when it's the single
				-- consumed rider and the junk tagging along is covered by
				-- the consumer row's own tap (its spoil closure/fellows);
				-- otherwise fall back to draining (rates go red, honest).
				local relay
				for _, b in ipairs(fellows[item_name] or {}) do
					local dup = false
					for _, c in ipairs(closure) do
						if c == b.name then dup = true end
					end
					if not dup then closure[#closure + 1] = b.name end
					if consumed[b.name] and not b.own then
						relay = (relay == nil) and b or false
					end
				end
				if packed3 then
					-- S10 (DESIGN 4.7, invariant 19): the packed far
					-- row's tap filters are closure(A) u closure(B) u
					-- fellows - NEVER A or B themselves (they are the
					-- row's demanded lanes; a decay chain A->B would
					-- otherwise put B on the tap's whitelist and let it
					-- steal the lane). Neither lane spoils nor hazards
					-- here (step_geometry's eligibility), so dropping
					-- the two names loses nothing else.
					for _, b in ipairs(fellows[ing_items[3]] or {}) do
						local dup = false
						for _, c in ipairs(closure) do
							if c == b.name then dup = true end
						end
						if not dup then closure[#closure + 1] = b.name end
					end
					for _, c in ipairs(protos.spoil_closure(ing_items[3])) do
						local dup = false
						for _, d in ipairs(closure) do
							if d == c then dup = true end
						end
						if not dup then closure[#closure + 1] = c end
					end
					local keep = {}
					for _, c in ipairs(closure) do
						if c ~= ing_items[2] and c ~= ing_items[3] then
							keep[#keep + 1] = c
						end
					end
					closure = keep
				end
				if relay then
					for _, c in ipairs(closure) do
						if c ~= relay.name and c ~= item_name then
							local covered = false
							for _, d in ipairs(protos.spoil_closure(relay.name)) do
								if d == c then covered = true end
							end
							for _, d in ipairs(fellows[relay.name] or {}) do
								if d.name == c then covered = true end
							end
							if not covered then relay = false end
						end
					end
				end
				if closure[1] and step.kind ~= "spoil" then
					if packed3 then packed_tap = true end
					if _AF_DEBUG then
						print(string.format("TAP row item=%s closure=%s relay=%s",
							item_name, table.concat(closure, ","),
							tostring(relay and relay.name)))
					end
					local e = place(surface, force, inserter,
						last_pick + 1 + 0.5, r + 0.5, defines.direction.west, nil, real)
					if e then
						plan.placed = plan.placed + 1
						pcall(function() e.use_filters = true end)
						for slot, cname in ipairs(closure) do
							pcall(function() e.set_filter(slot, { name = cname }) end)
							pcall(function() e.set_filter(slot, cname) end)
						end
						if hazard then
							pcall(function()
								e.inserter_spoil_priority = "spoiled_first"
							end)
							pcall(function()
								e.inserter_spoil_priority = "spoiled-first"
							end)
						end
					else
						plan.failed = plan.failed + 1
					end
					block(last_pick + 1, r)
					put(belt, last_pick + 2 + 0.5, r + 0.5, east)
					block(last_pick + 2, r)
					if relay then
						-- this row-block's share of the ridden-in rider
						local share = row_crafts
							/ math.max(step.crafts_per_sec, 1e-9)
						local fk = "item/" .. relay.name
						local fl = plan.flows[fk] or { sources = {} }
						plan.flows[fk] = fl
						fl.sources[#fl.sources + 1] = {
							cells = { { x = last_pick + 2, y = r } },
							head = { x = last_pick + 2, y = r },
							rate = relay.rate * share,
						}
						plan.taps = plan.taps + 1
					else
						register_drain(last_pick + 2, r, 0.5) -- nominal, transient
					end
					block_tapped = math.max(block_tapped or 0, last_pick + 1)
				end
				return nil
			end
			local function row_facing(geo)
				if geo.fluid_out
					and (geo.fluid_out.fout or geo.fluid_out.drop) then
					-- outputs must meet the east riser (or drop south
					-- into the header); inputs are served wherever this
					-- facing puts them
					return (geo.fluid_out.fout or geo.fluid_out.drop).facing
				elseif geo.header or geo.header_manifold then
					return (geo.header_manifold and geo.header_facing)
						or (geo.fin and geo.fin.facing)
						or defines.direction.south
				elseif geo.header2 then
					return geo.header2.facing
				elseif geo.flank then
					return (geo.fin and geo.fin.facing) or defines.direction.east
				end
				return defines.direction.north
			end
			-- round 11: a junk fluid's stub sits on the machine's north output
			-- connection, and on a cryogenic plant that is the far inserter's
			-- column: the stub was skipped and the hot fluoroketone had no way
			-- out (sandbox cryogenic science). The far inserter takes the next
			-- free column and the far belt runs on under it.
			local far_shift = 0
			if (compact or co_p) and geo.fluid_junk and mw >= 3 and not lane2 then
				local stubbed = params.pipe ~= nil
				for _, jn in ipairs(geo.fluid_junk) do
					stubbed = stubbed or fluid_consumed[jn]
				end
				local jc = stubbed and protos.conns_at_facing(
					prototypes.entity[step.machine], row_facing(geo), "north", "output")
				if jc then
					local taken = { [math.floor(mw / 2)] = true }
					for ji = 1, #geo.fluid_junk do
						local off = jc.offsets[ji]
						if off then taken[off.dx] = true end
					end
					if taken[0] then
						for c = 1, mw - 1 do
							if not taken[c] then far_shift = c break end
						end
					end
				end
			end
			local last_left = bx + (n - 1) * pitch
			if #ing_items >= 1 then
				-- near belts are priced at FULL capacity: their delivery must
				-- enter head-on at the tail (side-loading funnels both lanes
				-- of the incoming flow into one)
				near_ext = input_row(ing_items[1], r_near, bx + math.floor(mw / 2),
					true, geo.ings[1].amount,
					last_left + math.floor(mw / 2), nil, nil)
			end
			if chest_pair then
				far_ext = ing_items[2] -- chest-fed by construction (A8)
			elseif two then
				far_ext = input_row(ing_items[2], r_far, bx, nil,
					geo.ings[2].amount, last_left + far_shift, lane2 and true or nil)
			end
			-- S10 (DESIGN 4.7): the west-margin junction of a packed far
			-- row. A/B are one-cell router SINKS side-loading the north
			-- Z column at bx-3, which feeds the far belt's extended tail
			-- head-on; (bx-3, r_mach) is blocked (#, Z has no back
			-- input); the bx-1 column stays FREE for the near row's
			-- head-on feeder n (the router builds it from the south).
			-- Every junction cell is blocked (guarded belt records):
			-- no route can side-load them.
			if lane2 then
				local a2, a3 = ing_items[2], ing_items[3]
				-- Z column: north at r_ins and r_near, east at r_far
				put(belt, bx - 3 + 0.5, r_ins + 0.5, defines.direction.north)
				block(bx - 3, r_ins)
				put(belt, bx - 3 + 0.5, r_near + 0.5, defines.direction.north)
				block(bx - 3, r_near)
				-- (bx-3, r_far) is the far row's extended west tail,
				-- stamped east-facing by input_row(packed3)
				-- A: east-facing one-cell sink at (bx-4, r_ins), item 2
				put(belt, bx - 4 + 0.5, r_ins + 0.5, east)
				block(bx - 4, r_ins)
				plan.sinks[#plan.sinks + 1] = { item = "item/" .. a2,
					cells = { { x = bx - 4, y = r_ins } },
					dir = defines.direction.east,
					junction = true,
					order = sink_order(),
					rate = row_crafts * geo.ings[2].amount }
				tag(plan.sinks[#plan.sinks], "far")
				-- B: west-facing one-cell sink at (bx-2, r_ins), item 3
				put(belt, bx - 2 + 0.5, r_ins + 0.5, west_dir)
				block(bx - 2, r_ins)
				plan.sinks[#plan.sinks + 1] = { item = "item/" .. a3,
					cells = { { x = bx - 2, y = r_ins } },
					dir = defines.direction.west,
					junction = true,
					-- 0.2.2: B's back cell (bx-1, r_ins) is the near
					-- feeder n's only way up to the near tail (B itself
					-- is fed from the south); the router's approach
					-- reservation keeps it for the near item, not a3
					back_item = (#ing_items >= 1 and near_ext == nil)
						and ("item/" .. ing_items[1]) or nil,
					order = sink_order(),
					rate = row_crafts * geo.ings[3].amount }
				tag(plan.sinks[#plan.sinks], "far")
				-- #: Z has no back input
				block(bx - 3, r_mach)
				for px = bx - 4, bx - 1 do pole_avoid[px] = true end
				plan.junctions = plan.junctions or {}
				plan.junctions[#plan.junctions + 1] = {
					si = cur_si, blk = blk_i,
					a2 = a2, a3 = a3, ings_order = geo.ings_order,
					a = { x = bx - 4, y = r_ins },
					b = { x = bx - 2, y = r_ins },
					z = { { x = bx - 3, y = r_ins }, { x = bx - 3, y = r_near } },
					far = { { x = bx - 3, y = r_far }, { x = bx - 2, y = r_far },
						{ x = bx - 1, y = r_far } },
					far_last = { x = last_left, y = r_far },
					-- S10 review F4: the '#' block cell (Z has no back
					-- input) rides the digest so the harness can assert
					-- nothing was stamped there
					blk_cell = { x = bx - 3, y = r_mach },
					-- the invariant-19 tap only exists when the merged
					-- closure is non-empty; the harness asserts filters
					-- exactly when this is set
					tap = packed_tap and { x = last_left + 1, y = r_far } or nil }
			end
			-- (the tap pole is stamped AFTER the machine loop: the feed
			-- inserters/poles fill r_ins cells first, and the tap pole
			-- must dodge them — sweep find: four 3-wide machines put the
			-- last feed inserter exactly at block_tapped)

			-- machines, inserters, poles
			for i = 0, n - 1 do
				local left = bx + i * pitch
				local cx = left + math.floor(mw / 2)
				local far_c = left + far_shift
				if near_ext then supply_chest(near_ext, cx, r_near) end
				if chest_pair then
					-- A8: the ing-2 chest beside the ing-1 chest, fed into the
					-- machine by the configured inserter below it (priced as
					-- slot 2, long_ips <= ins_ips: verify V13 checks it)
					supply_chest(far_ext, far_c, r_near)
				elseif far_ext then supply_chest(far_ext, far_c, r_far) end
				if #ing_items >= 1 then
					-- S12 (DESIGN 4.7 hardware): the bulk knob stamps
					-- the NEAR slot with the bulk class where its
					-- calibrated rate covers this inserter's demand
					-- (one machine's ingredient-1 flow); unknown bulk
					-- rate or too-slow class keeps the configured
					-- inserter byte-for-byte. A chest-fed (external)
					-- near feed picks from a CHEST, not the belt the
					-- probe measured - keep it configured, conservative.
					local bneed = cpm_max * geo.ings[1].amount
					local bn, binfo = bulk_for(bneed, near_ext)
					local nm = bn or inserter
					put(nm, cx + 0.5, r_ins + 0.5, IN_DIR)
					block(cx, r_ins)
					slot("near", nm, cx, r_ins, nil, binfo)
				end
				if chest_pair then
					put(inserter, far_c + 0.5, r_ins + 0.5, IN_DIR)
					block(far_c, r_ins)
					slot("far", inserter, far_c, r_ins, true)
				elseif two then
					put(LONG_INSERTER, far_c + 0.5, r_ins + 0.5, IN_DIR)
					block(far_c, r_ins)
					slot("far", LONG_INSERTER, far_c, r_ins)
				end
				-- side spur for the third ingredient: inserter at the
				-- machine's east flank picks from the spur cell beside it
				-- (direction = pickup side, so it faces east and drops west
				-- into the machine).
				-- S8a (DESIGN 4.6): a SPUR PAIR's lower pass stamps the
				-- spur anatomy at the machine's BOTTOM row with the belt
				-- and sink FACING NORTH - items enter from the channel
				-- below through the mirrored comb at the same x (the
				-- router dives them under the feed rows; channels() gave
				-- this boundary its 2 rows). The inserter still faces
				-- east into the machine, riding the belt's row. The
				-- external-spur chest path is unchanged (no belt, no
				-- facing); spoilage taps / drain tunnels cannot occur
				-- for a paired spur (spur_pairable excludes them).
				if spur then
					local gy = (part == "lower")
						and (r_mach + mh - 1) or r_mach
					local gx = left + mw
					put(inserter, gx + 0.5, gy + 0.5, defines.direction.east)
					block(gx, gy)
					slot("spur", inserter, gx, gy)
					local k3 = "item/" .. ing_items[geo.spur_i or 3]
					if externals[k3] then
						supply_chest(ing_items[geo.spur_i or 3], gx + 1, gy,
							part == "lower" and defines.direction.north or defines.direction.south,
							row_cpm() * geo.ings[geo.spur_i or 3].amount)
					elseif part == "lower" then
						put(belt, gx + 1 + 0.5, gy + 0.5,
							defines.direction.north)
						block(gx + 1, gy)
						plan.sinks[#plan.sinks + 1] = { item = k3,
							cells = { { x = gx + 1, y = gy } },
							dir = defines.direction.north,
							order = sink_order(),
							rate = row_cpm()
								* geo.ings[geo.spur_i or 3].amount }
						tag(plan.sinks[#plan.sinks], "spur")
						pole_avoid[gx] = true
						pole_avoid[gx + 1] = true
						pole_avoid[gx + 2] = true
					else
						put(belt, gx + 1 + 0.5, r_mach + 0.5, defines.direction.south)
						block(gx + 1, r_mach)
						plan.sinks[#plan.sinks + 1] = { item = k3,
							cells = { { x = gx + 1, y = r_mach } },
							dir = defines.direction.south,
							order = sink_order(),
							rate = row_cpm()
								* geo.ings[geo.spur_i or 3].amount }
						tag(plan.sinks[#plan.sinks], "spur")
						pole_avoid[gx] = true
						pole_avoid[gx + 1] = true
						pole_avoid[gx + 2] = true
						-- spur spoilage tap: spoilage strands AT the spur
						-- cell itself (nutrient fuel spurs). Drained down
						-- the free gap column, tunneling under the output
						-- belt and pole row, surfacing EAST in the
						-- side-load channel where the router carries it to
						-- the exit. (geo.seeder guard: its flank drain owns
						-- this cell; header blocks would collide with the
						-- pipe rows — no spoiling-spur-plus-fluid recipe
						-- exists today, revisit if one appears)
						local closure = protos.spoil_closure(ing_items[geo.spur_i or 3])
						local hazard = protos.spoils_to_trigger(ing_items[geo.spur_i or 3])
						if hazard then closure[#closure + 1] = ing_items[geo.spur_i or 3] end
						if geo.spur_drain and not geo.seeder then
							local dx2 = gx + 1
							local e = place(surface, force, inserter,
								dx2 + 0.5, r_mach + 1 + 0.5,
								defines.direction.north, nil, real)
							if e then
								plan.placed = plan.placed + 1
								pcall(function() e.use_filters = true end)
								for slot, cname in ipairs(closure) do
									pcall(function() e.set_filter(slot, { name = cname }) end)
									pcall(function() e.set_filter(slot, cname) end)
								end
								if hazard then
									pcall(function()
										e.inserter_spoil_priority = "spoiled_first"
									end)
									pcall(function()
										e.inserter_spoil_priority = "spoiled-first"
									end)
								end
							else
								plan.failed = plan.failed + 1
							end
							block(dx2, r_mach + 1)
							local south = defines.direction.south
							for ry = r_mach + 2, r_outins - 1 do
								put(belt, dx2 + 0.5, ry + 0.5, south)
								block(dx2, ry)
							end
							local ug = params.belt_set.underground
							if place(surface, force, ug, dx2 + 0.5,
								r_outins + 0.5, south, nil, real, "input") then
								plan.placed = plan.placed + 1
							else
								plan.failed = plan.failed + 1
							end
							block(dx2, r_outins)
							if place(surface, force, ug, dx2 + 0.5,
								r_out + 1 + 0.5, south, nil, real, "output") then
								plan.placed = plan.placed + 1
							else
								plan.failed = plan.failed + 1
							end
							block(dx2, r_out + 1)
							spur_drains[#spur_drains + 1] = dx2
						end
					end
				end
				-- feed-row pole: channel poles can't reach this row on tall
				-- blocks, so the feed inserters need their own power
				local pole_every = (pitch >= 5) and 1 or 2
				if pole and i % pole_every == 0 then
					local pc
					if mw >= 3 then
						-- capped so the pole still reaches the near-belt
						-- inserter at the machine's west column (5-wide
						-- machines put mw-1 out of supply range)
						pc = left + math.min(mw - 1, 3)
					elseif mw == 2 and not two then
						pc = left
					elseif mw == 1 then
						-- spoil buffer chests: the spare pitch column
						pc = left + 1
					end
					if pc and #ing_items >= 1
						and not blocked_set[pc .. ":" .. r_ins] then
						put(pole, pc + 0.5, r_ins + 0.5)
						block(pc, r_ins)
					end
				end
				-- face the machine so its fluid INPUTS land where the pipes
				-- are: on the drop below the output belt (header) or on the
				-- gap column (flank). The facing comes from prototype data —
				-- most machines carry inputs on their facing side, but the
				-- cryogenic plant's are on the side OPPOSITE its facing, so
				-- a blind "face south" pipes into its output connections.
				local mdir = row_facing(geo)
				local machine = put(step.machine, left + mw / 2, r_mach + mh / 2, mdir,
					step.kind ~= "spoil" and step.recipe or nil)
				if real and machine and (step.rate_target or step.rate_perishable) and not step.seeder then
					local machines = plan.rate_machines[si]
					if not machines then machines = {}; plan.rate_machines[si] = machines end
					machines[#machines + 1] = machine
				end
				if geo.header2 and compact and real then
					-- 0.2.2 round 6 guard: each drop must sit under a
					-- connection of the box the game bound to ITS fluid
					-- (read off the placed machine) - a wrong binding
					-- mixes the two header rows the moment they are
					-- supplied, and the real config cannot see it (no
					-- supply declares the fluid). A miss counts both
					-- fluids skipped, so the candidate never verifies.
					local H2 = geo.header2
					local me = surface.find_entity(step.machine,
						{ left + mw / 2, r_mach + mh / 2 })
					local function binds(fluid, cx, cy)
						if not me then return false end
						local okn, nb = pcall(function() return me.fluids_count end)
						for bi = 1, (okn and nb or 0) do
							local okf, f = pcall(me.get_fluid_filter, bi)
							local fnm = okf and f and (type(f) == "string" and f or f.name)
							if fnm == fluid then
								local okc, conns = pcall(me.get_fluid_box_pipe_connections, bi)
								for _, c in ipairs(okc and conns or {}) do
									local tp = c.target_position
									if tp and math.floor(tp.x) == cx
										and math.floor(tp.y) == cy then
										return true
									end
								end
							end
						end
						return false
					end
					if not (binds(H2.fa, left + H2.a, r_outins)
						and binds(H2.fb, left + H2.b, r_outins)) then
						plan.skipped_fluids = plan.skipped_fluids + 2
						plan.header2_miss = (plan.header2_miss or 0) + 1
					end
				end
				for mx = left, left + mw - 1 do
					for my = r_mach, r_mach + mh - 1 do block(mx, my) end
				end
				-- S8b paired manifold taps (DESIGN 4.6 B3): ingredient i
				-- wires to the i-th input BOX (protos.conns_by_box
				-- pairing - defect 3: crude was piped into the refinery's
				-- FIRST input connection although the recipe feeds crude
				-- into its SECOND box, leaving 6/9 refineries dry). The
				-- boxes sit on the WEST edge (eligibility gate); the
				-- connector cell just outside each box carries this
				-- machine's own supply (the flank anatomy, generalized
				-- to paired box rows - defect 4 shape: every machine's
				-- petroleum box fed, not the first match's).
				if geo.header_manifold then
					for fi, fname in ipairs(geo.fluid_names) do
						local off = geo.manifold_taps and geo.manifold_taps[fi]
						if off then
							local tapx = left + off.dx
								+ ((off.edge == "west") and -1 or 1)
							local py2 = r_mach + off.dy
							if not blocked_set[tapx .. ":" .. py2] then
								fluid_supply(fname, tapx, py2)
							else
								plan.skipped_fluids = plan.skipped_fluids + 1
							end
						else
							plan.skipped_fluids = plan.skipped_fluids + 1
						end
					end
				end
				-- JUNK FLUID byproducts: the i-th fluid product fills the
				-- machine's i-th output fluidbox and jams the machine once
				-- it's full — each connection gets a VOID infinity pipe
				-- (at-most 0%), plus a plain dead-end stub beside it as
				-- the player's tap-in point (and the sim's hookup). On the
				-- reversed foundry facing north these land on the feed
				-- inserter row, between the feed columns.
				local junk_piped = false
				if compact or co_p or next(fluid_exports) then
					for _, jn in ipairs(geo.fluid_junk or {}) do
						if fluid_consumed[jn] and (compact or co_p or fluid_exports[jn]) then junk_piped = true end
					end
				end
				if geo.fluid_junk and (params.pipe or junk_piped) then
					local mproto = prototypes.entity[step.machine]
					local conns
					for _, edge in ipairs({ "north", "east", "south", "west" }) do
						conns = protos.conns_at_facing(mproto, mdir, edge, "output")
						if conns then
							conns.step = ({ north = { 0, -1 }, east = { 1, 0 },
								south = { 0, 1 }, west = { -1, 0 } })[edge]
							break
						end
					end
					for ji, jname in ipairs(geo.fluid_junk) do
						local off = conns and conns.offsets[ji]
						local vx = off and (left + off.dx + conns.step[1])
						local vy = off and (r_mach + off.dy + conns.step[2])
						if (compact or co_p or fluid_exports[jname]) and fluid_consumed[jname] then
							-- round 9: another step drinks it. A plain stub
							-- per machine, each a pipe source: the piper
							-- joins them all (join_sources)
							if vx and not blocked_set[vx .. ":" .. vy] then
								local source_y = vy
								if fluid_exports[jname] and conns and conns.step[2] == -1 then
									-- Bring the output past the input belts before routing the collector.
									local exit_y = (r_far or r_near) - 1
									if exit_y < vy and not blocked_set[vx .. ":" .. exit_y]
										and surface.can_place_entity{name = PIPE_UG,
											position = {vx + 0.5, exit_y + 0.5}, force = force} then
										put(PIPE_UG, vx + 0.5, vy + 0.5, defines.direction.south)
										put(PIPE_UG, vx + 0.5, exit_y + 0.5, defines.direction.north)
										block(vx, exit_y)
										source_y = exit_y
									end
								end
								-- round 11: the recipe's split rarely matches
								-- the plan's: separation makes more ammonia
								-- than ice platforms and science drink, the
								-- pipes fill, the plant stops with full_output
								-- and the ice it owes stops with it. One
								-- overflow per fluid, where a void exists: it
								-- only takes what is above half a pipe, so the
								-- consumers keep theirs, and the item (which
								-- is consumed) still throttles the row.
								local overflow = compact and params.pipe and not co_drain and not fluid_exports[jname]
									and (co_p or (out_product and out_product.type == "item"))
									and not (plan.overflow and plan.overflow[jname])
								local ope = overflow and place(surface, force, params.pipe,
									vx + 0.5, vy + 0.5, nil, nil, real) or nil
								if ope then
									plan.placed = plan.placed + 1
									plan.overflow = plan.overflow or {}
									plan.overflow[jname] = true
									pcall(function()
										ope.set_infinity_pipe_filter{
											name = jname,
											percentage = 0.5, mode = "at-most",
										}
									end)
								elseif source_y == vy then
									put(PIPE, vx + 0.5, vy + 0.5)
								end
								block(vx, vy)
								plan.pipe_sources[#plan.pipe_sources + 1] =
									{ fluid = jname, x = vx, y = source_y }
							else
								plan.skipped_fluids = plan.skipped_fluids + 1
							end
						elseif not params.pipe then
							-- real config, nothing drinks it: as before
						elseif vx and not blocked_set[vx .. ":" .. vy] then
							local pe = place(surface, force, params.pipe,
								vx + 0.5, vy + 0.5, nil, nil, real)
							if pe then
								plan.placed = plan.placed + 1
								pcall(function()
									pe.set_infinity_pipe_filter{
										name = jname,
										percentage = 0, mode = "at-most",
									}
								end)
							else
								plan.failed = plan.failed + 1
							end
							block(vx, vy)
							local px3 = vx - 1
							if px3 >= 0 and not blocked_set[px3 .. ":" .. vy] then
								put(PIPE, px3 + 0.5, vy + 0.5)
								block(px3, vy)
							end
						else
							plan.skipped_fluids = plan.skipped_fluids + 1
						end
					end
				end
				-- flank infinity pipes (two-fluid recipes), filter preset,
				-- at the flank's corners (chemical plant style)
				if geo.flank then
					local gx = left + mw
					local paired_flanks = geo.fin and geo.fin.opposite_edges
					-- S8b pairing-first (defects 3/4, COMPACT ONLY):
					-- feed ingredient fi at its OWN box's connection row
					-- (protos.conns_at_facing enumerates every input box
					-- at the chosen facing in BOX ORDER - the game's
					-- fi-th ingredient <-> fi-th input box pairing), not
					-- the positional corner pair {r_mach, r_mach+mh-1}.
					-- Gated on cand: classic (cand == nil) keeps the
					-- pre-S8a geo.fin-offset anatomy byte-for-byte - the
					-- conns_at_facing enumeration falls back to the
					-- corner rows whenever it can't serve every fluid,
					-- which moved the EM-plant flank pipes and grew
					-- sw-electromagnetic-science-pack-1.sandbox from
					-- 2500 to 2507 entities (G-HASH canon leak, found
					-- by the s8g-csb full-corpus gate; bisected to
					-- 1db3042's flank hunk).
					local rows_for = { r_mach, r_mach + mh - 1 }
					if geo.fin then
						local pairing = false
						if cand and not paired_flanks then
							local fconns = protos.conns_at_facing(
								prototypes.entity[step.machine],
								geo.fin.facing, "east", "input")
							if fconns
								and #fconns.offsets
								>= #geo.fluid_names then
								-- filter-driven pairing first (compact):
								-- ingredient fi rides the connector row
								-- of the box whose PROTOTYPE FILTER
								-- accepts it (defect 3: the refinery
								-- drinks crude at its FIRST box; box-
								-- order guesses fed the second and left
								-- every refinery dry); no filters -> box
								-- order (the committed pairing-first
								-- behaviour)
								pairing = true
								rows_for = {}
								local acc, allowed = {}, {}
								for oi, off in ipairs(fconns.offsets) do
									acc[oi] = off.accepts
									allowed[oi] = true
								end
								local fpair = cand.fluid_manifold
									and protos.pair_fluid_boxes(
										geo.fluid_names, acc, allowed)
									or nil
								for fi2 = 1, #geo.fluid_names do
									local o = fconns.offsets[fpair
										and fpair[fi2] or fi2]
									rows_for[fi2] = r_mach + o.dy
								end
							end
						end
						if not pairing then
							-- S8i (review item 3): a partial or missing
							-- conns_at_facing result falls back to the
							-- pre-S8 geo.fin.offsets rows (c9a4a00), NOT
							-- the corner pair - a corner supply can
							-- connect the WRONG box; partial offsets
							-- skip the fluids past them exactly as the
							-- old path did (skipped_fluids). Classic
							-- (cand == nil) already took this path per
							-- 6b4f1be; flag-off/failed compact now is
							-- byte-equal to c9a4a00 here too.
							rows_for = {}
							for fi2, off in ipairs(geo.fin.offsets) do
								rows_for[fi2] = r_mach + off.dy
							end
						end
					end
					for fi, fname in ipairs(geo.fluid_names) do
						local py = rows_for[fi]
						if py then
							local west = paired_flanks and geo.fin.offsets[fi].edge == "west"
							fluid_supply(fname, west and left - 1 or gx, py)
						else
							plan.skipped_fluids = plan.skipped_fluids + 1
						end
					end
					if exact then
						-- internal fluids are piped up or down the gap
						exact_rects[#exact_rects + 1] = { gx, r0 - 1, gx + 1, r_out + 3 }
					end
				end
				-- header blocks: the machine's bottom-center connection cell
				-- holds a pipe-to-ground diving under the output belt into the
				-- horizontal header; the output inserter shifts off-center
				local oc = cx
				local out_pole_col = (mw >= 3) and (left + mw - 1)
					or ((mw == 2) and left or nil)
				if geo.catalyst then
					-- the re-pickup sits one cell EAST of the drop (items
					-- flow east into its hand) and must still reach the
					-- machine; shift the drop west if needed and move the
					-- pole off the re-pickup column. On 2-wide machines
					-- (crusher) drop + re-pickup use BOTH machine columns:
					-- the pole takes the pitch gap east of the machine
					-- (step_geometry widens the pitch exactly for this)
					if oc + 1 > left + mw - 1 then oc = math.max(left, oc - 1) end
					out_pole_col = (mw >= 3) and left
						or ((pitch > mw) and (left + mw) or nil)
				end
				if geo.header then
					-- the drop goes under the machine's ACTUAL input
					-- connection column (off-center on wide machines);
					-- inserter and pole take other columns, the pole close
					-- enough to reach the inserter on 5-wide machines
					local fx = left + ((geo.fin and geo.fin.offsets[1].dx)
						or math.floor(mw / 2))
					oc = (mw >= 3) and (left + mw - 1) or left
					if oc == fx then oc = (oc == left) and (left + 1) or left end
					out_pole_col = nil
					for _, c in ipairs({ oc - 1, oc - 2, oc + 1, oc + 2 }) do
						-- round 9 (compact): never the re-pickup's cell (oc + 1
						-- on a catalyst row): pole and inserter both stamped
						-- there (pentapod eggs, geometry.overlaps). No free
						-- column left: the exact pole plan covers the row
						if c >= left and c <= left + mw - 1 and c ~= fx
							and not (compact and geo.catalyst and c == oc + 1) then
							out_pole_col = c
							break
						end
					end
					if geo_ctx.heating and pitch >= mw + 2 and not geo.header_manifold then
						out_pole_col = left + mw
					end
					if geo.header_manifold then
						-- S8b margin-tap variant: the paired box taps the
						-- margin main directly (stamped with the machine)
						-- - no under-belt dive, no per-row header run;
						-- the main is joined at the row tail
						header_dropped = true
					else
						put(PIPE_UG, fx + 0.5, r_outins + 0.5, defines.direction.north)
						block(fx, r_outins)
						put(PIPE_UG, fx + 0.5, r_out + 1 + 0.5, defines.direction.south)
						block(fx, r_out + 1)
					end
				end
				if geo.header2 then
					-- 0.2.2 round 6: both input boxes dive under the
					-- output belt - A surfaces at r_out+1 above its plain
					-- header row, B at r_out+2 inside the A row tunnel,
					-- above its own tap (step_geometry header2)
					local H2 = geo.header2
					local fa, fb = left + H2.a, left + H2.b
					oc = left + H2.oc
					out_pole_col = left + mw
					put(PIPE_UG, fa + 0.5, r_outins + 0.5, defines.direction.north)
					block(fa, r_outins)
					put(PIPE_UG, fa + 0.5, r_out + 1 + 0.5, defines.direction.south)
					block(fa, r_out + 1)
					put(PIPE_UG, fb + 0.5, r_outins + 0.5, defines.direction.north)
					block(fb, r_outins)
					put(PIPE_UG, fb + 0.5, r_out + 2 + 0.5, defines.direction.south)
					block(fb, r_out + 2)
				end
				if geo.header_drop then
					-- S8b south-drop manifold: the paired rotation faces the
					-- fluid product SOUTH; its product boxes drop plain
					-- pipes below the output belt into the product header
					-- row (row tail stamps the run and its termination).
					-- The paired west tap was stamped with the machine.
					if not header_dropped then
						header_dropped = true
						local mproto = prototypes.entity[step.machine]
						local dropf = protos.conns_by_box(mproto,
							(geo.fin and geo.fin.facing) or geo.header_facing
							or defines.direction.north,
							"output") or {}
						for _, off in ipairs(dropf) do
							if off.edge == "south" then
								for ry = r_mach + off.dy + 1, r_out + 2 do
									put(PIPE, left + off.dx + 0.5, ry + 0.5)
									block(left + off.dx, ry)
								end
							end
						end
					end
				end
				if geo.fluid_out then
					-- no output inserter: the product is a fluid. Per
					-- machine, an east RISER of plain pipes connects every
					-- output connection and dives to the export header on
					-- the belt-less output row; fluid ingredients get
					-- filtered infinity pipes at the facing's input
					-- connections (west edge on the chemical plant —
					-- machine 0's land in the margin, blocked, so the
					-- router treats them as obstacles)
					local fo = geo.fluid_out
					if fo.fout then
						local gx = left + mw
						local top = r_mach + mh - 1
						for _, off in ipairs(fo.fout.offsets) do
							top = math.min(top, r_mach + off.dy)
						end
						-- stop above the header row: the header's own
						-- cell continues the connection vertically
						for ry = top, r_out - 1 do
							put(PIPE, gx + 0.5, ry + 0.5)
							block(gx, ry)
						end
					elseif fo.drop then
						-- south-facing output boxes drop straight down
						-- into the header (same stop-above rule; for a
						-- bottom-edge connection this is one cell)
						for _, off in ipairs(fo.drop.offsets) do
							for ry = r_mach + off.dy + 1, r_out - 1 do
								put(PIPE, left + off.dx + 0.5, ry + 0.5)
								block(left + off.dx, ry)
							end
						end
					else
						plan.skipped_fluids = plan.skipped_fluids + 1
					end
					for fi, fname in ipairs(geo.fluid_names) do
						local off = fo.fin and fo.fin.offsets[fi]
						local box = not off and fo.fin_boxes
							and fo.fin_boxes[fi] or nil
						if off or box then
							local px2, py2
							if off then
								px2 = left + off.dx
									+ ((off.dx == 0) and -1 or 1)
								py2 = r_mach + off.dy
							else
								px2 = left + box.dx
									+ (box.edge == "west" and -1 or 1)
								py2 = r_mach + box.dy
							end
							if fo.manifold then
								-- S8b paired manifold (DESIGN 4.6 B3):
								-- ingredient fi feeds its OWN paired
								-- box (conns_by_box order; defect 3:
								-- crude enters the refinery's SECOND
								-- box), every machine gets its own
								-- supply at the connector cell outside
								-- that box (the flank anatomy,
								-- generalized to paired box rows)
								local o2 = off or box
								local tapx = o2 and (left + o2.dx
									+ ((o2.edge == "west") and -1 or 1)) or nil
								local py3 = o2 and (r_mach + o2.dy) or py2
								if tapx and not blocked_set[tapx .. ":" .. py3] then
									fluid_supply(fname, tapx, py3)
								else
									plan.skipped_fluids = plan.skipped_fluids + 1
								end
							elseif externals["fluid/" .. fname] then
								fluid_supply(fname, px2, py2)
							else
								-- INTERNAL fluid: the supply pipe sits in
								-- the west margin, walled in by trunk
								-- belts on dense plans (user's express-
								-- tier build: the piper could not reach
								-- machine 0's water pipe at all). Stamp
								-- an ESCAPE with it: plain pipes bridge
								-- to the block's bottom edge, then a
								-- pipe-to-ground dives under the export
								-- header into the channel row below —
								-- the sink registers THERE, where the
								-- piper has open ground.
								local pe = place(surface, force, PIPE,
									px2 + 0.5, py2 + 0.5, nil, nil, real)
								if pe then plan.placed = plan.placed + 1
								else plan.failed = plan.failed + 1 end
								block(px2, py2)
								for ry = py2 + 1, r_outins - 1 do
									put(PIPE, px2 + 0.5, ry + 0.5)
									block(px2, ry)
								end
								put(PIPE_UG, px2 + 0.5, r_outins + 0.5,
									defines.direction.north)
								block(px2, r_outins)
								put(PIPE_UG, px2 + 0.5, r_out + 1 + 0.5,
									defines.direction.south)
								block(px2, r_out + 1)
								put(PIPE, px2 + 0.5, r_out + 2 + 0.5)
								block(px2, r_out + 2)
								plan.pipe_sinks[#plan.pipe_sinks + 1] =
									{ fluid = fname,
										x = px2, y = r_out + 2 }
								plan.pipes = plan.pipes + 1
							end
						end
					end
				elseif step.kind == "spoil" or geo.seeder then
					-- filtered output: a buffer chest holds aging sources +
					-- spoiled results and only the RESULT may leave; a
					-- seeder machine holds catalyst + byproduct junk and
					-- only the CATALYST may reach the belt
					local e = place(surface, force, inserter,
						oc + 0.5, r_outins + 0.5, IN_DIR, nil, real)
					if e then
						plan.placed = plan.placed + 1
						local result_name = out_product and out_product.name
						pcall(function() e.use_filters = true end)
						pcall(function() e.set_filter(1, { name = result_name }) end)
						pcall(function() e.set_filter(1, result_name) end)
					else
						plan.failed = plan.failed + 1
					end
					block(oc, r_outins)
					slot("out", inserter, oc, r_outins)
				elseif compact and clean_out_items(step, recipe_proto, out_product) then
					-- round 10: a machine fed spoiling items hands the
					-- spoilage to whatever inserter empties it, and spoilage
					-- on a non-spoiling product's belt has no taker: it
					-- jams every row downstream (supercapacitor 0.09, tesla
					-- ammo 0.12, spoilage on the plastic belts). Only the
					-- recipe's own items may leave.
					local e = place(surface, force, inserter,
						oc + 0.5, r_outins + 0.5, IN_DIR, nil, real)
					if e then
						plan.placed = plan.placed + 1
						pcall(function() e.use_filters = true end)
						local fs = 0
						for _, p in pairs(recipe_proto.products) do
							if p.type == "item" then
								fs = fs + 1
								local n2 = p.name
								pcall(function() e.set_filter(fs, { name = n2 }) end)
								pcall(function() e.set_filter(fs, n2) end)
							end
						end
					else
						plan.failed = plan.failed + 1
					end
					block(oc, r_outins)
					slot("out", inserter, oc, r_outins)
				else
					put(inserter, oc + 0.5, r_outins + 0.5, IN_DIR)
					block(oc, r_outins)
					slot("out", inserter, oc, r_outins)
				end
				-- catalyst re-pickup: the loop closes AT the machine — a
				-- REVERSE inserter one cell downstream of the drop lifts the
				-- catalyst share back off the output belt (still fresh; a
				-- long belt loop would let spoiling catalysts die in transit).
				-- FILTERED to the catalyst: partial-catalyst drops also carry
				-- the recipe's real yield (iron ore beside the returned
				-- chunk), which must ride on to the consumers, never
				-- boomerang into the machine
				if geo.catalyst then
					local e = place(surface, force, inserter,
						oc + 1 + 0.5, r_outins + 0.5,
						defines.direction.south, nil, real)
					if e then
						plan.placed = plan.placed + 1
						pcall(function() e.use_filters = true end)
						pcall(function() e.set_filter(1,
							{ name = geo.catalyst.name }) end)
						pcall(function() e.set_filter(1, geo.catalyst.name) end)
					else
						plan.failed = plan.failed + 1
					end
					block(oc + 1, r_outins)
					-- the solver prices the re-pickup at the configured
					-- inserter too (effective_crafts: ips / repick)
					slot("repick", inserter, oc + 1, r_outins)
				end
				-- seeder byproducts (probabilistic bootstrap junk) leave via
				-- a WEST-facing filtered inserter onto a drain stub — they
				-- can never pollute the catalyst belt, and they ride the
				-- spoilage exit belt like every other drain
				local seeder_junk = {}
				if geo.seeder then
					for _, p in pairs(recipe_proto.products) do
						if p.type == "item" and out_product
							and p.name ~= out_product.name then
							seeder_junk[#seeder_junk + 1] = p
						end
					end
				end
				-- byproduct-FREE seeders (fuel kick-starters run clean
				-- deterministic recipes) skip the flank entirely: a
				-- zero-rate stub between machines of a multi-machine
				-- seeder row faces the next machine and can't route
				if geo.seeder and seeder_junk[1] then
					local gx = left + mw
					local e = place(surface, force, inserter,
						gx + 0.5, r_mach + 1 + 0.5, defines.direction.west, nil, real)
					local byp = 0
					if e then
						plan.placed = plan.placed + 1
						pcall(function() e.use_filters = true end)
						for slot, p in ipairs(seeder_junk) do
							pcall(function() e.set_filter(slot, { name = p.name }) end)
							pcall(function() e.set_filter(slot, p.name) end)
							byp = byp + (p.amount or 1) * protos.product_probability(p)
						end
					else
						plan.failed = plan.failed + 1
					end
					block(gx, r_mach + 1)
					put(belt, gx + 1 + 0.5, r_mach + 1 + 0.5, east)
					block(gx + 1, r_mach + 1)
					register_drain(gx + 1, r_mach + 1,
						row_crafts * byp * (1 + step_prod(step, recipe_proto)))
					if exact then
						-- the stub's route climbs or dives through the gap
						exact_rects[#exact_rects + 1] = { gx + 1, r0 - 1, gx + 3, r_out + 3 }
					end
				end
				-- output-row pole on a column the inserters don't use; header
				-- blocks need one per machine (their inserter sits a tile
				-- further from the previous machine's pole)
				-- header/catalyst blocks put extra hardware on the output
				-- row (pipe drops / re-pickups): pole every machine
				local out_pole_every = (geo.header or geo.header2
					or geo.catalyst) and 1 or pole_every
				if pole and out_pole_col and i % out_pole_every == 0 then
					-- the last machine's pole moves to its west column so the
					-- run-out junction zone beside the belt head stays clear
					local opc = out_pole_col
					if i == n - 1 and opc >= left + mw - 1 and mw >= 3
						and not geo.header2 and not (geo_ctx.heating and geo.header) then
						opc = left
					end
					put(pole, opc + 0.5, r_outins + 0.5)
					block(opc, r_outins)
				end
			end

			-- taps sit past the feed poles' reach on even machine counts:
			-- one pole at the block's east end powers both rows' taps.
			-- Placed now, with the machine rows' r_ins occupancy real;
			-- slide east when the preferred cell is a feed inserter
			-- (medium pole reach covers the taps from +1/+2 as well)
			if pole and block_tapped then
				for _, c in ipairs({ block_tapped, block_tapped + 1,
					block_tapped + 2 }) do
					if c < x1 and not blocked_set[c .. ":" .. r_ins] then
						put(pole, c + 0.5, r_ins + 0.5)
						block(c, r_ins)
						break
					end
				end
			end

			if geo.fluid_out then
				-- EXPORT HEADER instead of an output belt: plain pipes
				-- along the output row join every machine's riser and run
				-- into the margin. Never registered as a router flow:
				-- belts don't carry fluids. An INTERMEDIATE fluid (another
				-- step drinks it) registers the header end as a PIPE
				-- SOURCE for the piper — no voider, the consumers are the
				-- drain. A terminal fluid (the target) dead-ends as the
				-- player's hookup (thrusters, tanks), and with EE present
				-- that dead end becomes a VOID infinity pipe (at-most 0%)
				-- so sandbox machines produce forever instead of backing
				-- up against a full main — the fluid twin of the output
				-- voider loaders.
				local internal = fluid_consumed[geo.fluid_out.name]
				-- clamp WEST of the spoilage exit columns (x1-1 / x1-3
				-- plus their side-load approach): a full-width block's
				-- header once ran straight into the exit belt
				local head_right = math.min(right + 2, x1 - 5)
				-- east risers join at the gap column; south DROPS land
				-- inside the machine columns, so the header must start
				-- at machine 0's westmost drop
				local head_left = bx + mw
				if geo.fluid_out.drop then
					for _, off in ipairs(geo.fluid_out.drop.offsets) do
						head_left = math.min(head_left, bx + off.dx)
					end
				end
				for x = head_left, head_right do
					if x == head_right and params.pipe and not internal then
						local pe = place(surface, force, params.pipe,
							x + 0.5, r_out + 0.5, nil, nil, real)
						if pe then
							plan.placed = plan.placed + 1
							pcall(function()
								pe.set_infinity_pipe_filter{
									name = geo.fluid_out.name,
									percentage = 0, mode = "at-most",
								}
							end)
						else
							plan.failed = plan.failed + 1
						end
					else
						put(PIPE, x + 0.5, r_out + 0.5)
					end
					block(x, r_out)
				end
				if internal then
					plan.pipe_sources[#plan.pipe_sources + 1] = {
						fluid = geo.fluid_out.name,
						x = head_right, y = r_out,
					}
				end
				plan.pipes = plan.pipes + 1
			else
			-- output belt + source registration. Cells at or west of the LAST
			-- inserter drop only carry part of the block's production — a
			-- splitter branch there would starve its consumer of the other
			-- machines' output — so everything through the last drop is
			-- port-marked (no branching); only the run-out toward the east
			-- head sees the full flow.
			local drop_off = geo.header and (mw - 1) or math.floor(mw / 2)
			if geo.header2 then drop_off = geo.header2.oc end
			if geo.catalyst and drop_off + 1 > mw - 1 then
				drop_off = math.max(0, drop_off - 1)
			end
			local last_drop = bx + (n - 1) * pitch + drop_off
				+ (geo.catalyst and 1 or 0) -- port through the last re-pickup
			-- two run-out cells into the margin: splitter merges and branches
			-- need straight-fed trunk cells with approachable sides, and the
			-- strip beside the machines is too cramped to guarantee any
			local out_right = math.min(right + 2,
				will_drain and (x1 - 5) or (x1 - 2))
			if head_x then
				out_right = head_x
			end
			-- catalyst blocks reserve the belt tail (west of the first drop)
			-- as a SINK: seeder/priming flow enters there and rides east past
			-- every re-pickup before the surplus continues to the consumers.
			-- (A LOOP-BACK from the main flow into the seeder's tail was
			-- tried here and REMOVED: on paper a trickle sink, physically a
			-- SPLITTER on the trunk that diverts real flow into the priming
			-- network, where bacteria rot standing still and the tail
			-- entries choke saturated catalyst rows. Priming scale comes
			-- from MORE seeder machines instead.)
			-- (partial catalysts have no priming network — no tail reserve)
			local first_src = (geo.catalyst and not geo.catalyst.partial)
				and (bx + drop_off) or bx
			local cells = {}
			if blk and blk.flow == "west" then
				-- S7b (DESIGN 4.5): the output belt flows WEST behind the
				-- machines: run-out bx-2/bx-1 carry the FULL flow (the
				-- branchable trunk, head at bx-2, its front bx-3
				-- reserved), then every cell from the westmost drop east
				-- is port-marked (partial flow, never split). The lower
				-- half of a pair shares this belt (its pass skips the
				-- loop; its lanes come from drop_lane in the pair
				-- registration).
				if part ~= "lower" then
					local port_from = bx + drop_off
					for x = bx - 2, right do
						put(belt, x + 0.5, r_out + 0.5, west_dir)
						block(x, r_out)
						cells[#cells + 1] = { x = x, y = r_out,
							port = (x >= port_from) or nil }
					end
				end
			elseif part ~= "lower" then
				local heat_crossing = {}
				if geo_ctx.heating and geo.header and not geo.header_manifold and mw >= 3 then
					for i = 1, n - 1 do
						local x = bx + i * pitch
						heat_crossing[x - 1], heat_crossing[x], heat_crossing[x + 1] = "input", "gap", "output"
					end
				end
				for x = bx, out_right do
					local crossing = heat_crossing[x]
					belt_with_heat_gap(x, r_out, crossing)
					if x >= first_src and crossing ~= "gap" then
						cells[#cells + 1] = { x = x, y = r_out,
							port = (x <= last_drop) or nil }
					end
				end
			end
			if geo.catalyst and first_src > bx
				and primed["item/" .. geo.catalyst.name] then
				local tail = {}
				for x = bx, first_src - 1 do
					tail[#tail + 1] = { x = x, y = r_out }
				end
				plan.sinks[#plan.sinks + 1] = {
					item = "prime/" .. geo.catalyst.name,
					cells = tail, serve_x = first_src - 1, headon = true,
					order = sink_order(),
					rate = PRIME_RATE }
				tag(plan.sinks[#plan.sinks], "prime")
			end
			if out_key then
				-- the seeder's belt is the PRIMING network: its (main
				-- product) trickle branches to every catalyst row's tail,
				-- never mixing with the main flow's trunk
				local reg_key, src_rate = out_key,
					row_crafts * (out_items
						- (geo.catalyst and geo.catalyst.repick or 0))
				if geo.seeder and out_product and step.prime then
					-- catalyst seeders trickle into the separate PRIMING
					-- network (catalyst tails). FUEL seeders skip this:
					-- their output joins the item's normal flow so the
					-- kick-start nutrients ride the same belts the burner
					-- machines' fuel spurs pick from
					reg_key = "prime/" .. out_product.name
					src_rate = row_crafts * (out_product.amount or 1)
						* protos.product_probability(out_product)
						* (1 + step_prod(step, recipe_proto))
				end
				local fed = false
				if compact and G.flood then
					-- every input this step draws from an UNLIMITED
					-- supply (plain externals or sushi-looped chunks:
					-- raw_ext is the pre-strip map, loop items included)
					-- floods its output lanes; the router gives such
					-- sources dedicated per-source trunks (S4 G-NOREG,
					-- platform thruster)
					for _, ing in ipairs(geo.ings) do
						if raw_ext["item/" .. ing.name] then
							fed = true break
						end
					end
				end
				if co_drain then
					if blk and blk.flow == "west" then
						-- the west belt's head (see the source record below)
						register_drain(bx - 2, r_out, src_rate)
						local dsrc = plan.flows[drains[#drains].key].sources[1]
						dsrc.dir = defines.direction.west
						local ln = drop_lane("west", "north")
						dsrc.lanes = { [ln] = src_rate }
					else
						register_drain(out_right, r_out, src_rate)
					end
				elseif PS then
					-- S6b: the pair caller registers the MERGED source
					-- (both halves' rates on the shared belt, one lane
					-- each); the pass only contributes its rate/fed
					PS.reg_key = reg_key
					PS.rate = (PS.rate or 0) + src_rate
					-- 0.2.2: the pair's capacity (both halves; nil when
					-- either half is not unlimited-fed)
					local pcur = compact and layout.unlimited_cap_rate(step,
						recipe_proto, geo, { cand = true, externals = raw_ext })
					if pcur and reg_key == out_key and PS.cap_ok ~= false then
						PS.cap_rate = (PS.cap_rate or 0) + pcur * n
					else
						PS.cap_ok, PS.cap_rate = false, nil
					end
					if fed then PS.fed = true end
					if part ~= "lower" then
						PS.cells = cells
						PS.head = (blk and blk.flow == "west")
							and { x = bx - 2, y = r_out }
							or { x = out_right, y = r_out }
					end
				else
					local flow = plan.flows[reg_key]
					if not flow then
						flow = { sources = {} }
						plan.flows[reg_key] = flow
					end
					local cur = compact and layout.unlimited_cap_rate(step,
						recipe_proto, geo, { cand = true, externals = raw_ext })
					local src = {
						cells = cells,
						head = { x = out_right, y = r_out },
						rate = src_rate,
						-- 0.2.2: the row's full-speed rate (V14 capacity)
						cap_rate = (cur and reg_key == out_key) and (cur * n) or nil,
						extfed = fed or nil,
						-- 0.2.2 round 4: the row's lane group in its bin
						-- (router: same group as the canonical row = its
						-- lane, the other group = the other lane)
						lane_seg = (reg_key == out_key and lanes
							and lanes[si] and lanes[si][row_i]) or nil,
					}
					if blk and blk.flow == "west" then
						-- S7b (DESIGN 4.5): the west belt's drop
						-- inserters stand north of it; drop_lane is the
						-- single point of truth for the Q9 far-lane rule
						src.dir = defines.direction.west
						src.head = { x = bx - 2, y = r_out }
						local ln = drop_lane("west", "north")
						src.lanes = { [ln] = src_rate }
					end
					flow.sources[#flow.sources + 1] = src
				end
			end

			end

			-- spur drains chain onto ONE collection belt along the
			-- side-load row: sibling stubs on the same row would block
			-- each other's routes to the drain column; a single east-bound
			-- belt picks up every underground exit and leaves one head
			if spur_drains[1] then
				local dy = r_out + 2
				-- clamp west of the drain columns AND their underground
				-- approach (entrance column x1-4 must stay free)
				local dhead = math.min(right + 2, x1 - 5)
				for x = spur_drains[1], dhead do
					put(belt, x + 0.5, dy + 0.5, east)
					block(x, dy)
				end
				register_drain(dhead, dy, 0.5)
			end

			-- horizontal fluid header: a pipe run the width of the block,
			-- T-ing into each machine's vertical drop, with ONE supply point
			-- (infinity pipe when available) at the west end
			local bottom = r_out
			-- the spur-drain collection belt is part of the block (its own
			-- extra row): the channel's side-load row below stays free
			if spur_drains[1] then bottom = r_out + 2 end
			if geo.header and not geo.header_manifold then
				local hy = r_out + 2
				bottom = hy
				for x = bx, right do
					put(PIPE, x + 0.5, hy + 0.5)
					block(x, hy)
				end
				local fname = geo.fluid_names[1]
				if params.pipe or fluid_consumed[fname] then
					fluid_supply(fname, bx - 1, hy)
				else
					plan.pipes = plan.pipes + 1
				end
			end
			if geo.header2 then
				-- 0.2.2 round 6: the two header rows (step_geometry
				-- header2). Row A (r_out+2): plain pipes from bx to the
				-- last A drop, tunnelling past every B drop that lies
				-- before it. Row B (r_out+3): pipe-to-ground pairs, a
				-- plain tap under each B drop, the west end tunnelling
				-- from its supply at bx-2.
				local H2 = geo.header2
				local h1, hb = r_out + 2, r_out + 3
				bottom = hb
				local lastA = bx + (n - 1) * pitch + H2.a
				local hop = {}
				for i2 = 0, n - 1 do
					local xb = bx + i2 * pitch + H2.b
					if xb < lastA then
						hop[xb - 1] = "in"
						hop[xb] = "b"
						hop[xb + 1] = "out"
					end
				end
				for x = bx, lastA do
					local hk = hop[x]
					if hk == "in" then
						put(PIPE_UG, x + 0.5, h1 + 0.5, defines.direction.west)
						block(x, h1)
					elseif hk == "out" then
						put(PIPE_UG, x + 0.5, h1 + 0.5, defines.direction.east)
						block(x, h1)
					elseif hk == nil then
						put(PIPE, x + 0.5, h1 + 0.5)
						block(x, h1)
					end
				end
				fluid_supply(H2.fa, bx - 1, h1)
				block(bx - 1, h1)
				fluid_supply(H2.fb, bx - 2, hb)
				block(bx - 2, hb)
				local prev = bx - 1 -- the west tunnel entrance
				for i2 = 0, n - 1 do
					local xb = bx + i2 * pitch + H2.b
					put(PIPE_UG, prev + 0.5, hb + 0.5, defines.direction.west)
					block(prev, hb)
					put(PIPE_UG, xb - 1 + 0.5, hb + 0.5, defines.direction.east)
					block(xb - 1, hb)
					put(PIPE, xb + 0.5, hb + 0.5)
					block(xb, hb)
					prev = xb + 1
				end
			end
			if geo.header_drop then
				-- S8b south-drop manifold: the product header row below
				-- the output belt runs from the westmost machine's drop
				-- columns east and into the margin, where the plan's
				-- export header picks it up; an INTERMEDIATE product
				-- registers the west end as a pipe sink for the piper
				local internal = fluid_consumed[
					(step.products and step.products[1] and step.products[1].name)
					or geo.fluid_names[1]]
				local hd = r_out + 2
				bottom = hd
				local west_drop = bx + mw
				local mproto = prototypes.entity[step.machine]
				local dropf = protos.conns_by_box(mproto,
					(geo.fin and geo.fin.facing) or geo.header_facing
					or defines.direction.north,
					"output") or {}
				for _, off in ipairs(dropf) do
					if off.edge == "south" then
						west_drop = math.min(west_drop, bx + off.dx)
					end
				end
				for x = west_drop, right do
					put(PIPE, x + 0.5, hd + 0.5)
					block(x, hd)
				end
				for x = bx - 1, west_drop - 1 do
					if not blocked_set[x .. ":" .. hd] then
						put(PIPE, x + 0.5, hd + 0.5)
						block(x, hd)
					end
				end
				if internal then
					plan.pipe_sinks[#plan.pipe_sinks + 1] =
						{ fluid = (step.products and step.products[1]
							and step.products[1].name) or geo.fluid_names[1],
							x = bx - 1, y = hd }
				end
			end
			return bottom, r_ins, r_outins, right
		end

		while remaining > 0 do
			row_i = row_i + 1
			local n = row_sizes[row_i] or math.min(per_row, remaining)
			if not compact then y = y + spur_channel(geo, externals, n, #row_sizes) end
			local r0 = y
			local blk, ps_mark
			if compact then
				blk_i = blk_i + 1
				blk = G.blocks[blk_i]
				if not blk or blk.si ~= si or blk.rows[1] ~= n
					or r0 ~= y0 + blk.y then
					plan.geometry_mismatch = plan.geometry_mismatch + 1
					-- S11 debug: the DI identity miss verbatim (a
					-- STRING field: scalars() copies it into the record)
					if blk and blk.kind == "di" then
						plan.di_dbg = (plan.di_dbg or "")
							.. "id si=" .. tostring(si) .. " n=" .. tostring(n)
							.. " r0=" .. tostring(r0) .. " y0=" .. tostring(y0)
							.. " blk.si=" .. tostring(blk.si)
							.. " blk.y=" .. tostring(blk.y)
							.. " blk.h=" .. tostring(blk.h)
							.. " blk.n=" .. tostring(blk.rows[1]) .. ";"
					end
				end
				ps_mark = #plan.pipe_sinks
			end
			if blk and blk.kind == "di" then
				-- S11 (DESIGN 4.7, C5): the fused group band `P d C d P`.
				-- One block row = n GROUP UNITS (P + C pair each, equal
				-- counts is eligibility). Rows top-down (P's far row is
				-- excluded by di_pair's guards, so the two members share
				-- the classic row skeleton): r0+1 = P's near belt over
				-- P's columns | C's output belt over C's columns (each
				-- a contiguous run with its head-on tail at bx, the
				-- same anatomy classic prices); r0+2 = P's feed-row
				-- inserters at P's centre columns | C's output-row
				-- inserters at C's centres (south-facing: pickup side =
				-- the machine's top row, drop north onto the output
				-- belt); the mh machine rows with the d-column stacks
				-- (k = mh machine-adjacent inserters per flank, each
				-- FILTERED to the absorbed item, direction = pickup
				-- side: the west d faces west into P, the trailing d
				-- faces east into the next P; the row-end C's trailing
				-- stack serves nothing, the capacity gate priced that
				-- honestly at k not 2k); then C's classic lower half
				-- (feed row, near belt, far belt when c_two - the
				-- long-handed inserter bridges the two rows exactly as
				-- the mirrored pair's lower half does). P has NO output
				-- hardware: its product leaves through the d columns
				-- (full_output on P is expected, DESIGN 8 S11 gate);
				-- the absorbed item rides no belt, sink or trunk at
				-- all - the cable/belt blocks between the steps are
				-- deleted (DESIGN 11).
				local dg = blk.di
				local P = params.steps[dg.si_p]
				local pgeo = G and G.geos and G.geos[dg.si_p]
				local mwg, mhg, pitch_g = dg.mw, dg.mh, dg.pitch
				local r_pn = r0          -- P near belt | C output belt
				local r_ins = r0 + 1     -- P feeds | C output inserters
				local r_mach = r0 + 2
				local r_cins = r_mach + mhg
				local r_cnear = r_cins + 1
				local r_cfar = dg.c_two and (r_cins + 2) or nil
				local right = bx + n * pitch_g - 1
				-- machine rows first: the machines themselves (no
				-- recipe preset on sandboxes, classic rule)
				for j = 0, n - 1 do
					local ux = bx + j * pitch_g
					for my = r_mach, r_mach + mhg - 1 do
						for mx = ux, ux + mwg - 1 do block(mx, my) end
						for mx = ux + mwg + 1, ux + 2 * mwg do
							block(mx, my)
						end
					end
					put(P.machine, ux + mwg / 2, r_mach + mhg / 2,
						defines.direction.north,
						P.kind ~= "spoil" and P.recipe or nil)
					put(step.machine, ux + mwg + 1 + mwg / 2,
						r_mach + mhg / 2, defines.direction.north,
						step.kind ~= "spoil" and step.recipe or nil)
				end
				-- P's near belt: one contiguous run bx..last P pickup
				-- (head-on tail at bx, priced full-capacity like every
				-- classic near row); P's single belt ingredient
				-- (gp.two excluded by eligibility, so ing_items[1]
				-- only - P's own geometry list, NOT C's)
				local p_ing = pgeo and pgeo.ings[1]
				local p_near_cells = {}
				local p_last = bx + math.floor(mwg / 2)
				if p_ing then
					for x = bx, p_last do
						put(belt, x + 0.5, r_pn + 0.5, east)
						block(x, r_pn)
						p_near_cells[#p_near_cells + 1] =
							{ x = x, y = r_pn }
					end
					plan.sinks[#plan.sinks + 1] = {
						item = "item/" .. p_ing.name,
						cells = p_near_cells,
						serve_x = bx + math.floor(mwg / 2),
						headon = true, order = sink_order(),
						rate = (P.crafts_per_sec
							/ math.max(1, P.count)) * n
							* p_ing.amount }
					tag(plan.sinks[#plan.sinks], "near")
				end
				-- C's output belt: contiguous from the first d column
				-- east (items enter only via C's output inserters; no
				-- head-on feed needed - every classic output belt is
				-- source-only). The classic head sizing is kept
				-- EXACTLY (head_x override, clamped only by the row
				-- bound): shortening it re-shaped the router's branch
				-- choices and halved the drain of an externally-
				-- targeted C output (s11-live17/19/21: sw-poison-
				-- capsule sandbox C working 0.258 < 0.5). It must
				-- additionally reach under the last unit's drop tile
				-- (ccx + drop_off): head_x is sized for CLASSIC pitch
				-- and falls short of the band's wider spacing, wedging
				-- the d columns at waiting_for_space_in_destination
				-- (s11-live1..15: C's output buffer filled after one
				-- craft, full_output, whole plan starved)
				local drop_off = math.floor(mwg / 2)
				-- port boundary at the CLASSIC formula (pre-fix rule:
				-- moving it one cell east re-marked router branch
				-- points and flipped |D1 arm selection on marginal
				-- margins - s11-live17/19/21/22: sw-poison-capsule
				-- sandbox C working 0.258 < 0.5)
				local last_drop = bx + (n - 1) * pitch_g + mwg
				local out_right = math.min(right + 2, x1 - 2)
				if head_x then out_right = head_x end
				local need = last_drop + 1 + drop_off
				-- S11 fix round (MINOR-3): the x1-2 margin bound
				-- applies to the EXTEND too. Provably inert on the
				-- corpus: need <= last_drop + 1 + floor(mwg/2) <=
				-- right = bx + n*pitch_g - 1 (floor(mwg/2) <= mwg),
				-- and the fused winners' geometry reserves east >= 3
				-- (every |D1 winner record in s11w-eswp: east in
				-- {3,4}) so need <= x1-3. Where the band genuinely
				-- does not fit, the belt stops at the margin edge -
				-- the classic rule; it never spills past x1-2 like
				-- the head_x override alone once did (cf774e4:
				-- sw-poison-capsule sandbox C working 0.258 < 0.5
				-- when the boundary moved; that case's need sits far
				-- inside the margin, the truncation was head_x, not
				-- this clamp)
				if need > out_right then
					out_right = math.min(need, x1 - 2)
				end
				local out_cells = {}
				local d0 = bx + mwg
				-- port-marking follows the classic rule exactly: the
				-- cells under the drops (where items can enter the
				-- belt) are ports, the tail past the last drop is
				-- transit-only. Marking ALL cells ports re-shaped the
				-- router's branch choices and halved the drain rate
				-- of an externally-targeted C output (s11-live17/19:
				-- sw-poison-capsule sandbox C working 0.258 < 0.5)
				for x = d0, out_right do
					put(belt, x + 0.5, r_pn + 0.5, east)
					block(x, r_pn)
					out_cells[#out_cells + 1] = { x = x, y = r_pn,
						port = (x <= last_drop) or nil }
				end
				-- C's lower half: near (and far) feed belts, contiguous
				-- runs from bx under the free P columns (head-on tail)
				local function di_input_row(item_name, r, last_pick,
						amount, headon, cings_i)
					local item_key = "item/" .. item_name
					if externals[item_key] and not loader_name then
						return item_name
					end
					local cells = {}
					for x = bx, last_pick do
						put(belt, x + 0.5, r + 0.5, east)
						block(x, r)
						cells[#cells + 1] = { x = x, y = r }
					end
					if externals[item_key] then
						input_loader(item_name, r, last_pick, step.crafts_per_sec / math.max(1, eff_count) * n * amount)
					else
						plan.sinks[#plan.sinks + 1] = { item = item_key,
							cells = cells,
							serve_x = bx + mwg + 1
								+ (headon and drop_off or 0),
							headon = headon or nil,
							order = sink_order(),
							rate = (step.crafts_per_sec
								/ math.max(1, eff_count)) * n
								* amount }
						tag(plan.sinks[#plan.sinks],
							headon and "near" or "far")
					end
					return nil
				end
				local c_near_ext, c_far_ext
				if dg.cings[1] then
					c_near_ext = di_input_row(dg.cings[1].name, r_cnear,
						bx + (n - 1) * pitch_g + mwg + 1 + drop_off,
						dg.cings[1].amount, true)
				end
				if dg.c_two and dg.cings[2] then
					c_far_ext = di_input_row(dg.cings[2].name, r_cfar,
						bx + (n - 1) * pitch_g + mwg + 1,
						dg.cings[2].amount)
				end
				-- inserters + poles, per unit
				-- S11 fix round (MINOR-4): per-band filter success;
				-- the d stacks' pcall results land here and the value
				-- rides the di_groups record (anatomy.audit fails the
				-- audit when it is false)
				local di_filters_ok = true
				-- S12 fix round (evidence-audit A): d_nm/d_binfo are
				-- decided once per band (loop-invariant: dg.bulk, the
				-- demote rung and bulk_ctx are fixed for the band),
				-- but the di_groups record below reads d_nm OUTSIDE
				-- this loop - declared inside, it was always nil at
				-- the record site, so the group's bulk field NEVER
				-- rode (the audit trail the re-gate exists for).
				-- Declaration hoisted; the decision itself stays at
				-- its stamp site below.
				local d_nm, d_binfo
				for j = 0, n - 1 do
					local ux = bx + j * pitch_g
					local pcx = ux + math.floor(mwg / 2)
					local ccx = ux + mwg + 1 + math.floor(mwg / 2)
					local clx = ux + mwg + 1
					if c_near_ext then
						supply_chest(c_near_ext, ccx, r_cnear)
					end
					if c_far_ext then
						supply_chest(c_far_ext, clx, r_cfar)
					end
					-- P's feed inserter (near only; far excluded).
					-- S12: bulk-eligible like the classic near slot -
					-- one P machine's ingredient-1 flow is the demand;
					-- a chest-fed feed keeps the configured class.
					-- S12 fix round: thread the chest-fed condition
					-- instead of hardcoding false, exactly the C
					-- feed's pattern below (and the classic row's
					-- bulk_for(bneed, near_ext)): a chest-fed feed
					-- picks from a CHEST, not the belt the probe
					-- measured, so it keeps the configured class.
					-- di_pair already rejects external-P bands at
					-- scan time, so this is parity/honesty - inert
					-- on the corpus, live if the scan ctx and the
					-- stamp externals ever diverge.
					if p_ing then
						local p_near_ext = (not loader_name)
							and externals["item/" .. p_ing.name]
						local bn, binfo = bulk_for(
							(P.crafts_per_sec / math.max(1, P.count))
								* p_ing.amount, p_near_ext ~= nil)
						put(bn or inserter, pcx + 0.5, r_ins + 0.5,
							defines.direction.north)
						block(pcx, r_ins)
						slot("near", bn or inserter, pcx, r_ins, nil,
							binfo)
					end
					-- C's feed inserters (lower half: south-facing,
					-- pickup side = the belts below). S12: bulk on the
					-- near one (belt-fed demand); the far row stays the
					-- long-handed bridge (reach-2 needed, DESIGN).
					if dg.cings[1] then
						local bn, binfo = bulk_for(
							dg.cpm_c * dg.cings[1].amount,
							c_near_ext ~= nil)
						put(bn or inserter, ccx + 0.5, r_cins + 0.5,
							defines.direction.south)
						block(ccx, r_cins)
						slot("near", bn or inserter, ccx, r_cins, nil,
							binfo)
					end
					if dg.c_two and dg.cings[2] then
						put(LONG_INSERTER, clx + 0.5, r_cins + 0.5,
							defines.direction.south)
						block(clx, r_cins)
						slot("far", LONG_INSERTER, clx, r_cins)
					end
					-- C's output inserter (south-facing pickup from the
					-- machine's top row, drop north onto the belt row)
					put(inserter, ccx + 0.5, r_ins + 0.5,
						defines.direction.south)
					block(ccx, r_ins)
					slot("out", inserter, ccx, r_ins)
					-- the d-column DI stacks: k = mh per flank, one
					-- per machine row, filtered to the absorbed item;
					-- the trailing stack of the LAST unit is skipped
					-- (no P east of it - the honest k the gate used)
					local stacks = { { x = ux + mwg, dir = west_dir } }
					if j < n - 1 then
						stacks[2] = { x = ux + pitch_g - 1,
							dir = east }
					end
					-- S11 fix round (MINOR-4): the pcall results are
					-- recorded per band (di_filters_ok): the swallowed
					-- failures used to be invisible, so a band whose d
					-- stacks never got their filters moved whatever
					-- reached the pickup side. anatomy.audit fails the
					-- audit when the record says false.
					-- S12: a group whose configured-class capacity gate
					-- FAILED and the bulk re-gate passed (dg.bulk)
					-- stamps the d stacks with the bulk class - each
					-- stack inserter's certified demand is the absorbed
					-- flow over the k inserters the gate guaranteed
					-- (need_c/k); the re-gate covered exactly that rate
					-- x DERATE.bulk, so qualification holds per stack.
					-- S12 fix round: the per-step bulk rung must
					-- reach the d stacks too - cand.demote[si].bulk
					-- (compact.repair's "bulk off si" for this
					-- band's consumer step) strips the di-band bulk
					-- exactly like bulk_for consults it for the
					-- classic row. The band stamps under cur_si ==
					-- the consumer's si (the si loop owns the block),
					-- so demote[cur_si] is the right index here.
					-- (d_nm/d_binfo declared above the unit loop -
					-- the record site reads them)
					if dg.bulk and not (cand and cand.demote
							and cand.demote[cur_si]
							and cand.demote[cur_si].bulk) then
						d_nm = bulk_ctx and bulk_ctx.name
						if d_nm then
							plan.bulk_info = plan.bulk_info or {
								name = bulk_ctx.name,
								ips = bulk_ctx.ips,
								derate = bulk_derate(),
								bonus = bulk_ctx.bonus }
							d_binfo = {
								need = dg.cpm_c * dg.a_abs / dg.k,
								bonus = bulk_ctx.bonus,
								derate = bulk_derate() }
						else
							-- no bulk class facts at stamp time after
							-- the gate passed on them: conservative
							-- fallback, configured class (audit still
							-- checks the modelled configured rate)
							dg.bulk_fallback = true
						end
					end
					for _, st in ipairs(stacks) do
						for rj = 0, dg.k - 1 do
							local e = place(surface, force,
								d_nm or inserter,
								st.x + 0.5,
								r_mach + rj + 0.5, st.dir, nil, real)
							if e then
								plan.placed = plan.placed + 1
								local ok_uf = pcall(function()
									e.use_filters = true end)
								local ok_ft = pcall(function()
									e.set_filter(1,
										{ name = dg.item }) end)
								local ok_fs = pcall(function()
									e.set_filter(1, dg.item) end)
								if not (ok_uf and (ok_ft or ok_fs)) then
									di_filters_ok = false
								end
							else
								plan.failed = plan.failed + 1
							end
							block(st.x, r_mach + rj)
							slot("di", d_nm or inserter, st.x,
								r_mach + rj, nil, d_binfo)
						end
					end
					-- power: feed-row poles (classic cadence) plus one
					-- pole per unit at the west d column on C's feed
					-- row - it reaches the d stacks (<= mh rows up)
					local pole_every = (pitch_g >= 5) and 1 or 2
					if pole and (j + 1) % pole_every == 0 then
						local px2 = pcx
						if not blocked_set[px2 .. ":" .. r_ins] then
							put(pole, px2 + 0.5, r_ins + 0.5)
							block(px2, r_ins)
						end
						local px3 = ccx
						if not blocked_set[px3 .. ":" .. r_cins] then
							put(pole, px3 + 0.5, r_cins + 0.5)
							block(px3, r_cins)
						end
					end
					local pd = ux + mwg
					if pole and not blocked_set[pd .. ":" .. r_cins] then
						put(pole, pd + 0.5, r_cins + 0.5)
						block(pd, r_cins)
					end
				end
				-- C's product source (the absorbed item never appears:
				-- no sink, no trunk - fuse_di deleted its blocks)
				if out_key then
					local flow = plan.flows[out_key]
					if not flow then
						flow = { sources = {} }
						plan.flows[out_key] = flow
					end
					flow.sources[#flow.sources + 1] = {
						cells = out_cells,
						head = { x = out_right, y = r_pn },
						rate = (step.crafts_per_sec
							/ math.max(1, eff_count)) * n * out_items,
					}
				end
				-- the group record (contract 4: per-step di decisions,
				-- P/C indices, k, inserter cells)
				plan.di_groups = plan.di_groups or {}
				local dcols = {}
				for j = 0, n - 1 do
					dcols[#dcols + 1] = { x = bx + j * pitch_g + mwg,
						y0 = r_mach, k = dg.k }
					if j < n - 1 then
						dcols[#dcols + 1] = {
							x = bx + j * pitch_g + pitch_g - 1,
							y0 = r_mach, k = dg.k }
					end
				end
				plan.di_groups[#plan.di_groups + 1] = {
					si_c = si, si_p = dg.si_p, item = dg.item,
					amount = dg.a_abs, k = dg.k, n = n, y = r0,
					dcols = dcols,
					-- S11 fix round (MINOR-4): the d stacks' filter
					-- application succeeded on every stack (false =
					-- some pcall failed; anatomy.audit fails the audit)
					filters_ok = di_filters_ok,
					-- S12: the d stacks' stamped class (nil = the
					-- configured inserter; true-class name rides when
					-- the bulk re-gate admitted the group - the
					-- record shows WHAT was stamped, review NIT-3
					-- lineage for the di band)
					bulk = dg.bulk and (d_nm or nil) or nil,
					-- the band's P-side feed (anatomy.audit models the
					-- near row from it: the whole group records under
					-- the consumer's si)
					p_ing = pgeo and pgeo.ings[1] }
				local bottom = dg.c_two and (r_cins + 2) or r_cnear
				if compact then
					if bottom ~= y0 + blk.y + blk.h - 1 then
						plan.geometry_mismatch =
							plan.geometry_mismatch + 1
						plan.di_dbg = (plan.di_dbg or "")
							.. "bot si=" .. tostring(si) .. " n=" .. tostring(n)
							.. " bottom=" .. tostring(bottom)
							.. " exp=" .. tostring(y0 + blk.y + blk.h - 1)
							.. " r0=" .. tostring(r0) .. " y0=" .. tostring(y0)
							.. " blk.y=" .. tostring(blk.y)
							.. " blk.h=" .. tostring(blk.h) .. ";"
					end
					last_bottom = bottom
					y = bottom + 1 + (blk.c_below or CHANNEL)
				else
					y = bottom + 1 + channel
				end
				row_blocks[#row_blocks + 1] = { right = right,
					channel_y = bottom + 1 }
				if compact then
					row_blocks[#row_blocks].c = blk.c_below
					for jj = ps_mark + 1, #plan.pipe_sinks do
						plan.pipe_sinks[jj].blk = blk_i
					end
				end
				remaining = remaining - n
			elseif blk and blk.kind == "pair" then
				-- S6b (DESIGN 4.4): mirrored pair - the upper half stamps
				-- classically; the lower half mirrors below the SHARED
				-- output belt (south-facing inserters both rows of it).
				-- One merged source carries both halves' rates, one lane
				-- each (the belt's two transport lines).
				local pb = blk.rows[2]
				if not pb or pb ~= row_sizes[row_i + 1] then
					plan.geometry_mismatch = plan.geometry_mismatch + 1
				end
				local PS = {}
				local bottom, r_ins, r_outins, right =
					stamp_row(n, r0, "upper", INSERTER_DIR, blk, ps_mark, PS)
				local rate_u = PS.rate or 0
				local lb, lins, loutins, lright =
					stamp_row(pb or n, r0, "lower",
						defines.direction.south, blk, ps_mark, PS)
				-- the pair's lowest stamped row: the lower feed belt row
				-- (pairable: one input, no far row, so r_ins + 1; S8a: a
				-- spur pair's lower half mirrors the far row too)
				bottom = lins + (geo.two and 2 or 1)
				if PS.reg_key then
					local flow = plan.flows[PS.reg_key]
					if not flow then
						flow = { sources = {} }
						plan.flows[PS.reg_key] = flow
					end
					-- ports through BOTH halves' drops: the upper pass's
					-- marking (its own last drop) already covers every lower
					-- drop when the upper row is at least as long; widen
					-- only, never unmark - an unbalanced pair {2,1} must
					-- keep the upper second machine's drop a port (live
					-- gate find: truncating at the LOWER row's last drop
					-- left that drop unbranched: output_full 0.077,
					-- crafts x0.922). A west belt marks ports from
					-- bx+drop_off east already (its stamp loop); the
					-- widen there would port-mark the west run-out.
					local last_drop = bx + ((pb or n) - 1) * pitch
						+ math.floor(mw / 2)
					if not (blk.flow == "west") then
						for _, c in ipairs(PS.cells) do
							if c.x <= last_drop then c.port = true end
						end
					end
					local dir_name = (blk.flow == "west") and "west" or "east"
					-- the upper half's drop inserter stands NORTH of the
					-- shared belt, the lower half's SOUTH (in both flow
					-- directions); drop_lane is the single point of truth
					-- for which transport line each fills (measured:
					-- green-45 harness fills - east upper -> line 2,
					-- east lower -> line 1; the Q9 probe mirrors it for
					-- west). DESIGN 4.4: L = lower (east).
					local lower_rate = (PS.rate or 0) - rate_u
					local lanes = {}
					lanes[drop_lane(dir_name, "north")] = rate_u
					lanes[drop_lane(dir_name, "south")] = lower_rate
					local src = {
						cells = PS.cells, head = PS.head,
						rate = PS.rate,
						lanes = lanes,
						-- DESIGN 4.4 rule 1 (pair-trunk) reserves an
						-- exclusive bin in the router; rule 2 (light
						-- segment) side-loads (S6c, review finding 1)
						pair_rule = blk.rule,
						extfed = PS.fed or nil,
						cap_rate = PS.cap_rate,
					}
					if blk.flow == "west" then
						src.dir = defines.direction.west
					end
					flow.sources[#flow.sources + 1] = src
				end
				if compact then
					if bottom ~= y0 + blk.y + blk.h - 1 then
						plan.geometry_mismatch = plan.geometry_mismatch + 1
					end
					last_bottom = bottom
					y = bottom + 1 + (blk.c_below or CHANNEL)
				else
					y = bottom + 1 + channel
				end
				right = math.max(right, lright)
				row_blocks[#row_blocks + 1] = { right = right,
					channel_y = bottom + 1 }
				if compact then
					row_blocks[#row_blocks].c = blk.c_below
					exact_blocks[#exact_blocks + 1] = { r0 = r0,
						r_ins = r_ins, r_outins = r_outins,
						bottom = bottom, right = right }
					exact_blocks[#exact_blocks + 1] = { r0 = r0,
						r_ins = lins, r_outins = loutins,
						bottom = bottom, right = lright }
					for j = ps_mark + 1, #plan.pipe_sinks do
						plan.pipe_sinks[j].blk = blk_i
					end
				end
				remaining = remaining - n - (pb or n)
				row_i = row_i + 1
			else
			local bottom, r_ins, r_outins, right =
				stamp_row(n, r0, "single", INSERTER_DIR, blk, ps_mark)

			if compact then
				-- the block ends exactly where G says (invariant 3), then
				-- G's channel below it
				if not blk or bottom ~= y0 + blk.y + blk.h - 1 then
					plan.geometry_mismatch = plan.geometry_mismatch + 1
					plan.di_dbg = (plan.di_dbg or "")
						.. "sng si=" .. tostring(si) .. " n=" .. tostring(n)
						.. " bottom=" .. tostring(bottom)
						.. " exp=" .. tostring(blk and (y0 + blk.y + blk.h - 1))
						.. " kind=" .. tostring(blk and blk.kind) .. ";"
				end
				last_bottom = bottom
				y = bottom + 1 + (blk and blk.c_below or CHANNEL)
			else
			y = bottom + 1 + channel
			end
			-- channel pole row placed after the loop, once the width of the
			-- block below is known; lower channel row stays free for side-loads
			row_blocks[#row_blocks + 1] = { right = right, channel_y = bottom + 1 }
			if compact then
				-- the channel rows below (a B1 boundary may have none), the
				-- block's rows for exact_poles, its pipe sinks' block tag
				row_blocks[#row_blocks].c = blk and blk.c_below
				exact_blocks[#exact_blocks + 1] = { r0 = r0, r_ins = r_ins,
					r_outins = r_outins, bottom = bottom, right = right }
				for j = ps_mark + 1, #plan.pipe_sinks do
					plan.pipe_sinks[j].blk = blk_i
				end
			end
			remaining = remaining - n
			end
		end
	end
	if compact and (blk_i ~= #G.blocks or y ~= y0 + G.y_end) then
		plan.geometry_mismatch = plan.geometry_mismatch + 1
		plan.di_dbg = (plan.di_dbg or "")
			.. "fin blk_i=" .. tostring(blk_i) .. " nblk="
			.. tostring(#G.blocks) .. " y=" .. tostring(y) .. " yend="
			.. tostring(y0 + G.y_end) .. ";"
	end

	-- SPOILAGE EXIT BELT: every drain tap routes here; the head dead-ends
	-- toward the factory's south-east edge — the player connects it to a
	-- heating tower, chest or spoilage bus (spoilage is a resource too)
	if plan.taps > 0 then
		-- Stamped drain COLUMNS down the east edge: every tap side-loads
		-- into one with a short hop instead of each drain claiming its own
		-- vertical corridor (16 taps once ate the whole margin and starved
		-- product routing). The bottom cell dead-ends at the factory's
		-- south-east corner — the player's hookup.
		--
		-- TWIN columns when there is more than one drain: a side-load fills
		-- the lane NEAREST its entry side, and every tap lives WEST of the
		-- exit, so a single column carried all spoilage on its west lane —
		-- half the exit's capacity, user-visible as items hugging one side.
		-- Odd drains instead sink on an EAST collector column: their routes
		-- hop UNDER the exit column (the gap column between the two stays
		-- free for the underground exits), and the collector's bottom turn
		-- side-loads the exit column from its EAST side — the east lane.
		-- (the exit's end: two rows below the last block's bottom)
		local ey = (compact and last_bottom) and (last_bottom + 2)
			or (y - CHANNEL + 1)
		local twin = #drains >= 2
		local dx3 = twin and (x1 - 3) or (x1 - 2)
		local south = defines.direction.south
		local cells = {}
		-- with a loader mod the column's last cell is a CONSUMING infinity
		-- loader: excess spoilage vanishes instead of piling at the corner
		-- (sandbox observation, same gate as every other loader). Real
		-- games keep the bare dead end as the player's disposal hookup.
		local last_belt = ey
		if not loader_name or loader_name == belt then plan.drain_exit = {x = dx3, y = ey} end
		if loader_name then
			last_belt = ey - 1
			local e = place(surface, force, loader_name, dx3 + 0.5,
				ey + 0.5, south, nil, real, "input")
			if e then
				plan.placed = plan.placed + 1
			else
				plan.failed = plan.failed + 1
			end
			block(dx3, ey)
			plan.loaders = plan.loaders + 1
		end
		-- the columns' top: classic y0 + 2 (the first block's first row).
		-- A12 (compact exit_from_tap): one row above the topmost drain
		-- source, so the rows above it stay free for routing
		local top_y = y0 + 2
		if compact and cand.exit_from_tap then
			local ymin
			for _, d in ipairs(drains) do
				local fl = plan.flows[d.key]
				local src = fl and fl.sources[1]
				if src and src.head and (not ymin or src.head.y < ymin) then
					ymin = src.head.y
				end
			end
			if ymin then top_y = math.max(top_y, ymin - 1) end
		end
		for py = top_y, last_belt do
			put(belt, dx3 + 0.5, py + 0.5, south)
			block(dx3, py)
			cells[#cells + 1] = { x = dx3, y = py }
		end
		local cells2
		if twin then
			cells2 = {}
			local cx2 = x1 - 1
			for py = top_y, ey - 2 do
				put(belt, cx2 + 0.5, py + 0.5, south)
				block(cx2, py)
				cells2[#cells2 + 1] = { x = cx2, y = py }
			end
			-- bottom turn: two west-facing cells deliver the collector's
			-- flow into the exit column's EAST lane
			local wd = defines.direction.west
			put(belt, cx2 + 0.5, (ey - 1) + 0.5, wd)
			block(cx2, ey - 1)
			put(belt, (x1 - 2) + 0.5, (ey - 1) + 0.5, wd)
			block(x1 - 2, ey - 1)
		end
		-- registered LAST: product flows claim margin space first; each
		-- drain is its own low-rate flow side-loading anywhere on its
		-- column, alternating west exit / east collector
		for i, d in ipairs(drains) do
			local c2 = twin and (i % 2 == 0)
			-- a stub parked directly beside the WEST exit column can
			-- never reach the east collector (its only open front IS
			-- the exit belt): reachability beats lane alternation
			local src = plan.flows[d.key]
				and plan.flows[d.key].sources[1]
			if c2 and src and src.head and src.head.x >= dx3 - 1 then
				c2 = false
			end
			plan.sinks[#plan.sinks + 1] = { item = d.key,
				cells = c2 and cells2 or cells,
				serve_x = c2 and (x1 - 1) or dx3,
				order = 1e9 + i,
				rate = d.rate }
			tag(plan.sinks[#plan.sinks], "drain", d.blk)
		end
		y = ey + 1 + CHANNEL
	end
	-- one past the last row the stamp used (the drain exit's end, else the
	-- last block's bottom): classic writes it `y - CHANNEL`
	local y_used = y - CHANNEL
	if compact and last_bottom then
		y_used = (plan.taps > 0) and (last_bottom + 3) or (last_bottom + 1)
	end

	if exact then
		-- compact exact poles: the block poles plus exactly the fill-ins and
		-- relays the grid needs (layout.exact_poles)
		plan.pole_plan = exact_poles(layout.exact_ctx{ surface = surface,
			force = force, area = area, pole = pole, plan = plan, bx = bx,
			blocked = blocked_set, avoid_cols = pole_avoid, rects = exact_rects,
			blocks = exact_blocks,
			put = function(x, y)
				if not surface.can_place_entity{ name = pole,
					position = { x + 0.5, y + 0.5 }, force = force } then
					return false
				end
				put(pole, x + 0.5, y + 0.5)
				block(x, y)
				return true
			end })
	elseif compact and cand.poles == "lattice" and pole then
		-- a lattice pole (S5's P3 variant; DESIGN.md 4.6 S8c): one pole
		-- column at left + min(mw-1, 3), rows on the stride
		-- pitch * max(1, floor((2s+1)/pitch)) with s the pole's wire
		-- reach: the column wires itself across every stride and feeds
		-- everything inside supply area (verify's power group judges the
		-- plans too wide for one column; the polish variant is dropped
		-- when it fails)
		local _, reach = pole_stats(pole)
		local pitch, mwm = math.huge, math.huge
		for _, geo in ipairs(G.geos) do
			if geo.pitch and geo.pitch < pitch then pitch = geo.pitch end
			if geo.mw and geo.mw < mwm then mwm = geo.mw end
		end
		if pitch == math.huge then pitch = 1 end
		if mwm == math.huge then mwm = 3 end
		local stride = pitch * math.max(1, math.floor((2 * reach + 1) / pitch))
		local lx = x0 + math.min(mwm - 1, 3)
		for py = y0, y_used, stride do
			-- same rule as pole_row: keep the lattice column off any
			-- track column the flow rides
			local tr = plan.trackx and plan.trackx[lx]
			if not (tr and py >= tr.lo and py <= tr.hi)
				and not blocked_set[lx .. ":" .. py] and py < y1 then
				put(pole, lx + 0.5, py + 0.5)
				block(lx, py)
			end
		end
	else
	-- channel pole rows, spanning only the wider of the two adjacent blocks
	-- (compact: never into a B1 boundary that has no rows)
	if row_blocks[1] and not (compact and G.top == 0) then
		pole_row(y0, row_blocks[1].right) -- top channel serves the first block
	end
	for i, b in ipairs(row_blocks) do
		local below = row_blocks[i + 1]
		if not (compact and b.c == 0) then
		pole_row(b.channel_y, math.max(b.right, below and below.right or 0))
		end
	end

	-- far-left pole column ties the channel rows into one grid (compact:
	-- only on cells the stamp left free, a narrow west margin may hold an
	-- input loader there, and inside the area: a B1 area ends at the last
	-- boundary, where y_used may be the row past it)
	if pole then
		for py = y0, y_used, POLE_SPACING do
			if not (compact and (blocked_set[x0 .. ":" .. py] or py >= y1)) then
			put(pole, x0 + 0.5, py + 0.5)
			block(x0, py)
			end
		end
	end
	end

	plan.overflow = math.max(0, y_used - y1)
	return plan
end

-- exact_poles' cell rules for one stamped plan (E above): free(x, y) is a
-- cell inside the area that nothing occupies and that routing and piping
-- can spare: not the router's approach slots of any sink (the tail's back
-- and both sides of its first cell), not a head's run toward the area's
-- east edge nor the cells around its front (trunk growth, merges, target
-- stubs), not beside a non-port output cell (branches), not beside a pipe
-- sink or source, not a spur column (pole_avoid), not a gap column routes
-- or pipes climb through (rects), not the drain columns. cat(x, y): 0 for
-- the blocks' inserter rows, 1 for the channel rows beside the blocks,
-- 2 elsewhere (the margins).
function layout.exact_ctx(P)
	local plan, area = P.plan, P.area
	local x0 = math.floor(area.left_top.x)
	local y0 = math.floor(area.left_top.y)
	local x1 = math.ceil(area.right_bottom.x)
	local y1 = math.ceil(area.right_bottom.y)
	local av = {}
	local function a(x, y) av[x .. ":" .. y] = true end
	for _, sk in ipairs(plan.sinks) do
		local c = sk.cells and sk.cells[1]
		if c then
			if sk.dir == defines.direction.south then
				a(c.x, c.y - 1)
				a(c.x - 1, c.y)
				a(c.x + 1, c.y)
			else
				a(c.x - 1, c.y)
				a(c.x, c.y - 1)
				a(c.x, c.y + 1)
			end
		end
	end
	for _, fl in pairs(plan.flows) do
		for _, src in ipairs(fl.sources) do
			local h = src.head
			if h then
				-- the head's front column and its diagonal cells stay
				-- pole-free (S7b review): east belts run to the east
				-- margin (front h.x+1); a west-flowing source's head
				-- faces WEST (front h.x-1) - a fill-in or relay pole on
				-- the front hard-blocks the head's seed (build_seeds)
				-- and dead-ends the row
				local d = (src.dir == defines.direction.west) and -1 or 1
				if d > 0 then
					for x = h.x + 1, x1 - 1 do a(x, h.y) end
				else
					-- x0 is the area's FIRST column (inclusive, floor of
					-- left_top) while x1 is one PAST the last (exclusive),
					-- so the mirror of h.x+1 .. x1-1 starts at x0, not
					-- x0+1: at the west-margin floor 3 the head sits at
					-- x0+1 and its front (bx-3) IS x0 - starting at x0+1
					-- left the very cell this protects open to poles
					for x = x0, h.x - 1 do a(x, h.y) end
				end
				for dy = 1, 3 do a(h.x + d, h.y + dy) end
				a(h.x + d, h.y - 1)
				a(h.x + 2 * d, h.y - 1)
				a(h.x + 2 * d, h.y + 1)
			end
			for _, c in ipairs(src.cells or {}) do
				if not c.port then
					a(c.x, c.y - 1)
					a(c.x, c.y + 1)
				end
			end
		end
	end
	for _, list in ipairs({ plan.pipe_sinks, plan.pipe_sources }) do
		for _, p in ipairs(list) do
			a(p.x - 1, p.y)
			a(p.x + 1, p.y)
			a(p.x, p.y - 1)
			a(p.x, p.y + 1)
		end
	end
	local drain_x = (plan.taps > 0) and (x1 - 4) or x1
	local ins_row, chan_right = {}, {}
	local blocks = P.blocks
	for i, b in ipairs(blocks) do
		ins_row[b.r_ins] = math.max(ins_row[b.r_ins] or 0, b.right)
		ins_row[b.r_outins] = math.max(ins_row[b.r_outins] or 0, b.right)
		local nxt = blocks[i + 1]
		local rr = math.max(b.right, nxt and nxt.right or 0)
		for r = b.bottom + 1, nxt and (nxt.r0 - 1) or (y1 - 1) do
			chan_right[r] = math.max(chan_right[r] or 0, rr)
		end
	end
	if blocks[1] then
		for r = y0, blocks[1].r0 - 1 do
			chan_right[r] = math.max(chan_right[r] or 0, blocks[1].right)
		end
	end
	local blocked, cols, rects, bx = P.blocked, P.avoid_cols, P.rects, P.bx
	-- S7c (DESIGN 4.2: relays avoid the track columns): a relay on a
	-- flow's own column would block its vertical ride
	local trackx = nil
	if plan.track_cols then
		trackx = {}
		for _, x in pairs(plan.track_cols) do trackx[x] = true end
	end
	return {
		surface = P.surface, area = area, pole = P.pole, put = P.put,
		free = function(x, y)
			if x < x0 or y < y0 or x >= x1 or y >= y1 or x >= drain_x then
				return false
			end
			if cols[x] then return false end
			if trackx and trackx[x] then return false end
			local k = x .. ":" .. y
			if blocked[k] or av[k] then return false end
			for _, r in ipairs(rects) do
				if x >= r[1] and x <= r[3] and y >= r[2] and y <= r[4] then
					return false
				end
			end
			return true
		end,
		cat = function(x, y)
			if ins_row[y] and x >= bx and x <= ins_row[y] then return 0 end
			if chan_right[y] and x >= bx and x <= chan_right[y] then return 1 end
			return 2
		end,
	}
end

-- 0.2.2 round 12 (compact candidates only): the rows' poles are stamped
-- before routing, and a row can end with an inserter just outside every
-- pole's supply square (logistic science x10: 9 inserters, a 7,688-tile
-- build lost to an 18,216 classic one). Once routing is done the free tiles
-- are known: add a pole where it covers the most stranded consumers and
-- still reaches a pole on the wire. Greedy, inside the build's area, and
-- only for a small gap: a large one is a layout fault this must not paper
-- over. Returns the number of poles added.
local compact_fill = { MAX_GAP = 40, MAX_POLES = 16 }
function layout.fill_power(surface, area, pole_name, force)
	local proto = prototypes.entity[pole_name]
	if not proto then return 0 end
	local ok_s, sup = pcall(function() return proto.get_supply_area_distance() end)
	local ok_w, rch = pcall(function() return proto.get_max_wire_distance() end)
	sup = math.floor(ok_s and sup or 3)
	rch = ok_w and rch or 9
	local poles, consumers = {}, {}
	for _, e in pairs(surface.find_entities_filtered{ area = area }) do
		if e.type == "electric-pole" then
			poles[#poles + 1] = { x = math.floor(e.position.x), y = math.floor(e.position.y) }
		else
			local ok, src = pcall(function()
				return e.prototype.electric_energy_source_prototype end)
			if ok and src and e.type ~= "electric-energy-interface" then
				local bb, tiles = e.bounding_box, {}
				for x = math.floor(bb.left_top.x + 0.01),
					math.ceil(bb.right_bottom.x - 0.01) - 1 do
					for y = math.floor(bb.left_top.y + 0.01),
						math.ceil(bb.right_bottom.y - 0.01) - 1 do
						tiles[#tiles + 1] = { x = x, y = y }
					end
				end
				consumers[#consumers + 1] = tiles
			end
		end
	end
	if not poles[1] then return 0 end
	local function hits(tiles, px, py)
		for _, t in ipairs(tiles) do
			if math.abs(t.x - px) <= sup and math.abs(t.y - py) <= sup then return true end
		end
		return false
	end
	local function covered(tiles)
		for _, p in ipairs(poles) do
			if hits(tiles, p.x, p.y) then return true end
		end
		return false
	end
	local gap = {}
	for _, tiles in ipairs(consumers) do
		if not covered(tiles) then gap[#gap + 1] = tiles end
	end
	if not gap[1] or #gap > compact_fill.MAX_GAP then return 0 end
	local x0, y0 = math.ceil(area.left_top.x), math.ceil(area.left_top.y)
	local x1, y1 = math.floor(area.right_bottom.x) - 1, math.floor(area.right_bottom.y) - 1
	local added = 0
	while gap[1] and added < compact_fill.MAX_POLES do
		local seen, best, best_n = {}, nil, 0
		for _, tiles in ipairs(gap) do
			for _, t in ipairs(tiles) do
				for x = math.max(x0, t.x - sup), math.min(x1, t.x + sup) do
					for y = math.max(y0, t.y - sup), math.min(y1, t.y + sup) do
						local k = x .. ":" .. y
						if not seen[k] then
							seen[k] = true
							local n = 0
							for _, g in ipairs(gap) do
								if hits(g, x, y) then n = n + 1 end
							end
							if n > best_n or (n == best_n and best
								and (y < best.y or (y == best.y and x < best.x))) then
								local wired = false
								for _, p in ipairs(poles) do
									local dx, dy = p.x - x, p.y - y
									if dx * dx + dy * dy <= rch * rch then wired = true break end
								end
								if wired and not surface.find_entities_filtered{
									area = { { x + 0.01, y + 0.01 }, { x + 0.99, y + 0.99 } },
									limit = 1 }[1] then
									best, best_n = { x = x, y = y }, n
								end
							end
						end
					end
				end
			end
		end
		if not best then break end
		if not place(surface, force, pole_name, best.x + 0.5, best.y + 0.5, nil, nil, true) then
			break
		end
		poles[#poles + 1] = best
		added = added + 1
		local rest = {}
		for _, g in ipairs(gap) do
			if not hits(g, best.x, best.y) then rest[#rest + 1] = g end
		end
		gap = rest
	end
	return added
end

-- Post-route pole prune. Stamp places poles GENEROUSLY (channel rows and a
-- far-left tie column) because it can't know where the router will drop its
-- merge inserters; once routing is done the need is exact, so every pole
-- that powers nothing and isn't a necessary relay (deleting it keeps all
-- serving poles on one wire-connected grid) comes back out. Without this
-- the stamped blueprint carries columns of dead poles down the routing
-- margin. Supply/wire reach are 2.0 METHODS (quality-parameterized) —
-- the attribute spellings don't exist on LuaEntityPrototype.
function layout.prune_poles(surface, area)
	local poles, tiles = {}, {}
	for _, e in pairs(surface.find_entities_filtered{ area = area }) do
		-- ghost_* RAISES on non-ghosts ("Entity is not ghost.") — gate on
		-- the type, never read-and-fall-through
		local is_ghost = e.type == "entity-ghost"
		local etype = is_ghost and e.ghost_type or e.type
		if etype == "electric-pole" then
			local proto = prototypes.entity[is_ghost and e.ghost_name or e.name]
			local ok_s, supply = pcall(function()
				return proto.get_supply_area_distance() end)
			local ok_w, reach = pcall(function()
				return proto.get_max_wire_distance() end)
			poles[#poles + 1] = {
				e = e,
				x = math.floor(e.position.x), y = math.floor(e.position.y),
				supply = math.floor(ok_s and supply or 3),
				reach = ok_w and reach or 9,
			}
		elseif etype == "inserter" or etype == "assembling-machine"
			or etype == "furnace" or etype == "mining-drill" then
			local bb = e.bounding_box
			for x = math.floor(bb.left_top.x + 0.01),
				math.ceil(bb.right_bottom.x - 0.01) - 1 do
				for y = math.floor(bb.left_top.y + 0.01),
					math.ceil(bb.right_bottom.y - 0.01) - 1 do
					tiles[#tiles + 1] = { x = x, y = y }
				end
			end
		end
	end
	local useful = {}
	for pi, p in ipairs(poles) do
		for _, t in ipairs(tiles) do
			if math.abs(t.x - p.x) <= p.supply
				and math.abs(t.y - p.y) <= p.supply then
				useful[pi] = true
				break
			end
		end
	end
	local alive = {}
	for pi in ipairs(poles) do alive[pi] = true end
	local function one_grid()
		local start
		for pi in ipairs(poles) do
			if alive[pi] and useful[pi] then start = pi break end
		end
		if not start then return true end
		local seen, q = { [start] = true }, { start }
		while #q > 0 do
			local a = poles[table.remove(q)]
			for j, b in ipairs(poles) do
				if alive[j] and not seen[j] then
					local dx, dy = a.x - b.x, a.y - b.y
					local r = math.min(a.reach, b.reach)
					if dx * dx + dy * dy <= r * r then
						seen[j] = true
						q[#q + 1] = j
					end
				end
			end
		end
		for pi in ipairs(poles) do
			if alive[pi] and useful[pi] and not seen[pi] then return false end
		end
		return true
	end
	local pruned, changed = 0, true
	while changed do
		changed = false
		for pi, p in ipairs(poles) do
			if alive[pi] and not useful[pi] then
				alive[pi] = false
				if one_grid() then
					p.e.destroy()
					pruned = pruned + 1
					changed = true
				else
					alive[pi] = true
				end
			end
		end
	end
	return pruned
end

-- Alt-select: clear every ghost in the area.
-- RESUMABLE PRUNE (stage S3, the compact engine's builds): prune_poles as
-- a state machine, so the compact job can stop after a budget of grid
-- checks and go on in the next slice. The same scan, the same poles in the
-- same order, the same one-grid test, the same destroys:
--   ps = layout.prune_begin(surface, area)   the scan and every pole's use
--   layout.prune_step(ps, budget) -> true once done (ps.pruned); budget:
--       work units, a grid check costing (number of poles)^2 / 50
-- ps holds plain data and the poles' LuaEntity references.
local reach_graph

function layout.prune_begin(surface, area)
	local poles, tiles = {}, {}
	for _, e in pairs(surface.find_entities_filtered{ area = area }) do
		local is_ghost = e.type == "entity-ghost"
		local etype = is_ghost and e.ghost_type or e.type
		if etype == "electric-pole" then
			local proto = prototypes.entity[is_ghost and e.ghost_name or e.name]
			local ok_s, supply = pcall(function()
				return proto.get_supply_area_distance() end)
			local ok_w, reach = pcall(function()
				return proto.get_max_wire_distance() end)
			poles[#poles + 1] = {
				e = e,
				x = math.floor(e.position.x), y = math.floor(e.position.y),
				supply = math.floor(ok_s and supply or 3),
				reach = ok_w and reach or 9,
			}
		elseif etype == "inserter" or etype == "assembling-machine"
			or etype == "furnace" or etype == "mining-drill" then
			local bb = e.bounding_box
			for x = math.floor(bb.left_top.x + 0.01),
				math.ceil(bb.right_bottom.x - 0.01) - 1 do
				local column = tiles[x]
				if not column then column = {}; tiles[x] = column end
				for y = math.floor(bb.left_top.y + 0.01),
					math.ceil(bb.right_bottom.y - 0.01) - 1 do
					column[y] = true
				end
			end
		end
	end
	local useful = {}
	for pi, p in ipairs(poles) do
		for x = p.x - p.supply, p.x + p.supply do
			local column = tiles[x]
			if column then
				for y = p.y - p.supply, p.y + p.supply do
					if column[y] then useful[pi] = true; break end
				end
			end
			if useful[pi] then break end
		end
	end
	local alive = {}
	for pi in ipairs(poles) do alive[pi] = true end
	return { poles = poles, useful = useful, alive = alive, pi = 1,
		changed = false, pruned = 0, checks = 0 }
end

local function prune_one_grid(ps)
	local poles, alive, useful = ps.poles, ps.alive, ps.useful
	local start
	for pi in ipairs(poles) do
		if alive[pi] and useful[pi] then start = pi break end
	end
	if not start then return true end
	local seen, q = { [start] = true }, { start }
	while #q > 0 do
		local a = table.remove(q)
		for _, j in ipairs(ps.adj[a]) do
			if alive[j] and not seen[j] then
				seen[j] = true
				q[#q + 1] = j
			end
		end
	end
	for pi in ipairs(poles) do
		if alive[pi] and useful[pi] and not seen[pi] then return false end
	end
	return true
end

function layout.prune_step(ps, budget)
	local poles = ps.poles
	local n = #poles
	if not ps.adj then
		ps.adj = reach_graph(poles)
		ps.work = n
		for _, neighbours in ipairs(ps.adj) do ps.work = ps.work + #neighbours end
	end
	local calls = budget and math.max(1, math.floor(budget * 8 / math.max(1, ps.work)))
	while true do
		if ps.pi > n then
			-- prune_poles' `while changed`: another sweep after one that
			-- removed a pole
			if not ps.changed then return true end
			ps.changed = false
			ps.pi = 1
		end
		local pi = ps.pi
		local p = poles[pi]
		if ps.alive[pi] and not ps.useful[pi] then
			if calls then
				if calls <= 0 then return false end
				calls = calls - 1
			end
			ps.checks = ps.checks + 1
			ps.alive[pi] = false
			if prune_one_grid(ps) then
				p.e.destroy()
				ps.pruned = ps.pruned + 1
				ps.changed = true
			else
				ps.alive[pi] = true
			end
		end
		ps.pi = pi + 1
	end
end

-- REDUNDANT POLE PRUNE (DESIGN.md 4.2, stage S4; compact exact poles, after
-- routing and the classic prune). A pole goes when every electric consumer
-- its supply area reaches is reached by another live pole too, and the
-- grid's reach components do not grow. Poles are visited edge-first (by
-- their distance to the edge of the entities' bounding box, then x, then
-- y); sweeps repeat until one removes nothing. Then layout.wire_poles.
--   rs = layout.redundant_begin(surface, area)   the scan, cover counts
--   layout.redundant_step(rs, budget) -> true once done (rs.pruned)
-- budget: work units as prune_step's (a grid check costs poles^2 / 50).
-- rs holds plain data and the poles' LuaEntity references.
local POLE_STATS = {}
local function stats_of(name)
	local s = POLE_STATS[name]
	if not s then
		local sup, reach = pole_stats(name)
		s = { supply = sup, reach = reach }
		POLE_STATS[name] = s
	end
	return s
end

-- each pole's neighbours within wire reach (bucketed), ascending index
reach_graph = function(poles)
	local B = 1
	for _, p in ipairs(poles) do B = math.max(B, math.ceil(p.reach)) end
	local bucket = {}
	for i, p in ipairs(poles) do
		local k = math.floor(p.x / B) .. ":" .. math.floor(p.y / B)
		bucket[k] = bucket[k] or {}
		table.insert(bucket[k], i)
	end
	local adj = {}
	for i, p in ipairs(poles) do
		local a = {}
		local cx, cy = math.floor(p.x / B), math.floor(p.y / B)
		for by = cy - 1, cy + 1 do
			for bx = cx - 1, cx + 1 do
				for _, j in ipairs(bucket[bx .. ":" .. by] or {}) do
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

-- reach components among the live poles (skipping `gone`)
local function components(rs, gone)
	local seen, n = {}, 0
	for i in ipairs(rs.poles) do
		if rs.alive[i] and i ~= gone and not seen[i] then
			n = n + 1
			seen[i] = true
			local q = { i }
			while #q > 0 do
				local a = table.remove(q)
				for _, j in ipairs(rs.adj[a]) do
					if rs.alive[j] and j ~= gone and not seen[j] then
						seen[j] = true
						q[#q + 1] = j
					end
				end
			end
		end
	end
	return n
end

function layout.redundant_begin(surface, area)
	local list, poles = {}, {}
	local bx0, by0, bx1, by1
	for _, e in pairs(surface.find_entities_filtered{ area = area }) do
		list[#list + 1] = e
		local bb = e.bounding_box
		local ex0 = math.floor(bb.left_top.x + 0.01)
		local ey0 = math.floor(bb.left_top.y + 0.01)
		local ex1 = math.ceil(bb.right_bottom.x - 0.01) - 1
		local ey1 = math.ceil(bb.right_bottom.y - 0.01) - 1
		if not bx0 then
			bx0, by0, bx1, by1 = ex0, ey0, ex1, ey1
		else
			bx0, by0 = math.min(bx0, ex0), math.min(by0, ey0)
			bx1, by1 = math.max(bx1, ex1), math.max(by1, ey1)
		end
		if e.type == "electric-pole" then
			local st = stats_of(e.name)
			poles[#poles + 1] = { e = e, x = math.floor(e.position.x),
				y = math.floor(e.position.y), supply = st.supply, reach = st.reach }
		end
	end
	-- edge-first visiting order
	for _, p in ipairs(poles) do
		p.edge = math.min(p.x - bx0, bx1 - p.x, p.y - by0, by1 - p.y)
	end
	table.sort(poles, function(a, b)
		if a.edge ~= b.edge then return a.edge < b.edge end
		if a.x ~= b.x then return a.x < b.x end
		return a.y < b.y
	end)
	local cons = consumer_boxes(list)
	local count, of = {}, {}
	for i, p in ipairs(poles) do
		local s = p.supply
		local mine = {}
		for ci, c in ipairs(cons) do
			if p.x >= c.x0 - s and p.x <= c.x1 + s
				and p.y >= c.y0 - s and p.y <= c.y1 + s then
				mine[#mine + 1] = ci
				count[ci] = (count[ci] or 0) + 1
			end
		end
		of[i] = mine
	end
	local alive = {}
	for i in ipairs(poles) do alive[i] = true end
	local rs = { poles = poles, adj = reach_graph(poles), alive = alive,
		count = count, of = of, pi = 1, changed = false, pruned = 0,
		checks = 0 }
	rs.comps = components(rs, nil)
	return rs
end

function layout.redundant_step(rs, budget)
	local poles = rs.poles
	local n = #poles
	local calls = budget and math.max(1, math.floor(budget * 50 / math.max(1, n * n)))
	while true do
		if rs.pi > n then
			if not rs.changed then
				if not rs.wired then
					layout.wire_poles(rs)
					rs.wired = true
				end
				return true
			end
			rs.changed = false
			rs.pi = 1
		end
		local pi = rs.pi
		if rs.alive[pi] then
			local spare = true
			for _, ci in ipairs(rs.of[pi]) do
				if rs.count[ci] < 2 then spare = false break end
			end
			if spare then
				if calls then
					if calls <= 0 then return false end
					calls = calls - 1
				end
				rs.checks = rs.checks + 1
				local after = components(rs, pi)
				if after <= rs.comps then
					rs.alive[pi] = false
					rs.comps = after
					for _, ci in ipairs(rs.of[pi]) do
						rs.count[ci] = rs.count[ci] - 1
					end
					local e = poles[pi].e
					if e.valid then e.destroy() end
					rs.pruned = rs.pruned + 1
					rs.changed = true
				end
			end
		end
		rs.pi = pi + 1
	end
end

-- WIRES (compact exact poles): copper wires between the live poles so that
-- their wire components are their reach components, the grid the planner
-- and the prunes counted. Factorio wires a new pole to poles in reach, but
-- a removed pole takes its wires with it. Kruskal over the reach graph,
-- shortest first (then index): only poles in different wire components
-- are connected. rs: a redundant_begin state (poles, adj, alive).
function layout.wire_poles(rs)
	local poles, alive = rs.poles, rs.alive
	local idx, parent = {}, {}
	for i, p in ipairs(poles) do
		if alive[i] and p.e.valid then
			idx[p.e.unit_number] = i
			parent[i] = i
		end
	end
	local function find(i)
		while parent[i] ~= i do
			parent[i] = parent[parent[i]]
			i = parent[i]
		end
		return i
	end
	local function union(i, j)
		i, j = find(i), find(j)
		if i ~= j then
			if i < j then parent[j] = i else parent[i] = j end
		end
	end
	local conn = {}
	for i, p in ipairs(poles) do
		if parent[i] then
			local ok, c = pcall(function()
				return p.e.get_wire_connector(defines.wire_connector_id.pole_copper, true)
			end)
			if ok and c then
				conn[i] = c
				for _, w in pairs(c.connections or {}) do
					local t = w.target and w.target.owner
					local j = t and t.valid and idx[t.unit_number]
					if j then union(i, j) end
				end
			end
		end
	end
	local edges = {}
	for i, p in ipairs(poles) do
		if parent[i] then
			for _, j in ipairs(rs.adj[i]) do
				if j > i and parent[j] then
					local q = poles[j]
					local dx, dy = p.x - q.x, p.y - q.y
					edges[#edges + 1] = { d = dx * dx + dy * dy, i = i, j = j }
				end
			end
		end
	end
	table.sort(edges, function(a, b)
		if a.d ~= b.d then return a.d < b.d end
		if a.i ~= b.i then return a.i < b.i end
		return a.j < b.j
	end)
	local added = 0
	for _, ed in ipairs(edges) do
		if find(ed.i) ~= find(ed.j) and conn[ed.i] and conn[ed.j] then
			local ok, done = pcall(function() return conn[ed.i].connect_to(conn[ed.j]) end)
			if ok and done then
				union(ed.i, ed.j)
				added = added + 1
			end
		end
	end
	rs.wires_added = added
	return added
end

function layout.clear(surface, force, area)
	local removed = 0
	for _, ghost in pairs(surface.find_entities_filtered{
		area = area, name = "entity-ghost", force = force,
	}) do
		ghost.destroy()
		removed = removed + 1
	end
	return removed
end

return layout
