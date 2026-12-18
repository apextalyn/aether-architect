-- Convert output targets into machine counts, recipes, and external inputs.
--
-- Recipe chains can loop, so process outstanding demand in a worklist.
-- Reuse by-products before adding ingredient demand or drawing from an
-- external input. Use expected yields for probabilistic recipes and stop
-- with a warning if the worklist does not converge.
--
-- Use unlocked recipes and machines that suit the current surface. The
-- player can pick a recipe or machine, or mark an ingredient as external.
-- `result.candidates` holds the legal recipe choices shown in the planner.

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
-- Rank buildable machines first, then electric machines, then fewer tiles
-- per productivity-adjusted craft. Break ties by footprint, crafting
-- rate, and name.
local function better_policy(a, b)
	if not b then return true end
	for i = 1, 4 do
		if a[i] ~= b[i] then return a[i] < b[i] end
	end
	if a[5] ~= b[5] then return a[5] > b[5] end
	return a[6] < b[6]
end

-- Engine recipe limits apply to item slots, not fluid boxes. Fluid
-- connector geometry is validated by the builder against the placed boxes.
local function exceeds_item_slots(entries, limit)
	if not limit or #entries <= limit then return false end
	local items = 0
	for _, entry in ipairs(entries) do
		if entry.type == "item" then
			items = items + 1
			if items > limit then return true end
		end
	end
	return false
end

function solver.machine_accepts_recipe(machine, recipe)
	if not (machine and recipe and machine.crafting_categories) then return false end
	local compatible = false
	for _, category in ipairs(protos.recipe_categories(recipe)) do
		if machine.crafting_categories[category] then compatible = true; break end
	end
	if not compatible then return false end
	if machine.type == "assembling-machine" or machine.type == "rocket-silo" then
		local fixed = machine.fixed_recipe
		if fixed and fixed.name ~= recipe.name then return false end
	end
	return not exceeds_item_slots(recipe.ingredients, machine.ingredient_count)
		and not exceeds_item_slots(recipe.products, machine.max_item_product_count)
end

local function better_choice(a, b)
	if not b then return true end
	if a.buildable ~= b.buildable then return a.buildable end
	return better_machine(a.machine, b.machine)
end

-- Keep ranked choices, not just the fastest machine in each category:
-- the leader may only accept a fixed recipe or have fewer item slots.
local function build_machine_index(surface, force)
	local buildable = protos.buildable_items(force)
	local by_category = {}
	for _, machine in pairs(prototypes.get_entity_filtered{ { filter = "crafting-machine" } }) do
		if not machine.hidden and conditions_ok(machine.surface_conditions, surface) then
			local choice = { machine = machine, buildable = protos.is_buildable(machine, buildable) and true or false }
			for category in pairs(machine.crafting_categories) do
				local list = by_category[category]
				if not list then list = {}; by_category[category] = list end
				list[#list + 1] = choice
			end
		end
	end
	for _, list in pairs(by_category) do table.sort(list, better_choice) end
	return { by_category = by_category, by_recipe = {} }, buildable
end

-- A recipe may list several categories. Cache the best eligible machine
-- per solve; repeated recipe scoring still avoids scanning the catalog.
local function recipe_machine(machines, recipe)
	local hit = machines.by_recipe[recipe.name]
	if hit ~= nil then return hit or nil end
	local best
	for _, category in ipairs(protos.recipe_categories(recipe)) do
		for _, choice in ipairs(machines.by_category[category] or {}) do
			if solver.machine_accepts_recipe(choice.machine, recipe) then
				if better_choice(choice, best) then best = choice end
				break
			end
		end
	end
	local machine = best and best.machine
	machines.by_recipe[recipe.name] = machine or false
	return machine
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

-- Eligible recipes declare the target as their main product or have no
-- main product and yield it reliably. The latter rule allows crushing
-- and fruit processing without treating random recycling returns as sources.
--
-- For items, prefer recipes that use locally obtainable ingredients, then
-- recipes with item ingredients only. After that, prefer ingredients that
-- do not hatch, self-contained recipes when requested, guaranteed yields,
-- electric machines, then fewer by-products. An item without a usable
-- source becomes an external input.
--
-- `prefer_nonburner` tries electric recipes first so fuel production can
-- start on its own. `self_ok` checks whether an ingredient can be made,
-- supplied, or obtained by spoiling an available item. `main_only` keeps
-- fruit processing from introducing an import chain just to make spoilage.
local OBTAINABLE
local function choose_recipe(candidates, k, machines, prefer_nonburner,
		self_ok, main_only, viable)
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
				-- Compare these recipes in the same ranking so crushing can beat
				-- burning spoilage for carbon on a platform.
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
				-- Count only genuine local sources. Filling and emptying barrels
				-- moves fluid around without producing it. Keep this preference
				-- to item targets so local fluid supplies stay external where appropriate.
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
				if better and (not viable or viable(proto)) then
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
					if not m.hidden and solver.machine_accepts_recipe(m, proto) then
						local legal, c, v = conditions_ok(m.surface_conditions, surface)
						if legal then return nil end
						if not machine or m.name < machine then
							machine, condition, value = m.name, c, v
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

-- The typed plan only covers steady, single-temperature recipe streams.
-- Leave probability, recycling and priming under the old path.
local function steady_material_recipe(proto)
	local inputs, outputs = {}, {}
	for _, ing in ipairs(proto.ingredients) do
		if ing.minimum_temperature or ing.maximum_temperature or ing.temperature then return false end
		inputs[key(ing.type, ing.name)] = true
	end
	for _, product in ipairs(proto.products) do
		local k = key(product.type, product.name)
		if inputs[k] or outputs[k] or product.temperature
			or protos.product_probability(product) < 1 then
			return false
		end
		outputs[k] = true
	end
	return true
end

local function separated_fluid_recipe(proto, auto)
	if not steady_material_recipe(proto) then return false end
	for _, product in ipairs(proto.products) do
		if product.type ~= "fluid" or (auto and not product.amount
				and (not product.amount_min or product.amount_min ~= product.amount_max)) then
			return false
		end
	end
	if auto then
		local seen = {}
		for _, ingredient in ipairs(proto.ingredients) do
			if ingredient.type ~= "fluid" or seen[ingredient.name] then return false end
			seen[ingredient.name] = true
		end
	end
	return true
end

-- Book final planned rates, not rated machine capacity. Keep the legacy
-- maps intact; a capable builder uses this ledger for its covered keys.
local function material_plan(result, provided, external, opened)
	local flows, blocked, inputs = {}, {}, {}
	local function flow(k)
		if not flows[k] then
			flows[k] = { required = 0, produced = 0, internal = 0,
				external = 0, target = 0, surplus = 0, producers = {}, consumers = {}, transfers = {} }
		end
		return flows[k]
	end
	local function producer(k, step, kind, product_index, rate)
		local f = flow(k)
		f.produced = f.produced + rate
		f.producers[#f.producers + 1] = {
			step = step, kind = kind, product_index = product_index, rate = rate,
			internal = 0, target = 0, surplus = 0,
		}
	end
	local function consumer(k, step, kind, ingredient_index, rate)
		inputs[step][#inputs[step] + 1] = k
		local f = flow(k)
		f.required = f.required + rate
		f.consumers[#f.consumers + 1] = {
			step = step, kind = kind, ingredient_index = ingredient_index,
			rate = rate, internal = 0, external = 0,
		}
	end
	for i, step in ipairs(result.steps) do
		step.flow_id = i
		inputs[i] = {}
		local crafts = step.crafts_per_sec
		if step.kind == "mine" then
			-- The target's mining rate is reserved for its own blueprint.
			producer(step.item, i, "mine_target", nil, crafts)
		elseif step.kind == "spoil" then
			blocked[step.item] = true
			blocked[key("item", step.source_item)] = true
		else
			local proto = prototypes.recipe[step.recipe]
			local fuel = step.fuel and key("item", step.fuel.name)
			local steady = not (step.prime or step.seeder or step.loop_seeded or step.di)
				and steady_material_recipe(proto)
			if fuel then
				for _, product in ipairs(proto.products) do
					if key(product.type, product.name) == fuel then steady = false end
				end
				consumer(fuel, i, "fuel", nil, crafts * step.fuel.per_craft)
				if not steady then blocked[fuel] = true end
			end
			for ii, ing in ipairs(proto.ingredients) do
				local k = key(ing.type, ing.name)
				consumer(k, i, "ingredient", ii, crafts * ing.amount)
				if not steady then blocked[k] = true end
			end
			for pi, product in ipairs(proto.products) do
				local k = key(product.type, product.name)
				local amount = protos.product_amount(proto, pi, product, step.productivity)
				producer(k, i, "recipe", pi, crafts * amount)
				if not steady then blocked[k] = true end
			end
		end
	end

	-- A producer depending on the material it would supply is not a
	-- cold-start source. Walk all possible producers, conservatively.
	local function independent(step, k)
		local todo, seen = { step }, { [step] = true }
		while #todo > 0 do
			for _, ik in ipairs(inputs[table.remove(todo)]) do
				if ik == k then return false end
				if not (provided[ik] or external[ik]) then
					local f = flows[ik]
					for _, p in ipairs(f and f.producers or {}) do
						if p.kind ~= "mine_target" and not seen[p.step] then
							seen[p.step] = true
							todo[#todo + 1] = p.step
						end
					end
				end
			end
		end
		return true
	end

	for k in pairs(result.requested) do flow(k) end
	for k, f in pairs(flows) do
		if not blocked[k] then
			local requested = result.requested[k] or 0
			local need = requested
			-- Reserve mine exports first, without making the same ore
			-- available to the factory part of a mixed blueprint.
			for _, p in ipairs(f.producers) do
				if p.kind == "mine_target" then
					p.target = math.min(need, p.rate)
					need = need - p.target
				end
			end
			for _, p in ipairs(f.producers) do
				if p.kind == "recipe" then
					p.target = math.min(need, p.rate)
					need = need - p.target
				end
			end
			f.target = requested - need
			f.target_requested = requested
			f.target_shortfall = need
			local available, dependent = {}, false
			if not (provided[k] or external[k]) and #f.consumers > 0 then
				for i, p in ipairs(f.producers) do
					if p.kind == "recipe" and p.rate - p.target > EPS then
						if independent(p.step, k) then
							available[#available + 1] = i
						else
							dependent = true
						end
					end
				end
			end
			-- The endpoint arrays are ordered by final step and prototype
			-- slot. These are booked shares, not a physical path per source.
			local pi = 1
			for ci, c in ipairs(f.consumers) do
				local left = c.rate
				while left > EPS and available[pi] do
					local producer_index = available[pi]
					local p = f.producers[producer_index]
					local remaining = p.rate - p.target - p.internal
					local share = math.min(left, remaining)
					f.transfers[#f.transfers + 1] = {
						producer = producer_index, consumer = ci, rate = share,
					}
					p.internal = p.internal + share
					c.internal = c.internal + share
					left = left - share
					if remaining - share <= EPS then pi = pi + 1 end
				end
				c.external = left
				if left > EPS then
					c.external_reason = provided[k] and "provided"
						or external[k] and "explicit" or "unproduced"
				end
				f.internal = f.internal + c.internal
				f.external = f.external + c.external
			end
			-- A calculated residual is not evidence that downstream output
			-- self-primes this network. Leave explicit outside inputs alone.
			if dependent and f.external > EPS then f.cold_start_blocked = true end
			for _, p in ipairs(f.producers) do
				p.surplus = math.max(0, p.rate - p.target - p.internal)
				f.surplus = f.surplus + p.surplus
			end
		end
	end
	for k in pairs(blocked) do flows[k] = nil end

	-- If opening a multi-fluid recipe led to even one legacy-only port,
	-- do not pass a half-supported attempt to the physical builder.
	for _, step in ipairs(result.steps) do
		if opened[step.recipe] then
			local proto = prototypes.recipe[step.recipe]
			for _, ports in ipairs{proto.products, proto.ingredients} do
				for _, port in ipairs(ports) do
					local k = key(port.type, port.name)
					if not flows[k] then
						return nil, { reason = "unsupported-material-mixed-mechanics", material = k }
					end
				end
			end
		end
	end
	return flows
end

local function solve(params, retry)
	local surface, force = params.surface, params.force
	local use_materials = params.material_routing == true
	local material_auto = use_materials and params.material_auto == true
	local opened = use_materials and {} or nil
	local machines, buildable = build_machine_index(surface, force)
	local by_product = build_recipe_index(force, surface)
	local provided = params.provided or {}
	local recipe_overrides = params.recipe_overrides or {}
	local machine_overrides = params.machine_overrides or {}
	local external = params.external or {}
	-- A replay excludes one automatic choice at one material key only.
	-- Keep both the explicit choices and the user-visible candidate list.
	local function retry_allows(k, proto)
		return not retry or retry.material ~= k or retry.recipe ~= proto.name
	end
	if use_materials then
		-- Seeder planning can mark new inputs external. A declined opt-in
		-- must retry with the caller's original choices, not that scratch map.
		external = {}
		for k, v in pairs(params.external or {}) do external[k] = v end
	end
	-- mined items ship in (see protos.mined_items); mined TARGETS become
	-- drill fields (resolved below, once recipe overrides can be read)
	local mined = protos.mined_items(surface)

	-- OBTAINABLE HERE — the closure of what this planet yields on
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
	-- Record which recipes consume each product and at what rate. Direct
	-- insertion uses these rates to find wholly consumed outputs.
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
	-- Size spoil buffers below theoretical inserter throughput. An inserter
	-- unloading onto a belt must wait for gaps between passing items.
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
	-- Compact can use the shared slot model for inserter throughput.
	-- Without that option, use the standard per-slot estimates below.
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
		for _, choices in pairs(machines.by_category) do
			local m = choices[1].machine
			if not seen[m.name] then
				seen[m.name] = true
				local fuel = fuel_of(m)
				if fuel then fuel_items[key("item", fuel.name)] = true end
			end
		end
	end

	local anat_calls = 0 -- S9 probe: effective twin executions (result.anat_calls)
	local function effective_crafts(proto, machine, anat)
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
		local extended = not catalyst and not fuel and protos.extended_feeds(proto, machine, items, function(name)
			local k = key("item", name)
			return missing[k] or raw[k] or external[k] or provided[k]
		end)
		for i, ing in ipairs(items) do
			if i > (extended or 3) then break end
			local long = i == 2 or (extended and i == 3)
			local through = long and long_ips or ips
			local belt_slot = (extended and i == 3) and 2 or i
			cap = math.min(cap, belt_input(through, belt_slot, ing.name) / ing.amount)
		end
		local out_items = protos.item_output(proto, protos.prod_bonus(proto, machine, force))
		if out_items > 0 then cap = math.min(cap, output_ips / out_items) end
		return cap
	end

	-- Player-pinned machine for a recipe, validated: still a buildable,
	-- surface-legal crafting machine for the recipe's category. A stale name
	-- (mod update, unresearched) silently falls back to the automatic pick.
	-- Cache the optional policy's result by recipe. It ranks automatic machine
	-- choices by tiles per productivity-adjusted craft and keeps productivity
	-- bonuses in the calculation.
	local policy_cache
	if params.machine_policy then policy_cache = {} end
	local function policy_machine(proto)
		if not policy_cache then return nil end
		local hit = policy_cache[proto.name]
		if hit ~= nil then return hit or nil end
		local best_key, best_m
		for _, category in ipairs(protos.recipe_categories(proto)) do
			for _, choice in ipairs(machines.by_category[category] or {}) do
				local m = choice.machine
				if solver.machine_accepts_recipe(m, proto) then
					local bur = m.burner_prototype and 1 or 0
					local eff = effective_crafts(proto, m)
					local prod = protos.prod_bonus(proto, m, force)
					local mw, mh = protos.footprint(m)
					local tiles = mw * mh
					local crafts = eff * (1 + prod)
					local tpc = crafts > 0 and tiles / crafts or math.huge
					local k = { choice.buildable and 0 or 1, bur, tpc, tiles, -crafts, m.name }
					if better_policy(k, best_key) then best_key, best_m = k, m end
				end
			end
		end
		policy_cache[proto.name] = best_m or false
		return best_m
	end
	local function machine_for(proto)
		local name = machine_overrides[proto.name]
		local m = name and prototypes.entity[name]
		if m and not m.hidden and solver.machine_accepts_recipe(m, proto)
			and conditions_ok(m.surface_conditions, surface) and protos.is_buildable(m, buildable) then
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
	local mine_steps, mine_lane_ips = {}, nil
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
				local nominal = protos.drill_rate(drill, resource, force)
				-- One drop uses one collector lane. Meet the target with
				-- more drills rather than booking unreachable rate per drop.
				if not mine_lane_ips and params.mine_belt ~= nil then
					mine_lane_ips = protos.belt_set(buildable, params.mine_belt or nil).items_per_sec / 2
				end
				local per = mine_lane_ips and math.min(nominal, mine_lane_ips) or nominal
				mine_steps[#mine_steps + 1] = {
					kind = "mine", recipe = "mine/" .. t.name,
					item = k, resource = resource, machine = drill,
					machine_choices = drills, per_drill = per,
					nominal_per_drill = per < nominal and nominal or nil,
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

	-- Expand an internal fluid only if there is a usable source on this surface.
	-- Reject barrel cycles. Multiple intermediate fluid outputs need an
	-- explicit selection, or the opt-in Auto collector and physical gate.
	-- On planets, also require local producers for automatic item ingredients
	-- so supplies like offshore water can remain external.
	-- Platforms can build with imported items. Explicit recipe choices bypass
	-- the local-producer requirement. Fluid targets bypass both requirements.
	local space = false
	pcall(function() space = surface.get_property("gravity") == 0 end)
	local target_fluids = {}
	for _, t in pairs(params.targets) do
		if t.type == "fluid" then target_fluids[key(t.type, t.name)] = true end
	end
	local function fluid_viable(k, proto, selected)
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
		if nf > 1 and not (use_materials and (selected or material_auto)
				and separated_fluid_recipe(proto, not selected)) then
			return false
		end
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

	local function fluid_recipe(k, explicit, auto_filter)
		local selected = explicit or override_recipe(k)
		if selected then
			if fluid_viable(k, selected, true) then return selected end
			return nil
		end
		if not target_fluids[k] and natives and natives[k] then return nil end
		local proto = choose_recipe(by_product[k], k, machines, fuel_items[k], self_ok, nil, auto_filter)
		if not proto or fluid_viable(k, proto, false) then return proto end
		if use_materials then
			-- A higher-ranked cyclic recipe must not hide a usable source.
			return choose_recipe(by_product[k], k, machines, fuel_items[k], self_ok, nil,
				function(other)
					return other ~= proto and (not auto_filter or auto_filter(other))
						and fluid_viable(k, other, false)
				end)
		end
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

	-- Reserve direct targets before scheduling their inputs. Otherwise a
	-- co-product demanded early can grow a targeted row before another
	-- already-required row gets to contribute that same material.
	local target_pending, reserved
	if use_materials then
		target_pending, pending = pending, {}
		reserved = {}
	end
	local function drain(reserving)
	local queue = reserving and target_pending or pending
	for _ = 1, MAX_ITERATIONS do
		-- pop the smallest key: deterministic regardless of hash order
		local k
		for pk in pairs(queue) do
			if k == nil or pk < k then k = pk end
		end
		if not k then break end
		local rate = queue[k]
		queue[k] = nil

		-- A declared outside supply is not paid from the co-product bank.
		-- Otherwise draw the bank first; that still closes reprocessing loops.
		local banked = not (provided[k] or external[k]) and surplus[k]
		if banked and banked > EPS then
			local used = math.min(banked, rate)
			surplus[k] = banked - used
			rate = rate - used
		end

		if rate > EPS then
			local auto_filter
			if (reserved and not reserving) or (retry and retry.material == k) then
				auto_filter = function(proto)
					local targets = not reserving and reserved[proto.name]
					-- An automatic side demand may use what a targeted
					-- row already makes, never increase that row's other
					-- target and outside feeds to create more co-product.
					return (not targets or targets[k]) and retry_allows(k, proto)
				end
			end
			local fluid = k:sub(1, 6) == "fluid/"
			local approved = fluid and not (provided[k] or external[k]) and fluid_recipe(k, nil, auto_filter)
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
			elseif fluid and not approved then
				-- fluids without a routable on-surface producer chain become
				-- external inputs (infinity pipes at the consumers); see
				-- fluid_viable for the guards
				demanded[k] = true
				missing[k] = (missing[k] or 0) + rate
			else
				demanded[k] = true
				local picked = override_recipe(k)
				local proto = (use_materials and approved) or picked
				if not proto then
					proto = choose_recipe(by_product[k], k, machines,
						fuel_items[k], self_ok, nil, auto_filter)
					-- an AUTO pick whose chain needs k itself diverges
					-- (platform carbon via coal: coal-synthesis eats
					-- carbon) — ship k in instead, like fluids do
					if proto and loops_back(proto, k) then proto = nil end
				end
				if proto then
					if reserving then
						local targets = reserved[proto.name] or {}
						targets[k] = true
						reserved[proto.name] = targets
					end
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
						if use_materials then
							step.recipe_choice = { reason = picked == proto and "manual" or "automatic",
								material = k }
						end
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
					if opened and k:sub(1, 6) == "fluid/" then
						local nf = 0
						for _, product in ipairs(proto.products) do
							if product.type == "fluid" then nf = nf + 1 end
						end
						if nf > 1 then opened[proto.name] = true end
					end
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
						-- Record the spoil buffer's consumption under its synthetic recipe name.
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
	if use_materials then drain(true) end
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
						-- Combine a starter's consumption with any ordinary step that runs the same recipe.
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
						-- Record the reserve machines' extra demand for the same recipe.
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
		unconverged = next(pending) ~= nil or (target_pending ~= nil and next(target_pending) ~= nil),
		edges = edges,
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
				and (k:sub(1, 6) ~= "fluid/" or fluid_recipe(k, proto)) then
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

	local produces, other_producers = {}, use_materials and {} or nil
	for i, step in ipairs(list) do
		for _, p in pairs(step.proto.products) do
			local pk = key(p.type, p.name)
			local first = produces[pk]
			if not first then
				produces[pk] = i
			elseif other_producers and first ~= i and not (provided[pk] or external[pk]) then
				-- The material builder may need every source above its sinks.
				-- Do not create a new dependency for a declared external input.
				local more = other_producers[pk] or {}
				if more[#more] ~= i then more[#more + 1] = i end
				other_producers[pk] = more
			end
		end
	end
	local indeg, consumers = {}, {}
	for i = 1, #list do
		indeg[i] = 0
		consumers[i] = {}
	end
	for i, step in ipairs(list) do
		for _, ing in pairs(step.proto.ingredients) do
			local ik = key(ing.type, ing.name)
			local p = produces[ik]
			if p and p ~= i then
				consumers[p][#consumers[p] + 1] = i
				indeg[i] = indeg[i] + 1
			end
			local more = other_producers and other_producers[ik]
			if more then
				for _, j in ipairs(more) do
					if j ~= i then
						consumers[j][#consumers[j] + 1] = i
						indeg[i] = indeg[i] + 1
					end
				end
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
			if not machine then error("no compatible machine for planned recipe: " .. step.proto.name, 0) end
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
			if not use_materials and all_external and not step.seeder and exported
				and (not mode or mode == 0) and count >= 2 and count <= 10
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
				-- one machine's full-speed crafts/s (compact credits
				-- unlimited-fed rows at capacity, layout.lua cap_rate)
				crafts_per_machine = crafts_per_machine,
				item = step.item,
				recipe_choice = step.recipe_choice,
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

	-- When direct insertion is enabled, mark compatible producer and consumer
	-- steps. The consumer must use the producer's entire output, and both
	-- steps must have compatible item-only rows and equal machine heights.
	-- Keep the planned machine counts and their order. A candidate can use
	-- the marks to place both steps in one block with inserters between them.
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
		-- A direct-insertion producer must supply exactly one consumer. The item
		-- cannot be surplus, imported, or drawn from a separate provided supply.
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
									-- Require a single producer and consumer step per recipe. A recipe can
									-- belong to one group because the layout tags steps by recipe name.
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
			-- Keep the solved order. The layout finds the producer by recipe and
			-- places the shared block at the consumer's position.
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
		-- Report why candidate pairs were skipped, if any.
		result.di_skipped = di_skipped
	end
	-- Report slot-model calls, including those made while counting machines.
	result.anat_calls = anat_ctx and anat_calls or nil
	if use_materials then
		local flows, failure
		if result.unconverged then
			failure = { reason = "material-solver-unconverged" }
		else
			flows, failure = material_plan(result, provided, external, opened)
		end
		if not flows then
			local legacy = {}
			for k, v in pairs(params) do legacy[k] = v end
			legacy.material_routing = false
			local fallback = solve(legacy)
			if material_auto then fallback.material_plan_error = failure end
			return fallback
		end
		result.flow_v, result.material_flows = 1, flows
	end
	return result
end

function solver.solve(params)
	return solve(params)
end

local function outside(result, k)
	local flow = result.material_flows[k]
	if flow then return flow.external end
	return (result.raw[k] or 0) + (result.missing[k] or 0)
end

-- Retry one failed physical candidate from the original inputs, not by
-- replacing a recipe on an existing ledger. The caller still has to verify
-- the new candidate's physical outlet/inlet obligations and construction.
function solver.material_alternative(params, rejected, step_id)
	local step = rejected.steps[step_id]
	local choice = step and step.recipe_choice
	if params.material_routing ~= true or rejected.flow_v ~= 1
		or not choice or choice.reason ~= "automatic" then
		return nil, "no-automatic-retry"
	end
	for _, name in pairs(params.recipe_overrides or {}) do
		if name == step.recipe then return nil, "no-automatic-retry" end
	end
	local result = solve(params, { material = choice.material, recipe = step.recipe })
	if result.flow_v ~= 1 or result.unconverged then return nil, "no-material-plan" end

	local replaced, choices = false, {}
	for _, st in ipairs(result.steps) do
		if st.recipe_choice then
			choices[st.recipe_choice.material] = st
			if st.recipe_choice.material == choice.material and st.recipe ~= step.recipe then
				replaced = true
			end
		end
	end
	if not replaced then return nil, "no-alternative-recipe" end
	for _, st in ipairs(rejected.steps) do
		local chosen = st.recipe_choice
		if chosen and chosen.reason == "manual" then
			local kept = choices[chosen.material]
			if not kept or kept.recipe ~= st.recipe or kept.machine ~= st.machine then
				return nil, "changed-manual-recipe"
			end
		end
	end
	for k, rate in pairs(rejected.requested) do
		local f = result.material_flows[k]
		if not f or math.abs((result.requested[k] or 0) - rate) > EPS or f.target_shortfall > EPS then
			return nil, "changed-target"
		end
	end
	for k in pairs(result.requested) do
		if not rejected.requested[k] then return nil, "changed-target" end
	end
	for k, f in pairs(result.material_flows) do
		if f.external > outside(rejected, k) + EPS then return nil, "increased-external" end
	end
	for k in pairs(result.raw) do
		if outside(result, k) > outside(rejected, k) + EPS then return nil, "increased-external" end
	end
	for k in pairs(result.missing) do
		if outside(result, k) > outside(rejected, k) + EPS then return nil, "increased-external" end
	end
	return result
end

return solver
