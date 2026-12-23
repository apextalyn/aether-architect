local Solver = require("__MOD__/scripts/solver")
local Pipeline = require("__MOD__/scripts/pipeline")
local protos = require("__MOD__/scripts/protos")
local Rate = require("__MOD__/scripts/rate")
local Miner = require("__MOD__/scripts/miner")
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

	check("independent_item_network_cannot_mask_cold_start", function()
		local p = "aether-solver-cycle-"
		local args = {plan_surface = surface, force = force, targets = {
			{kind = "item", name = p .. "a-consumer", rate = 2},
			{kind = "item", name = p .. "z-main", rate = 3},
			{kind = "item", name = "aether-solver-early-a-consumer", rate = 4},
			{kind = "item", name = "aether-solver-early-z-main", rate = 3},
			{kind = "item", name = "aether-solver-recovery", rate = 1},
		}, prefs = {external = {["item/iron-plate"] = true}}}
		local cut = "item/" .. p .. "d-prerequisite"
		for _, mode in ipairs{true, "auto"} do
			args.material_routing = mode
			args.prefs.external[cut] = nil
			local blocked = remote.call("aether-architect", "solve", args)
			assert(blocked.error == "material-routing-unsupported" and blocked.detail.reason == "material-cold-start")
			assert(blocked.detail.material == "item/" .. p .. "b-side")
			args.prefs.external[cut] = true
			local ok = remote.call("aether-architect", "solve", args)
			assert(ok.material_routing == "enabled", ok.error)
			near(ok.material_external[cut], 3)
			near(ok.material_external["item/copper-ore"], 1)
			near(flow(ok, "item/" .. p .. "b-side").internal, 2)
		end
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
				for _, material in ipairs{false, true} do
					local result = solve(targets, {[field] = {[side] = true}, material_routing = material})
					near(result[field == "external" and "missing" or "raw"][side], 4)
					near(result.surplus[side], 6)
					if material then
						local f = flow(result, side)
						near(f.external, 4); near(f.internal, 0); near(f.surplus, 6)
						assert(f.consumers[1].external_reason == (field == "external" and "explicit" or "provided"))
						assert(not f.cold_start_blocked)
					else
						assert(not result.flow_v, "Standard no longer uses its own contract")
					end
				end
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

	check("public_solver_selects_compatible_machines_and_preserves_valid_pins", function()
		for _, p in ipairs{"aether-solver-capacity-", "aether-solver-different-"} do
			local wide = "ap-calib-" .. p .. "wide"
			local fixed, narrow, work = p .. "fixed", p .. "narrow", p .. "work"
			local function public(name, selected, policy, mode)
				local result = remote.call("aether-architect", "solve", {plan_surface = surface, force = force,
					targets = {{kind = "item", name = name, rate = 1}},
					material_routing = mode,
					prefs = {machine_policy = policy, machine_for = {[name] = selected},
						recipe_for = {["item/" .. name] = name},
						external = {["item/copper-plate"] = true, ["item/iron-plate"] = true}}})
				assert(not result.error, result.error)
				return assert(find_step(result, name)).machine
			end
			local work_proto = prototypes.recipe[work]
			assert(prototypes.entity[fixed].fixed_recipe.name == p .. "only")
			assert(prototypes.entity[narrow].ingredient_count == 1)
			assert(not Solver.machine_accepts_recipe(prototypes.entity[fixed], work_proto))
			assert(not Solver.machine_accepts_recipe(prototypes.entity[narrow], work_proto))
			for _, policy in ipairs{false, true} do
				for _, mode in ipairs{false, true, "auto"} do
					assert(public(work, nil, policy, mode) == wide)
					assert(public(work, fixed, policy, mode) == wide)
					assert(public(work, narrow, policy, mode) == wide)
					assert(public(p .. "only", fixed, policy, mode) == fixed)
					assert(public(p .. "small-job", narrow, policy, mode) == narrow)
				end
			end
		end
		return "two names, fixed and capacity rejection in default/policy/Manual/Auto, both valid pins survive"
	end)

	check("remote_defaults_match_stamped_equipment", function()
		local prefs = {belt = "transport-belt", external = {["item/copper-plate"] = true}}
		local request = {plan_surface = surface, force = advanced_force, prefs = prefs,
			targets = {{kind = "item", name = "copper-cable", rate = 5}}}
		local function cable()
			local result = remote.call("aether-architect", "solve", request)
			return assert(find_step(result, "copper-cable"))
		end
		local implicit = cable()
		prefs.inserter = "inserter"
		local explicit = cable()
		assert(implicit.count == explicit.count and implicit.count > 1)
		near(implicit.crafts_per_machine, explicit.crafts_per_machine)
		prefs.belt, prefs.unit, request.targets[1].rate = nil, "belt", 1
		local rate = remote.call("aether-architect", "solve", request).requested["item/copper-cable"]
		near(rate, protos.belt_set(protos.buildable_items(advanced_force)).items_per_sec)
	end)

	check("unavailable_machine_fallback_until_automation", function()
		local fresh = game.create_force("solver-before-automation")
		local prefs = {external = {["item/iron-plate"] = true}}
		local function step()
			local result = remote.call("aether-architect", "solve", {plan_surface = surface,
				force = fresh, prefs = prefs, targets = {{kind = "item", name = "iron-gear-wheel", rate = 1}}})
			assert(not result.error, result.error)
			return assert(find_step(result, "iron-gear-wheel"))
		end
		for _, policy in ipairs{false, true} do
			prefs.machine_policy = policy
			fresh.recipes["assembling-machine-1"].enabled = false
			local fallback = step()
			assert(fallback.machine_unavailable and not fresh.recipes[fallback.machine].enabled)
			fresh.recipes["assembling-machine-1"].enabled = true
			local ordinary = step()
			assert(ordinary.machine == "assembling-machine-1" and not ordinary.machine_unavailable)
		end
	end)

	check("public_explicit_side_inlet_and_separate_surplus", function()
		local p = "aether-solver-late-"
		local side = "item/" .. p .. "b-side"
		local args = {plan_surface = surface, force = force,
			targets = {{kind = "item", name = p .. "z-consumer", rate = 1},
				{kind = "item", name = p .. "a-main", rate = 1.5}},
			prefs = {belt = "transport-belt", inserter = "fast-inserter", surplus = "off",
				external = {[side] = true, ["item/iron-plate"] = true},
				recipe_for = {["item/" .. p .. "a-main"] = p .. "a-main"}}}
		local standard = remote.call("aether-architect", "solve", args)
		assert(not standard.error, standard.error)
		near(standard.missing[side], 1)
		near(standard.surplus[side], 3)
		assert(not standard.material_routing)
		for _, mode in ipairs{true, "auto"} do
			args.material_routing = mode
			local material = remote.call("aether-architect", "solve", args)
			assert(not material.error, material.error)
			assert(material.material_routing == "enabled")
			local f = flow(material, side)
			near(f.internal, 0); near(f.external, 1); near(f.surplus, 3)
			near(material.material_external[side], 1)
			assert(find_step(material, p .. "a-main").recipe_choice.reason == "manual")
		end
		args.mode, args.origin = "classic", {x = 0, y = 0}
		-- As in the material physical harness, leave the verifier's scan
		-- margin empty as well, or ordinary trees count as outside objects.
		local lab = game.create_surface("solver-explicit-port", {default_enable_all_autoplace_controls = false})
		lab.request_to_generate_chunks({0, 0}, 3)
		lab.force_generate_chunk_requests()
		local tiles = {}
		for x = -24, 80 do for y = -24, 96 do
			tiles[#tiles + 1] = {name = "landfill", position = {x, y}}
		end end
		lab.set_tiles(tiles)
		args.stamp_surface = lab
		local inv = game.create_inventory(1)
		inv[1].set_stack{name = "blueprint"}
		args.blueprint = inv[1]
		local built = remote.call("aether-architect", "build", args)
		assert(not built.error, built.error)
		assert(built.presentation.material_verified, "explicit feed or drain failed structural verification")
		local inlet, outlet = 0, 0
		for _, port in ipairs(built.plan.supply_ports) do
			if port.name == p .. "b-side" then inlet = inlet + assert(port.rate) end
		end
		for _, port in ipairs(built.plan.item_exports) do
			if port.name == p .. "b-side" and port.role == "surplus" then outlet = outlet + assert(port.rate) end
		end
		near(inlet, 1); near(outlet, 3)
		local exported = inv[1].export_stack()
		inv[1].clear()
		assert(inv[1].import_stack(exported) == 0, "blueprint reimport failed")
		local sorters = 0
		for _, e in ipairs(inv[1].get_blueprint_entities() or {}) do
			if e.filter and (e.filter == p .. "b-side" or type(e.filter) == "table" and e.filter.name == p .. "b-side") then
				sorters = sorters + 1
			end
		end
		assert(sorters == 1, "separated side collector lost in export")
		inv.destroy()
		return "Standard explicit bill; manual/Auto preserve handle; checked physical inlet 1/s and surplus 3/s in imported blueprint"
	end)

	check("net_fuel_target_excludes_only_its_internal_burn", function()
		local p = "aether-solver-burn-"
		local k = "item/" .. p .. "fuel"
		local targets = {target("item", p .. "fuel", 4), target("item", p .. "product", 2)}
		for _, typed in ipairs{false, true} do
			local result = solve(targets, {material_routing = typed,
				external = {["item/iron-plate"] = true, ["item/copper-plate"] = true}})
			local burner = assert(find_step(result, p .. "product"))
			local producer = assert(find_step(result, p .. "fuel"))
			assert(burner.machine == p .. "machine" and burner.fuel.name == p .. "fuel")
			local burn = burner.crafts_per_sec * burner.fuel.per_craft
			assert(burn > 0)
			near(producer.crafts_per_sec - burn, 4)
			local f = typed and flow(result, k)
			if f then near(f.internal, burn) end
			-- Isolate the estimate from outlet placement, which is covered by
			-- the physical harness. Rates are the real selected prototypes.
			result.edges = {}
			local plan = {rate_machines = {}}
			Rate.apply({result = result}, surface, nil, plan)
			near(plan.target_rates[k].expected, 4)
			if f then
				-- Model an exactly declared outside half of the same fuel slot.
				f.consumers[1].internal = burn / 2
				f.consumers[1].external = burn / 2
				f.internal, f.external, f.surplus = burn / 2, burn / 2, burn / 2
				f.producers[1].internal, f.producers[1].surplus = burn / 2, burn / 2
				f.transfers[1].rate = burn / 2
				local assisted = {rate_machines = {}}
				Rate.apply({result = result}, surface, nil, assisted)
				near(assisted.target_rates[k].expected, 4 + burn / 2)
			end
		end
		return "actual burner/recipe prototypes; legacy net4 and typed net4 plus outside share"
	end)

	check("mine_lane_cap_preserves_requested_total_and_old_direct_behavior", function()
		local saved = force.mining_drill_productivity_bonus
		force.mining_drill_productivity_bonus = 23
		local targets = {target("item", "iron-ore", 24)}
		local old = solve(targets).steps[1]
		local split = solve(targets, {mine_belt = "transport-belt"}).steps[1]
		force.mining_drill_productivity_bonus = saved
		near(old.per_drill, 12); near(old.count, 2)
		near(split.nominal_per_drill, 12); near(split.per_drill, 7.5)
		near(split.count, 4); near(split.crafts_per_sec, 24)
		return "24/s goal preserved; 7.5/s conservative lane limit, 12/s nominal"
	end)

	check("mixed_deposit_reserves_lane_for_every_product", function()
		local lab = game.create_surface("solver-mixed-deposit")
		local ore = "aether-solver-ore"
		local function mine(name)
			local result = remote.call("aether-architect", "solve", {plan_surface = lab, force = force,
				targets = {{kind = "item", name = name, rate = 4}}, prefs = {belt = "transport-belt"}})
			assert(not result.error, result.error)
			return assert(find_step(result, "mine/" .. name))
		end
		local primary, side = mine(ore), mine(ore .. "-side")
		local saved = force.mining_drill_productivity_bonus
		force.mining_drill_productivity_bonus = 4
		local limited = mine(ore)
		force.mining_drill_productivity_bonus = saved
		game.delete_surface(lab)
		near(primary.per_drill, 0.5); near(primary.lane_load, 2); near(primary.count, 8)
		near(side.per_drill, 1.5); near(side.lane_load, 2); near(side.count, 3)
		near(limited.nominal_per_drill, 2.5); near(limited.per_drill, 1.875)
		near(limited.lane_load, 7.5); near(limited.count, 3)
		for _, step in ipairs{primary, limited} do
			near(Miner.geometry(step, {belt_ips = 15}).bands, 2)
		end
	end)

	check("unconverged_loop_is_refused_by_pipeline", function()
		local a, b = "aether-solver-loop-a", "aether-solver-loop-b"
		local overrides = {["item/" .. a] = a, ["item/" .. b] = b}
		local raw = Solver.solve{surface = surface, force = force,
			targets = {target("item", a, 1e-6)}, recipe_overrides = overrides}
		assert(raw.unconverged, "fixture did not produce an unbalanced loop")
		local result, err = Pipeline.solve{plan_surface = surface, force = force,
			targets = {{kind = "item", name = a, rate = 0.00006}},
			prefs = {unit = "min", recipe_for = overrides}}
		assert(not result and err == "plan-unconverged", tostring(err))
		local stamp = game.create_surface("solver-loop-stamp")
		local built, why = pcall(Pipeline.build, {plan_surface = surface,
			stamp_surface = stamp, result = raw})
		game.delete_surface(stamp)
		assert(not built and tostring(why):find("plan-unconverged", 1, true), tostring(why))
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
