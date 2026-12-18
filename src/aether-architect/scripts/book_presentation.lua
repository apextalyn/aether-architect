local supply = require("scripts.supply")

local presentation = {}

local function goal_rows(targets, requested)
	local rows, seen = {}, {}
	for _, target in ipairs(targets or {}) do
		local kind, name = target.kind or "item", target.name
		local source = kind == "item" and prototypes.item or kind == "fluid" and prototypes.fluid
		if source and name and source[name] then
			local key = kind .. "/" .. name
			if not seen[key] then
				seen[key] = true
				rows[#rows + 1] = {
					key = key, icon = "[" .. kind .. "=" .. name .. "]",
					signal = { type = kind, name = name }, rate = requested and requested[key],
				}
			end
		end
	end
	return rows
end

presentation.goal_rows = goal_rows

local function set_icons(stack, rows, compact)
	local targets = {}
	for i, row in ipairs(rows) do targets[i] = { name = row.signal.name, kind = row.signal.type } end
	supply.set_icons(stack, targets, compact)
end

local function caption(rows)
	local icons = {}
	for i = 1, math.min(3, #rows) do icons[i] = rows[i].icon end
	if #rows > 3 then icons[#icons + 1] = "+" .. (#rows - 3) end
	return #icons > 0 and " " .. table.concat(icons, " ") or ""
end

local function copy_note(ru, segments, book)
	if book then
		return string.format(ru and "Для общей цели разместите каждый чертёж в %d экземплярах."
			or "Place %d copies of each layout for the total planned target.", segments)
	end
	return string.format(ru and "Число копий для общей цели: %d."
		or "Place %d copies for the total planned target.", segments)
end

local function goal_text(rows, ru, limit)
	local rates, listed = {}, 0
	for _, row in ipairs(rows) do
		if row.rate then
			listed = listed + 1
			if listed <= (limit or 8) then
				local n = supply.blueprint_number(row.rate, ru)
				rates[#rates + 1] = row.icon .. " " .. n .. (ru and "/с" or "/s")
			end
		end
	end
	if listed > #rates then rates[#rates + 1] = "+" .. (listed - #rates) end
	if #rates == 0 then return nil end
	return (ru and "Цели по плану на копию: " or "Planned targets per copy: ") .. table.concat(rates, " · ")
end

-- Keep the same legacy incomplete-layout criteria for a standalone factory and a book member.
function presentation.factory_partial(built)
	local plan = built.plan
	local belts, fluids, ingredients, capacity, placements, networks = supply.issue_counts(plan)
	return belts + fluids + ingredients + capacity + placements + networks > 0
		or (built.routes.unmerged or 0) > 0 or (plan.skipped_fluids or 0) > 0
		or (plan.unlabelled_products or 0) > 0 or (plan.rate_outlet_issues or 0) > 0
end

function presentation.verification_note(status, ru)
	if not (status and status.material_verified) then return nil end
	return ru and "Разводка прошла проверку подключений. Выпуск не измерялся."
		or "Material connections checked. Output was not measured."
end

function presentation.classic_fallback(info)
	return info.compact and info.compact.winner == "classic"
end

local function append(lines, text)
	if text and text ~= "" then lines[#lines + 1] = text end
end

function presentation.member(stack, info, segments, ru)
	local rows = goal_rows(info.targets, info.requested)
	local mine = info.kind == "mine"
	local title = mine and (ru and "Буровое поле" or "Drill field") or (ru and "Фабрика" or "Factory")
	stack.label = info.order .. ". " .. title .. caption(rows)
	set_icons(stack, rows, info.compact and info.compact.winner == "compact")
	local lines = {}
	if mine then
		append(lines, ru and "Разместите поле на месторождении." or "Place this drill field over a deposit.")
	end
	local goals, goal_index = goal_text(rows, ru), #lines + 1
	append(lines, goals)
	if segments > 1 then append(lines, copy_note(ru, segments, false)) end
	if info.partial then
		append(lines, ru and "Неполная разводка. Проверьте подключения перед использованием."
			or "Incomplete routing. Check connections before use.")
	end
	if presentation.classic_fallback(info) then
		append(lines, ru and "Выбрана классическая компоновка вместо компактной."
			or "Classic layout used instead of Compact.")
	end
	append(lines, presentation.verification_note(info.presentation, ru))
	local preferred, inherited = {}, stack.blueprint_description
	for i, line in ipairs(lines) do if not goals or i ~= goal_index then append(preferred, line) end end
	append(preferred, goal_text(rows, ru, 2))
	append(preferred, inherited)
	append(lines, inherited)
	stack.blueprint_description = supply.fit_blueprint_description(table.concat(lines, "\n"), ru, nil, table.concat(preferred, "\n"))
end

function presentation.book(stack, manifest, ru)
	local rows, has_mine, has_factory, partial, fallback = {}, false, false, false, false
	for _, info in ipairs(manifest.members) do
		if info.kind == "mine" then has_mine = true else has_factory = true end
		partial = partial or info.partial
		fallback = fallback or presentation.classic_fallback(info)
		for _, row in ipairs(goal_rows(info.targets, info.requested)) do rows[#rows + 1] = row end
	end
	stack.label = (ru and "Aether Architect: книга чертежей" or "Aether Architect: blueprint book") .. caption(rows)
	set_icons(stack, rows)
	local lines = {}
	if has_mine and has_factory then
		append(lines, ru and "Разместите буровые поля на месторождениях, фабрику отдельно."
			or "Place drill fields over deposits and the factory separately.")
		if #(manifest.transfers or {}) == 0 then
			append(lines, ru and "Подача между частями не предусмотрена. Подключите отмеченные входы фабрики."
				or "No supply link is reserved between layouts. Connect the factory’s marked inputs.")
		else
			append(lines, ru and "Подключите отмеченные входы и выходы вручную."
				or "Connect marked inputs and outputs manually.")
		end
	elseif has_mine then
		append(lines, ru and "Разместите каждое буровое поле на соответствующем месторождении."
			or "Place each drill field over its matching deposit.")
	end
	if manifest.segments > 1 then append(lines, copy_note(ru, manifest.segments, true)) end
	if partial then
		append(lines, ru and "У фабрики неполная разводка. Проверьте подключения перед использованием."
			or "The factory has incomplete routing. Check connections before use.")
	end
	if fallback then
		append(lines, ru and "Использована классическая компоновка фабрики, а не компактная."
			or "The factory uses Classic instead of Compact.")
	end
	append(lines, goal_text(rows, ru))
	local preferred = {}
	if has_mine and has_factory then
		append(preferred, ru and "Поля на месторождениях, фабрику отдельно." or "Place drill fields over deposits and factories separately.")
		if #(manifest.transfers or {}) == 0 then
			append(preferred, ru and "Между частями нет подачи. Подключите входы." or "No links between layouts. Connect the inputs.")
		else
			append(preferred, ru and "Подключите входы и выходы вручную." or "Connect inputs and outputs manually.")
		end
	elseif has_mine then
		append(preferred, ru and "Поля разместите на месторождениях." or "Place drill fields over deposits.")
	end
	if manifest.segments > 1 then append(preferred, copy_note(ru, manifest.segments, true)) end
	if partial then append(preferred, ru and "Неполная разводка: проверьте подключения." or "Incomplete routing: check connections.") end
	if fallback then append(preferred, ru and "Classic вместо Compact." or "Classic used instead of Compact.") end
	append(preferred, goal_text(rows, ru, 2))
	stack.blueprint_description = supply.fit_blueprint_description(table.concat(lines, "\n"), ru, nil, table.concat(preferred, "\n"))
end

return presentation
