-- Planner GUI. Opened from the shortcut.
--
--   Products   — rows of [signal chooser][rate/s][remove], plus Add
--   Hardware   — belt tier and inserter choice (default: fastest unlocked)
--   [Solve]    — runs the rate solver, renders the plan below
--   [Create blueprint] — synthesizes the factory with REAL entities on a
--       hidden lab surface sized to whatever the plan needs, snapshots it
--       into a blueprint, and puts it in the cursor. Place it anywhere.
--
-- Raw ingredients (anything no step produces) are fed from supply chests
-- included in the blueprint — infinity chests with the filter preset, which
-- the blueprint captures — so the paste is self-documenting. Replace the
-- chests with real supply after placing.
--
-- All state lives in storage.ui[player_index]; every clickable element
-- carries a tags.aether_action action string, dispatched from control.lua's gui events.
--
-- Solving and building live in scripts/pipeline.lua (shared with the
-- remote interface the test harness drives); this file is only the UI.
--
-- Factory blueprints are built by tick-chunked jobs (scripts/jobs.lua).
-- The button row shows progress and Cancel while the job runs. Debug jobs
-- export to a file and leave the cursor alone.

local pipeline = require("scripts.pipeline")
local supply = require("scripts.supply")
local protos = require("scripts.protos")
local jobs = require("scripts.jobs")

local gui = {}

local FRAME = "aether-architect-frame"
local SCRATCH = "aether-architect-scratch"

-- Rate units: per second, per minute, or full belts of the chosen tier.
local UNITS = { "s", "min", "belt" }
-- surplus headroom choices and segment counts (see scripts/pipeline.lua)
local SURPLUS = pipeline.SURPLUS
local surplus_index = pipeline.surplus_index
local SEGMENTS = pipeline.SEGMENTS
local segments_index = pipeline.segments_index
local function segments_of(st)
	return pipeline.segments_of(st.prefs)
end
local UNIT_LABELS = { { "aether-architect.unit-second" }, { "aether-architect.unit-minute" },
	{ "aether-architect.unit-belt" } }

local function unit_index(unit)
	for i, u in ipairs(UNITS) do
		if u == unit then return i end
	end
	return 2
end

local DEBUG_MAX_MACHINES = 200

local function state_of(player, create)
	storage.ui = storage.ui or {}
	local st = storage.ui[player.index]
	if not st and create then
		st = {}
		storage.ui[player.index] = st
	end
	if st then
		st.targets = st.targets or {}
		st.prefs = st.prefs or {}
		-- production-tree overrides: keyed by item key / recipe name; stale
		-- entries are ignored by the solver and shown as "Auto", never pruned
		-- (research may re-unlock them)
		st.prefs.recipe_for = st.prefs.recipe_for or {}
		st.prefs.machine_for = st.prefs.machine_for or {}
		st.prefs.external = st.prefs.external or {}
	end
	return st
end

local function fmt(n)
	return string.format("%.4g", n)
end

local function signal_of(kind, name)
	return { type = kind, name = name }
end

local function target_unit(st, target)
	local unit = st.prefs.unit
	-- "belts" applies to items. Fluid rates use units per second.
	if unit == "belt" and target.kind == "fluid" then return "s" end
	return unit
end

-- key "item/iron-plate" -> "[item=iron-plate]" rich text
local function rich(k)
	local kind, name = k:match("^(%w+)/(.+)$")
	return string.format("[%s=%s]", kind, name)
end

--------------------------------------------------------------------- rendering

local function render_targets(table_el, st)
	table_el.clear()
	for i, t in ipairs(st.targets) do
		table_el.add{
			type = "choose-elem-button", elem_type = "signal",
			signal = t.name and signal_of(t.kind, t.name) or nil,
			tags = { aether_action = "target-elem", index = i },
		}
		local rate = table_el.add{
			type = "textfield", text = t.rate,
			numeric = true, allow_decimal = true,
			tags = { aether_action = "target-rate", index = i },
		}
		rate.style.width = 60
		table_el.add{ type = "label",
			name = "target-unit-" .. i, caption = UNIT_LABELS[unit_index(target_unit(st, t))] }
		table_el.add{
			type = "sprite-button", sprite = "utility/trash",
			style = "tool_button_red",
			tags = { aether_action = "target-remove", index = i },
		}
	end
end

-- items for a hardware drop-down: entity icon + localized name
local function dropdown_items(names)
	local items = {}
	for i, name in ipairs(names) do
		items[i] = { "", "[entity=" .. name .. "] ", { "entity-name." .. name } }
	end
	return items
end

local function index_of(list, value)
	for i, v in ipairs(list) do
		if v == value then return i end
	end
	return nil
end

-- Belt/inserter picker. The choice list can be EMPTY: AAI Industry (and
-- similar overhauls) start you on burner inserters only, and burners are
-- excluded from inserter_choices, so before electric inserters are researched
-- there is nothing to pick. selected_index = 1 on an empty drop-down is
-- "out of bounds" — a hard error that kills a multiplayer server. Render it
-- disabled with nothing selected instead; downstream already falls back
-- (belt_set -> basic belt, layout -> INSERTER) when the pref is nil.
local function hardware_dropdown(parent, choices, current, action)
	if #choices == 0 then
		return parent.add{ type = "drop-down", items = {}, enabled = false,
			tags = { aether_action = action } }
	end
	return parent.add{ type = "drop-down", items = dropdown_items(choices),
		selected_index = index_of(choices, current) or 1,
		tags = { aether_action = action } }
end

-- drop-down whose first entry means "no override"
local function auto_dropdown(items)
	local out = { { "aether-architect.tree-auto" } }
	for _, it in ipairs(items) do out[#out + 1] = it end
	return out
end

local function recipe_dropdown_items(names)
	local items = {}
	for i, name in ipairs(names) do
		local src = name:match("^spoil/(.+)$")
		if src then
			-- spoilage pseudo-recipe: "[iron-bacteria] → [iron-ore]"
			local result = prototypes.item and prototypes.item[src]
				and prototypes.item[src].spoil_result
			items[i] = string.format("[item=%s] → %s", src,
				result and ("[item=" .. result.name .. "]") or "")
		else
			local proto = prototypes.recipe[name]
			items[i] = { "", "[recipe=" .. name .. "] ",
				proto and proto.localised_name or name }
		end
	end
	return items
end

-- The production tree: one row per step (consumer-first, targets on top —
-- the solver's step order), each with a recipe picker (all valid recipes
-- for the item, incl. recycling/casting the auto-solver refuses), a machine
-- picker, and an "external" checkbox that removes the step and ships the
-- item in like a raw input. External/unbuildable items follow as rows too.
-- Every control re-solves immediately; stale overrides display as Auto.
local function render_result(flow, st)
	flow.clear()
	local result = st.result
	if not result then return end

	if result.unconverged then
		local warn = flow.add{ type = "label", caption = { "aether-architect.unconverged" } }
		warn.style.font_color = { r = 1, g = 0.4, b = 0.4 }
	end

	local target_keys = {}
	for _, t in ipairs(st.targets) do
		if t.name then target_keys[(t.kind or "item") .. "/" .. t.name] = true end
	end
	local machine_choices = (st.choices or {}).machines or {}

	local tree = flow.add{ type = "flow", direction = "vertical" }

	local function external_box(row, k, state)
		row.add{ type = "checkbox", state = state,
			caption = { "aether-architect.tree-external" },
			tooltip = { "aether-architect.tree-external-tooltip" },
			tags = { aether_action = "tree-external", item = k } }
	end
	local function recipe_picker(row, k, current)
		local cands = result.candidates and result.candidates[k]
		if not (cands and #cands > (current and 1 or 0)) then return end
		row.add{ type = "drop-down",
			items = auto_dropdown(recipe_dropdown_items(cands)),
			selected_index = (index_of(cands, st.prefs.recipe_for[k]) or 0) + 1,
			tags = { aether_action = "tree-recipe", item = k, names = cands } }
	end

	for _, step in ipairs(result.steps) do
		local row = tree.add{ type = "flow", direction = "horizontal" }
		row.style.vertical_align = "center"
		local machine = string.format("%d × [entity=%s]", step.count, step.machine)
		local rate = fmt(step.crafts_per_sec)
		local caption
		if step.kind == "mine" then
			caption = { "aether-architect.tree-rate", machine, rich(step.item), rate }
		elseif step.kind == "spoil" then
			local products = "[item=" .. step.source_item .. "] → " .. rich(step.item)
			caption = { "aether-architect.tree-rate", machine, products, rate }
		else
			caption = { "aether-architect.tree-craft-rate", machine, "[recipe=" .. step.recipe .. "]", rate }
		end
		if step.seeder then
			-- an auto-added priming machine; no pickers — its item's row is
			-- the loop step, and a dropdown here would rewrite the MAIN pick
			row.add{ type = "label",
				caption = { "", caption, "  ", { "aether-architect.tree-seeder" } },
				tooltip = { "aether-architect.tree-seeder-tooltip" } }
		else
			row.add{ type = "label", caption = caption }
			if step.item then recipe_picker(row, step.item, step.recipe) end
			local recipe_proto = prototypes.recipe[step.recipe]
			local machines = step.machine_choices
			if not machines and recipe_proto then
				-- 2.1 recipes span several categories: offer every machine
				-- that can craft it, fastest first
				local seen, list = {}, {}
				for _, c in ipairs(protos.recipe_categories(recipe_proto)) do
					for _, n in ipairs(machine_choices[c] or {}) do
						if not seen[n] then seen[n] = true; list[#list + 1] = n end
					end
				end
				table.sort(list, function(a, b)
					local sa = protos.machine_speed(prototypes.entity[a])
					local sb = protos.machine_speed(prototypes.entity[b])
					if sa ~= sb then return sa > sb end
					return a < b
				end)
				machines = list
			end
			if machines and #machines > 1 then
				row.add{ type = "drop-down",
					items = auto_dropdown(dropdown_items(machines)),
					selected_index =
						(index_of(machines, st.prefs.machine_for[step.recipe]) or 0) + 1,
					tags = { aether_action = "tree-machine", recipe = step.recipe, names = machines } }
			end
			if step.item and not target_keys[step.item] then
				external_box(row, step.item, false)
			end
		end
	end

	local mkeys = {}
	for k in pairs(result.missing) do mkeys[#mkeys + 1] = k end
	table.sort(mkeys)
	for _, k in ipairs(mkeys) do
		local rate = result.missing[k]
		if k:find("^item/") then
			local row = tree.add{ type = "flow", direction = "horizontal" }
			row.style.vertical_align = "center"
			row.add{ type = "label", caption = { "", rich(k),
				" ", { "aether-architect.rate-second", fmt(rate) }, " ", { "aether-architect.auto-chest" } } }
			-- externally-forced items can be switched back on; items with a
			-- valid recipe the auto pick refuses (recycling byproducts) can
			-- be built by choosing one
			if st.prefs.external[k] then
				external_box(row, k, true)
			end
			recipe_picker(row, k, nil)
		elseif prototypes.entity["ee-infinity-pipe"] then
			tree.add{ type = "label", caption = { "", rich(k),
				" ", { "aether-architect.rate-second", fmt(rate) }, " ", { "aether-architect.auto-pipe" } } }
		else
			local miss = tree.add{ type = "label", caption = { "",
				{ "aether-architect.missing" }, " ", rich(k),
				" ", { "aether-architect.rate-second", fmt(rate) } } }
			miss.style.font_color = { r = 1, g = 0.4, b = 0.4 }
		end
	end
end

function gui.destroy(player)
	local frame = player.gui.screen[FRAME]
	if frame then frame.destroy() end
end

-- "Designing compact layout... k/N" for the search, or the Classic step count.
local function progress_caption(job)
	if job.kind == "classic" then
		return { "aether-architect.classic-progress", job.slices or 0 }
	end
	local e = job.engine
	return { "aether-architect.compact-progress", e.st.evals, e.max_evals or 1 }
end

function gui.open(player)
	gui.destroy(player)
	local st = state_of(player, true)

	-- hardware choices: default to the fastest of each; keep a previous
	-- choice only while it's still valid for this force
	local buildable = protos.buildable_items(player.force)
	st.choices = {
		belts = protos.belt_choices(buildable),
		inserters = protos.inserter_choices(buildable),
		machines = protos.machine_choices(player.surface, player.force),
	}
	if not index_of(st.choices.belts, st.prefs.belt) then
		st.prefs.belt = st.choices.belts[#st.choices.belts]
	end
	if not index_of(st.choices.inserters, st.prefs.inserter) then
		st.prefs.inserter = st.choices.inserters[#st.choices.inserters]
	end
	st.prefs.unit = st.prefs.unit or "min"
	if st.prefs.surplus == nil then st.prefs.surplus = "off" end
	if st.prefs.segments == nil then st.prefs.segments = 1 end
	if st.prefs.layout_mode == nil then st.prefs.layout_mode = "classic" end

	local frame = player.gui.screen.add{
		type = "frame", name = FRAME, direction = "vertical",
	}
	frame.auto_center = true

	local titlebar = frame.add{ type = "flow", direction = "horizontal" }
	titlebar.drag_target = frame
	titlebar.add{ type = "label", caption = { "aether-architect.gui-title" },
		style = "frame_title", ignored_by_interaction = true }
	local filler = titlebar.add{ type = "empty-widget", style = "draggable_space_header",
		ignored_by_interaction = true }
	filler.style.horizontally_stretchable = true
	filler.style.height = 24
	titlebar.add{ type = "sprite-button", sprite = "utility/close",
		style = "frame_action_button", tags = { aether_action = "close" } }

	local scroll = frame.add{ type = "scroll-pane", name = "planner-scroll",
		vertical_scroll_policy = "auto", horizontal_scroll_policy = "auto" }
	local body = scroll.add{ type = "frame", direction = "vertical",
		style = "inside_shallow_frame_with_padding" }

	local thead = body.add{ type = "flow", direction = "horizontal" }
	thead.add{ type = "label", caption = { "aether-architect.targets" }, style = "heading_2_label" }
	thead.add{ type = "drop-down", items = UNIT_LABELS,
		selected_index = unit_index(st.prefs.unit),
		tags = { aether_action = "pref-unit" } }
	local targets = body.add{ type = "table", name = "targets", column_count = 4 }
	render_targets(targets, st)
	body.add{ type = "button", caption = { "aether-architect.add-target" },
		tags = { aether_action = "target-add" } }

	body.add{ type = "line" }
	body.add{ type = "label", caption = { "aether-architect.hardware" }, style = "heading_2_label" }
	local hw = body.add{ type = "table", column_count = 4 }
	hw.add{ type = "label", caption = { "aether-architect.belt-label" } }
	hardware_dropdown(hw, st.choices.belts, st.prefs.belt, "pref-belt")
	hw.add{ type = "label", caption = { "aether-architect.inserter-label" } }
	hardware_dropdown(hw, st.choices.inserters, st.prefs.inserter, "pref-inserter")
	hw.add{ type = "label", caption = { "aether-architect.surplus-label" },
		tooltip = { "aether-architect.surplus-tooltip" } }
	local surplus_labels = {}
	for i, o in ipairs(SURPLUS) do surplus_labels[i] = o.label end
	hw.add{ type = "drop-down", items = surplus_labels,
		selected_index = surplus_index(st.prefs.surplus),
		tags = { aether_action = "pref-surplus" } }
	hw.add{ type = "label", caption = { "aether-architect.segments-label" },
		tooltip = { "aether-architect.segments-tooltip" } }
	local segment_labels = {}
	for i, n in ipairs(SEGMENTS) do
		segment_labels[i] = (n == 1) and { "aether-architect.segments-one" }
			or { "aether-architect.segments-n", n }
	end
	hw.add{ type = "drop-down", items = segment_labels,
		selected_index = segments_index(segments_of(st)),
		tags = { aether_action = "pref-segments" } }
	hw.add{ type = "label", caption = { "aether-architect.layout-label" },
		tooltip = { "aether-architect.layout-compact-tooltip" } }
	hw.add{ type = "checkbox", caption = { "aether-architect.layout-compact" },
		tooltip = { "aether-architect.layout-compact-tooltip" },
		state = st.prefs.layout_mode == "compact",
		tags = { aether_action = "pref-layout" } }

	local hint = body.add{ type = "label", caption = { "aether-architect.inputs-hint" } }
	hint.style.single_line = false
	hint.style.maximal_width = 320
	hint.style.font_color = { r = 0.7, g = 0.7, b = 0.7 }

	body.add{ type = "line" }
	local results = body.add{ type = "flow", name = "results", direction = "vertical" }
	render_result(results, st)

	local buttons = frame.add{ type = "flow", name = "buttons", direction = "horizontal" }
	buttons.style.vertical_align = "center"
	local spacer = buttons.add{ type = "empty-widget" }
	spacer.style.horizontally_stretchable = true
	buttons.add{ type = "button", caption = { "aether-architect.debug" },
		tooltip = { "aether-architect.debug-tooltip" }, tags = { aether_action = "debug" } }
	buttons.add{ type = "button", caption = { "aether-architect.solve" }, tags = { aether_action = "solve" } }
	local job = jobs.of_player(player.index)
	if job then
		-- a job is designing this player's blueprint: its progress
		-- and Cancel take the Create button's place until it ends
		buttons.add{ type = "label", name = "compact-progress",
			caption = progress_caption(job) }
		buttons.add{ type = "button", caption = { "aether-architect.compact-cancel" },
			tags = { aether_action = "compact-cancel" } }
	else
		buttons.add{ type = "button", caption = { "aether-architect.create-blueprint" },
			style = "confirm_button", tags = { aether_action = "blueprint" } }
	end

	player.opened = frame
	gui.resize(player)
end

function gui.resize(player)
	local frame = player.gui.screen[FRAME]
	local scroll = frame and frame["planner-scroll"]
	if not scroll then return end
	local resolution, scale = player.display_resolution, player.display_scale
	scroll.style.maximal_height = math.max(120, math.floor(resolution.height / scale) - 112)
	scroll.style.maximal_width = math.max(280, math.floor(resolution.width / scale) - 36)
end

function gui.toggle(player)
	if player.gui.screen[FRAME] then
		gui.destroy(player)
	else
		gui.open(player)
	end
end

local function refresh(player)
	if player.gui.screen[FRAME] then gui.open(player) end
end

------------------------------------------------------------------------ logic

local function do_solve(player, st)
	-- surface conditions come from where the player is standing — plan a
	-- platform factory while on the platform (scripts/pipeline.lua)
	local result, err, detail = pipeline.solve{
		plan_surface = player.surface,
		force = player.force,
		targets = st.targets,
		prefs = st.prefs,
	}
	st.result = result
	if detail and err == "target-surface-conditions" then
		local subject = detail.machine and "[entity=" .. detail.machine .. "]"
			or "[recipe=" .. detail.recipe .. "]"
		player.print({ "aether-architect.err-target-surface-conditions", subject,
			{ "surface-property-name." .. detail.property }, detail.value,
			detail.min or "−∞", detail.max or "+∞" })
	elseif detail and err == "target-unavailable" then
		player.print({ "aether-architect.err-target-unavailable", "[" .. detail.type .. "=" .. detail.name .. "]" })
	elseif err == "no-targets" then
		player.print({ "aether-architect.err-no-targets" })
	end
	return result, err
end

local function scratch_surface()
	local surface = game.surfaces[SCRATCH]
	if not surface then
		surface = game.create_surface(SCRATCH)
		surface.generate_with_lab_tiles = true
	end
	return surface
end

-- `built` (optional): the build the label is for. A Compact & tidy
-- layout says so ("[compact]"); a classic build, or the classic layout a
-- compact search fell back to, keeps the plain label.
-- Blueprint metadata is exported as plain strings.
local function russian(player)
	return player.locale:sub(1, 2) == "ru"
end

local BLUEPRINT_UNITS = { en = { "/s", "/min", "belts" }, ru = { "/с", "/мин", "конв." } }
local function blueprint_label(player, st, built)
	local ru = russian(player)
	local units = ru and BLUEPRINT_UNITS.ru or BLUEPRINT_UNITS.en
	local parts = {}
	for _, t in ipairs(st.targets) do
		if t.name then
			local u = target_unit(st, t)
			local unit = units[unit_index(u)]
			local sep = (u == "belt") and " " or ""
			parts[#parts + 1] = string.format("%s%s%s [%s=%s]",
				tostring(t.rate), sep, unit, t.kind or "item", t.name)
		end
	end
	-- the rates above are what the player ASKED for; a segmented blueprint
	-- only delivers its share, so say so on the label rather than shipping
	-- a stack that claims a rate it can't make alone
	local segments = segments_of(st)
	local suffix = segments > 1
		and string.format(ru and "  (сегмент 1/%d)" or "  (segment 1/%d)", segments) or ""
	local c = built and built.compact
	if c and c.winner == "compact" then suffix = suffix .. (ru and " [компактно]" or " [compact]") end
	return "Aether Architect: " .. table.concat(parts, "  ") .. suffix
end

-- each player's patch of the scratch lab (so parallel plans can't collide)
local function origin_of(player)
	return { x = (player.index % 64) * 512, y = 0 }
end

local function build_args(player, st, mode)
	return {
		plan_surface = player.surface,
		stamp_surface = scratch_surface(),
		force = player.force,
		result = st.result,
		targets = st.targets,
		prefs = st.prefs,
		origin = origin_of(player),
		keep = false,
		mode = mode,
	}
end

-- The delivery half of "Create blueprint": the unpiped warning, the label, the blueprint
-- into the cursor (or the inventory), the chat notes, the planner closed.
-- `st` holds the targets and prefs the blueprint was built for; `headline`
-- (optional) is printed right after the "blueprint ready" line. Returns
-- false when the blueprint could not be handed over.
local function log_build_error(reason)
	log("Aether Architect: " .. tostring(reason))
	return { "aether-architect.error-log" }
end

local function unpiped_details(entries)
	---@type LocalisedString[]
	local message = { "" }
	for i, detail in ipairs(entries) do
		local name = detail:match("^(.*) %(no source header%)$")
		local fluid, x, y = detail:match("^(.*) to (-?%d+),(-?%d+)$")
		if i > 1 then message[#message + 1] = ", " end
		if name then
			message[#message + 1] = { "aether-architect.pipe-no-source", "[fluid=" .. name .. "]" }
		elseif fluid then
			message[#message + 1] = { "aether-architect.pipe-destination", "[fluid=" .. fluid .. "]", x, y }
		else
			message[#message + 1] = detail
		end
		-- Factorio allows at most 20 parameters per LocalisedString.
		if i == 9 and #entries > i then
			log("Aether Architect: " .. table.concat(entries, ", "))
			table.insert(message, { "aether-architect.pipe-more", #entries - i })
			break
		end
	end
	return message
end

local function deliver(player, st, bp, built, headline)
	local plan, routes, pipes = built.plan, built.routes, built.pipes
	local width, height = built.w, built.h
	-- a fluid the solver expanded MUST reach its consumers — a silent
	-- routing failure ships a blueprint with disconnected plumbing
	if #pipes.unpiped > 0 then
		player.print({ "aether-architect.unpiped", unpiped_details(pipes.unpiped) })
	end
	pcall(function() bp.label = blueprint_label(player, st, built) end)
	pcall(function() bp.blueprint_description = supply.blueprint_description(plan, russian(player)) end)

	local delivered = false
	if player.clear_cursor() and player.cursor_stack then
		delivered = player.cursor_stack.set_stack(bp)
	end
	if not delivered then
		delivered = player.insert(bp) > 0
	end
	local entity_count = bp.is_blueprint_setup() and bp.get_blueprint_entity_count() or 0

	if not delivered then
		player.print({ "aether-architect.err-cursor" })
		return false
	end
	player.print({ "aether-architect.blueprint-ready", entity_count, width, height })
	if headline then player.print(headline) end
	-- a segmented blueprint is useless without its multiplier: the player
	-- has to place it N times to reach the rate they typed
	local segments = segments_of(st)
	if segments > 1 then
		player.print({ "aether-architect.segments-note", segments })
	end
	if routes.total > 0 then
		player.print({ "aether-architect.routed-report", routes.routed, routes.total })
		if #routes.unrouted > 0 then
			player.print({ "aether-architect.routed-unrouted", #routes.unrouted })
		end
		if routes.unmerged > 0 then
			player.print({ "aether-architect.routed-unmerged", routes.unmerged })
		end
	end
	if plan.loaders > 0 then
		player.print({ "aether-architect.loader-note", plan.loaders })
	end
	if plan.pipes > 0 then
		player.print({ "aether-architect.pipes-note", plan.pipes })
	end
	if plan.chest_fed > 0 then
		player.print({ "aether-architect.chest-note", plan.chest_fed })
	end
	if plan.skipped_fluids > 0 then
		player.print({ "aether-architect.fluids-note", plan.skipped_fluids })
	end
	if plan.skipped_ingredients > 0 then
		player.print({ "aether-architect.ingredients-note", plan.skipped_ingredients })
	end
	if (plan.rate_outlet_issues or 0) > 0 then
		player.print({ "aether-architect.rate-outlets-note", plan.rate_outlet_issues })
	end
	gui.destroy(player) -- clear the way for placing
	return true
end

local function start_build(player, st, debugging)
	local mode = st.prefs.layout_mode == "compact" and "compact" or "classic"
	local id, err = jobs.start{
		owner = "gui",
		player_index = player.index,
		debug = debugging,
		args = build_args(player, st, mode),
	}
	if not id then
		player.print({ mode == "classic" and "aether-architect.classic-error" or "aether-architect.compact-error",
			log_build_error(err) })
	end
	refresh(player)
	return id, err
end

local function build_mine(player, st, bp)
	local args = build_args(player, st, "classic")
	args.blueprint = bp
	return pipeline.build(args)
end

-- A drill field for a mined target (scripts/miner.lua): stamped on the
-- scratch lab like a factory, snapshotted into a blueprint the player
-- drops over the ore patch.
local function do_mine_blueprint(player, st, dbg)
	local inventory = game.create_inventory(1)
	local bp = inventory[1]
	bp.set_stack("blueprint")
	-- drill fields are classic in both layout modes (decision 13.5)
	local ok, built = pcall(build_mine, player, st, bp)
	if not ok then
		inventory.destroy()
		player.print({ "aether-architect.err-blueprint", log_build_error(built) })
		refresh(player)
		return
	end
	local width, height, field = built.w, built.h, built.field
	local step = built.step
	pcall(function() bp.label = blueprint_label(player, st) end)
	pcall(function() bp.blueprint_description = supply.blueprint_description({}, russian(player)) end)
	local entity_count = bp.is_blueprint_setup() and bp.get_blueprint_entity_count() or 0
	if dbg then
		dbg.size = { width = width, height = height }
		dbg.entity_count = entity_count
		dbg.field = { drills = field.drills, exits = #field.exits,
			rate = field.rate, failed = field.failed }
		dbg.blueprint = bp.is_blueprint_setup() and bp.export_stack() or nil
	end
	local delivered = dbg ~= nil
	if not dbg then
		if player.clear_cursor() and player.cursor_stack then
			delivered = player.cursor_stack.set_stack(bp)
		end
		if not delivered then delivered = player.insert(bp) > 0 end
	end
	inventory.destroy()
	if dbg then return end
	if not delivered then
		player.print({ "aether-architect.err-cursor" })
		return
	end
	player.print({ "aether-architect.blueprint-ready", entity_count, width, height })
	player.print({ "aether-architect.mine-report", field.drills, "[entity=" .. step.machine .. "]",
		fmt(field.rate), #field.exits })
	gui.destroy(player)
end

-- dbg captures failures before a Debug job can be queued, or a mining dump.
local function do_blueprint(player, st, dbg)
	-- a new blueprint replaces the player's running compact job
	if not dbg then jobs.cancel_player(player.index, "restart") end
	-- always re-solve: targets/prefs may have changed since the last preview
	local solved, err = do_solve(player, st)
	if not solved then
		if dbg then dbg.stopped = err end
		return
	end
	if not (st.result and #st.result.steps > 0) then
		player.print({ "aether-architect.err-nothing-to-place" })
		if dbg then dbg.stopped = "nothing to place" end
		return
	end

	-- Count every machine before choosing a build path: the 2000 ceiling
	-- applies to mining fields too, not only to factories.
	local total_machines, biggest = pipeline.plan_machines(st.result), st.result.steps[1]
	for _, s in ipairs(st.result.steps) do
		if s.count > biggest.count then biggest = s end
	end
	if total_machines > pipeline.MAX_PLAN_MACHINES then
		if dbg then dbg.stopped = "too big: " .. total_machines .. " machines" end
		local biggest_label = biggest.kind == "mine"
			and string.format("%d × [entity=%s]", biggest.count, biggest.machine)
			or string.format("%d × [entity=%s] [recipe=%s]",
				biggest.count, biggest.machine, biggest.recipe)
		player.print({ "aether-architect.err-too-big", total_machines, biggest_label })
		return
	end

	-- mined targets get a drill field; a field and a factory don't share
	-- one blueprint (the field goes on an ore patch, the factory anywhere)
	local mine
	for _, s in ipairs(st.result.steps) do
		if s.kind == "mine" then mine = s end
	end
	if mine then
		if #st.result.steps > 1 then
			player.print({ "aether-architect.err-mine-mixed" })
			if dbg then dbg.stopped = "mining mixed with other steps" end
			return
		end
		if st.prefs.layout_mode == "compact" and not dbg then
			player.print({ "aether-architect.compact-mining" })
		end
		return do_mine_blueprint(player, st, dbg)
	end

	if dbg and total_machines > DEBUG_MAX_MACHINES then
		dbg.stopped = "too big for the debug build"
		player.print({ "aether-architect.debug-too-big", DEBUG_MAX_MACHINES })
		return
	end

	local id, reason = start_build(player, st, dbg ~= nil)
	if dbg and not id then dbg.error = reason end
	return id
end

local DEBUG_FILE = "aether-architect-debug.txt"

-- Record the original inputs and the blueprint string after a Debug build.
local function write_debug(player, st, dbg, surface)
	local props = {}
	for name in pairs(prototypes.surface_property) do
		local okp, v = pcall(surface.get_property, name)
		if okp then props[name] = v end
	end
	local info = {
		mod_version = script.active_mods[script.mod_name],
		tick = game.tick,
		surface = {
			name = surface.name,
			planet = surface.planet and surface.planet.name or nil,
			platform = surface.platform and surface.platform.name or nil,
			global_power = surface.has_global_electric_network,
			properties = props,
		},
		targets = st.targets,
		prefs = st.prefs,
		run = dbg,
		result = st.result,
	}
	local blueprint = dbg.blueprint
	dbg.blueprint = nil
	local text = serpent.block(info, { comment = false, sortkeys = true })
		.. "\n\n-- blueprint string\n" .. (blueprint or "(none)") .. "\n"
	helpers.write_file(DEBUG_FILE, text, false, player.index)
	player.print({ "aether-architect.debug-written", DEBUG_FILE })
	refresh(player)
end

local function do_debug(player, st)
	if jobs.of_player(player.index) then
		player.print({ "aether-architect.compact-busy" })
		return
	end
	local dbg = {}
	local ok, result = pcall(do_blueprint, player, st, dbg)
	if not ok then dbg.error = tostring(result) end
	if not (ok and result) then write_debug(player, st, dbg, player.surface) end
end

----------------------------------------------------------------------- events

function gui.on_click(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action) then return end
	local player = game.get_player(event.player_index)
	local st = state_of(player, true)
	local action = el.tags.aether_action

	if action == "close" then
		gui.destroy(player)
	elseif action == "target-add" then
		st.targets[#st.targets + 1] = { kind = "item", name = nil, rate = "1" }
		st.result = nil
		refresh(player)
	elseif action == "target-remove" then
		table.remove(st.targets, el.tags.index)
		st.result = nil
		refresh(player)
	elseif action == "solve" then
		do_solve(player, st)
		refresh(player)
	elseif action == "blueprint" then
		do_blueprint(player, st)
	elseif action == "debug" then
		do_debug(player, st)
	elseif action == "compact-cancel" then
		jobs.cancel_player(player.index, "user")
	end
end

function gui.on_elem_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action == "target-elem") then return end
	local player = game.get_player(event.player_index)
	local st = state_of(player)
	if not st then return end

	local signal = el.elem_value
	local t = st.targets[el.tags.index]
	if not t then return end
	local kind = signal and (signal.type or "item") or "item"
	if (kind ~= "item" and kind ~= "fluid") or (signal and signal.quality and signal.quality ~= "normal") then
		el.elem_value = t.name and signal_of(t.kind, t.name) or nil
		player.print({ "aether-architect.err-target-signal" })
		return
	end
	t.kind = kind
	t.name = signal and signal.name or nil
	st.result = nil -- the previewed plan no longer matches the targets
	local unit = el.parent["target-unit-" .. el.tags.index]
	if not unit then
		refresh(player) -- a planner left open in an older save
		return
	end
	unit.caption = UNIT_LABELS[unit_index(target_unit(st, t))]
	el.parent.parent.results.clear()
end

function gui.on_selection_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action) then return end
	local player = game.get_player(event.player_index)
	local st = state_of(player)
	if not (st and st.choices) then return end
	if el.tags.aether_action == "pref-belt" then
		st.prefs.belt = st.choices.belts[el.selected_index]
		st.result = nil -- both belt units and machine throughput depend on the tier
		refresh(player)
	elseif el.tags.aether_action == "pref-inserter" then
		st.prefs.inserter = st.choices.inserters[el.selected_index]
		st.result = nil -- machine counts depend on inserter throughput
		refresh(player)
	elseif el.tags.aether_action == "pref-surplus" then
		st.prefs.surplus = (SURPLUS[el.selected_index] or SURPLUS[1]).key
		st.result = nil -- machine counts include the headroom
		refresh(player)
	elseif el.tags.aether_action == "pref-segments" then
		st.prefs.segments = SEGMENTS[el.selected_index] or 1
		st.result = nil -- each segment solves for its own share of the rate
		refresh(player)
	elseif el.tags.aether_action == "pref-unit" then
		st.prefs.unit = UNITS[el.selected_index] or "min"
		st.result = nil -- rates reinterpret under the new unit
		refresh(player)
	elseif el.tags.aether_action == "tree-recipe" then
		-- index 1 = Auto; the candidate list rode along in the tags so the
		-- selection resolves against exactly the list the dropdown showed
		local item, names = el.tags.item, el.tags.names
		if el.selected_index <= 1 then
			st.prefs.recipe_for[item] = nil
		else
			st.prefs.recipe_for[item] = names[el.selected_index - 1]
			st.prefs.external[item] = nil -- picking a recipe means: build it
		end
		st.result = nil
		do_solve(player, st) -- live re-solve: the tree stays up to date
		refresh(player)
	elseif el.tags.aether_action == "tree-machine" then
		local names = el.tags.names
		if el.selected_index <= 1 then
			st.prefs.machine_for[el.tags.recipe] = nil
		else
			st.prefs.machine_for[el.tags.recipe] = names[el.selected_index - 1]
		end
		st.result = nil
		do_solve(player, st)
		refresh(player)
	end
end

function gui.on_checked_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action) then return end
	local action = el.tags.aether_action
	if action == "pref-layout" then
		-- The preview stays the classic solve. The compact job re-solves
		-- with its packing flags and may add machines for throughput, so
		-- its final report can differ from the previewed count.
		local player = game.get_player(event.player_index)
		local st = state_of(player)
		if not st then return end
		st.prefs.layout_mode = el.state and "compact" or "classic"
		refresh(player)
		return
	end
	if action ~= "tree-external" then return end
	local player = game.get_player(event.player_index)
	local st = state_of(player)
	if not st then return end
	local item = el.tags.item
	if el.state then
		st.prefs.external[item] = true
		st.prefs.recipe_for[item] = nil -- external wins over a recipe pick
	else
		st.prefs.external[item] = nil
	end
	st.result = nil
	do_solve(player, st)
	refresh(player)
end

function gui.on_text_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action == "target-rate") then return end
	local player = game.get_player(event.player_index)
	local st = state_of(player)
	if not st then return end
	local t = st.targets[el.tags.index]
	if t then
		t.rate = el.text
		st.result = nil -- the previewed plan no longer matches the targets
		el.parent.parent.results.clear()
	end
end

function gui.on_closed(event)
	local el = event.element
	if el and el.valid and el.name == FRAME then
		el.destroy()
	end
end

------------------------------------------------------------- compact jobs

-- The planner's side of a Compact & tidy job (scripts/jobs.lua calls these
-- after its slices). A player who left has no job any more (control.lua
-- cancels it), so nothing here runs for one.

local function job_player(job)
	local p = job.player_index and game.get_player(job.player_index)
	if p and p.valid and p.connected then return p end
	return nil
end

-- what the job's blueprint is built for: its own copies, the planner may
-- have been edited meanwhile
local function job_state(job)
	return { targets = job.args.targets, prefs = job.args.prefs, result = job.args.result }
end

jobs.owners.gui = {
	progress = function(job)
		local player = job_player(job)
		local frame = player and player.gui.screen[FRAME]
		local row = frame and frame["buttons"]
		local label = row and row["compact-progress"]
		if label then label.caption = progress_caption(job) end
	end,
	finished = function(job, built, bp, args)
		local player = job_player(job)
		if not player then return end
		local st = job_state(job)
		if job.debug then
			local plan, pipes = built.plan, built.pipes
			if #pipes.unpiped > 0 then
				player.print({ "aether-architect.unpiped", unpiped_details(pipes.unpiped) })
			end
			pcall(function() bp.label = blueprint_label(player, st, built) end)
			pcall(function() bp.blueprint_description = supply.blueprint_description(plan, russian(player)) end)
			local setup = bp.is_blueprint_setup()
			write_debug(player, st, {
				size = { width = built.w, height = built.h },
				entity_count = setup and bp.get_blueprint_entity_count() or 0,
				routes = built.routes, unpiped = pipes.unpiped, compact = built.compact,
				plan_notes = { loaders = plan.loaders, pipes = plan.pipes,
					chest_fed = plan.chest_fed, skipped_fluids = plan.skipped_fluids,
					skipped_ingredients = plan.skipped_ingredients },
				blueprint = setup and bp.export_stack() or nil,
			}, args.plan_surface)
			return
		end
		local c = built.compact or {}
		local headline
		if built.classic_job then
			headline = { "aether-architect.classic-done", built.classic_job.slices }
		elseif c.winner == "compact" then
			local pct = (c.A and c.A_classic and c.A_classic > 0)
				and string.format("%.0f", 100 * c.A / c.A_classic) or "?"
			headline = { "aether-architect.compact-done", c.real_w or "?", c.real_h or "?",
				pct, string.format("%.0f", c.T or 0) }
		else
			headline = { "aether-architect.compact-fallback" }
		end
		if not deliver(player, st, bp, built, headline) then
			refresh(player)
			return
		end
		if built.classic_job and #(built.routes and built.routes.unrouted or {}) > 0 then
			player.print({ "aether-architect.classic-routing-incomplete",
				#built.routes.unrouted })
		end
	end,
	-- the job could not finish: its surface or force went away, or an
	-- error the engine does not contain (it contains every evaluation's).
	-- The classic layout is built instead, as classic mode would have.
	failed = function(job, err, args)
		local player = job_player(job)
		if not player then return end
		if job.debug then
			write_debug(player, job_state(job), { error = err }, args and args.plan_surface or player.surface)
			return
		end
		if job.kind == "classic" then
			player.print({ "aether-architect.classic-error", log_build_error(err) })
			refresh(player)
			return
		end
		if not args then
			player.print({ "aether-architect.compact-error", log_build_error(err) })
			refresh(player)
			return
		end
		-- whatever the failed slice left on the player's patch goes
		local w, h = jobs.extent(job)
		if w > 0 and h > 0 then
			pipeline.clear_area(args.stamp_surface, { left_top = args.origin,
				right_bottom = { x = args.origin.x + w, y = args.origin.y + h } })
		end
		local machines = pipeline.plan_machines(args.result)
		if machines == 0 then machines = job.machines or 0 end
		if machines > pipeline.MAX_PLAN_MACHINES then
			-- defensive: the launch points and the per-slice check refuse
			-- this before a build starts
			player.print({ "aether-architect.plan-too-big", machines,
				pipeline.MAX_PLAN_MACHINES })
			refresh(player)
			return
		end
		args.mode, args.keep = "classic", false
		local id, reason = jobs.start{ owner = "gui", player_index = job.player_index, args = args }
		if id then
			player.print({ "aether-architect.compact-failed", log_build_error(err) })
		else
			player.print({ "aether-architect.compact-error", log_build_error(reason) })
		end
		refresh(player)
	end,
	cancelled = function(job, why)
		local player = job_player(job)
		if not player then return end
		-- a new blueprint replacing the job says nothing
		if why ~= "restart" then
			player.print({ job.kind == "classic" and "aether-architect.classic-cancelled"
				or "aether-architect.compact-cancelled" })
		end
		refresh(player)
	end,
}

return gui
