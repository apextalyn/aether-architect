-- Per-player planner and blueprint delivery. The pipeline and jobs handle generation.

local pipeline = require("scripts.pipeline")
local book_presentation = require("scripts.book_presentation")
local protos = require("scripts.protos")
local supply = require("scripts.supply")
local solver = require("scripts.solver")
local jobs = require("scripts.jobs")

local gui = {}

local FRAME = "aether-architect-frame"
local SCRATCH = "aether-architect-scratch"

-- Fluid targets use per-second rates in belt mode.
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

local LAYOUTS = { { "aether-architect.layout-classic" }, { "aether-architect.layout-compact" } }
local DEBUG_MAX_MACHINES = 200
local SETTINGS_TWO_COLUMN_WIDTH = 736
local PLANNER_MIN_WIDTH = 740
local ROUTING_OPTIONS = {
	{ label = { "aether-architect.material-routing-standard" } },
	{ label = { "aether-architect.material-routing-coproducts" }, value = true },
	{ label = { "aether-architect.material-routing-auto" }, value = "auto" },
}
local function material_routing_of(st)
	local value = st.material_routing
	if value == true or value == "auto" then return value end
	return nil
end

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

local function russian(player)
	return player.locale:sub(1, 2) == "ru"
end

local function signal_of(kind, name)
	return { type = kind, name = name }
end

local function target_unit(unit, target)
	if unit == "belt" and target.kind == "fluid" then return "s" end
	return unit
end

local function target_unit_caption(st, target)
	return target_unit(st.prefs.unit, target) ~= st.prefs.unit and UNIT_LABELS[1] or ""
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
			name = "target-unit-" .. i, caption = target_unit_caption(st, t) }
		table_el.add{
			type = "sprite-button", sprite = "utility/trash",
			style = "tool_button", tooltip = { "aether-architect.remove-target" },
			tags = { aether_action = "target-remove", index = i },
		}
	end
end

-- items for a hardware drop-down: entity icon + localized name
local function dropdown_items(names)
	local items = {}
	for i, name in ipairs(names) do
		local proto = prototypes.entity[name]
		local label = proto and { "?", proto.localised_name, name } or name
		items[i] = { "", "[entity=" .. name .. "] ", label }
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
			tooltip = { "aether-architect.no-hardware-options" }, tags = { aether_action = action } }
	end
	return parent.add{ type = "drop-down", items = dropdown_items(choices),
		selected_index = index_of(choices, current) or 1,
		tags = { aether_action = action } }
end

-- Keep the two settings groups aligned without capping localized drop-down text.
local function settings_group(parent, name, caption)
	local group = parent.add{ type = "flow", name = name, direction = "vertical" }
	group.style.vertical_spacing = 4
	group.add{ type = "label", caption = { caption }, style = "heading_2_label" }
	local fields = group.add{ type = "table", name = "fields", column_count = 2 }
	fields.style.horizontal_spacing = 8
	fields.style.vertical_spacing = 4
	return fields
end

local function render_settings_fields(slot, st, direction)
	slot.clear()
	local groups = slot.add{ type = "flow", direction = direction }
	if direction == "horizontal" then
		groups.style.horizontal_spacing = 16
	else
		groups.style.vertical_spacing = 12
	end
	local hardware = settings_group(groups, "equipment", "aether-architect.settings-equipment")
	hardware.add{ type = "label", caption = { "aether-architect.belt-label" }, style = "semibold_label" }
	hardware_dropdown(hardware, st.choices.belts, st.prefs.belt, "pref-belt")
	hardware.add{ type = "label", caption = { "aether-architect.inserter-label" }, style = "semibold_label" }
	hardware_dropdown(hardware, st.choices.inserters, st.prefs.inserter, "pref-inserter")

	local plan = settings_group(groups, "plan-options", "aether-architect.settings-plan")
	plan.add{ type = "label", caption = { "aether-architect.material-routing" }, style = "semibold_label" }
	local routing_labels, selected = {}, 1
	local selected_routing = material_routing_of(st)
	for i, option in ipairs(ROUTING_OPTIONS) do
		routing_labels[i] = option.label
		if option.value == selected_routing then selected = i end
	end
	plan.add{ type = "drop-down", items = routing_labels, selected_index = selected,
		tooltip = { "aether-architect.material-routing-tooltip" }, tags = { aether_action = "material-routing" } }

	plan.add{ type = "label", caption = { "aether-architect.segments-label" }, style = "semibold_label",
		tooltip = { "aether-architect.segments-tooltip" } }
	local segment_labels = {}
	for i, n in ipairs(SEGMENTS) do
		segment_labels[i] = (n == 1) and { "aether-architect.segments-one" }
			or { "aether-architect.segments-n", n }
	end
	plan.add{ type = "drop-down", items = segment_labels,
		selected_index = segments_index(segments_of(st)),
		tags = { aether_action = "pref-segments" } }

	plan.add{ type = "label", caption = { "aether-architect.surplus-label" }, style = "semibold_label",
		tooltip = { "aether-architect.surplus-tooltip" } }
	local surplus_labels = {}
	for i, o in ipairs(SURPLUS) do surplus_labels[i] = o.label end
	plan.add{ type = "drop-down", items = surplus_labels,
		selected_index = surplus_index(st.prefs.surplus),
		tags = { aether_action = "pref-surplus" } }

	for _, fields in ipairs{ hardware, plan } do
		for _, field in ipairs(fields.children) do
			if field.type == "drop-down" then
				field.style.minimal_width = 216
				field.style.horizontally_stretchable = true
			end
		end
	end
end

local function update_settings_button(button, open)
	button.caption = { "", { "aether-architect.settings" }, open and "  ▾" or "  ▸" }
	button.tooltip = { open and "aether-architect.settings-collapse" or "aether-architect.settings-expand" }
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
				proto and { "?", proto.localised_name, name } or name }
		end
	end
	return items
end

local function wrapped(flow, caption, style)
	local label = flow.add{ type = "label", caption = caption, style = style or "label" }
	label.style.single_line = false
	label.style.maximal_width = 480
	return label
end

local function bundle_preview(flow, st, ru)
	if pipeline.classify(st.result) ~= "bundle" then return end
	local plan, reason = pipeline.partition{ result = st.result, targets = st.targets, prefs = st.prefs }
	flow.add{ type = "label", caption = { "aether-architect.bundle-title" }, style = "heading_2_label" }
	if not plan then
		local warning = wrapped(flow, { "aether-architect.bundle-unavailable" }, "red_label")
		if reason then warning.tooltip = { "aether-architect.bundle-error-detail", tostring(reason) } end
		return
	end
	-- A mine-only book never implies that there is a factory to connect.
	local has_factory = false
	for _, member in ipairs(plan.members) do
		if member.kind == "factory" then has_factory = true; break end
	end
	wrapped(flow, { has_factory and "aether-architect.bundle-placement" or "aether-architect.bundle-place-mines" })
	if plan.segments > 1 then wrapped(flow, { "aether-architect.bundle-copies", plan.segments }) end
	wrapped(flow, { "aether-architect.bundle-goal-rates" })
	for _, member in ipairs(plan.members) do
		---@type LocalisedString[]
		local goals = { "" }
		local rows = book_presentation.goal_rows(member.targets, member.result.requested)
		for index, row in ipairs(rows) do
			if index > 5 then
				goals[#goals + 1] = " +" .. (#rows - 5)
				break
			end
			if index > 1 then goals[#goals + 1] = " · " end
			local rate = row.rate and supply.blueprint_number(row.rate, ru)
			goals[#goals + 1] = rate and { "aether-architect.bundle-goal", row.icon, rate } or row.icon
		end
		local key = member.kind == "mine" and "aether-architect.bundle-mine" or "aether-architect.bundle-factory"
		wrapped(flow, { key, member.order, goals })
	end
	if #plan.transfers == 0 then
		if has_factory then wrapped(flow, { "aether-architect.bundle-no-transfer" }) end
	else
		local titles = {}
		for _, member in ipairs(plan.members) do titles[member.id] = member.order end
		for _, edge in ipairs(plan.transfers) do
			wrapped(flow, { "aether-architect.bundle-transfer", titles[edge.from], titles[edge.to],
				rich(edge.key), supply.blueprint_number(edge.rate, ru), supply.blueprint_number(edge.total_rate, ru) })
		end
	end
end

local FLOW_FIELDS = {
	{ "produced", "flow-produced" }, { "required", "flow-required" },
	{ "target_requested", "flow-target" }, { "target_shortfall", "flow-shortfall" },
	{ "internal", "flow-internal" }, { "external", "flow-external" },
	{ "provided", "flow-provided" }, { "surplus", "flow-surplus" },
}
local FLOW_REASONS = {
	explicit = "flow-reason-explicit", provided = "flow-reason-provided", unproduced = "flow-reason-unproduced",
}

local function legacy_material_flows(result)
	local materials = {}
	local function row(key)
		if not materials[key] then materials[key] = {} end
		return materials[key]
	end
	for key, rate in pairs(result.requested or {}) do row(key).target_requested = rate end
	for key, rate in pairs(result.missing or {}) do row(key).external = rate end
	for key, rate in pairs(result.raw or {}) do row(key).provided = rate end
	for key, rate in pairs(result.surplus or {}) do row(key).surplus = rate end
	return materials
end

local function recipe_other_products(result)
	local products = {}
	local seen = {}
	for _, step in ipairs(result.steps) do
		local name = step.recipe
		if name and not seen[name] then
			seen[name] = true
			local proto = prototypes.recipe[name]
			if proto and #proto.products > 1 then
				local main = proto.main_product
				for _, product in ipairs(proto.products) do
					if (product.type == "item" or product.type == "fluid")
						and (not main or product.name ~= main.name or product.type ~= main.type) then
						local key = product.type .. "/" .. product.name
						if not products[key] then products[key] = {} end
						products[key][#products[key] + 1] = { main and "aether-architect.flow-coproduct"
							or "aether-architect.flow-extra-product", "[recipe=" .. name .. "]" }
					end
				end
			end
		end
	end
	return products
end

local function render_material_flows(flow, result, ru)
	-- Older plans know which recipes require a material, not reserved links.
	local materials = result.flow_v == 1 and result.material_flows or legacy_material_flows(result)
	local ports = result.material_routing == "enabled" and result.material_external or {}
	local steps = {}
	for _, step in ipairs(result.steps) do
		if step.flow_id then steps[step.flow_id] = step end
	end
	local function source_name(step_id)
		local step = steps[step_id]
		if not step then return nil end
		if step.kind == "mine" then return rich(step.item) end
		if step.recipe and prototypes.recipe[step.recipe] then return "[recipe=" .. step.recipe .. "]" end
		return step.item and rich(step.item)
	end
	local other_products = recipe_other_products(result)
	local names = {}
	for key in pairs(materials) do names[#names + 1] = key end
	for key in pairs(other_products) do
		if not materials[key] then names[#names + 1] = key end
	end
	for key in pairs(ports) do
		if not materials[key] and not other_products[key] then names[#names + 1] = key end
	end
	table.sort(names)
	wrapped(flow, { "aether-architect.flow-plan-only" })
	for _, key in ipairs(names) do
		local material = materials[key] or {}
		---@type LocalisedString[]
		local caption = { "", rich(key) }
		local added = 0
		for _, entry in ipairs(FLOW_FIELDS) do
			local rate = material[entry[1]]
			if rate and rate > 0 then
				caption[#caption + 1] = added == 0 and "  " or " · "
				local rate_caption = { "aether-architect." .. entry[2], supply.blueprint_number(rate, ru) }
				caption[#caption + 1] = rate_caption
				added = added + 1
			end
		end
		if added > 0 or other_products[key] or ports[key] then
			local label = wrapped(flow, caption)
			local seen = {}
			---@type LocalisedString[]
			local tooltip = { "" }
			-- Bound tooltip lines; the material itself and its aggregate rates remain visible.
			local function tip(line)
				if #tooltip >= 17 then return end
				if #tooltip > 1 then tooltip[#tooltip + 1] = "\n" end
				tooltip[#tooltip + 1] = line
			end
			if ports[key] then tip({ "aether-architect.flow-physical-input", supply.blueprint_number(ports[key], ru) }) end
			local displayed = 0
			for i, transfer in ipairs(material.transfers or {}) do
				if i > 4 then break end
				local producer = material.producers and material.producers[transfer.producer]
				local consumer = material.consumers and material.consumers[transfer.consumer]
				local from = producer and source_name(producer.step)
				local to = consumer and source_name(consumer.step)
				if from and to then
					tip({ "aether-architect.flow-allocation", from, to, supply.blueprint_number(transfer.rate, ru) })
					displayed = displayed + 1
				end
			end
			if displayed > 0 and displayed < #(material.transfers or {}) then
				tip({ "aether-architect.flow-allocation-more", #material.transfers - displayed })
			end
			for _, line in ipairs(other_products[key] or {}) do tip(line) end
			for _, consumer in ipairs(material.consumers or {}) do
				local reason = consumer.external_reason
				if reason and FLOW_REASONS[reason] and not seen[reason] then
					seen[reason] = true
					tip({ "aether-architect." .. FLOW_REASONS[reason] })
				end
			end
			local recipes = {}
			local edges = (result.edges or {})[key] or {}
			for recipe in pairs(edges) do
				if prototypes.recipe[recipe] then recipes[#recipes + 1] = recipe end
			end
			table.sort(recipes)
			for _, recipe in ipairs(recipes) do
				tip({ "aether-architect.flow-consumer", "[recipe=" .. recipe .. "]", supply.blueprint_number(edges[recipe], ru) })
			end
			if #tooltip > 1 then label.tooltip = tooltip end
		end
	end
end

local RECIPE_REASONS = {
	manual = "recipe-reason-manual", automatic = "recipe-reason-automatic",
}
local function recipe_tooltip(proto, choice)
	local key = choice and RECIPE_REASONS[choice.reason]
	if not (proto and key and choice.material) then return proto and proto.localised_name end
	return { "", proto.localised_name, "\n", { "aether-architect." .. key, rich(choice.material) } }
end

local function recipe_label(name)
	local proto = prototypes.recipe[name]
	local label = proto and { "?", proto.localised_name, name } or name
	return { "", "[recipe=" .. name .. "] ", label }
end

local function material_choice_caption(detail)
	if detail and detail.reason == "alternate-recipe" and detail.material and detail.rejected and detail.selected then
		return { "aether-architect.material-alternate", rich(detail.material),
			recipe_label(detail.selected), recipe_label(detail.rejected) }
	end
	return nil
end

local function machine_warning(result)
	local icons, seen = {}, {}
	for _, step in ipairs(result.steps) do
		if step.machine_unavailable and not seen[step.machine] then
			icons[#icons + 1] = "[entity=" .. step.machine .. "]"
			seen[step.machine] = true
		end
	end
	if icons[1] then return { "aether-architect.unavailable-machines", table.concat(icons, " ") } end
end

-- Overrides stay next to the step they affect. External inputs have their own section.
local function render_result(flow, st, player)
	flow.clear()
	local ru = russian(player)
	local result = st.result
	if not result then
		local hint_key = st.preview_stale and "aether-architect.preview-stale"
			or (#st.targets == 0 and "aether-architect.empty-hint" or "aether-architect.preview-hint")
		local hint = flow.add{ type = "label", caption = st.solve_error or { hint_key },
			style = st.solve_error and "red_label" or "label" }
		hint.style.single_line = false
		hint.style.maximal_width = 420
		local issue = st.solve_error and st.routing_issue
		if issue then
			hint.tooltip = { "aether-architect.material-error-detail", issue.code }
			if issue.item and st.prefs.recipe_for[issue.item] == issue.recipe then
				flow.add{ type = "button", caption = { "aether-architect.material-reset-recipe",
					recipe_label(issue.recipe) },
					tags = { aether_action = "reset-routing-recipe", item = issue.item, recipe = issue.recipe } }
			end
		end
		return
	end

	if material_routing_of(st) then
		local key = result.material_routing == "enabled"
			and "aether-architect.material-route-planned" or "aether-architect.material-route-standard"
		wrapped(flow, { key })
		local alternative = material_choice_caption(result.material_reason)
		if alternative then wrapped(flow, alternative) end
	end

	if result.unconverged then
		local warn = flow.add{ type = "label", caption = { "aether-architect.unconverged" }, style = "red_label" }
		warn.style.single_line = false
		warn.style.maximal_width = 420
	end

	local warning = machine_warning(result)
	if warning then wrapped(flow, warning, "orange_label") end
	local machines = pipeline.plan_machines(result)
	if machines > pipeline.MAX_PLAN_MACHINES then
		wrapped(flow, { "aether-architect.bundle-limit", machines, pipeline.MAX_PLAN_MACHINES }, "red_label")
	else
		bundle_preview(flow, st, ru)
	end
	if #result.steps > 0 or next(result.missing or {}) then
		local expanded = st.material_flows_open == true
		flow.add{ type = "button", caption = { "aether-architect.flow-details" },
			toggled = expanded, tags = { aether_action = "material-flows" } }
		local details = flow.add{ type = "flow", name = "material-flows", direction = "vertical", visible = expanded }
		if expanded then render_material_flows(details, result, ru) end
	end

	local target_keys = {}
	for _, t in ipairs(st.targets) do
		if t.name then target_keys[(t.kind or "item") .. "/" .. t.name] = true end
	end
	local machine_choices = (st.choices or {}).machines or {}
	local global = player.surface.global_effect

	local function tree_table(title, columns)
		flow.add{ type = "label", caption = { title }, style = "heading_2_label" }
		local tree = flow.add{ type = "table", column_count = #columns }
		tree.style.horizontal_spacing = 8
		for i, key in ipairs(columns) do
			local header = tree.add{ type = "label", caption = { "aether-architect." .. key }, style = "semibold_label" }
			if i == 1 then header.style.minimal_width = 164 end
		end
		local function finish()
			-- Keep the grid aligned without advertising controls absent from every row.
			local cells = tree.children
			for i = 2, #columns do
				local j = i + #columns
				while cells[j] and cells[j].type == "empty-widget" do j = j + #columns end
				if not cells[j] then cells[i].caption = "" end
			end
		end
		return tree, finish
	end

	local function external_box(tree, k, state)
		tree.add{ type = "checkbox", state = state,
			tooltip = { "aether-architect.tree-external-tooltip" },
			tags = { aether_action = "tree-external", item = k } }
	end

	local function picker(tree, names, items, current, tags)
		if not names then
			tree.add{ type = "empty-widget" }
			return
		end
		tags.names = names
		local dropdown = tree.add{ type = "drop-down", items = auto_dropdown(items(names)),
			selected_index = (index_of(names, current) or 0) + 1, tags = tags }
		dropdown.style.width = 214
		dropdown.tooltip = dropdown.items[dropdown.selected_index]
	end

	local function recipe_picker(tree, k, current)
		local cands = result.candidates and result.candidates[k]
		local saved = st.prefs.recipe_for[k]
		if cands and #cands == 1 and cands[1] == current and not saved then cands = nil end
		picker(tree, cands, recipe_dropdown_items, saved,
			{ aether_action = "tree-recipe", item = k })
	end

	local starters = {}
	if #result.steps > 0 then
		local tree, finish = tree_table("aether-architect.production", { "tree-step", "tree-recipe", "tree-machine", "tree-external" })
		for _, step in ipairs(result.steps) do
			if step.prime_input then starters["item/" .. step.prime_input] = true end
			local machine = string.format("%d × [entity=%s]", step.count, step.machine)
			local rate = supply.blueprint_number(step.crafts_per_sec, ru)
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
				tree.add{ type = "label", caption = { "", caption, " ", { "aether-architect.tree-seeder" } },
					tooltip = { "aether-architect.tree-seeder-tooltip" } }
				for _ = 1, 3 do tree.add{ type = "empty-widget" } end
			else
				local recipe_proto = prototypes.recipe[step.recipe]
				tree.add{ type = "label", caption = caption,
					tooltip = recipe_tooltip(recipe_proto, step.recipe_choice) }
				if step.item then recipe_picker(tree, step.item, step.recipe)
				else tree.add{ type = "empty-widget" } end
				local machines = step.machine_choices
				if not machines and recipe_proto then
					-- A recipe may span several categories.
					local seen, list = {}, {}
					for _, c in ipairs(protos.recipe_categories(recipe_proto)) do
						for _, n in ipairs(machine_choices[c] or {}) do
							if not seen[n] then
								seen[n] = true
								if solver.machine_accepts_recipe(prototypes.entity[n], recipe_proto) then
									list[#list + 1] = n
								end
							end
						end
					end
					table.sort(list, function(a, b)
						local sa = protos.machine_speed(prototypes.entity[a], global)
						local sb = protos.machine_speed(prototypes.entity[b], global)
						if sa ~= sb then return sa > sb end
						return a < b
					end)
					machines = list
				end
				picker(tree, machines and #machines > 1 and machines or nil, dropdown_items,
					st.prefs.machine_for[step.recipe], { aether_action = "tree-machine", recipe = step.recipe })
				if step.item and not target_keys[step.item] then external_box(tree, step.item, false)
				else tree.add{ type = "empty-widget" } end
			end
		end
		finish()
	end

	local external_rates = result.material_routing == "enabled" and result.material_external or result.missing
	local mkeys = {}
	for k in pairs(external_rates) do mkeys[#mkeys + 1] = k end
	for k in pairs(starters) do
		if not external_rates[k] then mkeys[#mkeys + 1] = k end
	end
	table.sort(mkeys)
	if #mkeys == 0 then return end
	local inputs, finish = tree_table("aether-architect.external-inputs",
		{ "tree-input", "tree-recipe", "tree-external" })
	for _, k in ipairs(mkeys) do
		local item = k:find("^item/")
		---@type LocalisedString[]
		local caption = { "", rich(k), " " }
		if external_rates[k] then
			local rate_caption = { "aether-architect.rate-second", supply.blueprint_number(external_rates[k], ru) }
			caption[#caption + 1] = rate_caption
			caption[#caption + 1] = " "
			caption[#caption + 1] = { item and "aether-architect.auto-chest" or "aether-architect.auto-pipe" }
		end
		if starters[k] then
			if external_rates[k] then caption[#caption + 1] = " · " end
			caption[#caption + 1] = { "aether-architect.tree-starter" }
		end
		inputs.add{ type = "label", caption = caption,
			tooltip = starters[k] and { "aether-architect.tree-starter-tooltip" } or nil }
		if external_rates[k] then recipe_picker(inputs, k, nil)
		else inputs.add{ type = "empty-widget" } end
		if st.prefs.external[k] then external_box(inputs, k, true)
		else inputs.add{ type = "empty-widget" } end
	end
	finish()
end

function gui.destroy(player)
	local frame = player.gui.screen[FRAME]
	if frame then frame.destroy() end
end

local CLASSIC_PHASES = {
	gen = 1, stamp = 1, route = 2, emit = 2, pipe = 2,
	prune = 3, rate = 3, heat = 3, verify_belts = 3, verify_feeds = 3, verify_fluids = 3,
	verify_material = 3, finish = 4, cleanup = 4,
}
local CLASSIC_PHASE_NAMES = {
	"aether-architect.classic-phase-1", "aether-architect.classic-phase-2",
	"aether-architect.classic-phase-3", "aether-architect.classic-phase-4",
}

local function progress_caption(job)
	if job.waiting_stamp then return { "aether-architect.waiting-surface" } end
	if job.debug then return { "aether-architect.debug-progress" } end
	if job.kind == "bundle" then
		local total = #job.bundle.members
		if job.member_index > total then return { "aether-architect.bundle-assembling" } end
		return { "aether-architect.bundle-progress", job.member_index, total }
	end
	if job.kind == "classic" then
		local stage = job.bs and job.bs.stage or "gen"
		local phase = CLASSIC_PHASES[stage] or 4
		return { "aether-architect.classic-progress", { CLASSIC_PHASE_NAMES[phase] }, phase, #CLASSIC_PHASE_NAMES }
	end
	local e = job.engine
	return { "aether-architect.compact-progress", e.st.evals, e.max_evals or 1 }
end

local function update_create(frame, st)
	local row = frame and frame["buttons"]
	local button = row and row["planner-create"]
	if not button then return end
	local bundle = st.result and pipeline.classify(st.result) == "bundle"
	button.caption = { bundle and "aether-architect.create-book" or "aether-architect.create-blueprint" }
	button.tags = { aether_action = bundle and "blueprint-book" or "blueprint" }
end

function gui.open(player)
	gui.destroy(player)
	local st = state_of(player, true)
	-- A saved preview belongs to the surface and force used for its solve.
	if (st.result or st.solve_error) and (st.preview_surface ~= player.surface.index
			or st.preview_force ~= player.force.name) then
		st.result, st.solve_error, st.routing_issue, st.preview_stale = nil, nil, nil, true
	end
	if st.cancel_notice and player.connected then
		player.print({ "aether-architect.build-cancelled-configuration" })
		st.cancel_notice = nil
	end

	-- hardware choices: default to the fastest of each; keep a previous
	-- choice only while it's still valid for this force
	local buildable = protos.buildable_items(player.force)
	st.choices = {
		belts = protos.belt_choices(buildable),
		inserters = protos.inserter_choices(buildable),
		machines = protos.machine_choices(player.surface, player.force, buildable),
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

	local titlebar = frame.add{ type = "flow", direction = "horizontal", style = "frame_header_flow" }
	titlebar.drag_target = frame
	titlebar.add{ type = "label", caption = { "aether-architect.gui-title" },
		style = "frame_title", ignored_by_interaction = true }
	local filler = titlebar.add{ type = "empty-widget", style = "draggable_space_header",
		ignored_by_interaction = true }
	filler.style.horizontally_stretchable = true
	filler.style.height = 24
	titlebar.add{ type = "sprite-button", sprite = "utility/close",
		style = "frame_action_button", tooltip = { "aether-architect.close-planner" },
		tags = { aether_action = "close" } }

	local scroll = frame.add{ type = "scroll-pane", name = "planner-scroll",
		vertical_scroll_policy = "auto", horizontal_scroll_policy = "auto" }
	local body = scroll.add{ type = "frame", direction = "vertical",
		style = "inside_shallow_frame_with_padding_and_vertical_spacing" }
	body.style.minimal_width = 510

	local thead = body.add{ type = "flow", direction = "horizontal" }
	thead.style.vertical_align = "center"
	thead.add{ type = "label", caption = { "aether-architect.targets" }, style = "heading_2_label" }
	thead.add{ type = "empty-widget" }.style.horizontally_stretchable = true
	thead.add{ type = "drop-down", items = UNIT_LABELS, tooltip = { "aether-architect.unit-tooltip" },
		selected_index = unit_index(st.prefs.unit),
		tags = { aether_action = "pref-unit" } }
	thead.add{ type = "button", caption = { "aether-architect.add-target" },
		tags = { aether_action = "target-add" } }
	local targets = body.add{ type = "table", name = "targets", column_count = 4 }
	render_targets(targets, st)

	body.add{ type = "line" }
	local options = body.add{ type = "flow", direction = "horizontal" }
	options.style.vertical_align = "center"
	options.add{ type = "label", caption = { "aether-architect.layout-label" }, style = "semibold_label" }
	options.add{ type = "drop-down", items = LAYOUTS,
		tooltip = { "aether-architect.layout-compact-tooltip" },
		selected_index = st.prefs.layout_mode == "compact" and 2 or 1,
		tags = { aether_action = "pref-layout" } }
	options.add{ type = "empty-widget" }.style.horizontally_stretchable = true
	local settings_button = options.add{ type = "button", tags = { aether_action = "settings" } }
	update_settings_button(settings_button, st.settings_open)

	local settings = body.add{ type = "flow", name = "settings", direction = "vertical" }
	settings.visible = st.settings_open == true
	settings.style.vertical_spacing = 8
	settings.add{ type = "flow", name = "settings-groups", direction = "vertical" }
	settings.add{ type = "button", caption = { "aether-architect.debug" },
		enabled = jobs.of_player(player.index) == nil and not st.pending_delivery,
		tooltip = { "aether-architect.debug-tooltip" }, tags = { aether_action = "debug" } }

	body.add{ type = "line" }
	local results = body.add{ type = "flow", name = "results", direction = "vertical" }
	render_result(results, st, player)

	local buttons = frame.add{ type = "flow", name = "buttons", direction = "horizontal" }
	buttons.style.vertical_align = "center"
	local job = jobs.of_player(player.index)
	if job then
		local status = buttons.add{ type = "label", name = "compact-progress", caption = progress_caption(job) }
		status.style.single_line = false
		status.style.maximal_width = 270
	end
	buttons.add{ type = "empty-widget" }.style.horizontally_stretchable = true
	if job then
		buttons.add{ type = "button", caption = { "aether-architect.compact-cancel" },
			tags = { aether_action = "compact-cancel" } }
	else
		buttons.add{ type = "button", caption = { "aether-architect.solve" },
			tags = { aether_action = "solve" } }
		if st.pending_delivery then
			if st.pending_delivery.import_failed then
				buttons.add{ type = "button", caption = { st.pending_delivery.book
					and "aether-architect.discard-pending-book" or "aether-architect.discard-pending" },
					tags = { aether_action = "discard-pending" } }
			end
			buttons.add{ type = "button", caption = { st.pending_delivery.book
				and "aether-architect.take-pending-book" or "aether-architect.take-pending" },
				style = "confirm_button", tooltip = { st.pending_delivery.book
					and "aether-architect.pending-book" or "aether-architect.pending-blueprint" },
				tags = { aether_action = "take-pending" } }
		else
			buttons.add{ type = "button", name = "planner-create", style = "confirm_button" }
			update_create(frame, st)
		end
	end

	player.opened = frame
	gui.resize(player)
end

function gui.resize(player)
	local frame = player.gui.screen[FRAME]
	local scroll = frame and frame["planner-scroll"]
	if not scroll then return end
	local resolution, scale = player.display_resolution, player.display_scale
	scroll.style.maximal_height = math.max(120, math.floor(resolution.height / scale) - 132)
	local width = math.max(180, math.floor(resolution.width / scale) - 44)
	scroll.style.maximal_width = width
	local body = scroll.children[1]
	-- Keep the planner width consistent across locales on wide displays.
	if body then body.style.minimal_width = math.min(PLANNER_MIN_WIDTH, width) end
	local settings = body and body.settings
	local slot = settings and settings["settings-groups"]
	if slot then
		local direction = width >= SETTINGS_TWO_COLUMN_WIDTH and "horizontal" or "vertical"
		local groups = slot.children[1]
		if not groups or groups.direction ~= direction then
			local st = state_of(player)
			if st and st.choices then render_settings_fields(slot, st, direction) end
		end
	end
	frame.force_auto_center()
end

function gui.toggle(player)
	if player.gui.screen[FRAME] then
		gui.destroy(player)
	else
		gui.open(player)
	end
end

local function refresh(player, show_results)
	if not player.gui.screen[FRAME] then return end
	gui.open(player)
	if show_results then
		local scroll = player.gui.screen[FRAME]["planner-scroll"]
		local results = scroll.children[1].results
		if results.children[1] then scroll.scroll_to_element(results.children[1], "in-view") end
	end
end

-- Surface and research changes invalidate the preview. Keep the user's goals
-- and preferences so they can calculate again.
function gui.invalidate(player)
	if not (player and player.valid) then return end
	local st = storage.ui and storage.ui[player.index]
	if not st then return end
	if st.result or st.solve_error then st.preview_stale = true end
	st.result, st.solve_error, st.routing_issue = nil, nil, nil
	if player.connected and player.gui.screen[FRAME] then gui.open(player) end
end

function gui.invalidate_force(force)
	if not (force and force.valid) then return end
	for _, player in pairs(force.players) do gui.invalidate(player) end
end

------------------------------------------------------------------------ logic

local ROUTING_FAILURES = {
	["unsupported-shared-item-allocation"] = "material-error-shared-item",
	["unsupported-item-source"] = "material-error-item-source",
	["unsupported-item-co-product"] = "material-error-item-coproduct",
	["unsupported-item-inlet-capacity"] = "material-error-belt-capacity",
	["unsupported-item-primary-surplus"] = "material-error-item-surplus",
	["unsupported-shared-fluid-allocation"] = "material-error-shared-fluid",
	["unsupported-fluid-allocation"] = "material-error-shared-fluid",
	["unsupported-fluid-collector"] = "material-error-fluid-ports",
	["material-cold-start"] = "material-error-cold-start",
	["material-solver-unconverged"] = "material-error-unconverged",
	["unsupported-material-mixed-mechanics"] = "material-error-mixed-mechanics",
}

local function routing_issue(detail, overrides)
	local issue = { code = detail and detail.reason or "material-routing-unsupported" }
	local alternative = detail and detail.alternative
	if not (alternative and alternative.reason == "no-automatic-retry") then return issue end
	local subject = alternative.material
	if type(subject) ~= "string" then return issue end
	local item, recipe
	for key, saved in pairs(overrides) do
		if key == subject or saved == subject then
			-- A recipe may be selected for multiple products. Never guess which override to clear.
			if item then return issue end
			item, recipe = key, saved
		end
	end
	issue.item, issue.recipe = item, recipe
	return issue
end

local function do_solve(player, st)
	-- surface conditions come from where the player is standing — plan a
	-- platform factory while on the platform (scripts/pipeline.lua)
	local result, err, detail = pipeline.solve{
		plan_surface = player.surface,
		force = player.force,
		targets = st.targets,
		prefs = st.prefs,
		material_routing = material_routing_of(st),
	}
	st.result = result
	st.preview_surface, st.preview_force, st.preview_stale = player.surface.index, player.force.name, nil
	st.solve_error, st.routing_issue = nil, nil
	if detail and err == "target-surface-conditions" then
		local subject = detail.machine and "[entity=" .. detail.machine .. "]"
			or "[recipe=" .. detail.recipe .. "]"
		st.solve_error = { "aether-architect.err-target-surface-conditions", subject,
			{ "surface-property-name." .. detail.property }, detail.value,
			detail.min or "−∞", detail.max or "+∞" }
	elseif detail and err == "target-unavailable" then
		st.solve_error = { "aether-architect.err-target-unavailable", "[" .. detail.type .. "=" .. detail.name .. "]" }
	elseif err == "invalid-target-rate" then
		st.solve_error = { "aether-architect.err-invalid-target-rate", detail }
	elseif err == "plan-unconverged" then
		st.solve_error = { "aether-architect.unconverged" }
	elseif err == "no-targets" then
		st.solve_error = { "aether-architect.err-no-targets" }
	elseif err == "material-routing-unsupported" then
		local issue = routing_issue(detail, st.prefs.recipe_for)
		st.routing_issue = issue
		local key = ROUTING_FAILURES[issue.code] or "material-error-topology"
		local explanation = { "aether-architect." .. key }
		local material = detail and detail.material
		local context
		if type(material) == "string" then
			if material:find("^%w+/") then context = rich(material)
			elseif prototypes.recipe[material] then context = "[recipe=" .. material .. "]" end
		end
		st.solve_error = { "aether-architect.err-material-routing",
			context and { "", context, " ", explanation } or explanation }
	end
	return result, err
end

local function occupied(surface)
	for _, player in pairs(game.players) do
		if player.surface == surface or player.physical_surface == surface then return true end
	end
	return false
end

local function scratch_surface(player)
	-- Names and indices can be reused. Only a live reference proves ownership.
	storage.scratch_surfaces = storage.scratch_surfaces or {}
	local surface = storage.scratch_surfaces[player.index]
	if surface and surface.valid and not occupied(surface) then return surface end
	local base = SCRATCH .. "-" .. player.index
	local name, suffix = base, 1
	while game.surfaces[name] do
		name, suffix = base .. "-" .. suffix, suffix + 1
	end
	surface = game.create_surface(name)
	surface.generate_with_lab_tiles = true
	storage.scratch_surfaces[player.index] = surface
	return surface
end

function gui.remove_scratch(index)
	local surface = storage.scratch_surfaces and storage.scratch_surfaces[index]
	if not surface then return end
	storage.scratch_surfaces[index] = nil
	if not surface.valid or occupied(surface) or jobs.stamp_busy(surface.index, nil, true) then return end
	game.delete_surface(surface)
end

-- Blueprint metadata is exported as plain strings.
local BLUEPRINT_UNITS = { en = { "/s", "/min", "belts" }, ru = { "/с", "/мин", "конв." } }
local function blueprint_label(player, st, built)
	local ru = russian(player)
	local units = ru and BLUEPRINT_UNITS.ru or BLUEPRINT_UNITS.en
	local parts = {}
	for _, t in ipairs(st.targets) do
		if t.name then
			local u = target_unit(st.prefs.unit, t)
			local unit = units[unit_index(u)]
			local sep = (u == "belt") and " " or ""
			parts[#parts + 1] = string.format("%s%s%s [%s=%s]",
				supply.blueprint_number(tostring(t.rate), ru), sep, unit, t.kind or "item", t.name)
		end
	end
	-- The title shows the total target. Each copy supplies only its share.
	local segments = segments_of(st)
	local goal, suffix = "", ""
	if segments > 1 then
		goal = ru and "Общая цель " or "Total target "
		suffix = string.format(ru and " (копий: %d)" or " (place %d copies)", segments)
	end
	local c = built and built.compact
	if c and c.winner == "compact" then suffix = suffix .. (ru and " (компактная)" or " (Compact)") end
	return "Aether Architect: " .. goal .. table.concat(parts, "  ") .. suffix
end

local function set_blueprint_text(player, st, bp, built)
	pcall(function() bp.label = blueprint_label(player, st, built) end)
	local segments, ru = segments_of(st), russian(player)
	local notes = {}
	if segments > 1 then
		local copies = ru and "Число копий для общей цели: %d." or "Place %d copies for the total target."
		notes[#notes + 1] = string.format(copies, segments)
	end
	local verified = built and book_presentation.verification_note(built.presentation, ru)
	if verified then notes[#notes + 1] = verified end
	if #notes > 0 then
		bp.blueprint_description = supply.fit_blueprint_description(bp.blueprint_description, ru, table.concat(notes, "\n"))
	end
end

local function build_args(player, st, mode)
	return {
		plan_surface = player.surface,
		stamp_surface = scratch_surface(player),
		force = player.force,
		result = st.result,
		targets = st.targets,
		prefs = st.prefs,
		material_routing = material_routing_of(st),
		origin = { x = 0, y = 0 },
		keep = false,
		mode = mode,
		russian = russian(player),
	}
end

local function log_build_error(reason)
	log("Aether Architect: " .. tostring(reason))
	return { "aether-architect.error-log" }
end

local function unverified_material(reason)
	if type(reason) ~= "string" or not reason:find("material-route-unverified:", 1, true) then return nil end
	return { "aether-architect.material-build-unverified", log_build_error(reason) }
end

local function unpiped_details(entries)
	---@type LocalisedString[]
	local message = { "" }
	for i, detail in ipairs(entries) do
		local name = detail:match("^(.*) %(no source header%)$")
		local fluid, x, y = detail:match("^(.*) to (-?%d+),(-?%d+)$")
		local missing, mx, my = detail:match("^(.*) to (-?%d+),(-?%d+) %(missing pipe%)$")
		if i > 1 then message[#message + 1] = ", " end
		if name then
			message[#message + 1] = { "aether-architect.pipe-no-source", "[fluid=" .. name .. "]" }
		elseif fluid then
			message[#message + 1] = { "aether-architect.pipe-destination", "[fluid=" .. fluid .. "]", x, y }
		elseif missing then
			local proto = prototypes.fluid[missing]
			local label = proto and { "", "[fluid=" .. missing .. "] ", { "?", proto.localised_name, missing } } or missing
			message[#message + 1] = { "aether-architect.pipe-missing", label, mx, my }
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

local function give_blueprint(player, bp)
	if player.clear_cursor() and player.cursor_stack and player.cursor_stack.set_stack(bp) then
		return true
	end
	return player.insert(bp) > 0
end

local function finish_delivery(player, messages)
	for _, message in ipairs(messages) do player.print(message) end
	gui.destroy(player) -- clear the way for placing
end

-- Generated books contain only configured member blueprints, not nested books.
local function recoverable_item(item)
	if not item.valid_for_read then return false end
	if item.is_blueprint then return item.is_blueprint_setup() end
	if not item.is_blueprint_book then return false end
	local contents = item.get_inventory(defines.inventory.item_main)
	if not contents then return false end
	local count = 0
	for i = 1, #contents do
		local part = contents[i]
		if part.valid_for_read then
			if not part.is_blueprint or not part.is_blueprint_setup() then return false end
			count = count + 1
		end
	end
	return count > 0
end

local function deliver_or_keep(player, bp, messages)
	if give_blueprint(player, bp) then
		finish_delivery(player, messages)
		return true
	end
	-- The generator destroys its temporary inventory after this call.
	-- Keep the configured blueprint, not a reference to its slot.
	local data = recoverable_item(bp) and bp.export_stack()
	if data and data ~= "" then
		local book = bp.is_blueprint_book or nil
		state_of(player, true).pending_delivery = { data = data, messages = messages, book = book }
		player.print({ book and "aether-architect.pending-book" or "aether-architect.pending-blueprint" })
	else
		player.print({ "aether-architect.err-cursor" })
	end
	return false
end

local function take_pending(player, st)
	local pending = st.pending_delivery
	if not pending or jobs.of_player(player.index) then return end
	local inventory = game.create_inventory(1)
	local bp = inventory[1]
	local ok, code = pcall(bp.import_stack, pending.data)
	local imported = ok and code == 0 and recoverable_item(bp)
		and (not pending.book or bp.is_blueprint_book)
	local delivered = imported and give_blueprint(player, bp)
	inventory.destroy()
	if delivered then
		st.pending_delivery = nil
		finish_delivery(player, pending.messages)
	else
		local failed = not imported
		local changed = (pending.import_failed == true) ~= failed
		pending.import_failed = failed or nil
		local notice = pending.book and "aether-architect.pending-book" or "aether-architect.pending-blueprint"
		if failed then
			notice = pending.book and "aether-architect.err-pending-book" or "aether-architect.err-pending-blueprint"
		end
		player.print({ notice })
		if changed then refresh(player) end
	end
end

-- Use the job's targets and show the layout result when one is available.
local function deliver(player, st, bp, built, headline)
	local plan, pipes = built.plan, built.pipes
	local width, height = built.w, built.h
	set_blueprint_text(player, st, bp, built)
	local entity_count = bp.is_blueprint_setup() and bp.get_blueprint_entity_count() or 0
	local partial = book_presentation.factory_partial(built)
	local ready = { partial and "aether-architect.partial-blueprint" or "aether-architect.blueprint-ready",
		entity_count, width, height }
	local notice = { "", ready }
	if headline and (not partial or headline[1] == "aether-architect.compact-fallback") then
		notice[#notice + 1] = { "", " ", headline }
	end
	local segments = segments_of(st)
	if segments > 1 then notice[#notice + 1] = { "", " ", { "aether-architect.segments-note", segments } } end
	local messages = { notice }
	local presentation = built.presentation
	if presentation and presentation.material_verified then
		messages[#messages + 1] = { "aether-architect.material-route-verified" }
	end
	if #pipes.unpiped > 0 then
		messages[#messages + 1] = { "aether-architect.unpiped", unpiped_details(pipes.unpiped) }
	end
	if (plan.rate_outlet_issues or 0) > 0 then
		messages[#messages + 1] = { "aether-architect.rate-outlets-note", plan.rate_outlet_issues }
	end
	return deliver_or_keep(player, bp, messages)
end

local function start_build(player, st, debugging, mine)
	local mode = not mine and st.prefs.layout_mode == "compact" and "compact" or "classic"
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

local function start_bundle(player, st)
	local mode = st.prefs.layout_mode == "compact" and "compact" or "classic"
	local id, reason = jobs.start_bundle{
		owner = "gui",
		player_index = player.index,
		args = build_args(player, st, mode),
	}
	if not id then player.print({ "aether-architect.bundle-error", log_build_error(reason) }) end
	refresh(player)
	return id, reason
end

local function deliver_mine(player, st, bp, built, dbg)
	local width, height, field = built.w, built.h, built.field
	local step = built.step
	local ru = russian(player)
	local partial = field.failed > 0
	local description = ru
		and "Разместите чертёж на месторождении, подайте питание и забирайте добытые ресурсы с восточной стороны."
		or "Place the blueprint over the deposit, supply power, and collect the mined resource on the east side."
	if partial then
		description = ru
			and "Буровое поле неполное. Разместите его на месторождении, подайте питание и проверьте выходы перед использованием."
			or "Incomplete drill field. Place it over the deposit, supply power, and check the outputs before use."
	elseif segments_of(st) > 1 then
		description = description .. string.format(
			ru and "\nЦель на одну копию: %s/мин. Оценка на одну копию: %s/мин."
				or "\nTarget per copy: %s/min. Estimated per copy: %s/min.",
			supply.blueprint_number(step.crafts_per_sec * 60, ru), supply.blueprint_number(field.rate * 60, ru))
	end
	bp.blueprint_description = supply.fit_blueprint_description(description, ru)
	set_blueprint_text(player, st, bp)
	local entity_count = bp.is_blueprint_setup() and bp.get_blueprint_entity_count() or 0
	if dbg then
		dbg.size = { width = width, height = height }
		dbg.entity_count = entity_count
		dbg.field = { drills = field.drills, exits = #field.exits,
			rate = field.rate, failed = field.failed }
		dbg.blueprint = bp.is_blueprint_setup() and bp.export_stack() or nil
	else
		local ready = partial and "aether-architect.partial-blueprint" or "aether-architect.blueprint-ready"
		local report = partial and { "aether-architect.mine-placement-warning", field.failed }
			or { "aether-architect.mine-report", field.drills, "[entity=" .. step.machine .. "]",
				supply.blueprint_number(field.rate, ru), #field.exits }
		local delivered = deliver_or_keep(player, bp, {{ "", { ready, entity_count, width, height }, " ", report }})
		if not delivered then refresh(player) end
	end
end

-- dbg captures failures before a Debug job can be queued.
local function do_blueprint(player, st, dbg, book_requested)
	if st.pending_delivery or jobs.of_player(player.index) then return end
	-- always re-solve: targets/prefs may have changed since the last preview
	local solved, err = do_solve(player, st)
	if not solved then
		if dbg then dbg.stopped = err end
		refresh(player, true)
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

	local kind = pipeline.classify(st.result)
	if not dbg and book_requested == (kind == "bundle") then
		local warning = machine_warning(st.result)
		if warning then player.print(warning) end
	end
	if kind == "bundle" then
		if dbg then
			dbg.stopped = "mixed placement uses a blueprint book"
			player.print({ "aether-architect.bundle-debug" })
			return
		end
		-- An initial Create click can calculate a mixed plan, but cannot
		-- deliver a different item type without an explicit book action.
		if not book_requested then
			refresh(player, true)
			return
		end
		local preview, reason = pipeline.partition{ result = st.result, targets = st.targets, prefs = st.prefs }
		if not preview then
			player.print({ "aether-architect.bundle-error", log_build_error(reason) })
			refresh(player, true)
			return
		end
		return start_bundle(player, st)
	end
	if book_requested then
		refresh(player, true)
		return
	end
	if kind == "mine" then
		if st.prefs.layout_mode == "compact" and not dbg then
			player.print({ "aether-architect.compact-mining" })
		end
	elseif dbg and total_machines > DEBUG_MAX_MACHINES then
		dbg.stopped = "too big for the debug build"
		player.print({ "aether-architect.debug-too-big", DEBUG_MAX_MACHINES })
		return
	end

	local id, reason = start_build(player, st, dbg ~= nil, kind == "mine")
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
	if not player then return end
	local st = state_of(player, true)
	local action = el.tags.aether_action

	if action == "close" then
		gui.destroy(player)
	elseif action == "target-add" then
		st.targets[#st.targets + 1] = { kind = "item", name = nil, rate = "1" }
		st.result, st.solve_error = nil, nil
		refresh(player)
	elseif action == "target-remove" then
		table.remove(st.targets, el.tags.index)
		st.result, st.solve_error = nil, nil
		refresh(player)
	elseif action == "settings" then
		local frame = player.gui.screen[FRAME]
		local options = el.parent
		local body = options and options.parent
		if not (frame and body and body.settings) then return end
		st.settings_open = not st.settings_open
		el.toggled = false -- old saves can still have the previously toggled button open
		update_settings_button(el, st.settings_open)
		body.settings.visible = st.settings_open
		frame.force_auto_center()
	elseif action == "solve" then
		do_solve(player, st)
		refresh(player, true)
	elseif action == "material-flows" then
		local details = el.parent["material-flows"]
		local result = st.result
		if not (details and result) then return end
		st.material_flows_open = not details.visible
		details.visible = st.material_flows_open
		el.toggled = details.visible
		if details.visible and #details.children == 0 then render_material_flows(details, result, russian(player)) end
	elseif action == "reset-routing-recipe" then
		local issue = st.solve_error and st.routing_issue
		if issue and issue.item and issue.item == el.tags.item and issue.recipe == el.tags.recipe
			and st.prefs.recipe_for[issue.item] == issue.recipe then
			st.prefs.recipe_for[issue.item] = nil
			do_solve(player, st)
			refresh(player, true)
		end
	elseif action == "blueprint" or action == "blueprint-book" then
		do_blueprint(player, st, nil, action == "blueprint-book")
	elseif action == "take-pending" then
		take_pending(player, st)
	elseif action == "discard-pending" then
		if st.pending_delivery and st.pending_delivery.import_failed then
			st.pending_delivery = nil
			refresh(player)
		end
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
	if not player then return end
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
	st.result, st.solve_error = nil, nil -- the previewed plan no longer matches the targets
	local parent = el.parent
	local unit = parent and parent["target-unit-" .. el.tags.index]
	if not (unit and parent and parent.parent) then
		refresh(player) -- a planner left open in an older save
		return
	end
	unit.caption = target_unit_caption(st, t)
	render_result(parent.parent.results, st, player)
	update_create(player.gui.screen[FRAME], st)
end

function gui.on_selection_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action) then return end
	local player = game.get_player(event.player_index)
	if not player then return end
	local st = state_of(player)
	if not (st and st.choices) then return end
	if el.tags.aether_action == "pref-belt" then
		st.prefs.belt = st.choices.belts[el.selected_index]
		st.result, st.solve_error = nil, nil -- both belt units and machine throughput depend on the tier
		refresh(player)
	elseif el.tags.aether_action == "pref-inserter" then
		st.prefs.inserter = st.choices.inserters[el.selected_index]
		st.result, st.solve_error = nil, nil -- machine counts depend on inserter throughput
		refresh(player)
	elseif el.tags.aether_action == "pref-surplus" then
		st.prefs.surplus = (SURPLUS[el.selected_index] or SURPLUS[1]).key
		st.result, st.solve_error = nil, nil -- machine counts include the headroom
		refresh(player)
	elseif el.tags.aether_action == "pref-segments" then
		st.prefs.segments = SEGMENTS[el.selected_index] or 1
		st.result, st.solve_error = nil, nil -- each segment solves for its own share of the rate
		refresh(player)
	elseif el.tags.aether_action == "pref-unit" then
		local old, unit = st.prefs.unit, UNITS[el.selected_index] or "min"
		if old == unit then return end
		for _, target in ipairs(st.targets) do
			if target.name and (tonumber(target.rate) or 0) > 0
				and target_unit(old, target) ~= target_unit(unit, target) then
				player.print({ "aether-architect.unit-changed" })
				break
			end
		end
		st.prefs.unit = unit
		st.result, st.solve_error = nil, nil -- rates reinterpret under the new unit
		refresh(player)
	elseif el.tags.aether_action == "pref-layout" then
		st.prefs.layout_mode = el.selected_index == 2 and "compact" or "classic"
	elseif el.tags.aether_action == "material-routing" then
		local option = ROUTING_OPTIONS[el.selected_index] or ROUTING_OPTIONS[1]
		st.material_routing = option.value
		st.result, st.solve_error, st.routing_issue = nil, nil, nil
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
		st.result, st.solve_error = nil, nil
		do_solve(player, st)
		refresh(player, true)
	elseif el.tags.aether_action == "tree-machine" then
		local names = el.tags.names
		if el.selected_index <= 1 then
			st.prefs.machine_for[el.tags.recipe] = nil
		else
			st.prefs.machine_for[el.tags.recipe] = names[el.selected_index - 1]
		end
		st.result, st.solve_error = nil, nil
		do_solve(player, st)
		refresh(player, true)
	end
end

function gui.on_checked_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action) then return end
	if el.tags.aether_action ~= "tree-external" then return end
	local player = game.get_player(event.player_index)
	if not player then return end
	local st = state_of(player)
	if not st then return end
	local item = el.tags.item
	if el.state then
		st.prefs.external[item] = true
		st.prefs.recipe_for[item] = nil -- external wins over a recipe pick
	else
		st.prefs.external[item] = nil
	end
	st.result, st.solve_error = nil, nil
	do_solve(player, st)
	refresh(player, true)
end

function gui.on_text_changed(event)
	local el = event.element
	if not (el and el.valid and el.tags and el.tags.aether_action == "target-rate") then return end
	local player = game.get_player(event.player_index)
	if not player then return end
	local st = state_of(player)
	if not st then return end
	local t = st.targets[el.tags.index]
	if t then
		t.rate = el.text
		st.result, st.solve_error = nil, nil -- the previewed plan no longer matches the targets
		render_result(el.parent.parent.results, st, player)
		update_create(player.gui.screen[FRAME], st)
	end
end

function gui.on_closed(event)
	local el = event.element
	if el and el.valid and el.name == FRAME then
		el.destroy()
	end
end

------------------------------------------------------------- compact jobs

-- Planner callbacks update progress and deliver results to connected players.

local function job_player(job)
	local p = job.player_index and game.get_player(job.player_index)
	if p and p.valid and p.connected then return p end
	return nil
end

-- Use the job's saved targets and settings if the player edited the planner.
local function job_state(job)
	return { targets = job.args.targets, prefs = job.args.prefs, result = job.args.result }
end

jobs.owners.gui = {
	scratch = scratch_surface,
	progress = function(job)
		local player = job_player(job)
		local frame = player and player.gui.screen[FRAME]
		local row = frame and frame["buttons"]
		local label = row and row["compact-progress"]
		if label then
			if job.kind == "classic" and not job.waiting_stamp then
				local phase = CLASSIC_PHASES[job.bs and job.bs.stage or "gen"]
				if phase == job.display_phase then return end
				job.display_phase = phase
			end
			label.caption = progress_caption(job)
		end
	end,
	finished = function(job, built, bp, args)
		local player = job_player(job)
		if not player then return end
		local st = job_state(job)
		if built.mine then
			local dbg = job.debug and {} or nil
			deliver_mine(player, st, bp, built, dbg)
			if dbg then write_debug(player, st, dbg, args.plan_surface) end
			return
		end
		if job.debug then
			local plan, pipes = built.plan, built.pipes
			if #pipes.unpiped > 0 then
				player.print({ "aether-architect.unpiped", unpiped_details(pipes.unpiped) })
			end
			set_blueprint_text(player, st, bp, built)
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
		if not built.classic_job and c.winner == "compact" then
			if c.area_percent then
				local pct = string.format("%.1f", c.area_percent)
				if args.russian then pct = pct:gsub("%.", ",") end
				headline = { "aether-architect.compact-done", pct, c.classic_w, c.classic_h }
			end
		elseif not built.classic_job then
			headline = { "aether-architect.compact-fallback" }
		end
		if not deliver(player, st, bp, built, headline) then
			refresh(player)
			return
		end
	end,
	-- Retry a failed Compact job in Classic when the build context still exists.
	failed = function(job, err, args)
		local player = job_player(job)
		if not player then return end
		if job.debug then
			write_debug(player, job_state(job), { error = err }, args and args.plan_surface or player.surface)
			return
		end
		local material_failure = unverified_material(err)
		if material_failure then
			player.print(material_failure)
			refresh(player)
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
			local message = { "aether-architect.plan-too-big", machines, pipeline.MAX_PLAN_MACHINES }
			player.print(message)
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
		local state = storage.ui and storage.ui[job.player_index]
		if why == "configuration" and state then state.cancel_notice = true end
		local player = job_player(job)
		if not player then return end
		if why == "user" then player.print({ "aether-architect.build-cancelled" }) end
		if why == "configuration" then
			player.print({ "aether-architect.build-cancelled-configuration" })
			if state then state.cancel_notice = nil end
		end
		refresh(player)
	end,
}

jobs.owners.bundle_gui = {
	progress = jobs.owners.gui.progress,
	finished = function(job, manifest, book)
		local player = job_player(job)
		if not player then return end
		if not (book and book.valid_for_read and book.is_blueprint_book and recoverable_item(book)) then
			player.print({ "aether-architect.bundle-error", log_build_error("incomplete blueprint book") })
			refresh(player)
			return
		end
		local contents = book.get_inventory(defines.inventory.item_main)
		if not contents or contents.get_item_count("blueprint") ~= #manifest.members then
			player.print({ "aether-architect.bundle-error", log_build_error("blueprint book count mismatch") })
			refresh(player)
			return
		end
		local partial, fallback, verified = false, false, false
		for _, member in ipairs(manifest.members) do
			partial = partial or member.partial == true
			fallback = fallback or book_presentation.classic_fallback(member) == true
			verified = verified or (member.presentation and member.presentation.material_verified) == true
		end
		local ready = partial and "aether-architect.bundle-partial" or "aether-architect.bundle-ready"
		local messages = {{ ready, #manifest.members }}
		if fallback then messages[#messages + 1] = { "aether-architect.bundle-classic" } end
		if verified then messages[#messages + 1] = { "aether-architect.material-route-verified" } end
		if manifest.segments > 1 then messages[#messages + 1] = { "aether-architect.bundle-copies", manifest.segments } end
		if not deliver_or_keep(player, book, messages) then refresh(player) end
	end,
	failed = function(job, reason)
		local player = job_player(job)
		if not player then return end
		player.print({ "aether-architect.bundle-error", unverified_material(reason) or log_build_error(reason) })
		refresh(player)
	end,
	cancelled = jobs.owners.gui.cancelled,
}

return gui
