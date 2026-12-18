local Solver = require("__MOD__/scripts/solver")
local protos = require("__MOD__/scripts/protos")
local report = { status = "running", checks = {} }
local force, surface

local function check(name, run)
	local ok, detail = pcall(run)
	report.checks[#report.checks + 1] = {
		name = name, ok = ok, detail = detail and tostring(detail) or nil,
	}
end

local function near(actual, expected)
	assert(type(actual) == "number" and math.abs(actual - expected) < 1e-6,
		"expected " .. expected .. ", got " .. tostring(actual))
end

local function target(kind, name, rate)
	return { type = kind, name = name, rate = rate }
end

local function solve(targets, extra)
	local args = { surface = surface, force = force, targets = targets, material_routing = true }
	for k, v in pairs(extra or {}) do args[k] = v end
	local result = Solver.solve(args)
	assert(not result.unconverged, "solver did not converge")
	return result
end

local function flow(result, k)
	assert(result.flow_v == 1, "typed material plan absent")
	local f = assert(result.material_flows[k], k .. ": no supported flow")
	near(f.required, f.internal + f.external)
	near(f.produced, f.internal + f.target + f.surplus)
	local required, produced, consumed, supplied, external, surplus, exported = 0, 0, 0, 0, 0, 0, 0
	for _, c in ipairs(f.consumers) do
		assert(result.steps[c.step].flow_id == c.step, "unstable consumer ID")
		assert(c.kind == "fuel" or c.ingredient_index >= 1, "ingredient index absent")
		near(c.rate, c.internal + c.external)
		required, consumed, external = required + c.rate, consumed + c.internal, external + c.external
	end
	for _, p in ipairs(f.producers) do
		assert(result.steps[p.step].flow_id == p.step, "unstable producer ID")
		assert(p.kind == "mine_target" or p.product_index >= 1, "product index absent")
		near(p.rate, p.internal + p.target + p.surplus)
		produced, supplied = produced + p.rate, supplied + p.internal
		surplus, exported = surplus + p.surplus, exported + p.target
	end
	near(required, f.required); near(produced, f.produced)
	near(consumed, f.internal); near(supplied, f.internal)
	near(external, f.external); near(surplus, f.surplus); near(exported, f.target)
	local draw, receipt = {}, {}
	for _, t in ipairs(f.transfers) do
		assert(f.producers[t.producer] and f.consumers[t.consumer] and t.rate > 0, "invalid transfer")
		draw[t.producer] = (draw[t.producer] or 0) + t.rate
		receipt[t.consumer] = (receipt[t.consumer] or 0) + t.rate
	end
	for i, p in ipairs(f.producers) do near(draw[i] or 0, p.internal) end
	for i, c in ipairs(f.consumers) do near(receipt[i] or 0, c.internal) end
	return f
end

local function item_case(variant, demand, external_side, legacy, export_side, limited)
	local prefix = "aether-solver-" .. variant .. "-"
	local user = prefix .. (variant == "early" and "a-consumer" or "z-consumer")
	local main = prefix .. (variant == "early" and "z-main" or "a-main")
	local side = "item/" .. prefix .. "b-side"
	local targets = { target("item", user, demand), target("item", main, 3) }
	if export_side then
		targets[#targets + 1] = target("item", prefix .. "b-side", export_side)
	end
	return solve(targets, { material_routing = not legacy,
		inserter_ips = limited and 1 or nil,
		external = { ["item/iron-plate"] = true, [side] = external_side } }), side
end

local function find_step(result, recipe)
	for _, s in ipairs(result.steps) do if s.recipe == recipe then return s end end
end

local function run()
	surface = game.surfaces.nauvis
	force = game.create_force("solver-material-tests")
	for _, recipe in ipairs{"advanced-oil-processing", "basic-oil-processing",
			"heavy-oil-cracking", "light-oil-cracking", "lubricant", "plastic-bar",
			"iron-plate", "oil-refinery", "chemical-plant", "assembling-machine-1",
			"electric-mining-drill"} do
		force.recipes[recipe].enabled = true
	end

	check("legacy_opt_out_unchanged", function()
		local result, side = item_case("early", 4, nil, true)
		assert(result.flow_v == nil and result.material_flows == nil)
		for _, step in ipairs(result.steps) do assert(step.flow_id == nil) end
		near(result.missing[side], 4)
		near(result.surplus[side], 6)
	end)

	check("full_and_partial_order_independent", function()
		for _, variant in ipairs{"early", "late"} do
			for _, demand in ipairs{4, 8} do
				local result, side = item_case(variant, demand)
				local f = flow(result, side)
				near(f.required, demand)
				near(f.produced, 6)
				near(f.internal, math.min(6, demand))
				near(f.external, math.max(0, demand - 6))
				near(f.surplus, math.max(0, 6 - demand))
				near(f.target, 0)
			end
		end
		return "full: 6→4+2; partial: 6+2→8; order invariant"
	end)

	check("explicit_import_and_separate_target", function()
		local result, side = item_case("early", 4, true)
		local f = flow(result, side)
		near(f.internal, 0); near(f.external, 4); near(f.surplus, 6)
		assert(f.consumers[1].external_reason == "explicit")
		result, side = item_case("early", 4, false, false, 2)
		f = flow(result, side)
		near(f.target, 2); near(f.internal, 4); near(f.external, 0); near(f.surplus, 0)
		near(f.target_requested, 2); near(f.target_shortfall, 0)
	end)

	check("shared_input_productivity_uses_final_crafts", function()
		force.technologies["aether-solver-productivity"].researched = true
		local result = item_case("early", 4)
		local key = "aether-solver-early-c-shared"
		local f = flow(result, "item/" .. key)
		local step = assert(find_step(result, key), "shared step missing")
		near(f.required, 11); near(f.produced, 11); near(f.internal, 11)
		near(step.productivity, 0.25); near(step.crafts_per_sec, 4.4)
		near(flow(result, "item/iron-plate").external, 13.2)
		force.technologies["aether-solver-productivity"].researched = false
	end)

	check("transport_caps_change_counts_not_reserved_rates", function()
		local result, side = item_case("early", 4, nil, nil, nil, true)
		local capped = assert(find_step(result, "aether-solver-early-c-shared"))
		assert(capped.crafts_per_machine < capped.crafting_capacity)
		assert(capped.count * capped.crafts_per_machine >= capped.crafts_per_sec - 1e-6)
		near(flow(result, side).internal, 4)
		near(flow(result, "item/aether-solver-early-c-shared").required, 11)
	end)

	check("no_priming_credit_for_dependent_supplier", function()
		local p = "aether-solver-cycle-"
		local result = solve{target("item", p .. "a-consumer", 2),
			target("item", p .. "z-main", 3)}
		local f = flow(result, "item/" .. p .. "b-side")
		near(f.required, 5); near(f.produced, 6); near(f.internal, 0)
		near(f.external, 5); near(f.surplus, 6)
		assert(#f.transfers == 0 and f.cold_start_blocked,
			"downstream dependent supplier credited or not diagnosed")
		local cut = solve({target("item", p .. "a-consumer", 2), target("item", p .. "z-main", 3)},
			{external = {["item/" .. p .. "d-prerequisite"] = true}})
		local supplied = flow(cut, "item/" .. p .. "b-side")
		near(supplied.internal, 2); near(supplied.external, 0)
		assert(not supplied.cold_start_blocked, "declared supply did not cut the dependency")
		near(flow(cut, "item/" .. p .. "d-prerequisite").external, 3)
	end)

	check("three_oil_outputs_with_exact_allocations", function()
		local targets = { target("item", "plastic-bar", 1.1), target("fluid", "lubricant", 5) }
		local ext = { ["fluid/crude-oil"] = true, ["fluid/water"] = true, ["item/coal"] = true }
		local overrides = { ["fluid/petroleum-gas"] = "advanced-oil-processing",
			["fluid/heavy-oil"] = "advanced-oil-processing" }
		local result = solve(targets, { external = ext, recipe_overrides = overrides })
		local refinery = assert(find_step(result, "advanced-oil-processing"), "advanced oil not planned")
		near(refinery.crafts_per_sec, 0.2)
		local heavy = flow(result, "fluid/heavy-oil")
		local light = flow(result, "fluid/light-oil")
		local gas = flow(result, "fluid/petroleum-gas")
		near(heavy.produced, 5); near(heavy.internal, 5); near(heavy.external, 0); near(heavy.surplus, 0)
		near(light.produced, 9); near(light.surplus, 9); near(light.target, 0)
		near(gas.produced, 11); near(gas.internal, 11); near(gas.external, 0); near(gas.surplus, 0)
		for i, f in ipairs{heavy, light, gas} do
			assert(f.producers[1].step == refinery.flow_id, "disconnected refinery source")
			assert(f.producers[1].product_index == i, "unstable recipe product index")
		end
		near(flow(result, "fluid/crude-oil").external, 20)
		near(flow(result, "fluid/water").external, 10)
		near(flow(result, "item/coal").external, 0.55)
		near(flow(result, "item/plastic-bar").target, 1.1)
		near(flow(result, "fluid/lubricant").target, 5)

		local ortho = solve({targets[1]}, { external = ext,
			recipe_overrides = { ["fluid/petroleum-gas"] = "basic-oil-processing" } })
		near(flow(ortho, "fluid/petroleum-gas").produced, 11)
		assert(not find_step(ortho, "advanced-oil-processing"), "explicit basic oil was changed")
		local legacy = solve(targets, { external = ext, recipe_overrides = overrides,
			material_routing = false })
		assert(not find_step(legacy, "advanced-oil-processing"))
		assert(legacy.missing["fluid/petroleum-gas"], "legacy intermediate guard changed")
		return "crude20 water10 → heavy5/lube5 light9 surplus gas11/plastic1.1"
	end)

	-- Same force setup, targets, transport caps and input choices as the
	-- real oil Pipeline fixture; the existing checks above use a minimal force.
	local advanced_force = game.create_force("solver-material-advanced-research")
	advanced_force.research_all_technologies()
	for _, tech in pairs(advanced_force.technologies) do
		for _, effect in pairs(tech.prototype.effects) do
			if effect.type == "change-recipe-productivity" then tech.researched = false; break end
		end
	end
	local function full_research_oil(opted, explicit)
		local ips = prototypes.entity["fast-transport-belt"].belt_speed * 480
		return Solver.solve{surface = surface, force = advanced_force,
			targets = {target("item", "plastic-bar", 1.1), target("fluid", "lubricant", 5)},
			external = {["fluid/crude-oil"] = true, ["fluid/water"] = true, ["item/coal"] = true},
			recipe_overrides = {["fluid/heavy-oil"] = "advanced-oil-processing",
				["fluid/petroleum-gas"] = "advanced-oil-processing",
				["fluid/lubricant"] = explicit},
			material_routing = opted, headroom = 0, belt_ips = ips,
			inserter_ips = protos.inserter_throughput("bulk-inserter", advanced_force),
			output_ips = protos.inserter_belt_output("bulk-inserter", advanced_force, ips),
			long_ips = protos.inserter_throughput("long-handed-inserter", advanced_force)}
	end
	check("auto_oil_full_research_keeps_exact_flows", function()
		for _, name in ipairs{"lubricant", "lubricant-barrel", "empty-lubricant-barrel"} do
			assert(advanced_force.recipes[name].enabled, name .. " is not available")
		end
		local result = full_research_oil(true)
		assert(not result.unconverged)
		assert(not result.missing["fluid/lubricant"], "auto import lubricant: "
			.. tostring(result.missing["fluid/lubricant"]))
		assert(find_step(result, "lubricant"))
		assert(not find_step(result, "empty-lubricant-barrel"))
		near(flow(result, "fluid/lubricant").target, 5)
		near(flow(result, "fluid/heavy-oil").internal, 5)
		near(flow(result, "fluid/petroleum-gas").internal, 11)
		near(flow(result, "fluid/light-oil").surplus, 9)
		near(flow(result, "item/plastic-bar").target, 1.1)
		near(flow(result, "fluid/crude-oil").external, 20)
		near(flow(result, "fluid/water").external, 10)
		near(flow(result, "item/coal").external, 0.55)
		return "auto lube5/plastic1.1 from crude20/water10/coal0.55, light9 surplus"
	end)

	local tonic = "fluid/aether-solver-cycle-tonic"
	local tonic_target = {target("fluid", "aether-solver-cycle-tonic", 6)}
	local closed = "item/aether-solver-full-cell"
	local discharge = "aether-solver-open-cell"
	check("auto_fluid_fallback_generalizes_to_modded_cycle", function()
		local result = solve(tonic_target, {external = {["fluid/water"] = true}})
		assert(not result.missing[tonic], "auto import synthetic fluid: " .. tostring(result.missing[tonic]))
		near(flow(result, tonic).target, 6)
		near(flow(result, "fluid/water").external, 12)
		assert(find_step(result, "aether-solver-brew-tonic"))
		assert(not find_step(result, discharge))
		return "genuine source uses water12 for fluid6; item-only loop not chosen"
	end)

	check("fluid_recipe_explicit_external_and_legacy_unchanged", function()
		for _, legacy in ipairs{full_research_oil(), full_research_oil(false)} do
			assert(legacy.flow_v == nil)
			near(legacy.missing["fluid/lubricant"], 5)
		end
		local explicit_oil = full_research_oil(true, "lubricant")
		near(flow(explicit_oil, "fluid/lubricant").target, 5)
		local cyclic = solve(tonic_target, {recipe_overrides = {[tonic] = discharge}})
		near(cyclic.missing[tonic], 6)
		assert(not find_step(cyclic, "aether-solver-brew-tonic"), "explicit choice was silently replaced")
		for _, explicit in ipairs{false, true} do
			local imported = solve(tonic_target, {external = {[closed] = true},
				recipe_overrides = explicit and {[tonic] = discharge} or nil})
			near(flow(imported, tonic).target, 6)
			near(flow(imported, closed).external, 3)
			assert(find_step(imported, discharge))
		end
		return "legacy miss5, explicit oil kept, cyclic override not changed, valid external cells3"
	end)

	check("two_sources_two_consumers_and_fluid_branch", function()
		for _, variant in ipairs{"early", "late"} do
			local p = "aether-solver-branch-" .. variant .. "-"
			local c = p .. (variant == "early" and "a-" or "z-")
			local s = p .. (variant == "early" and "z-" or "a-")
			for _, demand in ipairs{4, 6, 8} do
				local targets = {target("item", c .. "a", 4), target("item", c .. "b", demand),
					target("item", s .. "a", 1), target("item", s .. "b", 1)}
				local opts = {external = {["item/iron-plate"] = true, ["item/copper-plate"] = true,
					["fluid/water"] = true}}
				for _ = 1, 2 do
					local result = solve(targets, opts)
					local f = flow(result, "item/" .. p .. "side")
					near(assert(find_step(result, s .. "a")).crafts_per_sec, 1)
					near(assert(find_step(result, s .. "b")).crafts_per_sec, 1)
					near(flow(result, "item/iron-plate").external, 1)
					near(flow(result, "item/copper-plate").external, 1)
					near(flow(result, "item/" .. s .. "a").surplus, 0)
					near(flow(result, "item/" .. s .. "b").surplus, 0)
					near(f.required, 4 + demand)
					near(f.produced, 10)
					near(f.internal, math.min(10, 4 + demand))
					near(f.external, math.max(0, demand - 6))
					near(f.surplus, math.max(0, 6 - demand))
					assert(#f.producers == 2 and #f.consumers == 2)
					local pairs = {}
					for i, alloc in ipairs(f.transfers) do
						local producer, consumer = f.producers[alloc.producer], f.consumers[alloc.consumer]
						assert(producer.step > consumer.step,
							"material producer stamped downstream of consumer")
						pairs[i] = ("%d:%d:%.6f"):format(alloc.producer, alloc.consumer, alloc.rate)
					end
					local signature = table.concat(pairs, ";")
					if opts.signature then
						assert(signature == opts.signature, "target order changed transfer allocation")
					else
						opts.signature = signature
					end
					local f_liquid = flow(result, "fluid/" .. p .. "tonic")
					near(f_liquid.internal, 8 + demand)
					near(f_liquid.external, 0)
					near(flow(result, "fluid/water").external, 2 * (8 + demand))
					assert(#f_liquid.producers == 1 and #f_liquid.consumers == 2
						and #f_liquid.transfers == 2, "fluid branch lacks both consumers")
					for _, t in ipairs(targets) do
						near(flow(result, "item/" .. t.name).target, t.rate)
					end
					targets = {targets[4], targets[3], targets[2], targets[1]}
				end
			end
			-- A side item explicitly requested as a target is a real demand.
			-- The target-only control must still be able to select a recipe.
			local side = p .. "side"
			local direct = solve({target("item", side, 7)}, {
				external = {["item/iron-plate"] = true, ["item/copper-plate"] = true}})
			local direct_flow = flow(direct, "item/" .. side)
			near(direct_flow.target, 7)
			assert(#direct_flow.producers == 1 and #direct_flow.transfers == 0)
		end
		return "2+2 side: available 10, need 8/10/12; raw caps and main targets exact; fluid: 1 to 2; direct side target supported"
	end)

	check("material_replay_only_automatic_no_new_or_larger_import", function()
		for _, variant in ipairs{"same", "more", "new"} do
			local p = "aether-solver-retry-" .. variant
			local k = "item/" .. p
			local args = {surface = surface, force = force, material_routing = true,
				targets = {target("item", p, 3)},
				external = {["item/iron-plate"] = true, ["item/copper-plate"] = true}}
			local first = Solver.solve(args)
			local before = assert(find_step(first, p .. "-a"), "wrong automatic fixture choice")
			assert(before.recipe_choice.reason == "automatic" and before.recipe_choice.material == k)
			local candidate, why = Solver.material_alternative(args, first, before.flow_id)
			if variant == "same" then
				assert(candidate, why)
				local alternate = assert(find_step(candidate, p .. "-z"), "wrong alternate")
				assert(alternate.recipe_choice.reason == "automatic", "replay alone is not physical proof")
				near(flow(candidate, k).target, 3)
				near(flow(candidate, "item/iron-plate").external, 3)
				assert(#candidate.candidates[k] == #first.candidates[k], "replay altered manual choices")
				assert(before.recipe == p .. "-a" and first.flow_v == 1, "replay mutated the first plan")
			else
				assert(not candidate and why == "increased-external", tostring(why))
			end
			args.recipe_overrides = {[k] = p .. "-a"}
			local manual = Solver.solve(args)
			local fixed = assert(find_step(manual, p .. "-a"))
			assert(fixed.recipe_choice.reason == "manual")
			local forbidden, code = Solver.material_alternative(args, manual, fixed.flow_id)
			assert(not forbidden and code == "no-automatic-retry")
		end
		return "same-rate alternate admitted for physical proof; new/increased import and override rejected"
	end)

	check("outside_supply_not_paid_by_the_coproduct_bank", function()
		for _, variant in ipairs{"early", "late"} do
			local p = "aether-solver-" .. variant .. "-"
			local c = p .. (variant == "early" and "a-consumer" or "z-consumer")
			local m = p .. (variant == "early" and "z-main" or "a-main")
			local side = "item/" .. p .. "b-side"
			local targets = {target("item", c, 4), target("item", m, 3)}
			for _, field in ipairs{"external", "provided"} do
				local result = solve(targets, {[field] = {[side] = true}})
				local f = flow(result, side)
				near(f.external, 4); near(f.internal, 0); near(f.surplus, 6)
				near(result[field == "external" and "missing" or "raw"][side], 4)
				near(result.surplus[side], 6)
				assert(f.consumers[1].external_reason == (field == "external" and "explicit" or "provided"))
				assert(not f.cold_start_blocked)
			end
		end
		return "external/provided obligations match scratch and typed ledgers even when stock is banked"
	end)

	check("two_independent_sources_of_one_fluid_share_two_consumers", function()
		for _, variant in ipairs{"early", "late"} do
			local p = "aether-solver-liquid-" .. variant .. "-"
			local c = p .. (variant == "early" and "a-" or "z-")
			local s = p .. (variant == "early" and "z-" or "a-")
			local targets = {target("item", c .. "a", 4), target("item", c .. "b", 6),
				target("fluid", s .. "a", 1), target("fluid", s .. "b", 1)}
			local result = solve(targets, {material_auto = true,
				external = {["fluid/water"] = true, ["fluid/crude-oil"] = true}})
			local f = flow(result, "fluid/" .. p .. "shared")
			near(f.required, 10); near(f.produced, 10); near(f.internal, 10)
			near(f.external, 0); near(f.target, 0); near(f.surplus, 0)
			assert(#f.producers == 2 and #f.consumers == 2 and #f.transfers == 3)
			for _, alloc in ipairs(f.transfers) do
				local producer, consumer = f.producers[alloc.producer], f.consumers[alloc.consumer]
				assert(producer.product_index == 2 and consumer.ingredient_index == 1)
				assert(producer.step > consumer.step, "fluid producer stamped after consumer")
			end
			near(flow(result, "fluid/" .. s .. "a").target, 1)
			near(flow(result, "fluid/" .. s .. "b").target, 1)
			near(flow(result, "fluid/water").external, 2)
			near(flow(result, "fluid/crude-oil").external, 3)
		end
		return "7+3 common liquid serves 4+6, primary targets kept at 1+1, 2 renamed orders"
	end)

	check("multioutput_intermediate_auto_keeps_manual_and_legacy_behavior", function()
		local p = "aether-solver-intermediate-"
		local k, recipe = "fluid/" .. p .. "feed", p .. "source"
		local targets = {target("item", p .. "consumer", 3)}
		local ext = {["fluid/water"] = true}
		for _, mode in ipairs{false, true} do
			local unchanged = solve(targets, {material_routing = mode, external = ext})
			near(unchanged.missing[k], 6)
			assert(not find_step(unchanged, recipe))
		end
		local manual = solve(targets, {external = ext, recipe_overrides = {[k] = recipe}})
		local automatic = solve(targets, {external = ext, material_auto = true})
		assert(find_step(manual, recipe).recipe_choice.reason == "manual")
		assert(find_step(automatic, recipe).recipe_choice.reason == "automatic")
		for _, complete in ipairs{manual, automatic} do
			near(flow(complete, k).internal, 6)
			near(flow(complete, k).external, 0)
			near(flow(complete, "fluid/" .. p .. "spare").surplus, 3)
			near(flow(complete, "fluid/water").external, 12)
			near(flow(complete, "item/" .. p .. "consumer").target, 3)
		end
		local forced = solve(targets, {external = {["fluid/water"] = true, [k] = true}, material_auto = true})
		near(flow(forced, k).external, 6)
		assert(not find_step(forced, recipe), "automatic choice replaced an explicit import")
		local unsafe = solve({target("item", p .. "temperature-sensitive", 3)},
			{external = ext, material_auto = true})
		local diagnostic = assert(unsafe.material_plan_error, "declined auto topology returned without explanation")
		assert(diagnostic.reason == "unsupported-material-mixed-mechanics" and diagnostic.material == k)
		assert(not unsafe.flow_v and not find_step(unsafe, recipe), "a partial typed plan escaped")
		return "auto opens source only with a complete ledger; plain Manual/off remain legacy unless recipe chosen"
	end)

	check("mine_target_reserved_not_factory_feed", function()
		local result = solve{target("item", "iron-ore", 5), target("item", "iron-plate", 8)}
		local f = flow(result, "item/iron-ore")
		near(f.produced, 5); near(f.target, 5); near(f.required, 8)
		near(f.internal, 0); near(f.external, 8)
		assert(f.producers[1].kind == "mine_target" and f.producers[1].product_index == nil)
		assert(result.missing["item/iron-ore"], "factory external ore disappeared")
	end)
end

script.on_event(defines.events.on_tick, function()
	if report.status ~= "running" then return end
	local ok, detail = pcall(run)
	if not ok then
		report.checks[#report.checks + 1] = { name = "fixture_setup", ok = false,
			detail = tostring(detail) }
	end
	report.status = "passed"
	for _, row in ipairs(report.checks) do
		if not row.ok then report.status = "failed"; break end
	end
	report.factorio = script.active_mods.base
	helpers.write_file("solver-material.json", helpers.table_to_json(report), false)
end)
