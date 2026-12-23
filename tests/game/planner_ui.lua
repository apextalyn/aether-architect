-- Sandbox-only fixture. The runner appends this file to a disposable copy
-- of control.lua so these calls use the actual planner handlers and storage.
do
	local test = require("scripts.jobs")
	local expect_recovery = __EXPECT_RECOVERY__
	local checkpoint_reload = __CHECKPOINT_RELOAD__
	local resumed = false
	if checkpoint_reload then script.on_load(function() resumed = true end) end
	local frame_name = "aether-architect-frame"
	local report = { status = "running", cases = {} }
	local step, started, current_id = 1, nil, nil
	local reexport, original_payload, scratch_index, original_stamp_count
	local finish = test.owners.gui.finished

	local function frame(player)
		return player.gui.screen[frame_name]
	end

	local function action(el, name)
		if not el or not el.valid then return end
		if el.tags.aether_action == name then return el end
		for _, child in ipairs(el.children) do
			local found = action(child, name)
			if found then return found end
		end
	end

	local function click(player, name)
		local el = assert(action(frame(player), name), "missing action: " .. name)
		script.get_event_handler(defines.events.on_gui_click){ player_index = player.index, element = el }
	end

	local function toggle(player)
		script.get_event_handler(defines.events.on_lua_shortcut){
			player_index = player.index, prototype_name = "aether-architect-planner",
		}
	end

	local function start(player, mode, rate)
		assert(not frame(player), "expected closed planner before start")
		storage.ui[player.index] = {
			targets = {{ kind = "item", name = "electronic-circuit", rate = tostring(rate) }},
			prefs = { unit = "min", layout_mode = mode, belt = "transport-belt", inserter = "fast-inserter" },
		}
		toggle(player)
		click(player, "blueprint")
		local job = assert(test.of_player(player.index), "generation not queued")
		assert(job.kind == mode, "wrong generation mode")
		return job
	end

	local function wait_for_job(player)
		local job = test.of_player(player.index)
		if job then assert(game.tick - started < 2500, "generation timeout") end
		return job
	end

	local function output()
		helpers.write_file("planner-ui.json", helpers.table_to_json(report), false)
	end

	local function capture(player, name)
		game.take_screenshot{ player = player, show_gui = true, force_render = true, path = name .. ".png" }
	end

	test.owners.gui.finished = function(job, built, bp, args)
		finish(job, built, bp, args)
		if step == 6 and bp and bp.valid and bp.is_blueprint_setup() then
			local original = bp.export_stack()
			original_payload = original
			local temporary = game.create_inventory(1)
			local reloaded = temporary[1]
			local code = reloaded.import_stack(original)
			local replay_ok = code == 0 and reloaded.is_blueprint_setup()
				and reloaded.get_blueprint_entity_count() == bp.get_blueprint_entity_count()
				and reloaded.label == bp.label
				and reloaded.blueprint_description == bp.blueprint_description
			reexport = {
				ok = replay_ok,
				serialized_bytes = #original,
				binary_roundtrip = replay_ok and reloaded.export_stack() == original,
			}
			temporary.destroy()
		end
	end

	local function recover_factory(player, expected)
		local inv = assert(player.get_main_inventory())
		local cursor = player.cursor_stack
		assert(cursor.valid_for_read and cursor.name == "iron-plate" and cursor.count == 43,
			"retry started with the wrong cursor")
		assert(not action(frame(player), "discard-pending"), "discard offered for valid pending")
		click(player, "take-pending")
		assert(action(frame(player), "take-pending"), "unsuccessful retry lost stored blueprint")
		assert(not action(frame(player), "discard-pending"), "full inventory was treated as import failure")
		assert(cursor.name == "iron-plate" and cursor.count == 43, "unsuccessful retry changed held item")
		inv[1].clear()
		click(player, "take-pending")
		assert(cursor.valid_for_read and cursor.is_blueprint and cursor.is_blueprint_setup(), "retry did not give the blueprint")
		assert(inv.get_item_count("iron-plate") == 43, "retry lost original held item")
		assert(cursor.export_stack() == expected, "recovered blueprint changed")
		assert(not frame(player), "successful retry left the planner open")
		assert(not storage.ui[player.index].pending_delivery, "successful retry left another copy pending")
		toggle(player)
		assert(action(frame(player), "blueprint") and not action(frame(player), "take-pending"),
			"successful retry did not restore ordinary creation")
		click(player, "close")
		return { retry_delivered = true, retry_entities = cursor.get_blueprint_entity_count(),
			retry_label = cursor.label, retry_exact = true, pending_cleared_once = true }
	end

	local function exercise_invalid_and_removal(player)
		local state = storage.ui[player.index]
		local corrupt = "synthetic unimportable blueprint"
		state.pending_delivery = { data = corrupt, messages = {} }
		toggle(player)
		assert(action(frame(player), "take-pending") and not action(frame(player), "discard-pending"),
			"pending offered discard before import failed")
		click(player, "take-pending")
		assert(state.pending_delivery.data == corrupt and action(frame(player), "discard-pending"),
			"failed import erased pending or did not expose explicit discard")
		assert(not action(frame(player), "blueprint"), "failed import allowed silent replacement")
		click(player, "discard-pending")
		assert(not state.pending_delivery and action(frame(player), "blueprint"), "discard did not restore creation")
		click(player, "blueprint")
		assert(test.of_player(player.index), "creation after deliberate discard did not start")
		click(player, "compact-cancel")
		assert(not test.of_player(player.index), "test left a generation job running")
		click(player, "close")
		report.cases[#report.cases + 1] = {
			name = "unimportable-pending-explicit-discard-then-create", kept_until_discard = true, can_create_again = true,
		}

		-- Call the real registered handlers with two synthetic non-player indices.
		local removed, other = player.index + 2048, player.index + 2049
		assert(not storage.ui[removed] and not storage.ui[other], "synthetic indices already present")
		local previous = { data = corrupt }
		local unrelated = { data = "unrelated pending" }
		storage.ui[removed] = { pending_delivery = previous, prefs = { unit = "belt" } }
		storage.ui[other] = { pending_delivery = unrelated }
		script.get_event_handler(defines.events.on_player_left_game){ player_index = removed }
		assert(storage.ui[removed].pending_delivery == previous, "disconnect erased pending")
		script.get_event_handler(defines.events.on_player_removed){ player_index = removed }
		assert(not storage.ui[removed], "hard removal left player state")
		storage.ui[removed] = { prefs = { unit = "belt" } }
		script.get_event_handler(defines.events.on_player_created){ player_index = removed }
		assert(not storage.ui[removed] and storage.ui[other].pending_delivery == unrelated,
			"new player inherited an old save's preferences or changed another player's state")
		storage.ui[other] = nil
		report.cases[#report.cases + 1] = {
			name = "hard-remove-and-reuse-index", genuine_handlers_synthetic_indices = true,
			disconnect_preserved = true, unrelated_preserved = true, old_state_cleared = true,
		}
	end

	local function exercise(player)
		local inv = assert(player.get_main_inventory(), "missing player inventory")
		if step == 1 then
			assert(player.locale == "__LOCALE__", "wrong locale")
			report.locale = player.locale
			report.display = { width = player.display_resolution.width, height = player.display_resolution.height,
				scale = player.display_scale }
			player.force.research_all_technologies()
			if frame(player) then toggle(player) end
			local job = start(player, "compact", 600)
			current_id, started = job.id, game.tick
			scratch_index = job.args.stamp_surface
			original_stamp_count = game.get_surface(scratch_index).count_entities_filtered{}
			assert(action(frame(player), "compact-cancel"), "missing cancel before close")
			click(player, "close")
			assert(not frame(player), "close did not remove frame")
			assert(test.of_player(player.index).id == current_id, "close cancelled/changed generation")
			step = 2
		elseif step == 2 then
			local job = assert(wait_for_job(player), "compact completed before reopen")
			assert(job.id == current_id, "reopen not attached to original job")
			toggle(player)
			local status = assert(frame(player).buttons["compact-progress"], "missing progress after reopen")
			assert(status.caption[1] == "aether-architect.compact-progress", "wrong progress after reopen")
			assert(action(frame(player), "compact-cancel"), "cancel unavailable after reopen")
			capture(player, "01-reopened-compact")
			step = 3
		elseif step == 3 then
			local job = assert(wait_for_job(player), "compact completed before cancel")
			assert(job.id == current_id, "pending job changed")
			click(player, "compact-cancel")
			assert(not test.of_player(player.index), "cancel left a job")
			assert(action(frame(player), "blueprint"), "cancel did not restore create-blueprint")
			assert(game.get_surface(scratch_index).count_entities_filtered{} == original_stamp_count, "cancel left owned scratch entities")
			assert(not player.cursor_stack.valid_for_read, "cancel unexpectedly delivered an item")
			report.cases[#report.cases + 1] = {
				name = "compact-close-reopen-cancel", elapsed_ticks = game.tick - started, scratch_clean = true,
			}
			click(player, "close")
			local occupied = player.cursor_stack
			assert(occupied.set_stack{ name = "iron-plate", count = 37 }, "cannot seed occupied cursor")
			local prior_iron = inv.get_item_count("iron-plate")
			report.prior_iron = prior_iron
			local next_job = start(player, "classic", 120)
			current_id, started = next_job.id, game.tick
			local el = frame(player)
			script.get_event_handler(defines.events.on_gui_closed){ player_index = player.index, element = el }
			assert(not frame(player) and test.of_player(player.index).id == current_id, "on_gui_closed affected Classic job")
			step = 4
		elseif step == 4 then
			local job = assert(wait_for_job(player), "classic completed before reopen")
			assert(job.id == current_id, "reopen did not retain the Classic job")
			toggle(player)
			local status = assert(frame(player).buttons["compact-progress"], "missing Classic progress")
			assert(status.caption[1] == "aether-architect.classic-progress", "wrong Classic progress")
			step = 5
		elseif step == 5 then
			if wait_for_job(player) then return end
			local cursor = player.cursor_stack
			assert(cursor.valid_for_read and cursor.is_blueprint and cursor.is_blueprint_setup(), "ordinary occupied cursor did not receive blueprint")
			assert(inv.get_item_count("iron-plate") == report.prior_iron + 37, "previous held iron not moved to inventory")
			report.prior_iron = nil
			report.cases[#report.cases + 1] = {
				name = "classic-reopen-cursor-with-room", entities = cursor.get_blueprint_entity_count(),
				elapsed_ticks = game.tick - started, prior_held_item_safe = true,
			}
			cursor.clear()
			if frame(player) then click(player, "close") end
			inv.clear()
			local filler = { name = "copper-plate", count = prototypes.item["copper-plate"].stack_size }
			for i = 1, #inv do assert(inv[i].set_stack(filler), "cannot fill test slot " .. i) end
			assert(not inv.can_insert{ name = "blueprint", count = 1 }, "test inventory accepts a blueprint")
			assert(cursor.set_stack{ name = "iron-plate", count = 43 }, "cannot seed full-inventory cursor")
			local next_job = start(player, "classic", 120)
			current_id, started = next_job.id, game.tick
			click(player, "close")
			step = 6
		elseif step == 6 then
			if wait_for_job(player) then return end
			assert(not frame(player), "background finish unexpectedly opened planner")
			local cursor = player.cursor_stack
			local delivery = cursor.valid_for_read and cursor.is_blueprint and cursor.is_blueprint_setup()
			local original_held = cursor.valid_for_read and cursor.name == "iron-plate" and cursor.count == 43
			local ground_iron = 0
			for _, e in ipairs(player.surface.find_entities_filtered{ position = player.position, radius = 4, type = "item-entity" }) do
				if e.stack.valid_for_read and e.stack.name == "iron-plate" then ground_iron = ground_iron + e.stack.count end
			end
			toggle(player)
			local pending = action(frame(player), "take-pending")
			local row = {
				name = "full-inventory-finish-while-closed", elapsed_ticks = game.tick - started,
				cursor_delivered = delivery, prior_held_item_unchanged = original_held, ground_iron = ground_iron,
				pending_action = pending ~= nil, scratch_roundtrip = reexport,
			}
			report.cases[#report.cases + 1] = row
			assert(reexport and reexport.ok, "temporary export/import failed to preserve the blueprint")
			if expect_recovery then
				assert(not delivery and original_held and ground_iron == 0, "full inventory did not retain original held item")
				assert(pending, "no retry action for undelivered blueprint")
				assert(not action(frame(player), "blueprint"), "cannot replace an undelivered blueprint")
				assert(not action(frame(player), "debug").enabled, "debug enabled while a blueprint waits")
				capture(player, "02-pending-delivery")
				step, started = 61, game.tick
				return
			else
				row.missing_recovery_reproduced = not delivery and not pending and original_held
			end
			report.status = "passed"
			output()
		elseif step == 61 then
			if game.tick < started + 5 then return end -- let the pending frame render
			if checkpoint_reload then
				click(player, "close")
				storage.aether_planner_probe_checkpoint = { payload = original_payload, tick = game.tick }
				game.auto_save("aether-pending-recovery")
				report.status = "checkpoint"
				output()
				return
			end
			local row = report.cases[#report.cases]
			for key, value in pairs(recover_factory(player, original_payload)) do row[key] = value end
			step = 7
		elseif step == 7 then
			local cursor = player.cursor_stack
			cursor.clear()
			inv.clear()
			local filler = { name = "copper-plate", count = prototypes.item["copper-plate"].stack_size }
			for i = 1, #inv do assert(inv[i].set_stack(filler)) end
			assert(cursor.set_stack{ name = "iron-plate", count = 53 })
			storage.ui[player.index] = {
				targets = {{ kind = "item", name = "iron-ore", rate = "60" }},
				prefs = { unit = "min", layout_mode = "classic", belt = "transport-belt", inserter = "fast-inserter" },
			}
			toggle(player)
			click(player, "blueprint")
			assert(cursor.name == "iron-plate" and cursor.count == 53, "mining changed previous cursor item")
			local pending = assert(storage.ui[player.index].pending_delivery, "mining did not keep blueprint")
			assert(action(frame(player), "take-pending"), "mining did not show retry action")
			inv[1].clear()
			click(player, "take-pending")
			assert(cursor.valid_for_read and cursor.is_blueprint and cursor.is_blueprint_setup(), "mining blueprint not recovered")
			assert(cursor.export_stack() == pending.data, "recovered mining blueprint changed")
			assert(inv.get_item_count("iron-plate") == 53 and not storage.ui[player.index].pending_delivery,
				"mining retry left a pending copy or changed previous cursor item")
			report.cases[#report.cases + 1] = {
				name = "full-inventory-mining-retry", entities = cursor.get_blueprint_entity_count(),
				prior_held_item_safe = true, retry_exact = true,
			}
			report.status = "passed"
			output()
		end
	end

	script.on_nth_tick(1, function()
		if report.status ~= "running" then return end
		local player = game.get_player(1)
		if not player or not player.connected or game.tick < 30 then return end
		local ok, err = xpcall(function()
			if checkpoint_reload and resumed then
				local saved = assert(storage.aether_planner_probe_checkpoint, "saved test checkpoint missing")
				assert(game.tick > saved.tick and not frame(player), "load did not resume the saved closed planner")
				local actual = assert(storage.ui[player.index].pending_delivery, "save lost pending blueprint")
				assert(actual.data == saved.payload, "save changed pending blueprint")
				toggle(player)
				local row = recover_factory(player, saved.payload)
				row.name = "pending-save-reload-retry"
				row.checkpoint_tick = saved.tick
				row.reload_tick = game.tick
				report.locale = player.locale
				report.cases[1] = row
				exercise_invalid_and_removal(player)
				report.status = "passed"
				output()
				return
			end
			if step == 1 then
				if player.controller_type == defines.controllers.cutscene then player.exit_cutscene() end
				if player.gui.screen.sandbox_window then player.gui.screen.sandbox_window.destroy() end
				if not player.character then assert(player.create_character(), "cannot create sandbox test character") end
				player.game_view_settings.show_minimap = false
			end
			exercise(player)
		end, debug.traceback)
		if not ok then
			report.status = "error"
			report.error = err
			output()
		end
	end)
end
