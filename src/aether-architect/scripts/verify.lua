-- Checks stamped layouts before the Compact search selects a candidate.
-- Classic uses the same checks when it serves as the reference.
--
--   verify.check{ surface, plan_surface, force, built, result, targets,
--                 u, ins_ips, long_ips }  -> report
--
--   plan      V1 V3   counters, traced creation failures, solver, capacity
--   route     V4 V8   router / piper reports
--   belts     V6      the physical belt network against the routing contract
--   feeds             inserters, supplies, input-row ends (harness feeds)
--   fluids    V9      fluidbox connections, flood-filled networks
--   geometry  V12     overlaps, entities outside the area, placeability
--   power     V10 V11 one network, every consumer connected, pole economy
--   compact   V2      plan.geometry_mismatch == 0 (compact candidates)
--             V5      lane slack u: trunk lanes, output rows, input sinks
--             V7      tail integrity: no input-row tail with two belt inputs
--             V13     slot model, positions, filters and throughput (compact)
--             V14     trunk coverage (with u): in a flow split into parallel
--                     trunks every consumer bin's rows supply its demand
--
-- Inputs:
--   surface       the surface the plan was stamped on (read only)
--   plan_surface  the surface the plan is FOR (surface conditions)
--   force
--   built         pipeline.build_one's result, or its pipeline.summary
--                 digest: area, plan (blocked, flows, sinks, pipe_*,
--                 counters, slots, geometry_mismatch), routes, pipes,
--                 failures (traced), gp, belt_set, loader, mixed, mine
--   result        the solver result (steps, missing, unconverged)
--   targets       GUI target rows { kind, name, rate }
--   u             lane slack for V5 (nil: V5 skipped)
--   ins_ips, long_ips   the solver's inserter prices (V13; nil: V13 skips
--                 the rate half)
--    created       optional: the entities made by this build. Check these
--                  for out-of-bounds placement and surface conditions.
--                  Otherwise scan the area and a margin around it.
--   real          optional: true = the real-game config. Default: the
--                 config the build ran in, i.e. no EE infinity-loader
--                 prototype (pipeline.build_one's own test; drill fields
--                 carry no built.loader, so that field is not used)
-- In the real game, traced place(nil) supplies are expected (as in the
-- harness).
--
-- Report: { ok, groups = { <name> = { pass, <counters>, ... } },
--           failures = { { group, counter, n, at } } }
-- Only reads entities. Classic builds have no Compact slot records.

local protos = require("scripts.protos")
local heat = require("scripts.heat")
local anatomy = require("scripts.anatomy")
local material = require("scripts.material")

local verify = {}

------------------------------------------------------------------ helpers

local key = protos.tile_key

local box_tiles = protos.box_tiles

local function copy(t)
	if type(t) ~= "table" then return t end
	local o = {}
	for k, v in pairs(t) do o[k] = copy(v) end
	return o
end

local function sorted_keys(t)
	local out = {}
	for k in pairs(t or {}) do out[#out + 1] = k end
	table.sort(out, function(a, b) return tostring(a) < tostring(b) end)
	return out
end

local function count(t)
	local n = 0
	for _ in pairs(t or {}) do n = n + 1 end
	return n
end

local function push(list, item, limit)
	if #list < (limit or 12) then list[#list + 1] = item end
end

local function round(x, d)
	local m = 10 ^ (d or 3)
	return math.floor(x * m + 0.5) / m
end

local BELTISH = {
	["transport-belt"] = true, ["underground-belt"] = true,
	["splitter"] = true, ["lane-splitter"] = true, ["loader"] = true,
	["loader-1x1"] = true, ["linked-belt"] = true,
}
local CRAFTER = {
	["assembling-machine"] = true, ["furnace"] = true, ["rocket-silo"] = true,
}
local IGNORED = protos.IGNORED
verify.IGNORED = IGNORED

local function spoil_closure(name)
	local out = {}
	local p = prototypes.item[name]
	local guard = 0
	while p and p.spoil_result and guard < 10 do
		out[#out + 1] = p.spoil_result.name
		p = prototypes.item[p.spoil_result.name]
		guard = guard + 1
	end
	return out
end

local function with_closure(set)
	local out = {}
	for name in pairs(set or {}) do
		out[name] = true
		for _, s in ipairs(spoil_closure(name)) do out[s] = true end
	end
	return out
end

local function fname(f)
	if f == nil or type(f) == "string" then return f end
	local ok, n = pcall(function() return f.name end)
	if not ok then return nil end
	if type(n) == "string" then return n end
	if n ~= nil then
		local ok2, n2 = pcall(function() return n.name end)
		if ok2 and type(n2) == "string" then return n2 end
	end
	return nil
end

local function tile_key(pos)
	return key(math.floor(pos.x), math.floor(pos.y))
end

-- the box "outside the area" is looked for in when the caller gives no
-- list of created entities (the harness path): the area plus a wide frame,
-- so entities a broken stamp left OUTSIDE the area are seen (rows past the
-- bottom edge above all). Nothing is ever cleared by this box.
function verify.scan_box(area)
	local x0, y0 = math.floor(area.left_top.x), math.floor(area.left_top.y)
	local x1, y1 = math.ceil(area.right_bottom.x), math.ceil(area.right_bottom.y)
	return {
		left_top = { x = x0 - 48, y = y0 - 48 },
		right_bottom = { x = x1 + 48, y = y1 + math.max(96, y1 - y0) },
	}
end

-- a set of names out of a list (summary.mixed) or a set (built.mixed)
local function name_set(m)
	local set = {}
	if type(m) ~= "table" then return set end
	if m[1] ~= nil then
		for _, n in ipairs(m) do set[n] = true end
	else
		for n, v in pairs(m) do if v then set[n] = true end end
	end
	return set
end

------------------------------------------------------- belt network (V6)

local function class_of(k)
	local kind, name = k:match("^([%a%-]+)/(.+)$")
	if kind == "item" or kind == "prime" then return name end
	if kind == "drain" then return "@drain" end
	return k
end

local LOADER = { ["loader-1x1"] = true, ["loader"] = true }

local function outputs(e)
	if e.type == "underground-belt" and e.belt_to_ground_type == "input" then
		local n = e.underground_belt_neighbour
		return n and { n } or {}
	end
	local ok, bn = pcall(function() return e.belt_neighbours end)
	return (ok and bn and bn.outputs) or {}
end

local function loader_items(e)
	local items = {}
	for slot = 1, 2 do
		local ok, f = pcall(e.get_filter, slot)
		local name = ok and fname(f) or nil
		if name then items[name] = true end
	end
	return items
end

local function tiles_of(e)
	local out = {}
	local x0, y0, x1, y1 = box_tiles(e.bounding_box)
	for x = x0, x1 do
		for y = y0, y1 do out[#out + 1] = key(x, y) end
	end
	return out
end

local function index_belts(ctx, limit)
	local by_tile, by_unit, next_belts = ctx.by_tile, ctx.by_unit, ctx.next_belts
	local first = ctx.index
	local last = math.min(#ctx.belts, first + limit - 1)
	for i = first, last do
		local e = ctx.belts[i]
		local id, kind = e.unit_number, e.type
		by_unit[id] = e
		local cells = tiles_of(e)
		local stamped = false
		for _, k in ipairs(cells) do
			by_tile[k] = e
			if ctx.blocked[k] then stamped = true end
		end
		local out = outputs(e)
		next_belts[id] = out
		if LOADER[kind] and e.loader_type == "output" then
			ctx.loaders[#ctx.loaders + 1] = e
		else
			local voider = LOADER[kind] and e.loader_type == "input"
			if voider then ctx.voiders[id] = e end
			local belt = kind == "transport-belt" or kind == "splitter" or kind == "underground-belt"
			if belt and #out == 0 then
				ctx.dead_list[#ctx.dead_list + 1] = e
				ctx.dead[id] = true
			end
			if not stamped and (belt or voider) then ctx.routed[id] = true end
		end
	end
	ctx.index = last + 1
	return last == #ctx.belts
end

local function belt_sources(ctx, plan, mixed)
	local sources, src_cell = {}, {}
	for _, fk in ipairs(sorted_keys(plan.flows or {})) do
		local flow = plan.flows[fk]
		for j, src in ipairs(flow.sources or {}) do
			local s = {kind = "flow", key = fk, class = class_of(fk), index = j,
				rate = src.rate or 0, ents = {},
				x = src.head and src.head.x, y = src.head and src.head.y}
			for _, c in ipairs(src.cells or {}) do
				local k = key(c.x, c.y)
				src_cell[k] = true
				local e = ctx.by_tile[k]
				if e then s.ents[#s.ents + 1] = e end
			end
			sources[#sources + 1] = s
		end
	end
	for _, e in ipairs(ctx.loaders) do
		local items, classes = loader_items(e), {}
		for name in pairs(items) do
			classes[mixed[name] and "@mixed" or name] = true
		end
		if next(classes) then
			sources[#sources + 1] = {kind = "loader", key = "loader", classes = classes,
				items = items, ents = {e}, x = e.position.x, y = e.position.y}
		end
	end
	for _, e in ipairs(ctx.sushi_row or {}) do
		sources[#sources + 1] = {kind = "script", key = "sushi",
			classes = {["@mixed"] = true}, items = copy(mixed), ents = {e},
			x = e.position.x, y = e.position.y}
	end
	return sources, src_cell
end

local function belts_analyse(summary, mixed, ctx, sliced)
	local plan = summary.plan or {}
	local by_tile, by_unit = ctx.by_tile, ctx.by_unit
	local limit = sliced and 512 or math.huge
	if not index_belts(ctx, limit) then return end
	if not ctx.sources then
		ctx.sources, ctx.src_cell = belt_sources(ctx, plan, mixed)
		if sliced and #ctx.belts > limit then return end
	end
	local sources, src_cell = ctx.sources, ctx.src_cell
	local function reachable(roots)
		local seen, q, qh = {}, {}, 1
		for _, e in ipairs(roots) do
			if not seen[e.unit_number] then
				seen[e.unit_number] = true
				q[#q + 1] = e
			end
		end
		while qh <= #q do
			local e = q[qh]
			qh = qh + 1
			for _, o in ipairs(ctx.next_belts[e.unit_number]) do
				if o.valid and by_unit[o.unit_number] and not seen[o.unit_number] then
					seen[o.unit_number] = true
					q[#q + 1] = o
				end
			end
		end
		return seen, #q
	end

	local labels, reached_by = ctx.labels, ctx.reached_by
	local work = 0
	for i = ctx.source, #sources do
		local s = sources[i]
		local seen, n = reachable(s.ents)
		work = work + n
		s.reach = seen
		local classes = s.classes or { [s.class] = true }
		for unit in pairs(seen) do
			local l = labels[unit]
			if not l then l = {} labels[unit] = l end
			for c in pairs(classes) do l[c] = true end
			-- Only endpoints need the identities of all contributing rows.
			if ctx.dead[unit] or ctx.voiders[unit] then
				local rb = reached_by[unit]
				if not rb then rb = {} reached_by[unit] = rb end
				rb[#rb + 1] = i
			end
		end
		ctx.source = i + 1
		if work >= 2 * limit then return end
	end

	local multi = {}
	-- A shared far belt carries one ingredient per lane. Its junction may
	-- have two flow labels. Check for mixed flows normally outside the junction.
	local junc_cell = {}
	for _, j in ipairs((summary.plan or {}).junctions or {}) do
		for _, c in ipairs(j.z or {}) do junc_cell[key(c.x, c.y)] = true end
		if j.far and j.far[1] and j.far_last then
			local y = j.far[1].y
			for x = j.far[1].x, j.far_last.x do
				junc_cell[key(x, y)] = true
			end
		end
		if j.a then junc_cell[key(j.a.x, j.a.y)] = true end
		if j.b then junc_cell[key(j.b.x, j.b.y)] = true end
	end
	for unit, l in pairs(labels) do
		if count(l) > 1 then
			local e = by_unit[unit]
			if not junc_cell[key(math.floor(e.position.x),
					math.floor(e.position.y))] then
				multi[#multi + 1] = { x = e.position.x, y = e.position.y,
					name = e.name, classes = sorted_keys(l) }
			end
		end
	end
	local function by_pos(a, b)
		if a.y ~= b.y then return a.y < b.y end
		return a.x < b.x
	end
	table.sort(multi, by_pos)

	local sink_at, feeds = {}, {}
	for si, sink in ipairs(plan.sinks or {}) do
		for _, c in ipairs(sink.cells or {}) do
			local k = key(c.x, c.y)
			sink_at[k] = sink_at[k] or {}
			table.insert(sink_at[k], si)
			local e = by_tile[k]
			if e then
				local id = e.unit_number
				feeds[id] = feeds[id] or {}
				feeds[id][sink.item] = true
			end
		end
	end
	local function sinks_on(e)
		local out = {}
		for _, k in ipairs(tiles_of(e)) do
			for _, si in ipairs(sink_at[k] or {}) do out[#out + 1] = si end
		end
		return out
	end
	local unfed = {}
	for si, sink in ipairs(plan.sinks or {}) do
		local class = class_of(sink.item)
		if class ~= "@drain" then
			local fed = false
			for _, c in ipairs(sink.cells or {}) do
				local e = by_tile[key(c.x, c.y)]
				if e and labels[e.unit_number] and labels[e.unit_number][class] then
					fed = true
					break
				end
			end
			if not fed then
				local c = (sink.cells or {})[1] or {}
				unfed[#unfed + 1] = { item = sink.item, x = c.x, y = c.y, sink = si,
					slot = sink.slot, blk = sink.blk }
			end
		end
	end

	local voiders = ctx.voiders
	local targets = ctx.targets or {}
	local drain_exit = {}
	if plan.drain_exit then
		local e = by_tile[key(plan.drain_exit.x, plan.drain_exit.y)]
		if e and ctx.dead[e.unit_number] then drain_exit[e.unit_number] = true end
	end
	for _, port in ipairs(plan.waste_ports or {}) do
		local e = by_tile[key(port.x, port.y)]
		if e and ctx.dead[e.unit_number] then drain_exit[e.unit_number] = true end
	end
	for _, sink in ipairs(plan.sinks or {}) do
		if class_of(sink.item) == "@drain" then
			local last = (sink.cells or {})[#(sink.cells or {})]
			local e = last and by_tile[key(last.x, last.y)]
			if e and ctx.dead[e.unit_number] then drain_exit[e.unit_number] = true end
		end
	end
	local dead_list = ctx.dead_list
	local exits, exit_of = {}, {}
	local function add_exit(e, kind)
		for c in pairs(labels[e.unit_number] or {}) do
			if targets[c] then
				local supply, nsrc, last_src = 0, 0, 0
				for _, i in ipairs(reached_by[e.unit_number] or {}) do
					local s = sources[i]
					if s.kind == "flow" and s.key == "item/" .. c then
						supply = supply + (s.rate or 0)
						nsrc = nsrc + 1
						last_src = math.max(last_src, i)
					end
				end
				local list = exits[c] or {}
				exits[c] = list
				list[#list + 1] = { e = e, x = e.position.x, y = e.position.y, kind = kind,
					supply = supply, sources = nsrc, last_src = last_src }
				exit_of[e.unit_number] = c
			end
		end
	end
	if not ctx.mine then
		for _, e in ipairs(dead_list) do
			if #sinks_on(e) == 0 and not drain_exit[e.unit_number] then add_exit(e, "dead-end") end
		end
		for _, e in pairs(voiders) do add_exit(e, "voider") end
	end

	-- the router's own bin rule; a compact plan bins at plan.bin_cap (the
	-- cap its rows were planned with, layout.bin_cap; invariant 5)
	local cap = (summary.plan and summary.plan.bin_cap)
		or (summary.belt_set or {}).items_per_sec or 15
	local trunks = {}
	for t in pairs(targets) do
		local supply = 0
		for _, s in ipairs(sources) do
			if s.kind == "flow" and s.key == "item/" .. t then supply = supply + (s.rate or 0) end
		end
		local flow = plan.flows and plan.flows["item/" .. t]
		trunks[t] = math.max(1, math.ceil(supply / (flow and flow.bin_cap or cap) - 1e-9))
	end

	local dead, counts = {}, {}
	for _, e in ipairs(dead_list) do
		local u = e.unit_number
		local kind
		local on = sinks_on(e)
		if ctx.mine then
			kind = "mine-exit"
		elseif drain_exit[u] then
			kind = "drain-exit"
		elseif #on > 0 then
			kind = "row-end"
			for _, si in ipairs(on) do
				if class_of(plan.sinks[si].item) == "@drain" then kind = "stray" end
			end
		elseif exit_of[u] then
			kind = "target-exit"
		else
			local is_src = false
			for _, k in ipairs(tiles_of(e)) do
				if src_cell[k] then is_src = true end
			end
			if is_src then
				kind = "parking"
			elseif not labels[u] then
				kind = "unreached"
			else
				local only_loader = true
				for _, i in ipairs(reached_by[u] or {}) do
					if sources[i].kind ~= "loader" then only_loader = false end
				end
				kind = only_loader and "loader-row-end" or "stray"
			end
		end
		counts[kind] = (counts[kind] or 0) + 1
		dead[#dead + 1] = { e = e, x = e.position.x, y = e.position.y, kind = kind,
			classes = sorted_keys(labels[u] or {}) }
	end
	table.sort(dead, by_pos)

	local orphans = {}
	if not ctx.mine then
		local supplied
		for id in pairs(ctx.routed) do
			if not labels[id] then
				-- An external port is also a root, even beyond a splitter or tunnel.
				if not supplied then
					local roots = {}
					for _, port in ipairs(plan.supply_ports or {}) do
						if port.type == "item" then
							local root = by_tile[key(port.x, port.y)]
							if root then roots[#roots + 1] = root end
						end
					end
					supplied = reachable(roots)
				end
				if not supplied[id] then
					local e = by_unit[id]
					orphans[#orphans + 1] = {x = e.position.x, y = e.position.y, name = e.name}
				end
			end
		end
	end
	table.sort(orphans, by_pos)

	local pickup_tiles = ctx.pickup_tiles or {}
	local stranded = {}
	for _, s in ipairs(sources) do
		local ok = false
		if s.kind == "flow" then
			for unit in pairs(s.reach) do
				if voiders[unit] or (exit_of[unit] and "item/" .. exit_of[unit] == s.key)
					or (feeds[unit] and feeds[unit][s.key]) then ok = true break end
			end
		elseif s.kind == "loader" and not s.classes["@mixed"] then
			for unit in pairs(s.reach) do
				for _, k in ipairs(tiles_of(by_unit[unit])) do
					if pickup_tiles[k] then ok = true break end
				end
				if ok then break end
			end
		else
			ok = true
		end
		if not ok and not ctx.mine then
			stranded[#stranded + 1] = { key = s.key, kind = s.kind, x = s.x, y = s.y,
				classes = s.classes and sorted_keys(s.classes) or { s.class } }
		end
	end

	local terminals, overruns = {}, {}
	for si, sink in ipairs(plan.sinks or {}) do
		local class = class_of(sink.item)
		local cells = sink.cells or {}
		local last = cells[#cells]
		local e = last and by_tile[key(last.x, last.y)]
		if class ~= "@drain" and not sink.item:match("^prime/") and e
				and not sink.junction then
			local term, steps, joins = e, 0, false
			while not ctx.dead[term.unit_number] and steps < 8 do
				local outs = ctx.next_belts[term.unit_number]
				local o = outs[1]
				if #outs ~= 1 or not (o.valid and by_unit[o.unit_number]) then
					joins = true
					break
				end
				local into_other = voiders[o.unit_number] ~= nil
				for _, k in ipairs(tiles_of(o)) do
					if src_cell[k] then into_other = true end
				end
				for _, sj in ipairs(sinks_on(o)) do
					if sj ~= si then into_other = true end
				end
				if into_other then
					joins = true
					break
				end
				term = o
				steps = steps + 1
			end
			if term ~= e or joins then
				overruns[#overruns + 1] = { item = sink.item, x = last.x, y = last.y,
					to_x = term.position.x, to_y = term.position.y, joins = joins or nil }
			end
			if not joins then
				terminals[#terminals + 1] = { e = term, x = term.position.x, y = term.position.y,
					kind = "row", sink = si, item = class, own = { [class] = true },
					runout = term ~= e or nil }
			end
		end
	end
	for _, d in ipairs(dead) do
		if d.kind == "loader-row-end" then
			local own = {}
			for _, i in ipairs(reached_by[d.e.unit_number] or {}) do
				for name in pairs(sources[i].items or {}) do own[name] = true end
			end
			local names = sorted_keys(own)
			terminals[#terminals + 1] = { e = d.e, x = d.x, y = d.y, kind = "loader-row",
				item = table.concat(names, "+"), own = own }
		end
	end

	return { labels = labels, by_tile = by_tile, by_unit = by_unit, sources = sources,
		next_belts = ctx.next_belts, multi = multi, unfed = unfed, dead = dead,
		dead_counts = counts, exits = exits, trunks = trunks,
		orphans = orphans, stranded = stranded, terminals = terminals,
		overruns = overruns, voiders = voiders, src_cell = src_cell, sink_at = sink_at }
end

local function allowed_sets(result, mixed)
	local fellows = {}
	for _, step in ipairs(result.steps or {}) do
		local out = step.item and step.item:match("^item/(.+)$")
		if out then
			local f = fellows[out] or {}
			fellows[out] = f
			if step.kind == "spoil" then
				if step.source_item then f[step.source_item] = true end
			elseif step.recipe and prototypes.recipe[step.recipe] then
				for _, p in pairs(prototypes.recipe[step.recipe].products) do
					if p.type == "item" and p.name ~= out then f[p.name] = true end
				end
			end
		end
	end
	local cache = {}
	local function allowed(class)
		if cache[class] then return cache[class] end
		local set
		if class == "@drain" then
			set = true
		elseif class == "@mixed" then
			set = {}
			for name in pairs(mixed or {}) do
				set[name] = true
				for _, s in ipairs(spoil_closure(name)) do set[s] = true end
			end
		else
			set = { [class] = true }
			for _, s in ipairs(spoil_closure(class)) do set[s] = true end
			for f in pairs(fellows[class] or {}) do
				set[f] = true
				for _, s in ipairs(spoil_closure(f)) do set[s] = true end
			end
		end
		cache[class] = set
		return set
	end
	return allowed
end

------------------------------------------------------------------- feeds

local HOLDER = {
	["transport-belt"] = "belt", ["underground-belt"] = "belt", ["splitter"] = "belt",
	["lane-splitter"] = "belt", ["loader"] = "belt", ["loader-1x1"] = "belt",
	["linked-belt"] = "belt",
	["container"] = "chest", ["infinity-container"] = "chest",
	["logistic-container"] = "chest",
	["assembling-machine"] = "machine", ["furnace"] = "machine", ["rocket-silo"] = "machine",
}

local function recipe_of(e)
	local ok, r = pcall(e.get_recipe)
	if ok and r then return r.prototype or r end
	local ok2, pr = pcall(function() return e.previous_recipe end)
	if ok2 and pr then
		local name = fname(pr) or (type(pr.name) == "string" and pr.name)
		return name and prototypes.recipe[name] or nil
	end
	return nil
end

local function inserter_filter(e)
	local ok, use = pcall(function() return e.use_filters end)
	if not (ok and use) then return nil end
	local mode = "whitelist"
	pcall(function() mode = e.inserter_filter_mode or "whitelist" end)
	local n = 0
	pcall(function() n = e.filter_slot_count end)
	local set = {}
	for i = 1, n do
		local okf, f = pcall(e.get_filter, i)
		local name = okf and fname(f) or nil
		if name then set[name] = true end
	end
	return { mode = mode, set = set }
end

local function pass_filter(items, filt)
	if not filt then return items end
	local out = {}
	for name in pairs(items) do
		local listed = filt.set[name] and true or false
		if (filt.mode == "blacklist") ~= listed then out[name] = true end
	end
	return out
end

local function chest_filters(e)
	local out = {}
	local ok, fs = pcall(function() return e.infinity_container_filters end)
	for _, f in ipairs(ok and fs or {}) do
		local n = fname(f)
		if n then out[n] = true end
	end
	return out
end

local function feeds_check(ctx, ents, net, allowed, state, sliced)
	local result = ctx.result
	-- Belt footprints already came from these same entities in check_a.
	local occ = net.by_tile
	local inserters, machines, chests, loaders = state.inserters, state.machines, state.chests, state.loaders
	local limit = sliced and 768 or math.huge
	local last = math.min(#ents, state.index + limit - 1)
	for i = state.index, last do
		local e = ents[i]
		local kind = e.type
		local role = HOLDER[kind]
		if role == "machine" or role == "chest" then
			local x0, y0, x1, y1 = box_tiles(e.bounding_box)
			for x = x0, x1 do
				for y = y0, y1 do occ[key(x, y)] = e end
			end
			local list = role == "machine" and machines or chests
			list[#list + 1] = e
		elseif LOADER[kind] and e.loader_type == "output" then
			loaders[#loaders + 1] = e
		elseif kind == "inserter" then
			inserters[#inserters + 1] = e
		end
	end
	state.index = last + 1
	if last < #ents then return end

	local step_of = {}
	for _, s in ipairs(result.steps or {}) do
		if s.recipe then step_of[s.recipe] = s end
	end
	local recipes = state.recipes
	local function fill(m, rp)
		local info = recipes[rp.name]
		if not info then
			local uses, makes = {}, {}
			for _, ing in pairs(rp.ingredients) do
				if ing.type == "item" then uses[ing.name] = "ingredient" end
			end
			for _, p in pairs(rp.products) do
				if p.type == "item" then makes[p.name] = true end
			end
			local st = step_of[rp.name]
			local fuel = st and st.fuel and st.fuel.name
			if fuel then uses[fuel] = uses[fuel] or "fuel" end
			info = {uses = uses, makes = with_closure(makes), fuel = fuel, recipe = rp}
			recipes[rp.name] = info
		end
		m.recipe, m.uses, m.makes, m.fuel = info.recipe, info.uses, info.makes, info.fuel
	end
	local mach, furnaces = state.mach, state.furnaces
	if not state.scanned then
		for _, e in ipairs(machines) do
			local rp = recipe_of(e)
			local m = { e = e, uses = {}, makes = {} }
			if rp then
				fill(m, rp)
			elseif e.type == "furnace" then
				furnaces[#furnaces + 1] = m
			end
			mach[e.unit_number] = m
		end
		state.scanned = true
	end
	-- A furnace takes its recipe from its first input, so a freshly stamped
	-- one has none (and no previous_recipe). It is resolved inside the item
	-- flow below, the way the game resolves it: the first of the plan's own
	-- recipes for that furnace (step order) whose item ingredients the
	-- inserters dropping into it can all deliver, preferring one made of its
	-- feed rows' own items over one made of a fellow byproduct riding along.
	-- A furnace that nothing feeds, or that is fed an item no plan recipe
	-- for it takes, stays unresolved, so its consumers still show as unfed
	-- (harness feeds.lua, the same rule)
	local recipes_for = {}
	for _, s in ipairs(result.steps or {}) do
		local rp = s.recipe and s.machine and prototypes.recipe[s.recipe]
		if rp then
			recipes_for[s.machine] = recipes_for[s.machine] or {}
			table.insert(recipes_for[s.machine], rp)
		end
	end

	local ins, pickup_at = state.ins, state.pickup_at
	local into, outof = state.into, state.outof
	for i = #ins + 1, math.min(#inserters, #ins + limit) do
		local e = inserters[i]
		local pp, dp, pos = e.pickup_position, e.drop_position, e.position
		local k = pp and tile_key(pp)
		local r = {e = e, x = pos.x, y = pos.y, pickup = k and occ[k],
			drop = dp and occ[tile_key(dp)], pickup_tile = k, filter = inserter_filter(e)}
		ins[i] = r
		if k then
			pickup_at[k] = pickup_at[k] or {}
			table.insert(pickup_at[k], r)
		end
		if r.drop and mach[r.drop.unit_number] then
			local u = r.drop.unit_number
			into[u] = into[u] or {}
			into[u][#into[u] + 1] = r
		end
		if r.pickup and mach[r.pickup.unit_number] then
			local u = r.pickup.unit_number
			outof[u] = outof[u] or {}
			outof[u][#outof[u] + 1] = r
		end
	end
	if #ins < #inserters then return end

	local carried, queue, qh = state.carried, state.queue, state.qh
	local function grow(e, items)
		local u = e.unit_number
		local c = carried[u]
		if not c then c = {} carried[u] = c end
		local grew = false
		for n in pairs(items) do
			if not c[n] then
				c[n] = true
				grew = true
			end
		end
		if grew and HOLDER[e.type] == "belt" then queue[#queue + 1] = e end
		return grew
	end
	local mixed = ctx.mixed or {}
	if not state.started then
		for _, port in ipairs(ctx.supply_ports or {}) do
			if port.type == "item" then
				local e = occ[key(port.x, port.y)]
				if e then grow(e, with_closure({[port.name]=true})) end
			end
		end
		for _, e in ipairs(loaders) do grow(e, with_closure(loader_items(e))) end
		for _, e in ipairs(chests) do
			if e.type == "infinity-container" then grow(e, with_closure(chest_filters(e))) end
		end
		for _, e in ipairs(ctx.sushi_row or {}) do grow(e, with_closure(mixed)) end
		state.started = true
	end
	local function offered(e)
		if not e then return {} end
		local m = mach[e.unit_number]
		if m then return m.makes end
		return carried[e.unit_number] or {}
	end
	local resolved = state.resolved or 0
	-- what a furnace's feed rows are FOR: the flow classes of the belts its
	-- inserters pick from (fellows and spoil results ride along but are not
	-- the row's own item), and what reaches the chests they pick from
	local function own_items(m)
		local own = {}
		for _, r in ipairs(into[m.e.unit_number] or {}) do
			local p = r.pickup
			if p and HOLDER[p.type] == "belt" then
				for c in pairs(net.labels[p.unit_number] or {}) do
					if type(c) == "string" and c:sub(1, 1) ~= "@" then own[c] = true end
				end
			elseif p and HOLDER[p.type] == "chest" then
				for n in pairs(carried[p.unit_number] or {}) do own[n] = true end
			end
		end
		return own
	end
	local function resolve_furnaces()
		local any = false
		for _, m in ipairs(furnaces) do
			if not m.recipe then
				local inflow = {}
				for _, r in ipairs(into[m.e.unit_number] or {}) do
					for n in pairs(r.moves or {}) do inflow[n] = true end
				end
				-- a recipe the feed rows' own items make first; only then one
				-- any deliverable item makes (a fellow byproduct riding along)
				local own = own_items(m)
				for pass = 1, 2 do
					local done = false
					for _, rp in ipairs(recipes_for[m.e.name] or {}) do
						local items, all = false, true
						for _, ing in pairs(rp.ingredients) do
							if ing.type == "item" then
								items = true
								if not inflow[ing.name] or (pass == 1 and not own[ing.name]) then
									all = false
								end
							end
						end
						if items and all then
							fill(m, rp)
							resolved = resolved + 1
							any = true
							done = true
							break
						end
					end
					if done then break end
				end
			end
		end
		return any
	end
	local sorters, bad_collectors = {}, {}
	for _, spec in ipairs(ctx.material_sorters or {}) do
		local e = occ[key(spec.x, spec.y)]
		local out = e and e.type == "splitter" and outputs(e) or {}
		local ok = #out == 2 and e.direction == defines.direction.east
			and e.splitter_output_priority == "right" and fname(e.splitter_filter) == spec.name
		local roles = {}
		if ok then
			for _, branch in ipairs(out) do
				local k = tile_key(branch.position)
				if k == key(spec.filtered.x, spec.filtered.y) then roles[branch.unit_number] = true
				elseif k == key(spec.main.x, spec.main.y) then roles[branch.unit_number] = false
				else ok = false end
			end
		end
		if ok then sorters[e.unit_number] = { item = spec.name, roles = roles }
		else bad_collectors[#bad_collectors + 1] = { x = spec.x, y = spec.y, item = spec.name } end
	end
	local guard, work = state.guard or 0, 0
	repeat
		while qh <= #queue do
			if work >= limit then
				state.qh, state.guard, state.resolved = qh, guard, resolved
				return
			end
			work = work + 1
			local e = queue[qh]
			qh = qh + 1
			local c = carried[e.unit_number]
			for _, o in ipairs(net.next_belts and net.next_belts[e.unit_number] or outputs(e)) do
				if o.valid and HOLDER[o.type] == "belt" and net.by_unit[o.unit_number] then
					local sorter = sorters[e.unit_number]
					if not sorter then grow(o, c)
					else
						local pass = {}
						for item in pairs(c) do
							if (item == sorter.item) == sorter.roles[o.unit_number] then pass[item] = true end
						end
						grow(o, pass)
					end
				end
			end
		end
		local any = false
		for _, r in ipairs(ins) do
			r.moves = pass_filter(offered(r.pickup), r.filter)
			if r.drop and HOLDER[r.drop.type] ~= "machine" then
				if grow(r.drop, with_closure(r.moves)) then any = true end
			end
		end
		if resolve_furnaces() then any = true end
		guard = guard + 1
	until not any or guard > 60

	local function hazard(name)
		local p = prototypes.item[name]
		local ok, t = pcall(function() return p.spoil_to_trigger_result end)
		return ok and t ~= nil
	end

	local g = { inserters = #ins, machines = #machines,
		unfed_ingredients = 0, unfed_at = {},
		foreign_drops = 0, foreign_drops_at = {},
		no_output = 0, no_output_at = {},
		bad_supplies = 0, bad_supplies_at = {},
		unliftable_ends = 0, unliftable_at = {},
		tap_steals = 0, tap_steals_at = {},
		terminals = #(net.terminals or {}), unresolved_machines = 0,
		furnaces_resolved = resolved }

	for _, e in ipairs(machines) do
		local m = mach[e.unit_number]
		if not m.recipe then
			g.unresolved_machines = g.unresolved_machines + 1
		else
			for item, role in pairs(m.uses) do
				local ok = false
				for _, r in ipairs(into[e.unit_number] or {}) do
					if r.moves[item] then ok = true break end
				end
				if not ok then
					g.unfed_ingredients = g.unfed_ingredients + 1
					push(g.unfed_at, { machine = e.name, recipe = m.recipe.name,
						x = e.position.x, y = e.position.y, item = item, role = role }, 10)
				end
			end
			for _, p in ipairs(m.recipe.products) do
				if p.type == "item" then
					local lifted = false
					for _, r in ipairs(outof[e.unit_number] or {}) do
						if r.drop and r.moves[p.name] then lifted = true break end
					end
					if not lifted then
						g.no_output = g.no_output + 1
						push(g.no_output_at, { machine = e.name, recipe = m.recipe.name,
							item = p.name, x = e.position.x, y = e.position.y }, 10)
					end
				end
			end
		end
	end

	for _, r in ipairs(ins) do
		local d = r.drop
		if d and HOLDER[d.type] == "belt" then
			local l = net.labels[d.unit_number]
			if l and next(l) then
				local any_set, sets = false, {}
				for c in pairs(l) do
					local s = allowed(c)
					if s == true then any_set = true else sets[#sets + 1] = s end
				end
				if not any_set then
					local bad = {}
					for item in pairs(r.moves) do
						local ok = false
						for _, s in ipairs(sets) do if s[item] then ok = true break end end
						if not ok then bad[#bad + 1] = item end
					end
					if #bad > 0 then
						table.sort(bad)
						g.foreign_drops = g.foreign_drops + 1
						push(g.foreign_drops_at, { x = r.x, y = r.y, items = bad }, 10)
					end
				end
			end
		end
	end

	local external = {}
	for k in pairs(result.missing or {}) do
		local n = k:match("^item/(.+)$")
		if n then external[n] = true end
	end
	local function used_by(r, item)
		if not r.moves[item] then return false end
		local d = r.drop
		if not d then return false end
		local m = mach[d.unit_number]
		if m then return m.uses[item] ~= nil end
		if HOLDER[d.type] == "belt" then
			local l = net.labels[d.unit_number] or {}
			for c in pairs(l) do
				local s = allowed(c)
				if s ~= true and s[item] then return true end
			end
			return false
		end
		return HOLDER[d.type] == "chest"
	end
	local function bad_supply(e, item, why)
		g.bad_supplies = g.bad_supplies + 1
		push(g.bad_supplies_at, { name = e.name, x = e.position.x, y = e.position.y,
			item = item, why = why }, 10)
	end
	for _, s in ipairs(net.sources or {}) do
		if s.kind == "loader" then
			local e = s.ents[1]
			for item in pairs(s.items or {}) do
				if not external[item] and not mixed[item] then
					bad_supply(e, item, "not an external item of the plan")
				else
					local ok = false
					for unit in pairs(s.reach) do
						local b = net.by_unit[unit]
						local x0, y0, x1, y1 = box_tiles(b.bounding_box)
						for x = x0, x1 do
							for y = y0, y1 do
								for _, r in ipairs(pickup_at[key(x, y)] or {}) do
									if used_by(r, item) then ok = true end
								end
							end
						end
						if ok then break end
					end
					if not ok then bad_supply(e, item, "nothing downstream uses it") end
				end
			end
		end
	end
	-- chests a loader pulls from (compact bus stubs: loader-1x1 +
	-- infinity chest behind it). The loader source above already checked
	-- that something downstream uses its items; the chest is its supply.
	local loader_fed = {}
	for _, s in ipairs(net.sources or {}) do
		if s.kind == "loader" then
			for _, le in ipairs(s.ents or {}) do
				-- loader_container reads nil for loader-1x1 (2.1): the
				-- container is the tile directly BEHIND the loader
				local d = le.direction
				local dx = (d == defines.direction.east and -1)
					or (d == defines.direction.west and 1) or 0
				local dy = (d == defines.direction.south and -1)
					or (d == defines.direction.north and 1) or 0
				loader_fed[math.floor(le.position.x + dx) .. ":"
					.. math.floor(le.position.y + dy)] = le
			end
		end
	end
	for _, e in ipairs(chests) do
		if e.type == "infinity-container"
				and loader_fed[math.floor(e.position.x) .. ":" .. math.floor(e.position.y)] then
			for item in pairs(chest_filters(e)) do
				if not external[item] then
					bad_supply(e, item, "not an external item of the plan")
				end
			end
		elseif e.type == "infinity-container" then
			for item in pairs(chest_filters(e)) do
				if not external[item] then
					bad_supply(e, item, "not an external item of the plan")
				else
					local ok, any = false, false
					for _, r in ipairs(ins) do
						if r.pickup == e then
							any = true
							if used_by(r, item) then ok = true end
						end
					end
					if not ok then
						bad_supply(e, item, any and "the machine it feeds does not use it"
							or "no inserter takes from it")
					end
				end
			end
		end
	end

	for _, t in ipairs(net.terminals or {}) do
		local e = t.e
		if e.valid then
			local arriving = carried[e.unit_number] or {}
			local lift = {}
			local all = false
			local x0, y0, x1, y1 = box_tiles(e.bounding_box)
			local here = {}
			for x = x0, x1 do
				for y = y0, y1 do
					for _, r in ipairs(pickup_at[key(x, y)] or {}) do here[#here + 1] = r end
				end
			end
			for _, r in ipairs(here) do
				local d = r.drop
				local m = d and mach[d.unit_number]
				local lifts
				if m then
					lifts = pass_filter(m.uses, r.filter)
				elseif d then
					if not r.filter then
						lifts = true
					elseif r.filter.mode == "whitelist" then
						lifts = copy(r.filter.set)
					else
						lifts = {}
						for item in pairs(arriving) do
							if not r.filter.set[item] then lifts[item] = true end
						end
					end
				end
				if lifts == true then
					all = true
				elseif type(lifts) == "table" then
					for item in pairs(lifts) do lift[item] = true end
				end
				if d and not m then
					if HOLDER[d.type] == "belt" then
						for own in pairs(t.own or {}) do
							if r.moves[own] and not hazard(own) then
								g.tap_steals = g.tap_steals + 1
								push(g.tap_steals_at, { x = r.x, y = r.y, item = own }, 10)
							end
						end
					end
				end
			end
			local stuck = {}
			if not all then
				for item in pairs(arriving) do
					if not lift[item] then stuck[#stuck + 1] = item end
				end
			end
			if #stuck > 0 then
				table.sort(stuck)
				g.unliftable_ends = g.unliftable_ends + 1
				push(g.unliftable_at, { x = t.x, y = t.y, row = t.item, kind = t.kind,
					runout = t.runout, items = stuck, pickups = #here }, 10)
			end
		end
	end

	g.pass = g.unfed_ingredients == 0 and g.foreign_drops == 0 and g.no_output == 0
		and g.bad_supplies == 0 and g.unliftable_ends == 0 and g.tap_steals == 0 and #bad_collectors == 0
	if #bad_collectors > 0 then g.bad_collectors, g.bad_collectors_at = #bad_collectors, bad_collectors end
	return g
end

------------------------------------------------------------- fluids (V9)

local function fluids_analyse(ents, ctx)
	local parent = {}
	local function find(k)
		parent[k] = parent[k] or k
		local r = k
		while parent[r] ~= r do r = parent[r] end
		while parent[k] ~= r do
			local n = parent[k]
			parent[k] = r
			k = n
		end
		return r
	end
	local function union(a, b)
		a, b = find(a), find(b)
		if a ~= b then parent[a] = b end
	end
	local function box_key(e, i)
		local ok, id = pcall(e.get_fluid_segment_id, i)
		if ok and id then return "s" .. id end
		return "b" .. e.unit_number .. ":" .. i
	end

	local decl = {}
	local ports_at, ports = {}, {}
	local function mark_port(port, fluid, role)
		local k = key(port.x, port.y)
		local entry = { fluid = fluid, role = role, port = port }
		local list = ports_at[k] or {}
		ports_at[k] = list
		list[#list + 1] = entry
		ports[#ports + 1] = entry
	end
	for _, port in ipairs(ctx.supply_ports or {}) do
		if port.type == "fluid" then mark_port(port, port.name, "external") end
	end
	for _, port in ipairs(ctx.fluid_exports or {}) do
		mark_port(port, port.fluid, "export")
	end
	local n_boxes, n_unconnected, n_player, unconnected_at = 0, 0, 0, {}
	local expected = ctx.material_fluids
	local overextended, overextended_at = {}, {}
	for _, e in ipairs(ents) do
		if (e.type == "pipe" or e.type == "pipe-to-ground")
			and e.status == defines.entity_status.pipeline_overextended and e.has_fluid_segment(1) then
			local id = e.get_fluid_segment_id(1)
			if id and not overextended[id] then
				overextended[id] = true
				push(overextended_at, { x = e.position.x, y = e.position.y }, 10)
			end
		end
		local okn, n = pcall(function() return e.fluids_count end)
		n = okn and n or 0
		if n > 0 then
			local rp = CRAFTER[e.type] and recipe_of(e) or nil
			local role_of = {}
			if rp then
				for _, ing in pairs(rp.ingredients) do
					if ing.type == "fluid" then role_of[ing.name] = "in" end
				end
				for _, p in pairs(rp.products) do
					if p.type == "fluid" then role_of[p.name] = role_of[p.name] and "both" or "out" end
				end
			end
			for i = 1, n do
				local k = box_key(e, i)
				find(k)
				local okc, conns = pcall(e.get_fluid_box_pipe_connections, i)
				local connected = false
				local segments = expected and rp and {} or nil
				for _, c in ipairs(okc and conns or {}) do
					if c.target and c.target.valid then
						connected = true
						local index = c.target_fluidbox_index or 1
						union(k, box_key(c.target, index))
						if segments and c.target.has_fluid_segment(index) then
							segments[c.target.get_fluid_segment_id(index)] = true
						end
					end
				end
				if e.type == "infinity-pipe" then
					local okf, f = pcall(e.get_infinity_pipe_filter)
					local name = okf and fname(f) or nil
					if name then
						-- An `at-most` infinity pipe removes fluid instead of supplying it.
						local void = f.mode == "at-most"
						decl[#decl + 1] = { key = k, fluid = name, role = void and "void" or "supply", e = e, i = i }
					end
				elseif rp then
					local okf, f = pcall(e.get_fluid_filter, i)
					local name = okf and fname(f) or nil
					if name and role_of[name] then
						n_boxes = n_boxes + 1
						local role = role_of[name]
						if role == "both" then
							local fb = e.get_fluid_box_prototype(i)
							local ty = fb and fb.production_type
							if ty == "input" then role = "in" end
							if ty == "output" then role = "out" end
						end
						decl[#decl + 1] = { key = k, fluid = name, role = role, e = e, i = i,
							recipe = segments and rp.name or nil, segments = segments }
						if not connected then
							local manual = ctx.real and ((role == "in" and not ctx.supply_ports
								and ctx.external[name]) or (role == "out" and ctx.junk[name]))
							if manual then
								n_player = n_player + 1
							else
								n_unconnected = n_unconnected + 1
								push(unconnected_at, { machine = e.name, x = e.position.x, y = e.position.y,
									fluid = name, box = i, role = role }, 10)
							end
						end
					end
				end
			end
			if e.type == "pipe" or e.type == "pipe-to-ground" then
				for _, d in ipairs(ports_at[tile_key(e.position)] or {}) do
					d.key, d.e, d.i = box_key(e, 1), e, 1
					decl[#decl + 1] = d
				end
			end
		end
	end

	local nets = {}
	for _, d in ipairs(decl) do
		local r = find(d.key)
		local nt = nets[r] or { fluids = {}, decl = {}, at = { x = d.e.position.x, y = d.e.position.y } }
		nets[r] = nt
		local f = nt.fluids[d.fluid] or {}
		nt.fluids[d.fluid] = f
		local roles = d.role == "both" and { "in", "out" } or { d.role }
		for _, role in ipairs(roles) do f[role] = (f[role] or 0) + 1 end
		nt.decl[#nt.decl + 1] = d
		d.net = r
	end

	local g = { boxes = n_boxes, networks = count(nets), player_plumbed = n_player,
		unconnected = n_unconnected, unconnected_at = unconnected_at,
		mixed = 0, mixed_at = {}, unsupplied = 0, unsupplied_at = {},
		undrained = 0, undrained_at = {}, product_supplied = 0, product_supplied_at = {},
		bad_ports = 0, bad_ports_at = {},
		overextended = count(overextended), overextended_at = overextended_at }
	for _, nt in pairs(nets) do
		if count(nt.fluids) > 1 then
			g.mixed = g.mixed + 1
			push(g.mixed_at, { x = nt.at.x, y = nt.at.y, fluids = sorted_keys(nt.fluids) }, 10)
		end
	end
	if expected then
		local actual = {}
		for _, d in ipairs(decl) do
			local spec = expected[d.fluid]
			if spec then
				local n = actual[d.fluid]
				if not n then
					n = { input = {}, output = {}, segments = {}, other = false }
					actual[d.fluid] = n
				end
				local role = d.role == "in" and "input" or d.role == "out" and "output"
				if not role or not d.recipe or not spec[role][d.recipe]
					or not d.segments or not next(d.segments) then
					n.other = true
				else
					n[role][d.recipe] = true
					for id in pairs(d.segments) do n.segments[id] = true end
				end
			end
		end
		g.shared_mismatch, g.shared_mismatch_at = 0, {}
		for _, fluid in ipairs(sorted_keys(expected)) do
			local spec, n = expected[fluid], actual[fluid]
			local bad = not n or n.other or count(n.segments) ~= 1
			if n and not bad then
				local id = next(n.segments)
				bad = overextended[id]
					or count(n.input) ~= count(spec.input) or count(n.output) ~= count(spec.output)
			end
			if bad then
				g.shared_mismatch = g.shared_mismatch + 1
				push(g.shared_mismatch_at, { fluid = fluid, reason = "pipes do not form one usable segment for the booked recipes" }, 10)
			end
		end
	end
	local seen_ps = {}
	for _, d in ipairs(decl) do
		local f = nets[d.net].fluids[d.fluid]
		local where = { machine = d.e.name, x = d.e.position.x, y = d.e.position.y,
			fluid = d.fluid, box = d.i }
		if d.role == "in" or d.role == "both" then
			local supplied = f.supply or f.external or (f.out or 0) > ((d.role == "both") and 1 or 0)
			if not supplied and not (ctx.real and not ctx.supply_ports and ctx.external[d.fluid]) then
				g.unsupplied = g.unsupplied + 1
				push(g.unsupplied_at, where, 10)
			end
		end
		if d.role == "out" or d.role == "both" then
			local drained = (f.void or 0) > 0 or (f["in"] or 0) > ((d.role == "both") and 1 or 0)
			local player = ctx.real and (ctx.junk[d.fluid] or (ctx.target[d.fluid] and not ctx.exported[d.fluid]))
			if not drained and not player and not f.export then
				g.undrained = g.undrained + 1
				push(g.undrained_at, where, 10)
			end
		end
		if d.role == "supply" and (f.out or 0) > 0 and not seen_ps[d.net .. d.fluid] then
			seen_ps[d.net .. d.fluid] = true
			g.product_supplied = g.product_supplied + 1
			push(g.product_supplied_at, { x = d.e.position.x, y = d.e.position.y, fluid = d.fluid }, 10)
		end
	end
	for _, d in ipairs(ports) do
		local f = d.net and nets[d.net].fluids[d.fluid]
		if not f or not f[d.role == "external" and "in" or "out"] then
			g.bad_ports = g.bad_ports + 1
			push(g.bad_ports_at, { x = d.port.x, y = d.port.y, fluid = d.fluid, role = d.role }, 10)
		end
	end
	return g
end

-------------------------------------------------------------- power (V10)

local is_consumer = protos.is_consumer

local function pole_stats(e)
	local ok_s, supply = pcall(function() return e.prototype.get_supply_area_distance() end)
	local ok_w, reach = pcall(function() return e.prototype.get_max_wire_distance() end)
	return math.floor(ok_s and supply or 3), (ok_w and reach or 9)
end

-- V11: would a prune with EVERY electric consumer counted as useful still
-- remove poles? (harness static.lua pole_economy)
local function pole_economy(poles, consumers)
	local P = {}
	for i, e in ipairs(poles) do
		local supply, reach = pole_stats(e)
		P[i] = { x = math.floor(e.position.x), y = math.floor(e.position.y),
			supply = supply, reach = reach }
	end
	local boxes = {}
	for i, e in ipairs(consumers) do
		local x0, y0, x1, y1 = box_tiles(e.bounding_box)
		boxes[i] = {x0=x0, y0=y0, x1=x1, y1=y1}
	end
	local _, serves = protos.pole_coverage(P, boxes)
	local useful, adj = {}, nil
	for i, served in ipairs(serves) do
		if served[1] then useful[i] = true end
	end
	local alive = {}
	for i in ipairs(P) do alive[i] = true end
	local function one_grid()
		local start
		for i in ipairs(P) do
			if alive[i] and useful[i] then start = i break end
		end
		if not start then return true end
		adj = adj or protos.pole_graph(P)
		local seen, q = { [start] = true }, { start }
		while #q > 0 do
			for _, j in ipairs(adj[table.remove(q)]) do
				if alive[j] and not seen[j] then
					seen[j] = true
					q[#q + 1] = j
				end
			end
		end
		for i in ipairs(P) do
			if alive[i] and useful[i] and not seen[i] then return false end
		end
		return true
	end
	local removable, relays = {}, 0
	for i, p in ipairs(P) do
		if not useful[i] then
			alive[i] = false
			if one_grid() then
				removable[#removable + 1] = { x = p.x + 0.5, y = p.y + 0.5 }
			else
				alive[i] = true
				relays = relays + 1
			end
		end
	end
	return { poles = #P, useful = count(useful), relays = relays,
		removable = #removable, removable_at = removable }
end

------------------------------------------------------------- the checker

local function failure(list, group, counter, n, at)
	list[#list + 1] = { group = group, counter = counter, n = n, at = at }
end

-- verify.check(a) runs its three parts at once. The compact job (scripts/
-- compact.lua) runs them in three slices: check_a (plan,
-- route, belts) returns vs (its groups, the belt network), check_f (feeds)
-- adds its group, check_b (geometry, power, fluids, compact, the verdict)
-- returns the report. The build stands unchanged between checks; vs keeps
-- plain data and LuaEntity references in storage.
function verify.check(a)
	local vs = verify.check_a(a)
	verify.check_f(a, vs)
	return verify.check_b(a, vs)
end

-- electric consumers of a list of entities: is_consumer depends on the
-- prototype only, so it runs once per entity name
local function classify(ents)
	local belts, poles, consumers, crafters = {}, {}, {}, {}
	local consumer_of = {}
	for _, e in ipairs(ents) do
		if BELTISH[e.type] then belts[#belts + 1] = e end
		if e.type == "electric-pole" then poles[#poles + 1] = e end
		local c = consumer_of[e.name]
		if c == nil then
			c = is_consumer(e)
			consumer_of[e.name] = c
		end
		if c then consumers[#consumers + 1] = e end
		if CRAFTER[e.type] then crafters[#crafters + 1] = e end
	end
	return belts, poles, consumers, crafters
end

local scan_ents = protos.scan_ents

local function real_build(a)
	if a.real ~= nil then return a.real end
	return (a.built.plan and a.built.plan.supply_ports ~= nil)
		or prototypes.entity["ee-infinity-loader"] == nil
end

local function begin_belt_check(a)
	local s, psurf, built = a.surface, a.plan_surface, a.built
	local area = built.area
	local gp = built.gp
	-- the config the build ran in: no EE loader prototype = the real game
	-- (the harness: no EditorExtensions). Not built.loader: drill fields
	-- never set it, which made every sandbox mining plan "real"
	local real = real_build(a)
	local result = a.result or {}
	local plan = built.plan or {}
	local mixed = name_set(built.mixed)

	local ents = scan_ents(s, area)
	local groups = {}

	local belts, pickup_tiles = {}, {}
	for _, e in ipairs(ents) do
		local kind = e.type
		if BELTISH[kind] then belts[#belts + 1] = e
		elseif kind == "inserter" and e.pickup_position then pickup_tiles[tile_key(e.pickup_position)] = true end
	end

	-- the real-game sushi loop's top row (harness static.lua): east-facing
	-- stamped belts on the first row below the top channel
	local sushi_row
	if real and next(mixed) then
		local top = (built.geometry and built.geometry.top) or 2
		local ytop = math.floor(area.left_top.y) + top
		local stamped = {}
		for _, c in ipairs(plan.blocked or {}) do stamped[key(c.x, c.y)] = true end
		sushi_row = {}
		for _, e in ipairs(belts) do
			if e.type == "transport-belt" and math.floor(e.position.y) == ytop
				and e.direction == defines.direction.east
				and stamped[tile_key(e.position)] then
				sushi_row[#sushi_row + 1] = e
			end
		end
		table.sort(sushi_row, function(p, q) return p.position.x < q.position.x end)
	end

	-- plan (V1, V3) -------------------------------------------------------
	local n_fail_real, fail_at = 0, {}
	for _, f in ipairs(built.failures or {}) do
		-- real game: the layout calls place(nil) for EE-only prototypes
		-- (infinity pipes): expected, counted apart
		if not (f.name == nil and real) then
			n_fail_real = n_fail_real + 1
			push(fail_at, { name = f.name, x = f.x, y = f.y, error = f.error }, 10)
		end
	end
	local overloaded, overloaded_at = 0, {}
	for _, step in ipairs(result.steps or {}) do
		local cap
		if step.kind == "mine" then
			cap = (step.count or 0) * (step.per_drill or 0)
		elseif step.kind ~= "spoil" and not step.seeder and step.recipe and step.machine then
			local r = prototypes.recipe[step.recipe]
			local m = prototypes.entity[step.machine]
			local speed = m and protos.machine_speed(m, psurf and psurf.global_effect)
			if r and speed and r.energy and r.energy > 0 then
				cap = (step.count or 0) * speed / r.energy
			end
		end
		local need = step.crafts_per_sec or 0
		if cap and need > cap * (1 + 1e-6) + 1e-9 then
			overloaded = overloaded + 1
			push(overloaded_at, { recipe = step.recipe, count = step.count }, 10)
		end
	end
	local g_plan = {
		failed = plan.failed or (built.field and built.field.failed) or 0,
		failed_unexpected = n_fail_real, failures_at = fail_at,
		overflow = plan.overflow or 0,
		skipped_fluids = plan.skipped_fluids or 0,
		skipped_ingredients = plan.skipped_ingredients or 0,
		unconverged = result.unconverged and true or false,
		overloaded_steps = overloaded, overloaded_at = overloaded_at,
	}
	g_plan.pass = g_plan.failed_unexpected == 0 and g_plan.overflow == 0
		and g_plan.skipped_fluids == 0 and g_plan.skipped_ingredients == 0
		and not g_plan.unconverged and overloaded == 0
	groups.plan = g_plan

	-- route (V4, V8) ------------------------------------------------------
	local routes = built.routes or { unrouted = {}, unmerged = 0, lane_overloads = 0 }
	local pipes_r = built.pipes or { unpiped = {} }
	local g_route = {
		total = routes.total or 0, routed = routes.routed or 0,
		unrouted = #(routes.unrouted or {}), unrouted_items = routes.unrouted or {},
		unmerged = routes.unmerged or 0,
		lane_overloads = routes.lane_overloads or 0,
		build_failed = routes.build_failed or 0,
		unpiped = #(pipes_r.unpiped or {}), unpiped_fluids = pipes_r.unpiped or {},
		failed_sinks = routes.failed_sinks, unmerged_items = routes.unmerged_items,
	}
	g_route.pass = g_route.unrouted == 0 and g_route.unmerged == 0
		and g_route.lane_overloads == 0 and g_route.unpiped == 0
	groups.route = g_route

	-- belts (V6) ----------------------------------------------------------
	local blocked = {}
	for _, c in ipairs(plan.blocked or {}) do blocked[key(c.x, c.y)] = true end
	local target_items = {}
	for _, t in ipairs(a.targets or {}) do
		if (t.kind or "item") ~= "fluid" and t.name then target_items[t.name] = true end
	end
	return {groups = groups, real = real, sushi_row = sushi_row, ents = ents,
		progress_belts = {targets = target_items, blocked = blocked, mine = built.mine,
			sushi_row = sushi_row, pickup_tiles = pickup_tiles, belts = belts, mixed = mixed,
			by_tile = {}, by_unit = {}, next_belts = {}, loaders = {}, voiders = {}, dead_list = {},
			dead = {}, routed = {}, labels = {}, reached_by = {}, index = 1, source = 1}}
end

function verify.check_a(a, vs, sliced)
	local built = a.built
	local plan = built.plan or {}
	vs = vs or begin_belt_check(a)
	local ctx = vs.progress_belts
	local target_items = ctx.targets
	local net = belts_analyse(built, ctx.mixed, ctx, sliced)
	if not net then return vs end
	local stray = {}
	for _, d in ipairs(net.dead) do
		if d.kind == "stray" then stray[#stray + 1] = { x = d.x, y = d.y, classes = d.classes } end
	end
	local extra, no_exit = 0, {}
	for t in pairs(target_items) do
		local n = #(net.exits[t] or {})
		if not built.mine then
			if n > (net.trunks[t] or 1) then extra = extra + n - (net.trunks[t] or 1) end
			local has_src = false
			for _, src in ipairs(net.sources) do
				if src.kind == "flow" and src.key == "item/" .. t then has_src = true end
			end
			if n == 0 and has_src then no_exit[#no_exit + 1] = t end
		end
	end
	table.sort(no_exit)
	local function first(list, n)
		local out = {}
		for i = 1, math.min(n or 10, #list) do out[i] = list[i] end
		return out
	end
	local g_belts = {
		sinks_unfed = #net.unfed, sinks_unfed_at = first(net.unfed),
		joined_flows = #net.multi, joined_flows_at = first(net.multi),
		stray_dead_ends = #stray, stray_dead_ends_at = first(stray),
		orphans = #net.orphans, orphans_at = first(net.orphans),
		stranded_sources = #net.stranded, stranded_at = first(net.stranded),
		row_overruns = #net.overruns, row_overruns_at = first(net.overruns),
		extra_exits = extra, targets_without_exit = no_exit,
		rate_outlet_issues = plan.rate_outlet_issues or 0,
		dead_ends = net.dead_counts,
	}
	g_belts.pass = g_belts.sinks_unfed == 0 and g_belts.joined_flows == 0
		and g_belts.stray_dead_ends == 0 and g_belts.orphans == 0
		and g_belts.stranded_sources == 0 and g_belts.row_overruns == 0
		and extra == 0 and #no_exit == 0 and g_belts.rate_outlet_issues == 0
	vs.groups.belts = g_belts
	vs.net, vs.progress_belts = net, nil
	return vs
end

-- feeds (check_a's belt network)
function verify.check_f(a, vs, sliced)
	local built = a.built
	local result = a.result or {}
	local mixed = name_set(built.mixed)
	local ents = vs.ents or scan_ents(a.surface, built.area)
	local allowed = allowed_sets(result, mixed)
	vs.progress_feeds = vs.progress_feeds or {index = 1, inserters = {}, machines = {}, chests = {}, loaders = {},
		recipes = {}, mach = {}, furnaces = {}, ins = {}, pickup_at = {}, into = {}, outof = {},
		carried = {}, queue = {}, qh = 1}
	vs.groups.feeds = feeds_check({ result = result, mixed = mixed,
		sushi_row = vs.sushi_row, supply_ports = built.plan.supply_ports,
		material_sorters = built.plan.material_sorters }, ents, vs.net, allowed, vs.progress_feeds, sliced)
	if not vs.groups.feeds then return end
	vs.net, vs.sushi_row, vs.progress_feeds = nil, nil, nil
	return vs
end

-- Check what the placed belt network delivers, even when the planned
-- trunks can cover demand. A splitter divides its incoming rate equally
-- when both branches want it, and sends unused capacity to the other side.
--
-- Each sink takes what it needs before forwarding the rest. Treat the other
-- branch as fully demanding its share. This conservative estimate can
-- reject a layout that has enough additional supply downstream. Skip
-- cycles and flows whose external or untracked sources make the delivered
-- rate uncertain. Return `{ short, short_at, cyclic }`.
verify.FLOW_TOL = 0.05
local function flow_deliver(belts, plan, tol, missing)
	local by_tile, by_unit = {}, {}
	for _, e in ipairs(belts) do
		if e.unit_number then
			by_unit[e.unit_number] = e
			for _, k in ipairs(tiles_of(e)) do by_tile[k] = e end
		end
	end
	local outs_c = {}
	local function outs(e)
		local u = e.unit_number
		local o = outs_c[u]
		if not o then
			o = {}
			for _, n in ipairs(outputs(e)) do
				if n.unit_number and by_unit[n.unit_number] then o[#o + 1] = n end
			end
			outs_c[u] = o
		end
		return o
	end
	local res = { short = 0, short_at = {}, cyclic = {} }
	local function shortage(row)
		res.short = res.short + 1
		push(res.short_at, row, 10)
	end
	for _, fk in ipairs(sorted_keys(plan.material_items or {})) do
		if not (plan.flows and plan.flows[fk]) then
			shortage({ item = fk, reason = "missing-material-network" })
		end
	end
	for _, fk in ipairs(sorted_keys(plan.flows or {})) do
		-- an item with ANY external supply (result.missing: input chests or
		-- loaders the planner adds) is not judged: those feeds are not flow
		-- sources here, so its sinks would read short (uranium-238 beside
		-- reprocessing output: kovarex rows read 1/4..9/10 delivered)
		-- A co-product supplement is recorded as a rated, real belt source.
		-- Unlike legacy outside-loader flows, its whole network is checkable.
		if fk:match("^item/") and (not (missing and missing[fk])
			or (plan.material_items and plan.material_items[fk])) then
			-- a source row's whole rate enters at its most UPSTREAM cell
			-- (resolved after the topological sort below): spreading it
			-- over the row's cells starved any sink that shares the row's
			-- belt downstream of part of it (gleba bioflux/biosulfur rows
			-- read 3/7 delivered on layouts that run fine live). The
			-- check is about branch topology, so the row is one injection
			local inject, dem, start, srcs = {}, {}, {}, {}
			for _, src in ipairs(plan.flows[fk].sources or {}) do
				local es = {}
				for _, c in ipairs(src.cells or {}) do
					local e = by_tile[key(c.x, c.y)]
					if e then es[#es + 1] = e end
				end
				if #es > 0 then
					srcs[#srcs + 1] = { es = es, rate = src.rate or 0 }
					for _, e in ipairs(es) do start[#start + 1] = e end
				end
			end
			local sinks = {}
			for i, sk in ipairs(plan.sinks or {}) do
				if sk.item == fk and not sk.passive and (sk.rate or 0) > 0 then
					local es, seen = {}, {}
					for _, c in ipairs(sk.cells or {}) do
						local e = by_tile[key(c.x, c.y)]
						if e and not seen[e.unit_number] then
							seen[e.unit_number] = true
							es[#es + 1] = e
						end
					end
					if #es > 0 then
						local r = sk.rate / #es
						for _, e in ipairs(es) do
							local u = e.unit_number
							dem[u] = (dem[u] or 0) + r
						end
						sinks[#sinks + 1] = { i = i, sk = sk, es = es, share = r }
					end
				end
			end
			-- reachable subgraph in post-order (children first); meeting a
			-- grey node again = a cycle: the item is not judged here
			local order, state, cyc = {}, {}, false
			for _, s0 in ipairs(start) do
				if not state[s0.unit_number] then
					state[s0.unit_number] = 1
					local stack = { { e = s0, i = 0 } }
					while #stack > 0 do
						local top = stack[#stack]
						top.i = top.i + 1
						local n = outs(top.e)[top.i]
						if n then
							local st = state[n.unit_number]
							if st == 1 then
								cyc = true
							elseif not st then
								state[n.unit_number] = 1
								stack[#stack + 1] = { e = n, i = 0 }
							end
						else
							state[top.e.unit_number] = 2
							order[#order + 1] = top.e
							stack[#stack] = nil
						end
					end
				end
			end
			-- supply V15 cannot see: registered source rows short of the
			-- registered sink demand means part of the item arrives by a
			-- path that is no flow source here (kovarex returns 2 U-238 a
			-- craft through its sorted mixed output row: reprocessing's
			-- 3/s alone read 5/s of kovarex demand as starved) - not judged
			local s_tot, d_tot = 0, 0
			for _, sr in ipairs(srcs) do s_tot = s_tot + sr.rate end
			for _, sk in ipairs(sinks) do d_tot = d_tot + sk.sk.rate end
			local blind = s_tot < d_tot * (1 - tol) - 1e-9
			if blind then res.blind = (res.blind or 0) + 1 end
			if cyc then res.cyclic[#res.cyclic + 1] = fk end
			local material = plan.material_items and plan.material_items[fk]
			local expected = material and ((material.internal or 0) + (material.external or 0))
			-- A ledger-backed stream has no untracked source. Missing
			-- sockets, invisible feed or cycles must fail verification
			-- instead of taking the legacy "not judged" escape hatch.
			local mismatch = expected and (math.abs(s_tot - expected) > 1e-7
				or math.abs(d_tot - expected) > 1e-7)
			if material and (cyc or mismatch or blind) then
				shortage({ item = fk, reason = cyc and "cyclic-material-network" or "material-network-rates",
					demand = round(d_tot, 3), delivered = round(s_tot, 3), expected = expected })
			elseif not cyc and #sinks > 0 and not blind then
				-- post-order index: upstream entities sit LATER in it
				local pos = {}
				for j, e in ipairs(order) do pos[e.unit_number] = j end
				for _, s in ipairs(srcs) do
					local best = s.es[1]
					for _, e in ipairs(s.es) do
						if (pos[e.unit_number] or 0) > (pos[best.unit_number] or 0) then
							best = e
						end
					end
					local u = best.unit_number
					inject[u] = (inject[u] or 0) + s.rate
				end
				local D = {}
				for _, e in ipairs(order) do
					local u = e.unit_number
					local d = dem[u] or 0
					for _, n in ipairs(outs(e)) do d = d + (D[n.unit_number] or 0) end
					D[u] = d
				end
				local inflow, got = {}, {}
				for j = #order, 1, -1 do
					local e = order[j]
					local u = e.unit_number
					local f = (inflow[u] or 0) + (inject[u] or 0)
					local take = math.min(dem[u] or 0, f)
					got[u] = take
					f = f - take
					local os = outs(e)
					if #os == 1 then
						local v = os[1].unit_number
						inflow[v] = (inflow[v] or 0) + f
					elseif #os >= 2 then
						local va, vb = os[1].unit_number, os[2].unit_number
						local da, db = D[va] or 0, D[vb] or 0
						local xa = math.min(da, math.max(f / 2, f - db))
						local xb = math.min(db, f - xa)
						inflow[va] = (inflow[va] or 0) + xa
						inflow[vb] = (inflow[vb] or 0) + xb
					end
				end
				for _, s in ipairs(sinks) do
					local reached, del = false, 0
					for _, e in ipairs(s.es) do
						local u = e.unit_number
						if state[u] then reached = true end
						local d = dem[u] or 0
						if d > 0 then del = del + s.share * (got[u] or 0) / d end
					end
					if (reached or material) and del < s.sk.rate * (1 - tol) - 1e-9 then
						local c = s.sk.cells[1]
						shortage({ item = fk, sink = s.i,
							x = c and c.x, y = c and c.y,
							demand = round(s.sk.rate, 3), delivered = round(del, 3) })
					end
				end
			end
		end
	end
	return res
end

-- The slow audits share one fixed view of a candidate and advance between ticks.
local B = {}

function B.scan(a, vs)
	local ents = vs.ents or scan_ents(a.surface, a.built.area)
	vs.ents = nil
	local belts, poles, consumers, crafters = classify(ents)
	vs.b = {ents = ents, belts = belts, poles = poles, consumers = consumers, crafters = crafters}
	return "geometry"
end

function B.geometry(a, vs)
	local s, psurf, area = a.surface, a.plan_surface, a.built.area
	local ents, groups = vs.b.ents, vs.groups
	-- geometry (V12) ------------------------------------------------------
	local occ, overlaps = {}, {}
	local n_overlap = 0
	for _, e in ipairs(ents) do
		local x0, y0, x1, y1 = box_tiles(e.bounding_box)
		for x = x0, x1 do
			for y = y0, y1 do
				local k = key(x, y)
				local other = occ[k]
				if other then
					n_overlap = n_overlap + 1
					push(overlaps, { x = x, y = y, a = other.name, b = e.name }, 10)
				else
					occ[k] = e
				end
			end
		end
	end
	local outside, n_outside = {}, 0
	local ax0, ay0 = area.left_top.x, area.left_top.y
	local ax1, ay1 = area.right_bottom.x, area.right_bottom.y
	local unplaceable, n_unplaceable = {}, 0
	-- what the build created (a.created), else everything in the scan box
	-- (the harness scans its whole lab, which holds this case only)
	local scan = a.created
	if not scan then scan = s.find_entities_filtered{ area = verify.scan_box(area) } end
	-- surface conditions belong to the prototype: judged once per name
	local unplaceable_by = {}
	local function unplaceable_of(e)
		local v = unplaceable_by[e.name]
		if v == nil then
			v = false
			local ok, conds = pcall(function() return e.prototype.surface_conditions end)
			if ok and conds and psurf then
				local good, c = protos.conditions_ok(conds, psurf)
				if not good then v = { property = assert(c).property } end
			end
			unplaceable_by[e.name] = v
		end
		return v
	end
	for _, e in pairs(scan) do
		if e.valid and not IGNORED[e.type] then
			local bb = e.bounding_box
			if bb.left_top.x < ax0 - 0.01 or bb.left_top.y < ay0 - 0.01
				or bb.right_bottom.x > ax1 + 0.01 or bb.right_bottom.y > ay1 + 0.01 then
				n_outside = n_outside + 1
				push(outside, { name = e.name, x = e.position.x, y = e.position.y }, 10)
			end
			local bad = unplaceable_of(e)
			if bad then
				n_unplaceable = n_unplaceable + 1
				push(unplaceable, { name = e.name, property = bad.property,
					x = e.position.x, y = e.position.y }, 10)
			end
		end
	end
	local g_geo = { overlaps = n_overlap, overlaps_at = overlaps,
		outside = n_outside, outside_at = outside,
		unplaceable = n_unplaceable, unplaceable_at = unplaceable }
	g_geo.pass = n_overlap == 0 and n_outside == 0 and n_unplaceable == 0
	groups.geometry = g_geo

	return "power"
end

function B.power(a, vs)
	local s, gp, groups = a.surface, a.built.gp, vs.groups
	local poles, consumers = vs.b.poles, vs.b.consumers
	-- power (V10, V11) ----------------------------------------------------
	local g_pow = { poles = #poles, consumers = #consumers, global_power = gp and true or false }
	if gp then
		-- zero poles is the contract (invariant 20). "Every consumer is
		-- connected" can only be judged where a global electric network
		-- exists: the harness's platform lab has one (like the platform the
		-- blueprint is for); the GUI's scratch lab never does, and there no
		-- pole-less consumer can have a network id
		local has_net = false
		pcall(function() has_net = s.has_global_electric_network and true or false end)
		local unconnected = 0
		if has_net then
			for _, e in ipairs(consumers) do
				if not e.electric_network_id then unconnected = unconnected + 1 end
			end
		end
		g_pow.unconnected = unconnected
		g_pow.network_checked = has_net
		g_pow.pass = #poles == 0 and unconnected == 0
	else
		local nets, unconnected, where = {}, 0, {}
		for _, e in ipairs(consumers) do
			local id = e.electric_network_id
			if not id then
				unconnected = unconnected + 1
				push(where, { name = e.name, x = e.position.x, y = e.position.y }, 10)
			else
				nets[id] = (nets[id] or 0) + 1
			end
		end
		local pole_nets = {}
		for _, p in ipairs(poles) do
			if p.electric_network_id then pole_nets[p.electric_network_id] = true end
		end
		local econ = pole_economy(poles, consumers)
		g_pow.unconnected = unconnected
		g_pow.unconnected_at = where
		g_pow.consumer_networks = count(nets)
		g_pow.pole_networks = count(pole_nets)
		g_pow.pole_economy = econ
		g_pow.pass = unconnected == 0 and count(nets) <= 1
			and count(pole_nets) <= 1 and econ.removable == 0
	end
	groups.power = g_pow

	return "fluids"
end

function verify.check_fluids(a, ents)
	local result, built = a.result or {}, a.built
	local plan = built.plan or {}
	-- fluids (V8 piper, V9) -------------------------------------------------
	local external_fluid = {}
	for k in pairs(result.missing or {}) do
		local f = k:match("^fluid/(.+)$")
		if f then external_fluid[f] = true end
	end
	local consumed_fluid = {}
	for _, step in ipairs(result.steps or {}) do
		local r = step.recipe and prototypes.recipe[step.recipe]
		if r then
			for _, ing in pairs(r.ingredients) do
				if ing.type == "fluid" then consumed_fluid[ing.name] = true end
			end
		end
	end
	local target_fluid = {}
	for _, t in ipairs(a.targets or {}) do
		if t.kind == "fluid" and t.name then target_fluid[t.name] = true end
	end
	local junk_fluid = {}
	for _, step in ipairs(result.steps or {}) do
		local r = step.recipe and prototypes.recipe[step.recipe]
		if r and step.kind ~= "spoil" then
			for _, p in pairs(r.products) do
				if p.type == "fluid" and not consumed_fluid[p.name] and not target_fluid[p.name] then
					junk_fluid[p.name] = true
				end
			end
		end
	end
	local exported = {}
	for _, port in ipairs(plan.fluid_exports or {}) do exported[port.fluid] = true end
	local g = fluids_analyse(ents or scan_ents(a.surface, built.area), {
		real = real_build(a), external = external_fluid, junk = junk_fluid,
		target = target_fluid, exported = exported,
		supply_ports = plan.supply_ports, fluid_exports = plan.fluid_exports,
		material_fluids = plan.material_fluids,
	})
	g.unpiped = #((built.pipes or {}).unpiped or {})
	g.pass = g.unconnected == 0 and g.unpiped == 0 and g.mixed == 0
		and g.unsupplied == 0 and g.undrained == 0 and g.product_supplied == 0
		and g.bad_ports == 0 and g.overextended == 0 and (g.shared_mismatch or 0) == 0
	return g
end

function B.fluids(a, vs)
	vs.groups.fluids = verify.check_fluids(a, vs.b.ents)
	return "compact"
end

-- V13 checks the stamped arms and the layout model against the same slot records.
local function slot_issue(a, sl, entity, step, model)
	if not entity then return "missing" end
	if entity.name ~= sl.name then return "wrong inserter " .. entity.name end
	if model and not model[sl.kind] then return "recorded slot not modelled" end
	local plan = a.built.plan
	if sl.bulk then
		if sl.kind ~= "near" and sl.kind ~= "di" then return "bulk class outside near/di" end
		if not plan.bulk_info or sl.name ~= plan.bulk_info.name then return "bulk class not the planned one" end
		local ok, ips = pcall(protos.inserter_throughput, sl.name, a.force)
		if not ok or not ips or ips * (sl.bulk_derate or 1) + 1e-9 < (sl.bulk_need or 0) then
			return "bulk slower than certified"
		end
		return
	end
	if sl.kind == "far" and sl.name ~= "long-handed-inserter" then
		if sl.name ~= (plan.inserter or protos.DEFAULT_INSERTER) then return "wrong inserter " .. sl.name end
		if not sl.cp or (a.ins_ips and a.long_ips and a.ins_ips < a.long_ips) then
			return "configured far inserter requires a fast enough chest pair"
		end
	end
	local price = (sl.kind == "far" or sl.kind == "rear") and a.long_ips or a.ins_ips
	local pack = sl.kind == "far" and model and model.far.pack
	if price or pack then
		local ips = protos.inserter_throughput(sl.name, a.force)
		if not ips or ips + 1e-9 < (price or 0) then return "slower than priced" end
		if pack and ips + 1e-9 < pack * step.crafts_per_sec / math.max(1, step.count) then
			return "packed far slower than both items' demand"
		end
	end
end

-- Anchor ordinary and mirrored blocks on their feed rows. A fluid stub can
-- displace a far arm, so compare the original machine columns.
local function check_rows(records, machine, fail)
	local mw, mh = protos.footprint(machine)
	local rows, spurs = {}, {}
	for _, sl in ipairs(records) do
		if sl.kind == "near" or sl.kind == "far" then
			local row = rows[sl.y] or {near = {}, far = {}}
			rows[sl.y] = row
			local xs = row[sl.kind]
			local x = sl.x - (sl.shift or 0)
			xs[#xs + 1] = x
			local side = x + mw - (sl.kind == "near" and math.floor(mw / 2) or 0)
			spurs[key(side, sl.y)] = true
		end
	end
	if not next(rows) then return end
	for y, row in pairs(rows) do
		local near, far = row.near, row.far
		table.sort(near)
		table.sort(far)
		if #near > 1 then
			local pitch = near[2] - near[1]
			for i = 2, #near do
				if pitch <= 0 or near[i] - near[i - 1] ~= pitch then
					fail({kind="near", x=near[i], y=y}, "near row pitch breaks")
					break
				end
			end
		end
		if #near > 0 and #far > 0 then
			if #near ~= #far then
				fail({kind="far", x=far[1], y=y}, "far/near machine counts differ")
			else
				for i, x in ipairs(near) do
					if x - far[i] ~= math.floor(mw / 2) then
						fail({kind="far", x=far[i], y=y}, "far column outside the block")
						break
					end
				end
			end
		end
	end
	for _, sl in ipairs(records) do
		if sl.kind == "spur" then
			if not spurs[key(sl.x, sl.y - 1)] and not spurs[key(sl.x, sl.y + 1)] then
				fail(sl, "spur is not beside its feed row")
			end
		elseif sl.kind == "out" or sl.kind == "repick" then
			if not rows[sl.y - mh - 1] and not rows[sl.y + mh + 1] then
				fail(sl, "wrong output-inserter row")
			end
		end
	end
end

local function check_slots(a, ents, group)
	local plan, result = a.built.plan, a.result or {}
	local function fail(sl, why)
		group.slots = group.slots + 1
		push(group.slots_at, {kind = sl.kind, name = sl.name, x = sl.x, y = sl.y,
			why = why, blk = sl.blk}, 10)
	end
	local arms, by_step, junctions, direct, columns = {}, {}, {}, {}, {}
	for _, e in ipairs(ents) do
		if e.type == "inserter" then arms[tile_key(e.position)] = e end
	end
	for _, j in ipairs(plan.junctions or {}) do junctions[j.si] = j end
	-- A consumer can span several direct-insertion bands. Check every band,
	-- including those preceding the one used to reconstruct the slot model.
	for _, g in ipairs(plan.di_groups or {}) do
		if g.si_c then direct[g.si_c] = g end
		if g.si_p then direct[g.si_p] = g end
		for _, col in ipairs(g.dcols or {}) do
			for y = col.y0, col.y0 + col.k - 1 do columns[key(col.x, y)] = g end
		end
		if g.filters_ok == false then
			local col = g.dcols and g.dcols[1]
			fail({kind = "di", x = col and col.x, y = col and col.y0}, "di inserter filters not applied")
		end
	end
	local projection = plan.material_items and {items = plan.material_items}
	local externals = result.missing and material.externals(result, projection)
	for si, step in ipairs(result.steps or {}) do
		local j, g = junctions[si], direct[si]
		local extended = plan.extended_feeds and plan.extended_feeds[si]
		local model = anatomy.slots(step, {
			inserter = plan.inserter, ins_ips = a.ins_ips, long_ips = a.long_ips,
			externals = externals, co_step = plan.co_steps and plan.co_steps[si],
			extended = extended, lane2 = j ~= nil,
			ings_order = extended and extended.order or j and j.ings_order,
			di_role = g and (si == g.si_c and "C" or "P"), di_item = g and (step.di_item or g.item),
			di_amount = g and g.amount, di_p_ing = g and g.p_ing,
		}) or {}
		by_step[si] = {model = model, seen = {}, records = {}}
	end
	for _, j in ipairs(plan.junctions or {}) do
		local item = by_step[j.si]
		if item then
			local far = item.model.far
			if not far or not far.pack or far.items[1].name ~= j.a2 or far.items[2].name ~= j.a3 then
				fail({kind="far", x=j.a.x, y=j.a.y, blk=j.blk}, "junction lanes mismatch the model")
			end
		end
	end
	for _, g in ipairs(plan.di_groups or {}) do
		local item = by_step[g.si_c]
		if item and (not item.model.di or item.model.di.items[1].name ~= g.item) then
			fail({kind="di", y=g.y}, "di model does not match the band")
		end
	end
	for _, sl in ipairs(plan.slots) do
		local pos = key(sl.x, sl.y)
		local item = by_step[sl.si]
		local step = result.steps and result.steps[sl.si]
		local why = slot_issue(a, sl, arms[pos], step, item and item.model)
		if result.steps and not step then why = "recorded slot has no solver step" end
		if sl.kind == "di" then
			local g, arm = columns[pos], arms[pos]
			if not g or g.si_c ~= sl.si then
				why = why or "di inserter off the recorded columns"
			elseif not why then
				local filter = arm.use_filters and arm.get_filter(1)
				if not filter or filter.name ~= g.item or filter.quality ~= "normal" or filter.comparator ~= "=" then
					why = "di inserter filter mismatch"
				end
			end
			columns[pos] = nil
		end
		if why then fail(sl, why) end
		if item then
			item.seen[sl.kind] = true
			item.records[#item.records + 1] = sl
		end
	end
	if next(columns) then fail({kind = "di"}, "missing direct-insertion slot") end
	for si, item in ipairs(by_step) do
		for kind in pairs(item.model) do
			if not item.seen[kind] then fail({kind=kind}, "modelled slot not recorded") end
		end
		local name = result.steps[si].machine
		local machine = name and prototypes.entity[name]
		if machine and not direct[si] then check_rows(item.records, machine, fail) end
	end
end

function B.compact(a, vs)
	local built, groups = a.built, vs.groups
	local plan, routes = built.plan or {}, built.routes or {}
	local ents, belts = vs.b.ents, vs.b.belts
	local by_tile = {}
	for _, e in ipairs(belts) do
		for _, k in ipairs(tiles_of(e)) do by_tile[k] = e end
	end
	-- compact (V2, V5, V7, V13) ---------------------------------------------
	local g_c = { geometry_mismatch = plan.geometry_mismatch or 0,
		lane_slack = 0, lane_slack_at = {}, tails = 0, tails_at = {},
		slots = 0, slots_at = {}, trunk_cover = 0, trunk_cover_at = {},
		u = a.u }
	-- V5: lane slack. Converged trunk lanes, every output row's lanes and
	-- every input sink stay within capacity x u (near sinks are fed
	-- head-on: both lanes; far/spur sinks side-load: one lane). Drains,
	-- priming tails, loader- and chest-fed externals are exempt.
	if a.u and built.belt_set then
		local beltc = built.belt_set.items_per_sec
		local lane_cap = beltc / 2 * a.u
		local worst, worst_at = 0, nil
		local function over(kind, what, load, cap)
			local r = cap > 0 and load / cap or math.huge
			if r > worst then
				worst = r
				worst_at = { kind = kind, what = what, load = round(load, 3),
					cap = round(cap, 3) }
			end
			if load > cap + 1e-9 then
				g_c.lane_slack = g_c.lane_slack + 1
				push(g_c.lane_slack_at, { kind = kind, what = what,
					load = round(load, 3), cap = round(cap, 3) }, 12)
			end
		end
		for _, ll in ipairs(routes.lane_loads or {}) do
			over("trunk", ll.item .. "#" .. tostring(ll.trunk) .. ":L", ll.L or 0, lane_cap)
			over("trunk", ll.item .. "#" .. tostring(ll.trunk) .. ":R", ll.R or 0, lane_cap)
		end
		for _, fk in ipairs(sorted_keys(plan.flows or {})) do
			if not fk:match("^drain/") then
				for j, src in ipairs(plan.flows[fk].sources or {}) do
					local lanes = src.lanes or { L = 0, R = src.rate or 0 }
					over("row", fk .. "#" .. j .. ":L", lanes.L or 0, lane_cap)
					over("row", fk .. "#" .. j .. ":R", lanes.R or 0, lane_cap)
				end
			end
		end
		for i, sk in ipairs(plan.sinks or {}) do
			if not (sk.item:match("^drain/") or sk.item:match("^prime/")) then
				over("sink", sk.item .. "@" .. i, sk.rate or 0,
					sk.headon and (beltc * a.u) or lane_cap)
			end
		end
		g_c.lane_worst = round(worst, 4)
		g_c.lane_worst_at = worst_at -- which lane (S2 calibration of u)
		-- Check each parallel trunk against its own consumers. Excess output on
		-- one trunk cannot make up for a shortfall on another.
		for _, tc in ipairs(routes.trunk_cover or {}) do
			local d, sup = tc.demand or 0, tc.supply or 0
			-- rows fed from unlimited supply cover at capacity
			-- (router capacity = their full-speed rate; planned otherwise)
			local capy = tc.capacity or sup
			if sup < d * (1 - 1e-6) - 1e-9 and capy < d * (1 - 1e-6) - 1e-9 then
				g_c.trunk_cover = g_c.trunk_cover + 1
				push(g_c.trunk_cover_at, { item = tc.item, trunk = tc.trunk,
					demand = round(d, 3), supply = round(sup, 3) }, 10)
			end
		end

	end
	-- V7: tail integrity. One perpendicular input turns a tail into a curve
	-- (both lanes kept); two inputs on a tail is the defect
	for i, sk in ipairs(plan.sinks or {}) do
		if not sk.item:match("^drain/") then
			local c = (sk.cells or {})[1]
			local e = c and by_tile[key(c.x, c.y)]
			if e and e.type == "transport-belt" then
				local ok, bn = pcall(function() return e.belt_neighbours end)
				local n = (ok and bn and bn.inputs) and #bn.inputs or 0
				if n > 1 then
					g_c.tails = g_c.tails + 1
					push(g_c.tails_at, { item = sk.item, x = c.x, y = c.y, inputs = n,
						slot = sk.slot, blk = sk.blk }, 10)
				end
			end
		end
	end
	if plan.slots then check_slots(a, ents, g_c) end
	g_c.pass = g_c.geometry_mismatch == 0 and g_c.lane_slack == 0
		and g_c.tails == 0 and g_c.slots == 0 and g_c.trunk_cover == 0
	groups.compact = g_c

	return "flow"
end

function B.flow(a, vs)
	if a.u and a.built.belt_set then
		local g_c = vs.groups.compact
		-- Check modelled flow for Compact candidates, the Classic reference,
		-- and standalone Classic builds using full material verification.
		local fd = flow_deliver(vs.b.belts, a.built.plan or {}, verify.FLOW_TOL,
			(a.result or {}).missing)
		g_c.flow_short = fd.short
		g_c.flow_short_at = fd.short_at
		if #fd.cyclic > 0 then g_c.flow_cyclic = fd.cyclic end
		g_c.pass = g_c.pass and fd.short == 0
	end
	vs.ents, vs.b = vs.b.ents, nil
	return "verdict"
end

function B.verdict(a, vs)
	local s, psurf, built = a.surface, a.plan_surface, a.built
	local area, gp, plan = built.area, built.gp, built.plan or {}
	local groups = vs.groups
	-- verdict -------------------------------------------------------------
	local fails = {}
	local COUNTERS = {
		plan = { "failed_unexpected", "overflow", "skipped_fluids", "skipped_ingredients",
			"overloaded_steps" },
		route = { "unrouted", "unmerged", "lane_overloads", "unpiped" },
		belts = { "sinks_unfed", "joined_flows", "stray_dead_ends", "orphans",
			"stranded_sources", "row_overruns", "extra_exits", "rate_outlet_issues" },
		feeds = { "unfed_ingredients", "foreign_drops", "no_output", "bad_supplies",
			"unliftable_ends", "tap_steals", "bad_collectors" },
		fluids = { "unconnected", "unpiped", "mixed", "unsupplied", "undrained",
			"product_supplied", "bad_ports", "overextended", "shared_mismatch" },
		geometry = { "overlaps", "outside", "unplaceable" },
		power = { "unconnected" },
		compact = { "geometry_mismatch", "lane_slack", "tails", "slots",
			"trunk_cover", "flow_short" },
	}
	local ok = true
	if heat.required(psurf) then
		local issue = heat.check(s, psurf, area, a.force, plan.heat)
		groups.heat = {pass = not issue, issue = issue}
		if issue then
			ok = false
			failure(fails, "heat", issue, 1)
		end
	end
	for _, gname in ipairs({ "plan", "route", "belts", "feeds", "fluids",
		"geometry", "power", "compact" }) do
		local gr = groups[gname]
		if not gr.pass then
			ok = false
			local any = false
			for _, c in ipairs(COUNTERS[gname]) do
				local v = gr[c]
				if type(v) == "number" and v > 0 then
					failure(fails, gname, c, v, gr[c .. "_at"])
					any = true
				end
			end
			if gname == "plan" and gr.unconverged then
				failure(fails, gname, "unconverged", 1)
				any = true
			end
			if gname == "belts" and #gr.targets_without_exit > 0 then
				failure(fails, gname, "targets_without_exit", #gr.targets_without_exit,
					gr.targets_without_exit)
				any = true
			end
			if gname == "power" then
				if (gr.consumer_networks or 0) > 1 then
					failure(fails, gname, "consumer_networks", gr.consumer_networks)
					any = true
				end
				if (gr.pole_networks or 0) > 1 then
					failure(fails, gname, "pole_networks", gr.pole_networks)
					any = true
				end
				if gr.pole_economy and gr.pole_economy.removable > 0 then
					failure(fails, gname, "removable_poles", gr.pole_economy.removable,
						gr.pole_economy.removable_at)
					any = true
				end
				if gp and gr.poles > 0 then
					failure(fails, gname, "poles_on_global_power", gr.poles)
					any = true
				end
			end
			if not any then failure(fails, gname, "fail", 1) end
		end
	end
	return { ok = ok, groups = groups, failures = fails }
end

function verify.check_b(a, vs, sliced)
	repeat
		local stage = vs.b_step or "scan"
		local next_step = B[stage](a, vs)
		if stage == "verdict" then return next_step end
		vs.b_step = next_step
	until sliced
end

-- Return pass results by group and the failure counters for test reports.
function verify.digest(rep)
	local pass = {}
	for k, g in pairs(rep.groups) do pass[k] = g.pass and true or false end
	local fails = {}
	for _, f in ipairs(rep.failures) do
		fails[#fails + 1] = f.group .. "." .. f.counter .. "=" .. tostring(f.n)
	end
	return { ok = rep.ok, pass = pass, failures = fails }
end

return verify
