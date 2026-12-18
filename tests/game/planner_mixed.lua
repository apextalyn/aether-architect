-- Sandbox-only fixture appended to a disposable copy of control.lua.
do
	local jobs_test = require("scripts.jobs")
	local p_test = require("scripts.pipeline")
	local supply_test = require("scripts.supply")
	local book_test = require("scripts.book_presentation")
	local locale = "__MIXED_LOCALE__"
	local checkpoint = __MIXED_RELOAD__
	local replay_requested = "__MIXED_AUTO_REPLAY__" == "yes"
	local report = { status = "running", locale = locale, cases = {} }
	local frame_name = "aether-architect-frame"
	local stage, job_id, begin_tick, resumed = 1, nil, nil, false
	local desired_members
	if checkpoint then script.on_load(function() resumed = true end) end

	local function frame(player)
		return player.gui.screen[frame_name]
	end

	local function find_action(element, name)
		if not element or not element.valid then return end
		if element.tags.aether_action == name then return element end
		for _, child in ipairs(element.children) do
			local found = find_action(child, name)
			if found then return found end
		end
	end

	local function toggle(player)
		script.get_event_handler(defines.events.on_lua_shortcut){
			player_index = player.index, prototype_name = "aether-architect-planner",
		}
	end

	local function click(player, name)
		script.get_event_handler(defines.events.on_gui_click){
			player_index = player.index, element = assert(find_action(frame(player), name), "missing " .. name),
		}
	end

	local function select_option(player, element, index)
		element.selected_index = index
		script.get_event_handler(defines.events.on_gui_selection_state_changed){
			player_index = player.index, element = element,
		}
	end

	local function select_routing(player, index)
		local control = assert(find_action(frame(player), "material-routing"), "missing routing mode")
		assert(control.type == "drop-down", "routing mode is not a native dropdown")
		select_option(player, control, index)
	end

	local function output()
		helpers.write_file("planner-mixed-ui.json", helpers.table_to_json(report), false)
	end

	local function capture(player, name)
		game.take_screenshot{ player = player, show_gui = true, force_render = true, path = name .. ".png" }
	end

	local function close_to(actual, intended)
		return math.abs((actual or 0) - intended) < 1e-6
	end

	local function details(player)
		local control = assert(find_action(frame(player), "material-flows"), "missing Material flows action")
		return assert(control.parent["material-flows"]), control
	end

	local function check_blueprint_text()
		local ru = locale == "ru"
		local plan = {
			supply_ports = {
				{ type = "item", name = "iron-ore", x = 4, y = 8, display = { x = 2, y = 9, fallback = true } },
				{ type = "item", name = "copper-ore", x = 0, y = 1, display = { x = 0, y = 2 } },
			},
			fluid_exports = {
				{ type = "fluid", name = "water", x = -2, y = 6, display = { x = -1, y = 4, fallback = true } },
			},
			target_rates = { ["item/iron-plate"] = { requested = 0.025, expected = 0.024, reasons = {} } },
		}
		local text = supply_test.blueprint_description(plan, ru)
		assert(text:find(ru and "Смещённые метки (2)" or "Shifted markers (2)", 1, true))
		assert(text:find("[item=iron-ore]: 2 →, 1 ↑", 1, true), "input offset or marker direction is wrong")
		assert(text:find("[fluid=water]: 1 ←, 2 ↓", 1, true), "output offset or marker direction is wrong")
		assert(not text:find("copper-ore", 1, true), "adjacent input reported as shifted")
		assert(text:find(ru and "1,5/мин" or "1.5/min", 1, true), "standalone decimal formatting is wrong")
		local inv = game.create_inventory(1)
		inv[1].set_stack{ name = "blueprint-book", count = 1 }
		book_test.book(inv[1], { members = { { targets = { { name = "iron-plate", kind = "item" } },
			requested = { ["item/iron-plate"] = 1.5 } } }, segments = 1 }, ru)
		local book_text = inv[1].blueprint_description
		inv.destroy()
		assert(book_text:find(ru and "1,5/с" or "1.5/s", 1, true), "book decimal formatting is wrong")
		report.blueprint_text = { input_and_output_offset = true, adjacent_ignored = true, decimal = ru and "," or "." }
	end

	local function same_members(book, expected, segments)
		assert(book.valid_for_read and book.is_blueprint_book, "book not present")
		local parts = assert(book.get_inventory(defines.inventory.item_main))
		assert(parts.get_item_count("blueprint") == #expected, "missing or extra book members")
		local digest, expected_icons = {}, {}
		for i, member in ipairs(expected) do
			local part = parts[i]
			assert(part.valid_for_read and part.is_blueprint and part.is_blueprint_setup(), "unconfigured member " .. i)
			local drills, furnaces = 0, 0
			for _, e in ipairs(part.get_blueprint_entities()) do
				local typ = prototypes.entity[e.name].type
				if typ == "mining-drill" then drills = drills + 1 end
				if typ == "furnace" then furnaces = furnaces + 1 end
			end
			if member.kind == "mine" then
				assert(drills > 0 and furnaces == 0 and part.label:find(member.id:sub(6), 1, true), "missing drill field in its order")
			else
				assert(furnaces > 0 and drills == 0, "missing factory in its order")
			end
			local product = member.kind == "mine" and member.id:sub(6) or "iron-plate"
			local signal = part.preview_icons and part.preview_icons[1] and part.preview_icons[1].signal
			assert(signal and signal.name == product and (signal.type or "item") == "item",
				"wrong target icon on layout " .. i .. ": " .. serpent.line(part.preview_icons))
			assert(part.label:find("[item=" .. product .. "]", 1, true), "missing goal in layout title")
			local rate = member.kind == "mine" and 1 / segments or 2 / segments
			local suffix = locale == "ru" and "/с" or "/s"
			local number = string.format("%.4g", rate)
			if locale == "ru" then number = number:gsub("%.", ",") end
			assert(part.blueprint_description:find("[item=" .. product .. "] " .. number .. suffix, 1, true),
				"layout has no correct planned rate per copy")
			if segments > 1 then
				local copies = locale == "ru" and ("Число копий для общей цели: " .. segments) or ("Place " .. segments .. " copies")
				assert(part.blueprint_description:find(copies, 1, true), "missing copy instructions on layout")
			end
			expected_icons[i] = product
			digest[i] = { id = member.id, label = part.label, entities = part.get_blueprint_entity_count(), goal = product }
		end
		local book_icons = assert(book.preview_icons, "missing blueprint book goal icons")
		for i, product in ipairs(expected_icons) do
			assert(book_icons[i] and book_icons[i].signal.name == product, "wrong target icon order on book")
		end
		if segments > 1 then
			local copies = locale == "ru" and ("в " .. segments .. " экземплярах") or ("Place " .. segments .. " copies of each layout")
			assert(book.blueprint_description:find(copies, 1, true), "missing copy instructions on book")
		end
		return digest
	end

	local function recover(player, expected, ordered, segments)
		local state = storage.ui[player.index]
		local pending = assert(state.pending_delivery, "saved book lost")
		assert(pending.book and pending.data == expected, "saved book bytes/type changed")
		local inv = assert(player.get_main_inventory())
		local cursor = player.cursor_stack
		assert(cursor.valid_for_read and cursor.name == "iron-plate" and cursor.count == 43, "previous held item lost")
		if not frame(player) then toggle(player) end
		assert(find_action(frame(player), "take-pending"), "saved book action not shown")
		assert(not find_action(frame(player), "discard-pending"), "discard offered on an importable book")
		click(player, "take-pending")
		assert(state.pending_delivery and state.pending_delivery.data == expected, "full retry lost or changed book")
		assert(cursor.name == "iron-plate" and cursor.count == 43, "unsuccessful retry changed the cursor")
		inv[1].clear()
		click(player, "take-pending")
		local members = same_members(cursor, ordered, segments)
		assert(cursor.export_stack() == expected, "recovered book differs from original")
		assert(not state.pending_delivery and not frame(player), "successful handoff left a duplicate or open planner")
		assert(inv.get_item_count("iron-plate") == 43 and inv.get_item_count("blueprint-book") == 0,
			"existing item lost or duplicate book inserted")
		return { name = "pending-book-recovered-once", exact = true, prior_iron = 43,
			members = members, cursor_books = 1, inventory_books = 0, reload = resumed }
	end

	-- Use the same real recipe/machine prototypes as the physical replay suite.
	-- No Solver/build substitution: these checks drive the planner's native event handlers.
	local replay_target = "aa-replay-feed"
	local bad_recipe, good_recipe = "aa-replay-invalid-recipe", "aa-replay-viable-recipe"
	local replay_phase, replay_job, replay_tick, replay_done, book_started
	local function assert_replay_plan(result)
		assert(result and result.material_policy == "auto" and result.material_routing == "enabled", "Auto did not reach Solver")
		local reason = assert(result.material_reason, "compatible recipe retry was not reported")
		assert(reason.reason == "alternate-recipe" and reason.selected == good_recipe and reason.rejected == bad_recipe,
			"wrong recipe chosen in Auto")
		assert(close_to(result.requested["fluid/" .. replay_target], 20), "Auto changed the target")
		assert(close_to(result.material_external["fluid/water"], 10)
			and close_to(result.material_external["fluid/crude-oil"], 20), "Auto changed the declared supply")
		local imports = 0
		for _ in pairs(result.material_external) do imports = imports + 1 end
		assert(imports == 2, "Auto added an input")
	end

	local function exercise_replay(player)
		local st = storage.ui[player.index]
		if not replay_phase then
			assert(prototypes.fluid[replay_target] and prototypes.recipe[good_recipe] and prototypes.recipe[bad_recipe],
				"native replay requires the real material_network_data fixture")
			st = { targets = { { kind = "item", name = "iron-plate", rate = "20" } },
				prefs = { layout_mode = "classic", unit = "s", segments = 1,
					belt = "fast-transport-belt", inserter = "fast-inserter",
					external = { ["fluid/water"] = true, ["fluid/crude-oil"] = true },
					recipe_for = { ["item/iron-plate"] = "iron-plate" } },
				material_routing = true, settings_open = true }
			storage.ui[player.index] = st -- emulate a saved C03 opt-in boolean, not an Auto selection
			toggle(player)
			assert(find_action(frame(player), "material-routing").selected_index == 2, "legacy true shifted to Auto")
			select_routing(player, 1)
			assert(st.material_routing == nil, "Standard was not saved as the legacy option")
			click(player, "solve")
			assert(st.result and not st.result.material_policy, "ordinary Standard plan did not solve: " .. serpent.line(st.solve_error))
			local prior_rate = st.result.requested["item/iron-plate"]
			select_option(player, assert(find_action(frame(player), "pref-unit")), 2)
			assert(st.prefs.unit == "min" and st.targets[1].rate == "20", "unit selection converted the input")
			assert(not st.result, "previews must be reset when the target unit changes")
			click(player, "solve")
			assert(close_to(prior_rate, 20) and close_to(st.result and st.result.requested["item/iron-plate"], 20 / 60),
				"unit selection did not reinterpret the same numeral")
			report.unit_selection = { number_unchanged = true, before_per_second = prior_rate, after_per_second = 20 / 60 }
			select_option(player, assert(find_action(frame(player), "pref-unit")), 1)
			local goal = assert(find_action(frame(player), "target-elem"), "missing target control")
			goal.elem_value = { type = "fluid", name = replay_target }
			script.get_event_handler(defines.events.on_gui_elem_changed){ player_index = player.index, element = goal }
			assert(st.targets[1].kind == "fluid" and st.targets[1].name == replay_target, "target signal did not change")
			select_routing(player, 3)
			click(player, "solve")
			assert(st.result, "Auto replay did not solve: " .. serpent.line(st.solve_error))
			assert_replay_plan(st.result)
			local picker = assert(find_action(frame(player), "tree-recipe"), "no recipe picker for the replay target")
			assert(picker.tags.item == "fluid/" .. replay_target, "wrong target picker")
			local manual_index
			for i, recipe in ipairs(picker.tags.names) do
				if recipe == bad_recipe then manual_index = i + 1; break end
			end
			select_option(player, picker, assert(manual_index, "manual recipe not selectable"))
			click(player, "blueprint")
			assert(st.material_routing == "auto" and st.solve_error and not st.result
				and st.prefs.recipe_for["fluid/" .. replay_target] == bad_recipe and not jobs_test.of_player(player.index),
				"Auto replaced the manual recipe or queued an unsupported plan")
			local reset = assert(find_action(frame(player), "reset-routing-recipe"), "no explicit reset for the blocked manual recipe")
			local label = reset.caption[2]
			assert(type(label) == "table" and label[2] == "[recipe=" .. bad_recipe .. "] "
				and type(label[3]) == "table" and label[3][1] == "?"
				and serpent.line(label[3][2]) == serpent.line(prototypes.recipe[bad_recipe].localised_name),
				"the reset caption did not include the localized recipe name")
			capture(player, "00-auto-manual-refusal")
			replay_phase, replay_tick = "refused", game.tick
		elseif replay_phase == "refused" then
			if game.tick < replay_tick + 6 then return end
			click(player, "reset-routing-recipe")
			assert(st.prefs.recipe_for["item/iron-plate"] == "iron-plate"
				and not st.prefs.recipe_for["fluid/" .. replay_target], "reset lost an unrelated override or did not clear the selected one")
			assert_replay_plan(st.result)
			capture(player, "00-auto-replay-planned")
			replay_phase, replay_tick = "preview", game.tick
		elseif replay_phase == "preview" then
			if game.tick < replay_tick + 6 then return end
			click(player, "blueprint")
			local job = assert(jobs_test.of_player(player.index), "Auto build was not queued")
			assert_replay_plan(job.args.result)
			replay_job, replay_phase, replay_tick = job.id, "cancel", game.tick
		elseif replay_phase == "cancel" then
			local job = assert(jobs_test.of_player(player.index), "Auto build finished before cancel check")
			assert(job.id == replay_job)
			if game.tick <= replay_tick + 1 then return end
			click(player, "compact-cancel")
			assert(not jobs_test.of_player(player.index) and not st.pending_delivery and not player.cursor_stack.valid_for_read,
				"cancel delivered a partial result")
			click(player, "blueprint")
			local retry = assert(jobs_test.of_player(player.index), "Auto build did not restart")
			assert(retry.id ~= replay_job, "retry reused the cancelled id")
			assert_replay_plan(retry.args.result)
			replay_phase, replay_tick = "export", game.tick
		else
			if jobs_test.of_player(player.index) then
				assert(game.tick - replay_tick < 3500, "native Auto build timed out")
				return
			end
			local cursor = player.cursor_stack
			assert(cursor.is_blueprint and cursor.is_blueprint_setup(), "Auto build produced no blueprint")
			local inventory = game.create_inventory(1)
			local part = inventory[1]
			local encoded = cursor.export_stack()
			assert(part.import_stack(encoded) == 0 and part.is_blueprint_setup(), "Auto blueprint cannot be reimported")
			local chosen = false
			for _, e in ipairs(part.get_blueprint_entities()) do
				assert(e.recipe ~= bad_recipe, "manual-refusal recipe leaked to final blueprint")
				if e.recipe == good_recipe then chosen = true end
			end
			local entities = part.get_blueprint_entity_count()
			inventory.destroy()
			assert(chosen and entities > 0, "compatible recipe not stamped in the real blueprint")
			cursor.clear()
			report.cases[#report.cases + 1] = {
				name = "native-auto-replay-manual-refusal-cancel-retry", selected = good_recipe,
				rejected = bad_recipe, entities = entities, target = 20, water = 10, crude = 20,
				manual_override_preserved_on_refusal = true, unrelated_override_preserved = true,
				localized_reset_caption = true,
				legacy_true = "explicit", cancelled = true, real_export_reimport = true,
			}
			assert(not frame(player), "normal blueprint handoff did not close the planner")
			replay_done = true
		end
	end

	local function exercise(player)
		if resumed then
			local saved = assert(storage.aether_mixed_fixture_checkpoint, "did not load test checkpoint")
			assert(game.tick > saved.tick and not frame(player), "wrong or still-open save")
			assert(not jobs_test.of_player(player.index), "finished book unexpectedly has a job")
			local st = storage.ui[player.index]
			assert(st.material_routing == saved.routing and st.settings_open == true
				and st.prefs.segments == saved.segments and st.prefs.unit == "min"
				and st.material_flows_open == true, "planner settings changed on reload")
			toggle(player)
			assert(find_action(frame(player), "material-routing").selected_index == (saved.routing == "auto" and 3 or 2),
				"reopened planner lost the saved routing choice")
			report.cases[1] = recover(player, saved.exact, saved.ordered, saved.segments)
			report.cases[1].settings_preserved = true
			report.cases[1].routing = saved.routing
			report.checkpoint_tick, report.resumed_tick = saved.tick, game.tick
			report.status = "passed"
			output()
			return
		end
		if not book_started then
			assert(player.locale == locale, "wrong locale")
			if player.controller_type == defines.controllers.cutscene then player.exit_cutscene() end
			if player.gui.screen.sandbox_window then player.gui.screen.sandbox_window.destroy() end
			if not player.character then assert(player.create_character(), "cannot create sandbox test character") end
			player.game_view_settings.show_minimap = false
			player.force.research_all_technologies()
			report.display = { width = player.display_resolution.width, height = player.display_resolution.height,
				scale = player.display_scale }
			report.auto_replay_requested = replay_requested
			check_blueprint_text()
			book_started = true
		end
		if replay_requested and not replay_done then
			exercise_replay(player)
			return
		end
		if stage == 1 then
			local targets = {
				{ kind = "item", name = "iron-ore", rate = "60" },
				{ kind = "item", name = "iron-plate", rate = "120" },
			}
			local segments = locale == "ru" and 2 or 1
			if segments > 1 then
				targets[#targets + 1] = { kind = "item", name = "copper-ore", rate = "30" }
				targets[#targets + 1] = { kind = "item", name = "copper-ore", rate = "30" }
			end
			storage.ui[player.index] = { targets = targets, prefs = { layout_mode = "classic", unit = "min",
				segments = segments, belt = "transport-belt", inserter = "fast-inserter" } }
			toggle(player)
			click(player, "blueprint")
			assert(not jobs_test.of_player(player.index), "mixed generation started without explicit book request")
			assert(find_action(frame(player), "blueprint-book"), "book preview action not offered")
			local panel = details(player)
			assert(not panel.visible and #panel.children == 0, "fresh plan should not expand Material flows")
			click(player, "material-flows")
			click(player, "solve")
			local rebuilt, control = details(player)
			assert(not panel.valid and rebuilt.visible and control.toggled and #rebuilt.children > 0,
				"Material flows did not rebuild the open panel after calculation")
			click(player, "material-flows")
			click(player, "solve")
			local closed, closed_control = details(player)
			assert(not closed.visible and not closed_control.toggled and #closed.children == 0,
				"Material flows ignored the collapsed state after calculation")
			click(player, "material-flows")
			report.material_flows_recalculation = { open_rebuilt = true, closed_kept = true }
			local state = storage.ui[player.index]
			assert(p_test.classify(state.result) == "bundle", "mixed plan lost its type")
			local plan = assert(p_test.partition{ result = state.result, targets = state.targets, prefs = state.prefs })
			assert(plan.segments == segments and #plan.transfers == 0, "bad segmentation or invented automatic supply")
			assert(close_to(state.result.requested["item/iron-ore"], 1 / segments)
				and close_to(state.result.missing["item/iron-ore"], 2 / segments), "mine goal was conflated with external factory input")
			if segments > 1 then
				assert(close_to(state.result.requested["item/copper-ore"], 1 / segments), "duplicate ore goal not aggregated")
			end
			desired_members = {}
			for i, member in ipairs(plan.members) do
				assert(member.order == i)
				desired_members[i] = { id = member.id, kind = member.kind }
			end
			assert(#desired_members == (segments == 2 and 3 or 2), "missing mixed member or duplicate field")
			report.cases[#report.cases + 1] = { name = "explicit-mixed-preview", members = desired_members, segments = segments,
				external_iron_per_copy = state.result.missing["item/iron-ore"], no_auto_transfer = true,
				duplicate_copper_target_preserved = segments > 1 or nil }
			capture(player, "01-mixed-preview")
			stage, begin_tick = 2, game.tick
		elseif stage == 2 then
			if game.tick < begin_tick + 6 then return end
			local inv = assert(player.get_main_inventory())
			inv.clear()
			local filler = { name = "copper-plate", count = prototypes.item["copper-plate"].stack_size }
			for i = 1, #inv do assert(inv[i].set_stack(filler)) end
			assert(not inv.can_insert{ name = "blueprint-book", count = 1 })
			assert(player.cursor_stack.set_stack{ name = "iron-plate", count = 43 })
			click(player, "blueprint-book")
			local job = assert(jobs_test.of_player(player.index), "explicit book request did not start")
			assert(job.kind == "bundle")
			job_id, begin_tick = job.id, game.tick
			click(player, "close")
			stage = 3
		elseif stage == 3 then
			local job = assert(jobs_test.of_player(player.index), "bundle finished before reopen check")
			assert(job.id == job_id and not frame(player))
			toggle(player)
			assert(find_action(frame(player), "compact-cancel"), "bundle cannot cancel after reopening")
			assert(frame(player).buttons["compact-progress"], "missing mixed build progress")
			click(player, "close")
			stage = 4
		elseif stage == 4 then
			if jobs_test.of_player(player.index) then
				assert(game.tick - begin_tick < 3500, "mixed generation timed out")
				return
			end
			assert(not frame(player), "background book completion opened planner")
			local pending = assert(storage.ui[player.index].pending_delivery, "finished book not available")
			assert(pending.book and player.cursor_stack.name == "iron-plate" and player.cursor_stack.count == 43)
			local temporary = game.create_inventory(1)
			assert(temporary[1].import_stack(pending.data) == 0)
			local segments = storage.ui[player.index].prefs.segments
			local contents = same_members(temporary[1], desired_members, segments)
			temporary.destroy()
			report.cases[#report.cases + 1] = { name = "book-pending-after-background-finish",
				book_members = contents, blueprint_bytes = #pending.data, job_id_unchanged_on_reopen = true }
			toggle(player)
			assert(find_action(frame(player), "take-pending").caption[1] == "aether-architect.take-pending-book")
			capture(player, "02-pending-book")
			stage, begin_tick = 5, game.tick
		elseif stage == 5 then
			if game.tick < begin_tick + 6 then return end
			local exact = storage.ui[player.index].pending_delivery.data
			if checkpoint then
				click(player, "settings")
			local route = assert(find_action(frame(player), "material-routing"), "missing routing setting")
			assert(route.selected_index == 1, "routing must remain opt-in in a fresh planner")
			local wanted = locale == "ru" and "auto" or true
			select_routing(player, wanted == "auto" and 3 or 2)
			local st = storage.ui[player.index]
			assert(st.material_routing == wanted and st.pending_delivery.data == exact, "changing a setting modified the finished book")
				click(player, "close")
				storage.aether_mixed_fixture_checkpoint = {
					exact = exact, ordered = desired_members, tick = game.tick, segments = st.prefs.segments,
				routing = wanted,
				}
				game.auto_save("aether-mixed-book")
				report.status = "checkpoint"
			else
				report.cases[#report.cases + 1] = recover(player, exact, desired_members, storage.ui[player.index].prefs.segments)
				report.status = "passed"
			end
			output()
		end
	end

	script.on_nth_tick(1, function()
		if report.status ~= "running" then return end
		local player = game.get_player(1)
		if not player or not player.connected or game.tick < 30 then return end
		local ok, err = xpcall(function() exercise(player) end, debug.traceback)
		if not ok then
			report.status, report.error = "error", err
			output()
		end
	end)
end
