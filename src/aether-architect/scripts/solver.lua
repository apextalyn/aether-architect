-- Rate solver: turn "I want X items/sec of these products, and I provide these
-- raw inputs" into a machine list: { recipe, machine, count } per step.
--
-- This is deliberately NOT a topological pass — platform recipe graphs are
-- cyclic (asteroid reprocessing, carbon/sulfur/ice chains), so we run demand
-- propagation with a worklist instead:
--
--   * every target adds pending demand for its item
--   * popping a demand first drains any byproduct SURPLUS already banked for
--     that item, then either charges it to a provided input (raw), or picks a
--     recipe and converts it into crafts/sec — which pushes ingredient demand
--     back onto the worklist and banks the OTHER products as surplus
--   * probabilistic products (asteroid crushing) use expected value
--
-- Net-positive loops converge because each trip around a cycle shrinks the
-- outstanding demand; we cap iterations and flag `unconverged` if a
-- net-negative loop never settles.
--
-- Recipe choice: prefer the recipe whose main_product is the demanded item,
-- restricted to recipes the force has unlocked, allowed on this surface
-- (surface_conditions), and craftable by some machine allowed on this surface.
-- The player can override per item (params.recipe_overrides — explicit picks
-- may use non-main-product recipes like recycling), pin a machine per recipe
-- (params.machine_overrides), or exclude an item from being built at all
-- (params.external — it joins `missing` and ships in like any raw input).
-- result.candidates lists every valid recipe per demanded item for the GUI.

local protos = require("scripts.protos")
local anatomy = require("scripts.anatomy")

local solver = {}

local EPS = 1e-9
local MAX_ITERATIONS = 10000

local function key(kind, name)
	return kind .. "/" .. name
end
solver.key = key

local conditions_ok = protos.conditions_ok
local machine_speed = protos.machine_speed

-- Best crafting machine allowed on this surface, per crafting category.
-- Preference order: buildable by the force (has an unlocked recipe — keeps out
-- editor super-machines), non-burner before burner (no fuel logistics, and
-- burners are useless on platforms), then fastest. If a category has no
-- buildable machine at all, fall back to any allowed machine rather than
-- failing the solve.
local function better_machine(a, b)
	if not b then return true end
	local a_burns = a.burner_prototype ~= nil
	local b_burns = b.burner_prototype ~= nil
	if a_burns ~= b_burns then return not a_burns end
	local sa, sb = machine_speed(a), machine_speed(b)
	if sa ~= sb then return sa > sb end
	return a.name < b.name -- deterministic tie-break
end
-- S12 (DESIGN 4.7 hardware, flag B `machine_policy`): the policy's
-- rank comparison over the key built by policy_machine: fallback-tier
-- first (buildable 0 before fallback-only 1, exactly build_machine_
-- index's preference), then electric before burner (its own tier, so a
-- productivity burner like a foundry still competes inside the burner
-- tier rather than being pruned), then TILES PER PRODUCT CRAFT
-- ascending - footprint area / (effective_crafts x (1 + prod_bonus)),
-- the DESIGN 4.7 ranking - then tiles ascending (a smaller machine wins
-- a rate tie), then effective crafts descending (faster first at equal
-- area), then name. Every field is finite or a string: deterministic
-- on every host, no iteration-order dependence (the lists are built
-- once, sorted here by comparison only).
local function better_policy(a, b)
	if not b then return true end
	for i = 1, 4 do
		if a[i] ~= b[i] then return a[i] < b[i] end
	end
	if a[5] ~= b[5] then return a[5] > b[5] end
	return a[6] < b[6]
end

-- Machines that are in the index only as a FALLBACK (no buildable machine
-- serves their category). Reset by every build_machine_index.
local fallback_only = {}

-- Best indexed machine for a recipe: across ALL its categories (2.1 recipes
-- list several — circuits are {crafting, electromagnetics}). A buildable
-- machine always beats a fallback-only one: before electromagnetic plants are
-- researched, circuits must go to the assembler, not the faster locked plant.
local function recipe_machine(machines, proto)
	local best
	for _, c in ipairs(protos.recipe_categories(proto)) do
		local m = machines[c]
		if m then
			local fb, bfb = fallback_only[m.name], best and fallback_only[best.name]
			if not best or (bfb and not fb)
				or (fb == bfb and better_machine(m, best)) then
				best = m
			end
		end
	end
	return best
end

local function build_machine_index(surface, force)
	local buildable = protos.buildable_items(force)
	local by_category, fallback = {}, {}
	for _, proto in pairs(prototypes.get_entity_filtered{ { filter = "crafting-machine" } }) do
		if not proto.hidden and conditions_ok(proto.surface_conditions, surface) then
			for category in pairs(proto.crafting_categories) do
				if protos.is_buildable(proto, buildable) then
					if better_machine(proto, by_category[category]) then
						by_category[category] = proto
					end
				elseif better_machine(proto, fallback[category]) then
					fallback[category] = proto
				end
			end
		end
	end
	fallback_only = {}
	for category, proto in pairs(fallback) do
		if not by_category[category] then
			by_category[category] = proto
			fallback_only[proto.name] = true
		end
	end
	return by_category
end

-- product_key -> list of usable recipe prototypes (name-sorted, so recipe
-- choice never depends on table iteration order).
local function build_recipe_index(force, surface)
	local by_product = {}
	for name, recipe in pairs(force.recipes) do
		if recipe.enabled and not recipe.hidden then
			local proto = recipe.prototype
			if conditions_ok(proto.surface_conditions, surface) then
				for _, product in pairs(proto.products) do
					local k = key(product.type, product.name)
					by_product[k] = by_product[k] or {}
					table.insert(by_product[k], proto)
				end
			end
		end
	end
	for _, list in pairs(by_product) do
		table.sort(list, function(a, b) return a.name < b.name end)
	end
	return by_product
end

-- Expected output of `k` per craft of `proto`, net of any catalyst
-- ingredient. Productivity changes the product yield, never the inputs.
local function net_output_per_craft(proto, k, prod)
	local out = 0
	for i, product in ipairs(proto.products) do
		if key(product.type, product.name) == k then
			out = out + protos.product_amount(proto, i, product, prod)
		end
	end
	for _, ing in pairs(proto.ingredients) do
		if key(ing.type, ing.name) == k then
			out = out - ing.amount
		end
	end
	return out
end

-- Recipes whose MAIN product is the demanded item qualify. When NO recipe
-- declares the item as its main product, a FALLBACK pass accepts recipes
-- that declare no main_product AT ALL and yield the item DETERMINISTICALLY:
-- the real primary sources in space and on Gleba are shaped exactly like
-- that (asteroid crushing and fruit processing have nil main_product — the
-- yield hides among probabilistic returns). Both gates matter: requiring a
-- deterministic yield keeps reverse/scavenging recipes out (recycling,
-- uranium processing, asteroid reprocessing — ALL their outputs are
-- probabilistic junk), and requiring nil main_product keeps recipes with a
-- DECLARED main from being scavenged for their byproducts (the bacteria
-- bootstrap sheds 4 spoilage deterministically, but demanding spoilage
-- must reach the spoil-source path, not craft bacteria from jelly).
-- An item with no qualifying recipe (mined resources like stone) becomes a
-- raw input instead. Among qualifying recipes: all-item ingredients first
-- (fluids can't be routed yet, so smelting beats foundry casting), then
-- fewer NON-DEMANDED products (they ride the output belt as unrouted junk;
-- basic metallic crushing — chunk return only — beats advanced crushing's
-- copper + chunk for iron ore, while advanced remains copper's only
-- source), then name order (candidates are sorted).
-- prefer_nonburner: the demanded item is burner FUEL somewhere — prefer a
-- recipe an ELECTRIC machine can craft, so fuel production self-starts
-- (nutrients-from-spoilage in an assembler over from-bioflux in a
-- biochamber that would need its own first fuel). Falls back to any recipe.
-- self_ok(itype, iname): true when the ingredient is SELF-CONTAINED —
-- producible here, provided, or a spoil result of something producible.
-- Recipes whose every ingredient passes beat ones that would ship in a
-- foreign resource (nutrients-from-spoilage over nutrients-from-fish: the
-- factory already sheds spoilage; fish would have to be imported).
-- main_only: skip the no-main fallback pass — spoil_auto qualifying a
-- SPOIL SOURCE must not count fallback-produced items (the fallback made
-- mash "producible" via fruit processing, and every Gleba solve started
-- importing fruit to ROT for spoilage instead of shipping spoilage in).
-- OBTAINABLE: the running solve's "obtainable on this planet" closure
-- (solver.solve sets it before any pick; nil = tier neutral). 0.2.2: it is
-- the FIRST tier - a recipe that needs an import loses to one that doesn't,
-- even when the import-free one takes a fluid.
local OBTAINABLE
local function choose_recipe(candidates, k, machines, prefer_nonburner,
		self_ok, main_only)
	if not candidates then return nil end
	local function pick(nonburner_only)
		local best, bt -- bt = best's preference tuple
		for _, proto in ipairs(candidates) do
			local main = proto.main_product
			local machine = recipe_machine(machines, proto)
			local yield -- the product entry for k under the active rule
			if main then
				if key(main.type, main.name) == k then yield = main end
			elseif not main_only then
				-- no-main fallback candidates compete in the SAME ladder
				-- as declared-main ones: crushing must be able to BEAT
				-- burnt-spoilage for carbon in space (both all-item, but
				-- the biochamber burns fuel) — a strict main-first rule
				-- never let it compete
				for _, p in pairs(proto.products) do
					if key(p.type, p.name) == k
						and protos.product_probability(p) >= 1 then
						yield = p
					end
				end
			end
			if yield and machine and net_output_per_craft(proto, k) > EPS
				and not (nonburner_only and machine.burner_prototype) then
				local all_items, hazard_free, contained = true, true, true
				-- 0.2.2: every ingredient obtainable on this planet (the
				-- solve's OBTAINABLE closure; nil = tier neutral)
				-- barrel fill/empty recipes never count as obtainable: they
				-- only move a fluid in and out of a barrel (water on Nauvis
				-- read "obtainable" through empty-water-barrel, beat
				-- ice-melting, and the barrel-loop guard then left nothing)
				-- The tier ranks ITEM picks only: fluid sourcing (what ships in
				-- as a pipe input, what gets built) keeps the 0.2.1 ladder - a
				-- fluid-wide tier expanded Nauvis water/petroleum/acid into
				-- ice-melting and oil-processing chains (gate r022d)
				local sg = proto.subgroup and proto.subgroup.name
				local here = not (sg == "fill-barrel" or sg == "empty-barrel")
				local rank_here = OBTAINABLE and k:sub(1, 5) == "item/"
				for _, ing in pairs(proto.ingredients) do
					if rank_here and not OBTAINABLE[key(ing.type, ing.name)] then
						here = false
					end
					if ing.type == "fluid" then
						all_items = false
					elseif protos.spoils_to_trigger(ing.name) then
						-- biter eggs hatch if they linger on a belt — never
						-- the AUTO pick when a safe alternative exists
						hazard_free = false
					end
					if self_ok and not self_ok(ing.type, ing.name) then
						contained = false
					end
				end
				-- deterministic yield beats a probabilistic one: the
				-- bacteria BOOTSTRAP recipe (10% yield) sorts before the
				-- self-sustaining cultivation loop but must not win by
				-- name. This tier stays ABOVE the electric one — the
				-- burner cultivation loop must still beat the electric
				-- bootstrap.
				local det = protos.product_probability(yield) >= 1
				-- ...then ELECTRIC machines beat burners (fuel is a whole
				-- logistics chain: burnt-spoilage's biochamber pulls
				-- nutrients -> spoilage onto a platform where crushing
				-- needs one belt of chunks)...
				local elec = not machine.burner_prototype
				-- ...then fewer non-demanded products (junk rides the
				-- output belt unrouted)
				local junk = 0
				for _, p in pairs(proto.products) do
					if key(p.type, p.name) ~= k then junk = junk + 1 end
				end
				if not rank_here then here = true end
				local t = { here, all_items, hazard_free, contained, det, elec }
				-- nil = every tier equal (only then may junk decide);
				-- false = a tier decided AGAINST this candidate
				local better = nil
				if not best then
					better = true
				else
					for i = 1, #t do
						if t[i] ~= bt[i] then
							better = t[i]
							break
						end
					end
					if better == nil then better = junk < bt.junk end
				end
				if better then
					t.junk = junk
					best, bt = proto, t
				end
			end
		end
		return best
	end
	if prefer_nonburner then
		local best = pick(true)
		if best then return best end
	end
	return pick(false)
end

-- params: { surface, force, targets = { {type, name, rate} },
--           provided = { [key] = true } }
-- returns: { steps = { {recipe, machine, count, crafts_per_sec} } (demand order),
--            raw = { [key] = rate }, missing = { [key] = rate },
--            surplus = { [key] = rate }, unconverged = bool }
-- A missing ingredient can be imported, but a missing target needs an explanation.
function solver.target_surface_blocker(force, surface, target)
	local k = key(target.type, target.name)
	local machines = prototypes.get_entity_filtered{ { filter = "crafting-machine" } }
	local blocker
	for name, recipe in pairs(force.recipes) do
		if recipe.enabled and not recipe.hidden
			and net_output_per_craft(recipe.prototype, k) > EPS then
			local proto = recipe.prototype
			local ok, condition, value = conditions_ok(proto.surface_conditions, surface)
			local machine
			if ok then
				for _, m in pairs(machines) do
					if not m.hidden then
						for _, category in ipairs(protos.recipe_categories(proto)) do
							if m.crafting_categories[category] then
								local legal, c, v = conditions_ok(m.surface_conditions, surface)
								if legal then return nil end
								if not machine or m.name < machine then
									machine, condition, value = m.name, c, v
								end
								break
							end
						end
					end
				end
			end
			if condition and (not blocker or name < blocker.recipe) then
				blocker = { recipe = name, machine = machine, property = condition.property,
					value = value, min = condition.min, max = condition.max }
			end
		end
	end
	return blocker
end

function solver.solve(params)
	local surface, force = params.surface, params.force
	local machines = build_machine_index(surface, force)
	-- S12 (DESIGN 4.7 hardware, flag B `machine_policy`): the full
	-- per-category machine lists the policy ranks, collected ONLY when
	-- the flag is set (classic pays nothing: no scan, no closure run,
	-- the solve stays byte-for-byte). One entry per surface-legal,
	-- non-hidden crafting machine per category it crafts - buildable
	-- and non-buildable both ride the list; the rank tiers them exactly
	-- as build_machine_index prefers (buildable before fallback-only,
	-- electric before burner), then by tiles per craft instead of speed
	local machine_list
	if params.machine_policy then
		machine_list = {}
		for _, proto in pairs(prototypes.get_entity_filtered{
				{ filter = "crafting-machine" } }) do
			-- S12 (evidence-auditor): the harness's calibration rig
			-- entity (ap-calib-assembler, crafting_speed=50, harness
			-- data.lua) is NOT a game machine — ranking it would measure
			-- the rig, not the policy. The calib probe selects it
			-- explicitly by name (scripts/calib.lua), so excluding the
			-- prefix here leaves calibration untouched.
			if not proto.name:find("^ap%-calib%-")
					and not proto.hidden
					and conditions_ok(proto.surface_conditions, surface) then
				for category in pairs(proto.crafting_categories) do
					local l = machine_list[category]
					if not l then l = {} machine_list[category] = l end
					l[#l + 1] = proto
				end
			end
		end
	end
	local by_product = build_recipe_index(force, surface)
	local provided = params.provided or {}
	local recipe_overrides = params.recipe_overrides or {}
	local machine_overrides = params.machine_overrides or {}
	local external = params.external or {}
	-- mined items ship in (see protos.mined_items); mined TARGETS become
	-- drill fields (resolved below, once recipe overrides can be read)
	local mined = protos.mined_items(surface)

	-- 0.2.2: OBTAINABLE HERE — the closure of what this planet yields on
	-- its own (protos.native_items: ore, plants, trees, rocks, fish), what
	-- the player provides or marks external, the planet's own fluids
	-- (wells, vents, ocean tiles) and whatever a usable recipe or a spoil makes from
	-- obtainable inputs. choose_recipe ranks a recipe whose ingredients
	-- are all obtainable above one that needs an import: Nauvis plastic
	-- used to auto-pick bioplastic (fluid-free) and ship in Gleba fruit.
	-- Not a planet with a known autoplace list (platforms, labs): nil,
	-- and the tier is neutral.
	local natives = protos.native_items(surface)
	if natives then
		local ob = {}
		for k in pairs(provided) do ob[k] = true end
		for k in pairs(external) do ob[k] = true end
		for k in pairs(natives) do ob[k] = true end
		for name in pairs(mined) do ob[key("item", name)] = true end
		local spoil_src = {}
		for name, item in pairs(prototypes.item or {}) do
			local ok, res = pcall(function() return item.spoil_result end)
			if ok and res and res.name then
				local rk = key("item", res.name)
				spoil_src[rk] = spoil_src[rk] or {}
				table.insert(spoil_src[rk], key("item", name))
			end
		end
		local keys = {}
		for k in pairs(by_product) do keys[#keys + 1] = k end
		for k in pairs(spoil_src) do
			if not by_product[k] then keys[#keys + 1] = k end
		end
		table.sort(keys)
		local changed = true
		while changed do
			changed = false
			for _, k in ipairs(keys) do
				if not ob[k] then
					local yes = false
					for _, p in ipairs(by_product[k] or {}) do
						local psg = p.subgroup and p.subgroup.name
						if psg ~= "fill-barrel" and psg ~= "empty-barrel"
								and recipe_machine(machines, p) and net_output_per_craft(p, k) > EPS then
							local all = true
							for _, ing in pairs(p.ingredients) do
								if not ob[key(ing.type, ing.name)] then all = false break end
							end
							if all then yes = true break end
						end
					end
					if not yes then
						for _, src in ipairs(spoil_src[k] or {}) do
							if ob[src] then yes = true break end
						end
					end
					if yes then ob[k] = true changed = true end
				end
			end
		end
		OBTAINABLE = ob
	else
		OBTAINABLE = nil
	end

	local pending = {} -- key -> rate still to be produced
	local requested = {}
	local surplus = {} -- key -> byproduct rate banked and reusable
	local raw = {} -- key -> rate charged to provided inputs
	local missing = {} -- key -> rate with no recipe and no input
	local steps = {} -- recipe name -> { proto, crafts, order }
	-- S9 (DESIGN.md 4.7): producer->consumer edges, recorded in the drain
	-- loop as items/sec each consumer recipe eats of each produced key —
	-- pure observability (ARCH 1.3's missing edge list), nothing reads it
	-- for counts yet (S11's DI eligibility will)
	local edges = {}
	local order = 0

	for _, t in pairs(params.targets) do
		local k = key(t.type, t.name)
		pending[k] = (pending[k] or 0) + t.rate
		requested[k] = pending[k]
	end

	-- Effective crafts/sec one machine can sustain: raw crafting speed, capped
	-- by what its inserters can physically move. The layout gives each machine
	-- ONE inserter per belted ingredient (the highest-volume ingredient rides
	-- the near belt with the configured inserter, the second the far belt with
	-- the long-handed one) and one output inserter for all item products.
	-- Without this cap a machine is counted at a rate its feeds can't deliver.
	local ips = params.inserter_ips
	local output_ips = params.output_ips or ips
	local long_ips = params.long_ips or ips
	-- Internal merges budget both lanes but don't balance the flow at pickup.
	-- Size a belted slot for one reliably supplied lane.
	local function belt_input(through, slot, name)
		local k = key("item", name)
		if slot <= 2 and params.belt_ips and not (missing[k] or raw[k] or external[k] or provided[k]) then
			return math.min(through, params.belt_ips / 2)
		end
		return through
	end
	-- buffer (spoil staging) inserters are priced below their theoretical
	-- swing rate — see the spoil-step emission for why. The EXTRACT side
	-- (chest->belt) is priced lower still: a hand grabs from the chest
	-- instantly, but DROPPING onto a belt happens one item per passing
	-- gap, so swing*hand is unreachable there — boxes planned at 80%
	-- extract duty still backed up in-game (user report)
	local BUFFER_DUTY = 0.8
	local EXTRACT_DUTY = 0.65

	-- fuel item per burner machine, cached per solve (real games have
	-- thousands of item prototypes; scan once per machine)
	local fuel_cache = {}
	local function fuel_of(machine)
		if fuel_cache[machine.name] == nil then
			fuel_cache[machine.name] = protos.fuel_for(machine) or false
		end
		return fuel_cache[machine.name] or nil
	end
	-- S9 (DESIGN.md 4.7): opt-in anatomy pricing. params.anatomy is an
	-- OPT-IN flag with no production caller: its only entry point is the
	-- S9 probe kind "compact-anatprobe" (compact.MODES), whose harness
	-- solve sets prefs.anatomy so every effective_crafts below delegates
	-- to anatomy.eff_crafts, the shared slot model's numeric twin
	-- (scripts/anatomy.lua). Absent — every other caller — anat_ctx stays
	-- nil and the verbatim classic pricing below runs untouched (G-HASH:
	-- classic is frozen). There is no compact preview solve (S9 F6).
	local anat_ctx = params.anatomy and anatomy.context{
		inserter_ips = ips, output_ips = output_ips, long_ips = params.long_ips,
		missing = missing, fuel_of = fuel_of, belt_input = belt_input,
		lane2 = params.lane2 or nil, force = force } or nil

	-- items some buildable burner crafting machine eats: demands for these
	-- prefer electric-craftable recipes (see choose_recipe). Precomputed so
	-- no worklist ordering can pick the wrong recipe first.
	local fuel_items = {}
	do
		local seen = {}
		for _, m in pairs(machines) do
			if not seen[m.name] then
				seen[m.name] = true
				local fuel = fuel_of(m)
				if fuel then fuel_items[key("item", fuel.name)] = true end
			end
		end
	end

	local anat_calls = 0 -- S9 probe: effective twin executions (result.anat_calls)
	local function effective_crafts(proto, machine, anat)
		-- S9 (DESIGN.md 4.7): the anatomy path prices through the shared
		-- slot model (scripts/anatomy.lua, its numeric twin); anat == nil
		-- and no params.anatomy — every other caller — runs the verbatim
		-- code below (G-HASH: classic is frozen)
		if anat or anat_ctx then
			anat_calls = anat_calls + 1
			return anatomy.eff_crafts(proto, machine, anat or anat_ctx)
		end
		local cap = machine_speed(machine) / proto.energy
		if not ips then return cap end
		-- a FULL catalyst ingredient never rides an input belt: it has its
		-- own re-pickup inserter on the output belt (mirrored in the
		-- layout). A PARTIAL catalyst still rides the belt, but only for
		-- the NET share the re-pickup can't recover
		local catalyst = protos.catalyst_of(proto)
		if catalyst then cap = math.min(cap, ips / catalyst.repick) end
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
		if #items >= 3 then
			local function ext(i)
				return missing[key("item", items[i].name)] ~= nil
			end
			if ext(3) then
				if not ext(2) then
					items[2], items[3] = items[3], items[2]
				elseif not ext(1) then
					items[1], items[3] = items[3], items[1]
				end
			end
		end
		-- burner fuel rides the slot after the real item ingredients (its
		-- inserter drops into the machine's fuel slot like any feed)
		local fuel = fuel_of(machine)
		if fuel then
			items[#items + 1] = { name = fuel.name,
				amount = protos.energy_per_craft(proto, machine) / fuel.fuel_value }
		end
		-- ingredient 1: near belt (configured inserter); 2: far belt
		-- (long-handed); 3: side spur (configured inserter again)
		for i, ing in ipairs(items) do
			if i > 3 then break end
			local through = (i == 2) and long_ips or ips
			cap = math.min(cap, belt_input(through, i, ing.name) / ing.amount)
		end
		local out_items = protos.item_output(proto, protos.prod_bonus(proto, machine, force))
		if out_items > 0 then cap = math.min(cap, output_ips / out_items) end
		return cap
	end

	-- Player-pinned machine for a recipe, validated: still a buildable,
	-- surface-legal crafting machine for the recipe's category. A stale name
	-- (mod update, unresearched) silently falls back to the automatic pick.
	local buildable = protos.buildable_items(force)
	-- S12 (DESIGN 4.7 hardware, flag B): the policy's automatic pick -
	-- the same category union recipe_machine walks, but ranked over the
	-- FULL per-category lists by better_policy (tiles per productivity-
	-- adjusted craft); productivity-bonus machines keep their bonus in
	-- the rank denominator (never pruned for size). Cache per recipe
	-- name: the solve queries the same recipes repeatedly. Flag off =>
	-- nil here and machine_for's fallback stays the verbatim
	-- recipe_machine below (G-HASH: classic untouched).
	local policy_cache
	if params.machine_policy then policy_cache = {} end
	local function policy_machine(proto)
		if not policy_cache then return nil end
		local hit = policy_cache[proto.name]
		if hit ~= nil then return hit or nil end
		local best_key, best_m
		for _, c in ipairs(protos.recipe_categories(proto)) do
			local l = machine_list[c]
			for _, m in ipairs(l or {}) do
				-- S12 fix round: fallback_only marks only a whole
				-- category being unbuildable (:119-125), so an
				-- UNRESEARCHED-but-faster machine in a buildable
				-- category used to ride fb=0 and could out-rank the
				-- buildable pick on tiles-per-craft. The tier must
				-- ask the actual question: buildable for THIS force
				-- (same test build_machine_index tiers on at :109) -
				-- anything else is a fallback, whatever its category.
				-- Total-order determinism intact: the key keeps the
				-- name tie-break last.
				local fb = (fallback_only[m.name]
						or not protos.is_buildable(m, buildable))
					and 1 or 0
				local bur = m.burner_prototype and 1 or 0
				local eff = effective_crafts(proto, m)
				local prod = protos.prod_bonus(proto, m, force)
				local mw, mh = protos.footprint(m)
				local tiles = mw * mh
				local crafts = eff * (1 + prod)
				local tpc = (crafts and crafts > 0)
					and tiles / crafts or math.huge
				local k = { fb, bur, tpc, tiles,
					-(crafts or 0), m.name }
				if better_policy(k, best_key) then
					best_key, best_m = k, m
				end
			end
		end
		policy_cache[proto.name] = best_m or false
		return best_m
	end
	local function machine_for(proto)
		local name = machine_overrides[proto.name]
		local m = name and prototypes.entity[name]
		local fits = false
		if m and not m.hidden and m.crafting_categories then
			for _, c in ipairs(protos.recipe_categories(proto)) do
				if m.crafting_categories[c] then fits = true end
			end
		end
		if fits and conditions_ok(m.surface_conditions, surface)
			and protos.is_buildable(m, buildable) then
			return m
		end
		-- S12: the policy only replaces the AUTOMATIC pick; the player
		-- override path above is byte-identical either way
		return policy_machine(proto) or recipe_machine(machines, proto)
	end

	-- Explicit recipe pick for an item. Unlike choose_recipe this skips the
	-- main-product rule (the player may deliberately reach for recycling or
	-- casting), but keeps the machine and net-positive checks. by_product
	-- membership already proves enabled/visible/surface-ok. Invalid names
	-- fall back to the automatic choice.
	local function override_recipe(k)
		local name = recipe_overrides[k]
		if not name then return nil end
		for _, proto in ipairs(by_product[k] or {}) do
			if proto.name == name and recipe_machine(machines, proto)
				and net_output_per_craft(proto, k) > EPS then
				return proto
			end
		end
		return nil
	end

	local demanded = {} -- non-provided item keys seen: candidate list domain

	-- MINING: a target that is an ore patch here gets a drill field
	-- (scripts/miner.lua) — best electric drill, count from the rate. An
	-- explicit recipe pick (coal-synthesis) builds it instead, and so does
	-- an ore no electric drill can mine.
	local mine_steps = {}
	for _, t in pairs(params.targets) do
		local k = key(t.type, t.name)
		local resource = t.type == "item" and mined[t.name]
		if resource then
			demanded[k] = true -- the tree still offers its recipes
			local drills = override_recipe(k) and {}
				or protos.drill_choices(resource, surface, force)
			local drill = drills[1]
			for _, name in ipairs(drills) do
				if name == machine_overrides["mine/" .. t.name] then
					drill = name
				end
			end
			if drill and pending[k] then
				local per = protos.drill_rate(drill, resource, force)
				mine_steps[#mine_steps + 1] = {
					kind = "mine", recipe = "mine/" .. t.name,
					item = k, resource = resource, machine = drill,
					machine_choices = drills, per_drill = per,
					count = math.max(1, math.ceil(pending[k] / per - 1e-6)),
					crafts_per_sec = pending[k],
				}
				pending[k] = nil
			elseif not drill then
				mined[t.name] = nil -- no drill: build it if a recipe can
			end
		end
	end

	-- items that appear by SPOILING another item (iron bacteria -> iron
	-- ore): spoil_from["item/iron-ore"] = { "iron-bacteria" }, name-sorted
	local spoil_from = {}
	for name, item in pairs(prototypes.item or {}) do
		local ok, res = pcall(function() return item.spoil_result end)
		if ok and res and res.name then
			local rk = key("item", res.name)
			spoil_from[rk] = spoil_from[rk] or {}
			table.insert(spoil_from[rk], name)
		end
	end
	for _, list in pairs(spoil_from) do table.sort(list) end

	-- is this ingredient SELF-CONTAINED — obtainable without shipping in a
	-- foreign resource? Producible by a usable recipe here, provided by the
	-- player, or the spoil result of something producible (a factory that
	-- carries nutrients sheds spoilage on its own belts)
	local function producible(kk)
		for _, p in ipairs(by_product[kk] or {}) do
			if recipe_machine(machines, p) and net_output_per_craft(p, kk) > EPS then
				return true
			end
		end
		return false
	end
	local function self_ok(itype, iname)
		local ik = key(itype, iname)
		if provided[ik] or producible(ik) then return true end
		if itype == "item" then
			for _, src in ipairs(spoil_from[ik] or {}) do
				if producible(key("item", src)) then return true end
			end
		end
		return false
	end

	-- explicit "spoil/<src>" recipe override for k
	local function spoil_override(k)
		local src = recipe_overrides[k]
			and recipe_overrides[k]:match("^spoil/(.+)$")
		if not src then return nil end
		for _, s in ipairs(spoil_from[k] or {}) do
			if s == src then return src end
		end
		return nil
	end
	-- auto-pick a spoil source only when it can itself be produced by a
	-- real recipe on this surface — everywhere bacteria can't be
	-- cultivated, ore stays a plain raw input. A source whose own recipe
	-- CONSUMES k is a net-negative loop and diverges (spoilage "made" by
	-- spoiling nutrients that cost 10 spoilage each) — skipped. Among
	-- qualifying sources, the fastest-spoiling wins (best throughput per
	-- buffer chest: jelly over 2-hour bioflux).
	-- ...and the net-negative check must be TRANSITIVE: crafting the source
	-- may burn fuel (nutrients) whose own recipe consumes k — the real game
	-- offered to "produce" spoilage by rotting agricultural science packs
	-- whose biochambers eat 5 spoilage worth of nutrients per 1 yielded,
	-- and demand diverged. Walk the would-be production chain, fuel
	-- included; any path back to k rejects the source.
	local function chain_demands(ik, k, seen)
		if ik == k then return true end
		if seen[ik] or provided[ik] or external[ik] then return false end
		if ik:sub(1, 5) == "item/" and mined[ik:sub(6)]
			and not override_recipe(ik) then
			return false -- mined: ships in
		end
		seen[ik] = true
		local proto = override_recipe(ik)
			or choose_recipe(by_product[ik], ik, machines,
				fuel_items[ik], self_ok)
		if not proto then return false end -- ships in from outside
		for _, ing in pairs(proto.ingredients) do
			if chain_demands(key(ing.type, ing.name), k, seen) then
				return true
			end
		end
		local machine = machine_for(proto)
		local fuel = machine and fuel_of(machine)
		if fuel and chain_demands(key("item", fuel.name), k, seen) then
			return true
		end
		return false
	end

	local function spoil_auto(k)
		local best, best_ticks
		for _, src in ipairs(spoil_from[k] or {}) do
			local sk = key("item", src)
			-- main_only: a fallback-produced source (mash via fruit
			-- processing) must not turn "demand spoilage" into "import
			-- fruit and rot it" — shipping spoilage directly is cheaper
			local r = override_recipe(sk)
				or choose_recipe(by_product[sk], sk, machines,
					fuel_items[sk], self_ok, true)
			local ok = r ~= nil and not chain_demands(sk, k, {})
			if ok then
				local sp = prototypes.item[src]
				local ticks = (sp and sp.get_spoil_ticks and sp.get_spoil_ticks()) or 0
				if not best or ticks < best_ticks
					or (ticks == best_ticks and src < best) then
					best, best_ticks = src, ticks
				end
			end
		end
		return best
	end

	-- Fluid demands expand like item demands when a REAL producer chain
	-- exists on this surface — the piper routes pipes from the producer
	-- block's export header to every consumer's supply points. Guards, in
	-- order: (1) the barrel-loop walk (water via empty-water-barrel
	-- demands water-barrel, which demands water: rejected); (2) non-target
	-- fluids must come from a SINGLE-fluid-product recipe (oil-processing
	-- style multi-fluid headers aren't routable yet); (3) on PLANETS,
	-- non-target fluids expand only when every ITEM ingredient of the
	-- recipe has an on-surface producer — fluids with environmental
	-- sources (offshore water on Nauvis) must stay external infinity-pipe
	-- inputs instead of absurd import chains (melting shipped ice for
	-- water). Gravity-0 platforms skip (3): nothing is pumpable in space,
	-- so a chain built on shipped items (dissolving imported holmium ore)
	-- IS the intended supply, and producer-less item ingredients are
	-- routable belt externals anyway (user report: electrolyte's
	-- holmium-solution input was never produced). Explicit recipe choices
	-- also skip (3): their item ingredients can enter through supply belts.
	-- Targets skip (2)/(3): the player asked for the fluid itself.
	local space = false
	pcall(function() space = surface.get_property("gravity") == 0 end)
	local target_fluids = {}
	for _, t in pairs(params.targets) do
		if t.type == "fluid" then target_fluids[key(t.type, t.name)] = true end
	end
	local function fluid_expandable(k, explicit)
		local selected = explicit or override_recipe(k)
		if not selected and not target_fluids[k] and natives and natives[k] then
			return false
		end
		local proto = selected
			or choose_recipe(by_product[k], k, machines, fuel_items[k], self_ok)
		if not proto then return false end
		for _, ing in pairs(proto.ingredients) do
			if chain_demands(key(ing.type, ing.name), k, {}) then
				return false
			end
		end
		if target_fluids[k] then return true end
		local nf = 0
		for _, p in pairs(proto.products) do
			if p.type == "fluid" then nf = nf + 1 end
		end
		if nf > 1 then return false end
		if not space and not selected then
			for _, ing in pairs(proto.ingredients) do
				if (ing.type or "item") == "item" then
					local ik = key("item", ing.name)
					if not provided[ik] and not external[ik] and not (natives and natives[ik])
						and not override_recipe(ik)
						and not choose_recipe(by_product[ik], ik, machines,
							fuel_items[ik], self_ok) then
						return false
					end
				end
			end
		end
		return true
	end

	-- INGREDIENT cycles only: catalysts (cultivation eats its own
	-- product) and fuel loops (biochambers burning nutrients) are
	-- deliberate and get seeders below; a cycle through plain ingredients
	-- (coal-synthesis -> carbon -> coal) has no seeder and diverges
	local function ingredient_cycle(ik, k, seen)
		if ik == k then return true end
		if seen[ik] or provided[ik] or external[ik] then return false end
		if ik:sub(1, 5) == "item/" and mined[ik:sub(6)]
			and not override_recipe(ik) then
			return false
		end
		seen[ik] = true
		local proto = override_recipe(ik)
			or choose_recipe(by_product[ik], ik, machines,
				fuel_items[ik], self_ok)
		if not proto then return false end
		for _, ing in pairs(proto.ingredients) do
			local nk = key(ing.type, ing.name)
			if nk ~= ik and ingredient_cycle(nk, k, seen) then
				return true
			end
		end
		return false
	end
	local loop_cache = {}
	local function loops_back(proto, k)
		if loop_cache[k] == nil then
			local loops = false
			for _, ing in pairs(proto.ingredients) do
				local ik = key(ing.type, ing.name)
				if ik ~= k and ingredient_cycle(ik, k, {}) then
					loops = true
					break
				end
			end
			loop_cache[k] = loops
		end
		return loop_cache[k]
	end

	local function drain()
	for _ = 1, MAX_ITERATIONS do
		-- pop the smallest key: deterministic regardless of hash order
		local k
		for pk in pairs(pending) do
			if k == nil or pk < k then k = pk end
		end
		if not k then break end
		local rate = pending[k]
		pending[k] = nil

		-- Drain banked byproducts first (this is what closes reprocessing loops).
		local banked = surplus[k]
		if banked and banked > EPS then
			local used = math.min(banked, rate)
			surplus[k] = banked - used
			rate = rate - used
		end

		if rate > EPS then
			if provided[k] then
				raw[k] = (raw[k] or 0) + rate
			elseif external[k] then
				-- player marked it "provide externally": same path as items
				-- with no recipe (supply chests/loaders in the blueprint)
				demanded[k] = true
				missing[k] = (missing[k] or 0) + rate
			elseif k:sub(1, 5) == "item/" and mined[k:sub(6)]
				and not override_recipe(k) then
				-- mined here (ore patch): ship it in like any raw input,
				-- even when a recipe exists — only an explicit pick builds
				-- it (see protos.mined_items)
				demanded[k] = true
				missing[k] = (missing[k] or 0) + rate
			elseif k:sub(1, 6) == "fluid/" and not fluid_expandable(k) then
				-- fluids without a routable on-surface producer chain become
				-- external inputs (infinity pipes at the consumers); see
				-- fluid_expandable for the guards
				demanded[k] = true
				missing[k] = (missing[k] or 0) + rate
			else
				demanded[k] = true
				local proto = override_recipe(k)
				if not proto then
					proto = choose_recipe(by_product[k], k, machines,
						fuel_items[k], self_ok)
					-- an AUTO pick whose chain needs k itself diverges
					-- (platform carbon via coal: coal-synthesis eats
					-- carbon) — ship k in instead, like fluids do
					if proto and loops_back(proto, k) then proto = nil end
				end
				if proto then
					-- built-in machine productivity scales products (the
					-- validity checks above stay at prod 0, conservative)
					local machine = machine_for(proto)
					local prod = protos.prod_bonus(proto, machine, force)
					local crafts = rate / net_output_per_craft(proto, k, prod)
					local step = steps[proto.name]
					if not step then
						order = order + 1
						step = { proto = proto, crafts = 0, order = order,
							item = k }
						-- burner machines eat fuel per craft; the demand
						-- rides the same worklist (biochambers making their
						-- own nutrients converge: self-fuel ratio ~0.0125)
						local fuel = fuel_of(machine)
						if fuel then
							step.fuel = { name = fuel.name,
								per_craft = protos.energy_per_craft(proto, machine)
									/ fuel.fuel_value }
						end
						steps[proto.name] = step
					end
					step.crafts = step.crafts + crafts
					for _, ing in pairs(proto.ingredients) do
						local ik = key(ing.type, ing.name)
						if ik ~= k then -- catalyst use of k is already netted out
							pending[ik] = (pending[ik] or 0) + crafts * ing.amount
							local ex = edges[ik]
							if not ex then ex = {}; edges[ik] = ex end
							ex[proto.name] = (ex[proto.name] or 0)
								+ crafts * ing.amount
						end
					end
					if step.fuel and step.fuel.per_craft > 0 then
						local fk = key("item", step.fuel.name)
						pending[fk] = (pending[fk] or 0)
							+ crafts * step.fuel.per_craft
						local ex = edges[fk]
						if not ex then ex = {}; edges[fk] = ex end
						ex[proto.name] = (ex[proto.name] or 0)
							+ crafts * step.fuel.per_craft
					end
					for i, product in ipairs(proto.products) do
						local pk = key(product.type, product.name)
						if pk ~= k then
							surplus[pk] = (surplus[pk] or 0)
								+ crafts * protos.product_amount(proto, i, product, prod)
						end
					end
				else
					-- spoil steps age items in plain buffer chests — and
					-- Space Age gravity-locks every plain chest off space
					-- platforms, so a surface with no legal container gets
					-- no spoil steps at all (the item ships in instead)
					local src = protos.chest_name(buildable, surface)
						and (spoil_override(k) or spoil_auto(k)) or nil
					if src then
						-- spoilage conversion: 1 source item ages into 1
						-- result item in a buffer chest (no machine). The
						-- synthetic proto keeps the topo sort, headroom and
						-- layout row plans working unmodified.
						local sname = "spoil/" .. src
						local step = steps[sname]
						if not step then
							order = order + 1
							step = { kind = "spoil", crafts = 0, order = order,
								item = k, source_item = src,
								proto = { name = sname, energy = 0,
									ingredients = { { type = "item",
										name = src, amount = 1 } },
									products = { { type = "item",
										name = k:sub(6), amount = 1 } } } }
							steps[sname] = step
						end
						step.crafts = step.crafts + rate
						local sk = key("item", src)
						pending[sk] = (pending[sk] or 0) + rate
						-- S9 (MINOR 3): the same producer->consumer edge
						-- recording the drain loop does above, keyed by
						-- the CONSUMER's proto name (the spoil step's
						-- synthetic proto) everywhere
						local ex = edges[sk]
						if not ex then ex = {}; edges[sk] = ex end
						ex[sname] = (ex[sname] or 0) + rate
					else
						missing[k] = (missing[k] or 0) + rate
					end
				end
			end
		end
	end
	end
	drain()

	-- CATALYST SEEDERS. A step that consumes its own product (bacteria
	-- cultivation: 1 in, 4 out) self-sustains once running but starts
	-- EMPTY. Add one machine running an alternative recipe for the
	-- catalyst (the game's probabilistic bootstrap recipes exist exactly
	-- for this) so the loop primes itself and re-primes after outages;
	-- belt backpressure throttles it once the loop saturates. The seeder
	-- banks NOTHING — its output is pure priming headroom on the belts.
	do
		local names = {}
		for name in pairs(steps) do names[#names + 1] = name end
		table.sort(names)
		local added = false
		for _, name in ipairs(names) do
			local step = steps[name]
			local catalyst, fuel_loop
			if not step.kind and not step.seeder then
				-- PARTIAL catalysts (asteroid crushing's 0.2 chunk return)
				-- get no seeder: the loop cannot self-sustain and the input
				-- belt both primes and supplies it
				local cat = protos.catalyst_of(step.proto)
				if cat and not cat.partial then catalyst = cat.name end
				-- FUEL SELF-LOOP: the recipe has no catalyst, but the
				-- MACHINE burns the step's own product (nutrients-from-
				-- bioflux in a biochamber burning nutrients). Same
				-- empty-start problem, same cure: one seeder machine
				if not catalyst and step.fuel then
					for _, p in pairs(step.proto.products) do
						if p.type == "item" and p.name == step.fuel.name then
							catalyst = p.name
							fuel_loop = true
						end
					end
				end
			end
			local ck = catalyst and key("item", catalyst)
			if ck and not provided[ck] and not external[ck] then
				local seeder
				if fuel_loop then
					-- the fuel seeder must be able to START with nothing:
					-- refuse recipes whose own machine burns the looped
					-- item, and honor the normal auto-pick preferences
					-- (hazard-free, self-contained — the whole point is
					-- an electric nutrients-from-spoilage, not fish)
					local cands = {}
					for _, proto in ipairs(by_product[ck] or {}) do
						if proto.name ~= step.proto.name
							and recipe_machine(machines, proto)
							and net_output_per_craft(proto, ck) > EPS then
							local m = machine_for(proto)
							local f = m and fuel_of(m)
							if not (f and key("item", f.name) == ck) then
								cands[#cands + 1] = proto
							end
						end
					end
					seeder = choose_recipe(cands, ck, machines, true, self_ok)
				else
					-- any OTHER recipe producing the catalyst qualifies;
					-- the deterministic-main preference is deliberately
					-- ignored (bootstrap recipes are probabilistic by
					-- design)
					for _, proto in ipairs(by_product[ck] or {}) do
						local main = proto.main_product
						if proto.name ~= step.proto.name and main
							and key(main.type, main.name) == ck
							and recipe_machine(machines, proto)
							and net_output_per_craft(proto, ck) > EPS then
							seeder = proto
							break
						end
					end
				end
				if seeder and not steps["seeder/" .. seeder.name] then
					local machine = machine_for(seeder)
					local crafts = effective_crafts(seeder, machine)
					local n = 1
					if not fuel_loop then
						-- catalyst seeders scale with the loop they prime:
						-- one machine's trickle halves at every splitter
						-- and the far rows' share rots before arriving
						-- (bacteria: 60s). One seeder per ~8 loop machines
						local per_m = effective_crafts(step.proto,
							machine_for(step.proto))
						local loop_m = math.ceil(step.crafts
							/ math.max(per_m, 1e-9))
						n = math.min(4, math.max(1, math.ceil(loop_m / 8)))
						crafts = crafts * n
					end
					if fuel_loop then
						-- one machine's trickle crosses the whole map and
						-- every fuel inserter en route intercepts it before
						-- the far consumers see any — priming took forever
						-- (user report). Scale the kick-starter to ~30% of
						-- the loop's steady fuel demand, capped: enough to
						-- prime in minutes, still a rounding error once the
						-- loop feeds itself and backpressure idles them
						local demand = 0
						for _, other in pairs(steps) do
							if other.fuel and other.fuel.name == catalyst then
								demand = demand + other.crafts
									* other.fuel.per_craft
							end
						end
						local per = crafts * net_output_per_craft(seeder, ck)
						if per > EPS then
							n = math.min(6, math.max(1,
								math.ceil(demand * 0.3 / per)))
						end
						crafts = crafts * n
						-- remember the loop step: the layout must stack
						-- the kick-starter BESIDE it (fuel makes no topo
						-- edges, so the seeder would drift to the far end)
						step.loop_seeded = ck
						-- and the loop itself must hug its INGREDIENT's
						-- producer (bioflux chambers): their fuel comes
						-- from this loop, so any distance between them is
						-- a splitter tree the priming trickle must survive
						for _, ing in pairs(step.proto.ingredients) do
							local ik2 = key(ing.type, ing.name)
							for _, other in pairs(steps) do
								if other ~= step and other.item == ik2 then
									step.stack_target = ik2
									break
								end
							end
							if step.stack_target then break end
						end
					end
					order = order + 1
					local s = { proto = seeder, crafts = crafts,
						order = order, item = ck, seeder = true,
						machines_n = n,
						-- catalyst seeders feed the separate priming
						-- network; fuel seeders join the item's normal
						-- flow (their nutrients ride the fuel belts)
						prime = not fuel_loop or nil }
					local fuel = fuel_of(machine)
					if fuel then
						s.fuel = { name = fuel.name,
							per_craft = protos.energy_per_craft(seeder, machine)
								/ fuel.fuel_value }
						local fk = key("item", fuel.name)
						pending[fk] = (pending[fk] or 0)
							+ crafts * s.fuel.per_craft
						-- S9 (MINOR 3): one consumer-key scheme for every
						-- edges site — the consumer step's PROTO NAME
						-- (seeders: the seeder recipe's name; a plan with
						-- both a normal and a seeder step of one recipe
						-- merges their appetite, by design)
						local ex = edges[fk]
						if not ex then ex = {}; edges[fk] = ex end
						ex[seeder.name] = (ex[seeder.name] or 0)
							+ crafts * s.fuel.per_craft
					end
					steps["seeder/" .. seeder.name] = s
					for _, ing in pairs(seeder.ingredients) do
						local ik = key(ing.type, ing.name)
						-- a seeder's inputs must exist BEFORE the factory
						-- runs — spoil-sourcing them (rot fresh nutrients
						-- into spoilage to feed the spoilage seeder...)
						-- needs production already flowing, which is the
						-- very thing the seeder bootstraps. If no recipe
						-- the auto-pick accepts can craft the ingredient
						-- (main-product rule and all), ship it in.
						if ing.type == "item" and not provided[ik]
							and not external[ik] and not override_recipe(ik)
							and not choose_recipe(by_product[ik], ik,
								machines, fuel_items[ik], self_ok) then
							external[ik] = true
						end
						pending[ik] = (pending[ik] or 0) + crafts * ing.amount
						local ex = edges[ik]
						if not ex then ex = {}; edges[ik] = ex end
						ex[seeder.name] = (ex[seeder.name] or 0)
							+ crafts * ing.amount
					end
					added = true
				end
			end
		end
		if added then drain() end
	end

	-- SURPLUS HEADROOM. Rows break exactly at trunk-demand boundaries,
	-- so coverage needs no bulk slack — but a little spare production
	-- lets lanes refill after junction transients instead of demanding
	-- eternally perfect side-load timing. Added here, inside
	-- propagation, so the extra machines' ingredient appetite flows
	-- down to their producers. params.headroom:
	--   nil / 0       off: exact provisioning (default)
	--   "auto"        one machine's worth per parallel trunk
	--   0 < n < 1     flat fraction of every step's demanded crafts
	local mode = params.headroom
	if (mode == "auto" and params.belt_ips)
		or (type(mode) == "number" and mode > 0) then
		for _ = 1, 6 do
			local names = {}
			for name in pairs(steps) do names[#names + 1] = name end
			table.sort(names)
			local added = false
			for _, name in ipairs(names) do
				local step = steps[name]
				local have = step.headroom or 0
				local want
				-- seeders are fixed priming machines, never scaled
				if step.seeder then
					want = nil
				elseif type(mode) == "number" then
					want = (step.crafts - have) * mode
				else
					local out_items = 0
					local prod = step.kind ~= "spoil"
						and protos.prod_bonus(step.proto, machine_for(step.proto), force) or 0
					for i, p in ipairs(step.proto.products) do
						if p.type == "item" then
							out_items = out_items + protos.product_amount(step.proto, i, p, prod)
						end
					end
					local flow = step.crafts * out_items
					if out_items > 0 and flow > params.belt_ips * 1.02 then
						local trunks = math.ceil(flow / (params.belt_ips * 1.02))
						-- spoil buffers have no machine: one chest's worth
						-- (inserter-bound) of headroom per trunk
						local eff = ips and math.min(ips, params.belt_ips / 2)
						want = trunks * (step.kind == "spoil"
							and (eff and eff * EXTRACT_DUTY or 0)
							or effective_crafts(step.proto, machine_for(step.proto)))
					end
				end
				if want and want > have + EPS then
					local extra = want - have
					step.headroom = want
					step.crafts = step.crafts + extra
					for _, ing in pairs(step.proto.ingredients) do
						local ik = key(ing.type, ing.name)
						pending[ik] = (pending[ik] or 0)
							+ extra * ing.amount
						-- S9 (MINOR 3): headroom appetite rides the same
						-- edges map (consumer = the step's proto name)
						local ex = edges[ik]
						if not ex then ex = {}; edges[ik] = ex end
						ex[step.proto.name] = (ex[step.proto.name] or 0)
							+ extra * ing.amount
					end
					if step.fuel and step.fuel.per_craft > 0 then
						local fk = key("item", step.fuel.name)
						pending[fk] = (pending[fk] or 0)
							+ extra * step.fuel.per_craft
						local ex = edges[fk]
						if not ex then ex = {}; edges[fk] = ex end
						ex[step.proto.name] = (ex[step.proto.name] or 0)
							+ extra * step.fuel.per_craft
					end
					added = true
				end
			end
			if not added then break end
			drain()
		end
	end

	local result = {
		steps = {},
		requested = requested,
		rate_headroom = mode,
		raw = raw,
		missing = missing,
		surplus = surplus,
		unconverged = next(pending) ~= nil,
		edges = edges,
		-- S9 probe evidence: twin executions this solve — assigned
		-- below, after the emit loop (the last effective_crafts calls
		-- live THERE, at the step-emission count math)
	}
	for _, name in ipairs{"constant-combinator", "decider-combinator"} do
		local entity = prototypes.entity[name]
		if not entity or not protos.is_buildable(entity, buildable)
			or not conditions_ok(entity.surface_conditions, surface) then
			result.rate_control_unavailable = true
			break
		end
	end
	for _, ms in ipairs(mine_steps) do result.steps[#result.steps + 1] = ms end

	-- All valid recipe choices per demanded item, for the GUI's dropdowns.
	-- The main-product rule is deliberately NOT applied: an explicit player
	-- choice may reach for recycling/casting recipes the auto pick refuses.
	-- Names only — the result is stored in `storage` and must serialize.
	result.candidates = {}
	for k in pairs(demanded) do
		local list = {}
		for _, proto in ipairs(by_product[k] or {}) do
			if recipe_machine(machines, proto) and net_output_per_craft(proto, k) > EPS
				and (k:sub(1, 6) ~= "fluid/" or fluid_expandable(k, proto)) then
				list[#list + 1] = proto.name
			end
		end
		-- spoilage sources are always offered (even where their recipe
		-- isn't available — the source can be shipped in instead)
		for _, src in ipairs(spoil_from[k] or {}) do
			list[#list + 1] = "spoil/" .. src
		end
		if list[1] then result.candidates[k] = list end
	end

	-- Topologically order the steps: consumers first, producers last. The
	-- layout stamps the list back-to-front, so producers end up at the TOP of
	-- the area and material flows downward — demand order alone can stack a
	-- producer below its consumer and force routes uphill through congestion.
	local list = {}
	for _, step in pairs(steps) do list[#list + 1] = step end
	table.sort(list, function(a, b) return a.order < b.order end)

	local produces = {}
	for i, step in ipairs(list) do
		for _, p in pairs(step.proto.products) do
			local pk = key(p.type, p.name)
			produces[pk] = produces[pk] or i
		end
	end
	local indeg, consumers = {}, {}
	for i = 1, #list do
		indeg[i] = 0
		consumers[i] = {}
	end
	for i, step in ipairs(list) do
		for _, ing in pairs(step.proto.ingredients) do
			local p = produces[key(ing.type, ing.name)]
			if p and p ~= i then
				consumers[p][#consumers[p] + 1] = i
				indeg[i] = indeg[i] + 1
			end
		end
	end
	local topo, done = {}, {}
	while #topo < #list do
		local pick
		for i = 1, #list do
			if not done[i] and indeg[i] == 0 and (not pick or i < pick) then pick = i end
		end
		if not pick then -- recipe cycle (reprocessing): break at the smallest
			for i = 1, #list do
				if not done[i] and (not pick or i < pick) then pick = i end
			end
		end
		done[pick] = true
		topo[#topo + 1] = pick
		for _, c in ipairs(consumers[pick]) do indeg[c] = indeg[c] - 1 end
	end


	for i = #topo, 1, -1 do -- topo is producers-first; emit consumers-first
		local step = list[topo[i]]
		if step.kind == "spoil" then
			-- a chest converts source -> result at the lesser of what its
			-- two inserters move and what can spoil through its inventory.
			-- Sized by the EXTRACT side, the slower direction — and capped
			-- by the LANE: a chest->belt inserter drops everything onto ONE
			-- lane, so half a belt is its hard ceiling no matter how big
			-- researched hands get (maxed bulk research = hand 12 = a
			-- pretend 28.8/s that planned 2 boxes for a FULL belt). And a
			-- buffer served at exactly its arrival rate never drains a
			-- backlog, so the budget stays well under the ceiling
			local chest = protos.chest_name(buildable, surface)
			local eff = ips and (params.belt_ips
				and math.min(ips, params.belt_ips / 2) or ips)
			local per = eff and eff * EXTRACT_DUTY or step.crafts
			local src = prototypes.item and prototypes.item[step.source_item]
			local secs = src and src.get_spoil_ticks
				and (src.get_spoil_ticks() / 60) or 0
			if secs > 0 then
				local ok, slots = pcall(function()
					return prototypes.entity[chest].get_inventory_size(
						defines.inventory and defines.inventory.chest)
				end)
				local capacity = ((ok and slots) or 48)
					* ((src and src.stack_size) or 50)
				per = math.min(per, capacity / secs)
			end
			table.insert(result.steps, {
				kind = "spoil", recipe = step.proto.name,
				source_item = step.source_item,
				machine = chest,
				count = math.max(1, math.ceil(step.crafts / per - 1e-6)),
				crafts_per_sec = step.crafts,
				item = step.item,
			})
		else
			local machine = machine_for(step.proto)
			local crafts_per_machine = effective_crafts(step.proto, machine)
			local crafts = step.crafts
			local count = math.max(1, math.ceil(crafts / crafts_per_machine - 1e-6))
			local exported, perishable, target_crafts = false, false, math.huge
			local productivity = protos.prod_bonus(step.proto, machine, force)
			for i, product in ipairs(step.proto.products) do
				local request = requested[key(product.type, product.name)]
				if request then
					exported = true
					local yield = protos.product_amount(step.proto, i, product, productivity)
					if yield > 0 then target_crafts = math.min(target_crafts, request / yield) end
				end
				local item = product.type == "item" and prototypes.item[product.name]
				if item and item.get_spoil_ticks() > 0 then perishable = true end
			end
			-- Save a building only when it saves at least a tenth of the row
			-- and the smaller plan still covers 95% without shared demand.
			local all_external = not step.fuel
			for _, ingredient in ipairs(step.proto.ingredients) do
				if not missing[key(ingredient.type, ingredient.name)] then all_external = false break end
			end
			if all_external and not step.seeder and exported and (not mode or mode == 0) and count >= 2 and count <= 10
				and (count - 1) * crafts_per_machine >= crafts * 0.95
				and not edges[step.item] and #step.proto.products == 1 then
				count = count - 1
				crafts = count * crafts_per_machine
				for _, ingredient in ipairs(step.proto.ingredients) do
					local k = key(ingredient.type, ingredient.name)
					missing[k] = missing[k] - (step.crafts - crafts) * ingredient.amount
					edges[k][step.proto.name] = edges[k][step.proto.name] - (step.crafts - crafts) * ingredient.amount
				end
			end

			table.insert(result.steps, {
				recipe = step.proto.name,
				machine = machine.name,
				count = step.seeder and (step.machines_n or 1)
					or count,
				crafts_per_sec = crafts,
				productivity = productivity,
				crafting_capacity = machine_speed(machine) / step.proto.energy,
				rate_target = exported or nil,
				rate_target_crafts = exported and math.min(crafts, target_crafts) or nil,
				rate_perishable = perishable and not step.loop_seeded and not step.stack_target or nil,
				-- 0.2.2: one machine's full-speed crafts/s (compact credits
				-- unlimited-fed rows at capacity, layout.lua cap_rate)
				crafts_per_machine = crafts_per_machine,
				item = step.item,
				fuel = step.fuel,
				seeder = step.seeder,
				prime = step.prime,
				loop_seeded = step.loop_seeded,
				stack_target = step.stack_target,
			})
		end
	end

	-- A fuel LOOP step hugs its ingredient's producer: the producer's
	-- burners run on this loop's output, so stacking them apart puts a
	-- splitter tree between the kick-start trickle and the machines it
	-- must reach first (user: bioflux at the top, complex at the bottom,
	-- circular priming never closed).
	for si = #result.steps, 1, -1 do
		local st = result.steps[si]
		if st.loop_seeded and st.stack_target then
			for li, other in ipairs(result.steps) do
				if other ~= st and other.item == st.stack_target then
					if li ~= si then
						table.remove(result.steps, si)
						table.insert(result.steps,
							si < li and li - 1 or li, st)
					end
					break
				end
			end
		end
	end

	-- FUEL seeders stack right beside the loop they kick-start. Fuel makes
	-- no topo edges (only recipe ingredients do), so the seeder is an
	-- isolated node and drifts to the list's far end — stamped at the
	-- BOTTOM of the map, its trickle diluted through every splitter and
	-- got intercepted by every hungry fuel inserter long before the
	-- amplifier at the top saw a single nutrient (user: unprimed after
	-- 3 minutes). Emit it immediately before its loop step instead: the
	-- layout stamps back-to-front, so it lands directly BELOW the block
	-- whose machines it must feed first.
	for si = #result.steps, 1, -1 do
		local st = result.steps[si]
		if st.seeder and not st.prime then
			for li, other in ipairs(result.steps) do
				if other.loop_seeded == st.item then
					if li ~= si then
						table.remove(result.steps, si)
						table.insert(result.steps,
							si < li and li - 1 or li, st)
					end
					break
				end
			end
		end
	end

	-- S11 (DESIGN 4.7, C5): DIRECT INSERTION fuse (fuse_di). Runs only
	-- when the caller opts in (params.di — pipeline forwards prefs.di,
	-- the harness's di kinds set it; classic and the accepted compact
	-- kinds never do, so their solves stay byte-identical). A producer
	-- P whose WHOLE output is absorbed by ONE consumer C — no residual
	-- anywhere — and where both steps are plain item-only non-spoiling
	-- rows (no catalyst, seeder, fuel, cluster) with P a single-item
	-- product and equal machine heights, becomes a DI group: the layout
	-- stamps the group pattern `P d C d P` (machines alternating in one
	-- row band, machine-adjacent inserter columns d moving P's product
	-- straight into C) and the pair's cable/belt blocks between them
	-- disappear (DESIGN 11: "direct insertion deletes the cable blocks
	-- on circuit plans"). This post-pass sits AFTER the two cluster
	-- post-passes above (ARCH 1.3's 1187-1226 pair) and never touches
	-- their members: the eligibility below excludes loop_seeded /
	-- stack_target / seeder steps outright. Pricing stays classic (the
	-- S10 fix12 rule): the absorbed step keeps its classic caps; the
	-- group only reorders adjacency + marks the pair, so a DI-winning
	-- plan is the same machine list, stamped differently.
	if params.di then
		local function di_plain(st)
			if st.kind == "mine" or st.kind == "spoil" then return false end
			if st.seeder or st.loop_seeded or st.stack_target or st.prime then
				return false
			end
			if st.fuel and st.fuel.per_craft > 0 then return false end
			local proto = prototypes.recipe[st.recipe]
			if not proto then return false end
			if protos.catalyst_of(proto) then return false end
			for _, ing in pairs(proto.ingredients) do
				if (ing.type or "item") ~= "item" then return false end
				if protos.spoil_closure(ing.name)[1]
					or protos.spoils_to_trigger(ing.name) then
					return false
				end
			end
			for _, p in pairs(proto.products) do
				if (p.type or "item") ~= "item" then return false end
			end
			return true
		end
		local function di_step_mh(st)
			local mproto = st.machine and prototypes.entity[st.machine]
			if not mproto then return nil end
			local _, mh = protos.footprint(mproto)
			return mh
		end
		-- Index steps by recipe; a step is a DI producer only when its
		-- demanded product key has exactly ONE consumer in the recorded
		-- flow edges (solver drain loop, S9), nothing banked as
		-- surplus, nothing shipped in as missing and nothing charged
		-- raw — the whole step absorbed by that one edge, so there is
		-- no residual-splitting surgery (DESIGN 4.7 line 578).
		local used = {}
		local groups = {}
		-- S11 fix round (MINOR-1): recipes claimed by an ACCEPTED group,
		-- keyed by recipe -> "P"/"C". The mark loop below tags EVERY
		-- step whose recipe matches a group, so a recipe that is C of
		-- one group and P of another would keep the earlier role in
		-- that chain's elseif and anatomy would under-price its slots
		-- (di_role P prices items = {}). The chain is forbidden at
		-- eligibility instead: such a candidate group is skipped and
		-- recorded in di_skipped.
		local marked = {}
		local di_skipped
		-- a plan TARGET on ik would leak output past C (the drain
		-- charges targets straight off the worklist, never onto an
		-- edge): with surplus/missing/raw all zero, non-target ik is
		-- produced exactly pamt and consumed entirely by its one edge
		local targeted = {}
		for _, t in pairs(params.targets) do
			targeted[key(t.type, t.name)] = true
		end
		for ci = 1, #result.steps do
			local C = result.steps[ci]
			if not used[C.recipe] and di_plain(C) then
				for _, ing in pairs(prototypes.recipe[C.recipe].ingredients) do
					local ik = key("item", ing.name)
					local ex = edges[ik]
					if ex and not used[ik] and not targeted[ik] then
						local pn, pamt, ncons = nil, 0, 0
						for name, amt in pairs(ex) do
							ncons = ncons + 1
							pn, pamt = name, amt
						end
						if ncons == 1 and pn == C.recipe
								and not used[pn] then
							-- the producer of ik: exactly one step
							-- demanded-produces it (two producers of
							-- one absorbed item stay classic-split)
							local P, nprod_step = nil, 0
							for _, st in ipairs(result.steps) do
								if st.item == ik then
									nprod_step = nprod_step + 1
									P = st
								end
							end
							if P and di_plain(P)
									and nprod_step == 1
									and not used[P.recipe]
									and (surplus[ik] or 0) <= EPS
									and (missing[ik] or 0) <= EPS
									and (raw[ik] or 0) <= EPS then
								local pproto =
									prototypes.recipe[P.recipe]
								local nprod = 0
								for _, p in pairs(pproto.products) do
									if (p.type or "item") == "item" then
										nprod = nprod + 1
									end
								end
								local mhP, mhC = di_step_mh(P),
									di_step_mh(C)
								if nprod == 1 and mhP and mhP == mhC then
									-- S11 fix round (MINOR-2): the mark
									-- loop tags EVERY step whose recipe
									-- matches, and layout.di_ppos binds
									-- the FIRST P - a second step with
									-- the same recipe would be tagged
									-- into a group it does not belong
									-- to. Require exactly one P step
									-- and one C step.
									-- S11 fix round (MINOR-1): a recipe
									-- an accepted group already claimed
									-- (as P or C) must not enter a
									-- second group: the mark loop's
									-- elseif chain keeps the earlier
									-- role and anatomy under-prices the
									-- slots (di_role P prices
									-- items = {}). Both are eligibility
									-- guards; the corpus has neither
									-- shape, so the fused set is
									-- unchanged.
									local np, nc = 0, 0
									for _, st in ipairs(result.steps) do
										if st.recipe == P.recipe then
											np = np + 1
										end
										if st.recipe == C.recipe then
											nc = nc + 1
										end
									end
									if np ~= 1 or nc ~= 1 then
										di_skipped = di_skipped or {}
										di_skipped[#di_skipped + 1] = {
											p = P.recipe, c = C.recipe,
											item = ing.name,
											why = "dup-steps:"
												.. tostring(np) .. "~"
												.. tostring(nc) }
									elseif marked[P.recipe]
											or marked[C.recipe] then
										di_skipped = di_skipped or {}
										di_skipped[#di_skipped + 1] = {
											p = P.recipe, c = C.recipe,
											item = ing.name,
											why = "marked:" .. tostring(
												marked[P.recipe]
												and ("P:" .. P.recipe)
												or ("C:" .. C.recipe)) }
									else
										used[ik] = true
										used[P.recipe] = true
										used[C.recipe] = true
										marked[P.recipe] = "P"
										marked[C.recipe] = "C"
										groups[#groups + 1] = {
											p = P.recipe, c = C.recipe,
											item = ing.name, mh = mhP }
									end
								end
							end
						end
					end
				end
			end
		end
		if groups[1] then
			-- NO reorder (the S10 additivity bar): the pair roles go
			-- onto the step records as plain data ONLY - a candidate
			-- without the DI knob lays out the same step order as the
			-- accepted tree byte-for-byte (the S10 fix12 lesson:
			-- anything the di kind perturbs in the shared solve leaks
			-- into the plain arms' machine counts). layout.di_pair
			-- resolves the producer's index from the marks (di_from),
			-- so the band needs no adjacency in the demand list; the
			-- group stamps as ONE block at the consumer's position.
			for _, g in ipairs(groups) do
				for _, st in ipairs(result.steps) do
					if st.recipe == g.p then
						st.di = "P"
						st.di_into = g.c
					elseif st.recipe == g.c then
						st.di = "C"
						st.di_from = g.p
						st.di_item = g.item
					end
				end
			end
			result.di_groups = groups
		end
		-- S11 fix round: the candidates fuse_di skipped at eligibility
		-- (dup-steps / marked role collision), with the reason - plain
		-- evidence for the digest (the accepted groups above are
		-- unchanged; nil whenever nothing was skipped)
		result.di_skipped = di_skipped
	end
	-- S9 probe: the true twin-execution count (effective_crafts runs in
	-- the emit loop above too). nil when params.anatomy was off, so
	-- classic digests stay byte-identical.
	result.anat_calls = anat_ctx and anat_calls or nil
	return result
end

return solver
