-- Compact builds, checks, and ranks alternative factory layouts.
--
-- P0 builds the Classic reference and measures routing work for the search
-- budget. P1 enumerates possible geometries without placing entities.
-- P2 builds and verifies candidates and attempts bounded repairs. P3 tries
-- routing variants. P4 rebuilds and checks the winner before exporting it.
--
-- Selection weighs footprint, longest side, logistics, connections, equipment,
-- and estimated rate error. With a usable Classic reference, a candidate
-- needs a practical improvement. If none qualifies or a final rebuild cannot
-- be verified, the pipeline uses Classic.

-- A failed candidate can receive wider routing space or simpler row geometry.
-- `compact.repair` chooses what to change from the failing connection and
-- block. Stop when no repair applies, a repair repeats the same failures,
-- or the candidate breaks a layout check that extra space cannot fix.
--
-- Budget (deterministic): at most BUDGET evaluations by
-- machine count (P0 and P4 included), and at most max(EXP_PER_EVAL x
-- evaluations x X0, EXP_FLOOR) A* expansions over the job; each
-- candidate's router gets at most max(EVAL_FACTOR x X0, EVAL_FLOOR) of
-- what is left (route's exp_cap), so a runaway candidate fails fast.
--
-- The caller reserves the stamp area. Preparing a build removes any entities
-- inside it. Each evaluation records the entities it creates and removes them
-- afterwards, including after a partial failure.

-- The normal mode searches verified layouts. The diagnostic modes below
-- compare individual candidates, force verification failures, or inject
-- faults to exercise fallback and cleanup. The single-candidate modes can
-- return unverified builds for inspection. Mining uses its standard layout.

local supply = require("scripts.supply")
local verify = require("scripts.verify")
local metrics = require("scripts.metrics")
local layout = require("scripts.layout")
local protos = require("scripts.protos")
local solver = require("scripts.solver")

local compact = {}

compact.MODES = {
	["compact"] = "engine",
	["compact-identity"] = "identity",
	["compact-forcefail"] = "forcefail",
	["compact-evalerror"] = "evalerror",
	["compact-p4fail"] = "p4fail",
	["compact-p4error"] = "p4error",
	["compact-repairerror"] = "repairerror",
	["compact-faultslot"] = "faultslot",
	["compact-faultprice"] = "faultprice",
	["compact-faulttail"] = "faulttail",
	["compact-faultgeom"] = "faultgeom",
	["compact-anatprobe"] = "anatprobe",
	-- Test the slot model with shared far belts.
	["compact-anatprobe-lane2"] = "anatprobe",
	-- Test direct insertion between compatible producer and consumer steps.
	["compact-anatprobe-di"] = "anatprobe",
	-- Test bulk inserters. The layout qualifies each substitution using its
	-- calibrated throughput.
	["compact-anatprobe-bulk"] = "anatprobe",
	-- Test automatic machine ranking by tiles per productivity-adjusted craft.
	["compact-anatprobe-mp"] = "anatprobe",
	-- Test direct insertion with bulk inserters available to serve the group.
	["compact-anatprobe-bulkdi"] = "anatprobe",
	-- Compare the bulk search using the configured inserter in place of the
	-- bulk inserter.
	["compact-anatprobe-bulkcfg"] = "anatprobe",
}
-- debug and calibration test modes (compact.run_sync): "compact-seed<N>"
-- ships seed N as built, "compact-u<NN>" runs the engine at u = NN / 100
for n = 1, 9 do compact.MODES["compact-seed" .. n] = "seed" end
-- Inspect one seed with shared far belts enabled.
for n = 1, 9 do compact.MODES["compact-seed" .. n .. "-l2"] = "seed" end
-- Inspect one seed with direct insertion enabled.
for n = 1, 9 do compact.MODES["compact-seed" .. n .. "-di"] = "seed" end
-- Inspect one seed with bulk inserters enabled.
for n = 1, 9 do compact.MODES["compact-seed" .. n .. "-bulk"] = "seed" end
-- The slot-model test uses the same candidate search and budget as normal Compact.
local function engine_kind(kind)
	return kind == "engine" or kind == "anatprobe"
end
for n = 80, 100 do compact.MODES["compact-u" .. n] = "engine" end
-- Large searches keep promising candidates within this predicted-area band.
compact.EPSILON = 0
-- A packed far row puts two ingredients on one inserter. Require a clear
-- gain in area or overall practical cost over verified unpacked layouts.
compact.L2_MARGIN = 0.02
-- Reserve five percent of nominal belt capacity in Compact. A lane can
-- lose effective capacity to merges and uneven loading near saturation.
compact.LANE_U = 0.95
compact.FORCE_FAIL = false -- G-FALLBACK: every candidate fails verification
-- Geometry and routing options available to the default Compact search.
compact.FEATURES = {
	width = true, margins = true, balanced = true, chest_pair = true,
	platform_pitch = true, exit_from_tap = true, lane_slack = true,
	poles = true, channels = true, tidy = true, heads = true,
	pairs = true, flow = true, tracks = true,
	-- Experimental: same-side manifolds can merge distinct fluid networks.
	-- Explicit test modes can exercise this option.
	fluid_manifold = false,
	-- A mirrored spur pair supplies the lower machine row from the channel below.
	spur_pair = true,
	-- Two items can share the far belt on separate lanes.
	lane2 = true,
	-- Direct insertion fuses compatible producer and consumer rows.
	di = true,
	-- Bulk inserters are available on the near and direct-insertion slots
	-- when the force can build them and the supply checks pass.
	bulk = true,
}
-- the channel profiles P1 crosses every width with (F.channels)
compact.PROFILES = { "auto", "one", "two" }
-- Maximum channel width after repair.
compact.CHANNEL_CAP = 2
-- Evaluations per job by machine count, including P0 and P4.
compact.BUDGET = { { 60, 32 }, { 150, 20 }, { 300, 12 } }
-- A* expansions (X0 = the classic reference's): per job at most
-- max(EXP_PER_EVAL x evaluations x X0, EXP_FLOOR), per candidate at most
-- max(EVAL_FACTOR x X0, EVAL_FLOOR) of the remaining budget.
compact.EXP_PER_EVAL = 2
compact.EXP_FLOOR = 100000
compact.EVAL_FACTOR = 4
compact.EVAL_FLOOR = 40000
compact.SEEDS = 6          -- P1 keeps this many seeds (+ compact-safe)
compact.PER_WIDTH = 2      -- ... at most this many per inner width
-- Keep separate slots for mirrored side-feed variants so their smaller
-- predicted areas do not displace every ordinary candidate.
compact.PAIRED_SEEDS = 6
-- Give shared far belts their own slots when the plan has an eligible step.
compact.LANE2_SEEDS = 6
-- Give direct-insertion variants their own slots when a pair qualifies.
compact.DI_SEEDS = 6
-- Reserve extra slots for bulk variants only when the force can build them.
compact.BULK_SEEDS = 6
compact.P4_RETRIES = 3     -- Try runners-up if the final rebuild mismatches
compact.SKIP = 1.25        -- P2 skips seeds predicted this much larger
compact.ROUNDS = 4         -- repair rounds per seed
-- If no candidate passes, retry promising candidates that ran out of routing
-- work. Give them a larger per-candidate cap and allow repairs within a
-- separate budget.
compact.RESCUE_SEEDS = 6     -- candidates re-run
compact.RESCUE_FACTOR = 6    -- x job.per_eval, per candidate
compact.RESCUE_EVALS = 16    -- evaluations of the whole phase
compact.RESCUE_EXP_MAX = 12000000 -- A* expansions of the whole phase
compact.MARGIN_SLACK = 2   -- repair caps: classic margin + this

------------------------------------------------------------- candidates

-- deterministic id built from the fields (the final selection tie-break)
function compact.key(c)
	local function n(v) return v == nil and "*" or tostring(v) end
	local function b(v) return v and "1" or "0" end
	local over = {}
	for bnd, v in pairs((c.chan and c.chan.over) or {}) do
		over[#over + 1] = tostring(bnd) .. "=" .. tostring(v)
	end
	table.sort(over)
	local dem = {}
	for si, d in pairs(c.demote or {}) do
		local f = {}
		for k, v in pairs(d) do if v then f[#f + 1] = k end end
		table.sort(f)
		dem[#dem + 1] = tostring(si) .. ":" .. table.concat(f, "+")
	end
	table.sort(dem)
	local parts = {
		"i" .. n(c.inner), "w" .. n(c.west), "e" .. n(c.east),
		"c:" .. ((c.chan and c.chan.profile) or "classic")
			.. (over[1] and ("[" .. table.concat(over, ",") .. "]") or ""),
		"u" .. n(c.u),
		"B" .. b(c.balanced) .. b(c.chest_pair) .. b(c.platform_pitch)
			.. b(c.exit_from_tap),
		"p:" .. (c.poles or "classic"), "h:" .. (c.heads or "free"),
		"r:" .. (c.costs or "classic"), "b:" .. (c.branch or "free"),
		"P" .. b(c.pairs), "f" .. ((c.flow == "west") and "W" or "E"),
		"t" .. b(c.tracks), "mF" .. b(c.fluid_manifold),
		"S" .. b(c.spur_pair),
		"L" .. b(c.lane2),
		"D" .. b(c.di),
		-- Include the bulk option so two otherwise identical candidates get distinct keys.
		"U" .. b(c.bulk),
	}
	-- Append optional parts to keep the list dense for `table.concat`.
	if dem[1] then parts[#parts + 1] = "d:" .. table.concat(dem, ",") end
	-- lane-planned rows (the repair rung below); only
	-- keys that carry it change
	if c.lanes then parts[#parts + 1] = "N1" end
	-- a rescue-phase candidate (see compact.RESCUE_*)
	if c.rescue then parts[#parts + 1] = "R1" end
	return table.concat(parts, "|")
end

-- The identity candidate uses Classic's geometry options, with Compact's
-- more precise margin and block height calculations.
function compact.identity()
	local c = {
		inner = nil, west = nil, east = nil,
		chan = { profile = "classic", over = {} },
		balanced = false, chest_pair = false, platform_pitch = false,
		exit_from_tap = false,
		u = nil,
		poles = "classic", heads = "free", costs = "classic", branch = "free",
		pairs = false, flow = "east", tracks = false,
		fluid_manifold = false,
		spur_pair = false,
		lane2 = false,
		di = false,
		bulk = false,
		demote = {},
	}
	c.key = compact.key(c)
	return c
end

-- a candidate with the stage's features (S2: F1 knobs; S4: exact poles,
-- B1 channels with `profile`, default "auto"; classic costs).
-- inner/west/east nil = the classic values
local function featured(F, u, profile)
	return {
		inner = nil, west = nil, east = nil,
		chan = { profile = F.channels and (profile or "auto") or "classic",
			over = {} },
		balanced = F.balanced and true or false,
		chest_pair = F.chest_pair and true or false,
		platform_pitch = F.platform_pitch and true or false,
		exit_from_tap = F.exit_from_tap and true or false,
		u = F.lane_slack and u or nil,
		poles = F.poles and "exact" or "classic",
		heads = "free",
		costs = F.tidy and "tidy" or "classic", branch = "free",
		pairs = F.pairs and true or false,
		flow = F.flow and "west" or "east", tracks = false,
		fluid_manifold = F.fluid_manifold and true or false,
		spur_pair = F.spur_pair and true or false,
		lane2 = F.lane2 and true or false,
		di = F.di and true or false,
		bulk = F.bulk and true or false,
		demote = {},
	}
end

local function copy(t)
	if type(t) ~= "table" then return t end
	local o = {}
	for k, v in pairs(t) do o[k] = copy(v) end
	return o
end

-- Margin seeds and floors. West: the bx - 1 approach
-- column whenever something sits at or is fed from it (input rows, header
-- supplies, fluid-product inlets, priming tails), then routing columns per
-- extra trunk. East: the output run-out's 2 cells and the head's front
-- (3), 7 with drain columns (x1 - 1 .. x1 - 3 plus the approach x1 - 4),
-- one column per extra trunk and the classic fuel-seeder bump; plans whose
-- drains are fellow stubs only start at the classic margin (invariant 15).
-- Caps: classic margin + MARGIN_SLACK on either side.
-- CLASSIC POLES (the S2 candidates, the compact-safe seed) tie the west
-- margin down on pole plans: the far-left pole column x0 powers the first
-- machine column (and survives the prune) once west <= 3, and the channel
-- pole rows start at x0 + 2 and survive while they reach bx (west <= 5).
-- So below the classic 4 the bbox's west edge does not move in (it moves
-- OUT to x0), and the spoilage-drain and fuel-seeder bumps are what A3
-- takes off the west side there: west = the classic margin without them
-- (4 + 2 per extra trunk). Global-power plans have no poles, and exact
-- poles (S4) place nothing in the margins unless a relay must go there:
-- both take the tight seed.
function compact.margins(facts, global_power, exact)
	local poles = not global_power and not exact
	local wmin = facts.west_tail and 1 or 0
	local west
	if poles then
		west = math.min(facts.margin, 4 + 2 * facts.extra)
		wmin = math.max(wmin, 4)
	else
		west = math.max(wmin, 2 + facts.extra)
	end
	local emin = facts.drains and 7 or 3
	local east = emin + facts.extra + facts.seeders
	if facts.drains and not facts.spoily then east = facts.margin end
	local cap = facts.margin + compact.MARGIN_SLACK
	return { west = math.min(west, cap), east = math.min(east, cap),
		wmin = math.min(wmin, cap), emin = math.min(emin, cap),
		wcap = cap, ecap = cap }
end

-- P1: the seeds, pure geometry. compact.seeds returns seeds (ascending
-- pred_area, each { cand, pred, W, H }), the facts, the margin seeds, the
-- identity's prediction (the classic reference's stand-in) and the number
-- of widths enumerated.
--
-- The tick-chunked job runs the same work in slices:
-- seeds_begin (facts, margins, the candidate widths, each crossed with the
-- channel profiles), seeds_chunk (the next n of those), seeds_finish (rank
-- and pick). Their state `p1` is plain data (the compact ctx, the facts,
-- the candidates so far), so a job keeps it in storage between slices;
-- compact.seeds runs all three at once.

-- one compact ctx, its candidate swapped per geometry (pure: geometry
-- never keeps or changes the ctx)
local function p1_geometry(args, p1, c)
	p1.ctx.cand = c
	return layout.geometry(args.result.steps, p1.ctx)
end

-- V14's forecast (layout.geometry's cover_short): a seed whose balanced
-- rows leave a consumer bin short starts with those consumers greedy
local function p1_covered(args, p1, c)
	local G = p1_geometry(args, p1, c)
	if c.balanced and G.cover_consumers[1] then
		for _, si in ipairs(G.cover_consumers) do
			c.demote[si] = c.demote[si] or {}
			c.demote[si].balanced = true
		end
		c.key = compact.key(c)
		G = p1_geometry(args, p1, c)
	end
	return G
end

function compact.seeds_begin(args, P, F, u)
	-- a copy: a job keeps p1 in storage, never a module table
	F = copy(F or compact.FEATURES)
	u = u or compact.LANE_U
	-- Use unpacked, unfused geometry to choose the base widths and margins.
	-- Lane sharing and direct insertion can change pitch and therefore belong
	-- in individual candidates.
	local Fb = copy(F)
	Fb.lane2 = false
	Fb.di = false
	local ctx = P.compact_ctx(args, featured(Fb, u))
	local facts = layout.compact_facts(args.result.steps, ctx)
	local m = compact.margins(facts, args.result.global_power, F.poles)
	local widths = F.width and facts.widths or { facts.inner_max }
	-- a flood plan (outside-fed steps sharing a product) routes with
	-- classic costs and classic channeling: the merged outside feed needs
	-- the splitter-fed dedicated lanes (S4 G-NOREG, platform thruster)
	local flood = layout.flood_count(args.result.steps, ctx) > 1
	if flood then F.tidy = false; F.flood = true end
	-- S4: every width with every B1 channel profile (one margin seed each)
	local profiles = F.channels and compact.PROFILES or { "classic" }
	if flood then profiles = { "classic" } end
	-- With no internally supplied items the two track choices are identical.
	local trackknob = (F.tracks and F.flow and facts.internal) and { false, true } or { false }
	-- Keep paired and unpaired seeds only when the layout can stamp a pair.
	local cross = F.spur_pair and F.spur_cross ~= false
	if cross then
		local probe = { ctx = ctx }
		-- Probe unpacked geometry because lane packing hides the spur.
		local F0 = featured(F, u)
		F0.lane2 = false
		local G0 = p1_geometry(args, probe, F0)
		local steps0 = args.result.steps
		local pairable_spur = false
		for si0, geo0 in ipairs(G0.geos) do
			if layout.spur_pairable(geo0, steps0[si0]) then
				pairable_spur = true
				break
			end
		end
		cross = pairable_spur
	end
	-- With no eligible spur pair, keep the ordinary unpaired geometry.
	local spurknob = (not F.spur_pair or not cross) and { false }
		or { false, true }
	-- A packed far belt replaces the spur, so test packing on unpaired seeds.
	local try_shared_belt = F.lane2 and F.spur_cross ~= false
	if try_shared_belt then
		local probe = { ctx = ctx }
		local F2 = featured(F, u)
		F2.lane2 = true
		local G2 = p1_geometry(args, probe, F2)
		local packed_any = false
		for _, geo2 in ipairs(G2.geos) do
			if geo2.lane2 then packed_any = true break end
		end
		try_shared_belt = packed_any
	end
	-- Probe direct insertion only where the solved plan has a compatible pair.
	local try_direct_insertion = F.di and F.spur_cross ~= false
	local di_why
	if try_direct_insertion then
		-- Keep the first reason the direct-insertion probe rejected a pair.
		di_why = {}
		ctx.di_why = di_why
		local probe = { ctx = ctx }
		local F3 = featured(F, u)
		F3.di = true
		-- Include bulk inserters in the probe. Their higher rate can qualify a pair
		-- the configured inserter cannot feed.
		if F.bulk then F3.bulk = true end
		local G3 = p1_geometry(args, probe, F3)
		try_direct_insertion = G3.di ~= nil
		-- the reason captures the PROBE only: later evaluation geoms
		-- must not overwrite it through the shared ctx
		ctx.di_why = nil
	end
	-- Try bulk when it is available. The placement check sees whether the
	-- candidate actually uses it. Try it on ordinary and direct-insertion
	-- rows without shared belts or mirrored side feeds.
	local try_bulk_inserters = F.bulk and ctx.bulk ~= nil
	local items = {}
	for _, w in ipairs(widths) do
		for _, pr in ipairs(profiles) do
			for _, tr in ipairs(trackknob) do
				for _, sp in ipairs(spurknob) do
					local l2knob = (sp or not try_shared_belt) and { false }
						or { false, true }
					for _, l2 in ipairs(l2knob) do
						-- Try direct insertion only where no shared far belt or mirrored side feed
						-- is selected. The group has its own row geometry.
						local diknob = (sp or l2 or not try_direct_insertion)
							and { false } or { false, true }
						for _, dk in ipairs(diknob) do
							-- Try bulk inserters on both ordinary and direct-insertion rows.
							local buknob = (sp or l2 or not try_bulk_inserters)
								and { false } or { false, true }
							for _, bk in ipairs(buknob) do
								items[#items + 1] = { w = w,
									profile = pr, tracks = tr,
									spur = sp, lane2 = l2, di = dk,
									bulk = bk }
							end
						end
					end
				end
			end
		end
	end
	return { F = F, u = u, ctx = ctx, facts = facts, m = m,
		widths = widths, items = items, i = 0, all = {}, cross = cross,
		cross2 = try_shared_belt, cross3 = try_direct_insertion, di_why = di_why,
		cross4 = try_bulk_inserters }
end

-- a geometry's channel rows, top to bottom (seeds with equal rows and
-- widths are the same layout: P1 keeps one of them)
local function chan_sig(G)
	local t = { G.top, G.after_mixed or "-" }
	for _, b in ipairs(G.blocks) do t[#t + 1] = b.c_below end
	return table.concat(t, ",")
end

-- the computed track assignment (nil when the knob changed nothing:
-- the same-layout twins then dedup through chan_sig)
local function track_sig(G)
	if not G.tracks then return "-" end
	local ks = {}
	for k in pairs(G.tracks) do ks[#ks + 1] = k end
	table.sort(ks)
	local t = {}
	for _, k in ipairs(ks) do t[#t + 1] = k .. "=" .. G.tracks[k] end
	return table.concat(t, ",")
end

-- the next n width-profile pairs (all of them when n is nil); true once
-- every pair is enumerated
function compact.seeds_chunk(args, p1, n)
	local F, u, m = p1.F, p1.u, p1.m
	local last = #p1.items
	if n and p1.i + n < last then last = p1.i + n end
	for i = p1.i + 1, last do
		local it = p1.items[i]
		local c = featured(F, u, it.profile)
		c.tracks = it.tracks and true or false
		c.spur_pair = it.spur and true or false
		c.lane2 = it.lane2 and true or false
		c.di = it.di and true or false
		c.bulk = it.bulk and true or false
		c.inner = it.w
		if F.margins then c.west, c.east = m.west, m.east end
		c.key = compact.key(c)
		-- Outside a DI band, bulk substitutes hardware in the same slots.
		-- Enumeration puts its plain geometry twin immediately before it.
		if it.bulk and not it.di then
			local twin = p1.all[#p1.all]
			c.demote = copy(twin.cand.demote)
			c.key = compact.key(c)
			p1.all[#p1.all + 1] = {cand = c, pred = twin.pred, W = twin.W, H = twin.H,
				short = twin.short, sig = twin.sig .. "|U1"}
		else
			local G = p1_covered(args, p1, c)
			p1.all[#p1.all + 1] = { cand = c, pred = G.pred_area, W = G.W, H = G.H,
				short = G.cover_short[1] and true or nil,
				-- Keep both candidates when they differ only in inserter type.
				sig = it.w .. "|" .. track_sig(G) .. "|" .. chan_sig(G)
					.. (it.bulk and "|U1" or "") }
		end
	end
	p1.i = last
	return p1.i >= #p1.items
end

function compact.seeds(args, P, F, u)
	local p1 = compact.seeds_begin(args, P, F, u)
	compact.seeds_chunk(args, p1, nil)
	return compact.seeds_finish(args, p1)
end

local function seed_rank(s)
	return s.pred * (math.max(s.W, s.H) / math.max(1, math.min(s.W, s.H))) ^ 0.20
end

function compact.seeds_finish(args, p1)
	local F, u = p1.F, p1.u
	local all = p1.all
	if args.mode == "compact" then
		for _, seed in ipairs(all) do
			seed.rank = seed_rank(seed)
		end
	end
	-- seeds V14's forecast still finds short go last: they would only fail
	table.sort(all, function(a, b)
		if (a.short or false) ~= (b.short or false) then return not a.short end
		if a.rank and b.rank and a.rank ~= b.rank then return a.rank < b.rank end
		if a.pred ~= b.pred then return a.pred < b.pred end
		if a.cand.inner ~= b.cand.inner then return a.cand.inner < b.cand.inner end
		return a.cand.key < b.cand.key
	end)
	local seeds, per, sigs = {}, {}, {}
	-- Keep ordinary and mirrored side-feed layouts in separate slots. Otherwise
	-- the smaller predicted area of a mirrored row can crowd out ordinary
	-- layouts that are easier to route. With no mirrored variants, keep the
	-- normal list.
	local l2any = false
	if p1.cross2 then
		for _, s in ipairs(all) do
			if s.cand.lane2 then l2any = true break end
		end
	end
	-- S11: same retention discipline for the DI-fused arms (their own
	-- pass and their own slots; a plan whose probe found no fusable
	-- pair never enters this branch - the seed list stays byte-for-byte)
	local diany = false
	if p1.cross3 then
		for _, s in ipairs(all) do
			if s.cand.di then diany = true break end
		end
	end
	-- S12: same retention discipline for the bulk arms (their own pass
	-- and their own slots; a plan without a buildable bulk class never
	-- enters this branch - the seed list stays byte-for-byte). A
	-- di+bulk twin counts as a bulk arm (pass 4), keeping the plain
	-- DI pass's list byte-identical.
	local buany = false
	if p1.cross4 then
		for _, s in ipairs(all) do
			if s.cand.bulk then buany = true break end
		end
	end
	if p1.cross or l2any or diany or buany then
		local lastcap = compact.SEEDS + (p1.cross and compact.PAIRED_SEEDS or 0)
			+ (l2any and compact.LANE2_SEEDS or 0)
			+ (diany and compact.DI_SEEDS or 0)
			+ (buany and compact.BULK_SEEDS or 0)
		for pass = 0, (buany and 4 or diany and 3 or l2any and 2 or 1) do
			if pass > 0 then per = {} end
			for _, s in ipairs(all) do
				local w = s.cand.inner
				local paired = s.cand.spur_pair and true or false
				local l2 = s.cand.lane2 and true or false
				local dk = s.cand.di and true or false
				local bk = s.cand.bulk and true or false
				local mine
				if pass == 0 then mine = not paired and not l2 and not dk
						and not bk
				elseif pass == 1 then mine = paired
				elseif pass == 2 then mine = l2 and not paired
				elseif pass == 3 then mine = dk and not paired
						and not l2 and not bk
				else mine = bk and not paired and not l2 end
				if mine and #seeds < (pass == 0 and compact.SEEDS
						or pass == 1 and (compact.SEEDS + compact.PAIRED_SEEDS)
						or pass == 2 and (compact.SEEDS + compact.PAIRED_SEEDS
							+ (l2any and compact.LANE2_SEEDS or 0))
						or pass == 3 and (compact.SEEDS + compact.PAIRED_SEEDS
							+ (l2any and compact.LANE2_SEEDS or 0)
							+ (diany and compact.DI_SEEDS or 0))
						or lastcap)
					and (per[w] or 0) < compact.PER_WIDTH
					and not sigs[s.sig] then
					seeds[#seeds + 1] = s
					per[w] = (per[w] or 0) + 1
					sigs[s.sig] = true
				end
			end
		end
	else
		for _, s in ipairs(all) do
			local w = s.cand.inner
			if #seeds < compact.SEEDS and (per[w] or 0) < compact.PER_WIDTH
				and not sigs[s.sig] then
				seeds[#seeds + 1] = s
				per[w] = (per[w] or 0) + 1
				sigs[s.sig] = true
			end
		end
	end
	-- compact-safe: the best width, balanced rows (A4) and lane slack,
	-- classic margins, channels and poles, no structural feature. The
	-- widths came from the featured pitches; without A9 the spoil-chest and
	-- 2-wide catalyst steps take their classic (wider) pitch again, so the
	-- safe seed's inner is at least its own widest pitch: a row never spans
	-- more than inner (all_row_plans and stamp clamp per_row to 1 machine,
	-- which would spill a pitch past inner into the east margin)
	if seeds[1] then
		local c = featured(F, u)
		c.chest_pair, c.platform_pitch, c.exit_from_tap = false, false, false
		-- S8i: no structural feature includes the spur pair (the s7d
		-- safe seed never carried one; the paired arms ride their own
		-- seeds). Unconditional (s8m): with the crossing off every
		-- candidate is the unpaired arm, so the safe seed is too.
		c.spur_pair = false
		c.lane2 = false
		c.di = false
		-- S12: the safe seed never carries the bulk class either
		c.bulk = false
		c.chan = { profile = "classic", over = {} }
		c.poles = "classic"
		p1.ctx.cand = c
		local own = layout.compact_facts(args.result.steps, p1.ctx)
		c.inner = math.max(seeds[1].cand.inner, own.inner_min)
		c.key = compact.key(c)
		local dup = false
		for _, s in ipairs(seeds) do
			if s.cand.key == c.key then dup = true end
		end
		if not dup then
			local G = p1_covered(args, p1, c)
			local seed = { cand = c, pred = G.pred_area, W = G.W, H = G.H,
				safe = true, short = G.cover_short[1] and true or nil }
			if args.mode == "compact" then seed.rank = seed_rank(seed) end
			seeds[#seeds + 1] = seed
		end
	end
	-- Evaluate ordinary and mirrored layouts in predicted area order so promising
	-- mirrored layouts get a chance before their budget runs out.
	if p1.cross or l2any or diany then
		table.sort(seeds, function(a, b)
			-- Evaluate shared-belt and direct-insertion variants later so they cannot
			-- use the routing work needed by ordinary and mirrored layouts.
			local la = a.cand.lane2 and 1 or 0
			local lb = b.cand.lane2 and 1 or 0
			if la ~= lb then return la < lb end
			local da = a.cand.di and 1 or 0
			local db = b.cand.di and 1 or 0
			if da ~= db then return da < db end
			if a.pred ~= b.pred then return a.pred < b.pred end
			if a.cand.inner ~= b.cand.inner then return a.cand.inner < b.cand.inner end
			return a.cand.key < b.cand.key
		end)
	end
	local Gi = p1_geometry(args, p1, compact.identity())
	return seeds, p1.facts, p1.m, Gi.pred_area, #all
end

----------------------------------------------------------------- helpers

-- remove exactly what one build created (its args.created list, filled by
-- pipeline.build_one's traced surface). Entities the same build already
-- removed again (a belt a splitter replaced, a pruned pole) are skipped.
local function destroy_created(list, progress)
	-- Remove consumers before their poles so tearing down the network is cheap.
	local first = progress and progress.remove_next or 1
	local last = progress and math.min(#list, first + 511) or #list
	for i = first, last do
		local e = list[i]
		if e.valid then pcall(function() e.destroy() end) end
	end
	if progress then progress.remove_next = last + 1 end
	return last == #list
end

local function shallow(t)
	local o = {}
	for k, v in pairs(t) do o[k] = v end
	return o
end

-- an evaluation build: kept for the checks, traced, no blueprint, no
-- observer (the stage hook watches only the shipped build), the list of
-- everything it creates (ev.created), and the job's remaining A* budget.
-- Engine builds also take the job's static context and the fast searches
-- (scripts/pipeline.lua: the same layouts), and in a sliced job the list
-- that disables inserters while the build stands
local function eval_args(args, ev)
	local a = shallow(args)
	a.keep = true
	a.trace = true
	a.blueprint = nil
	a.mode = ev.cand and "compact" or "classic"
	a.created = ev.created
	a.exp_cap = ev.exp_cap
	a.deact = ev.deact
	-- the classic reference counts its routing's heuristic work (the
	-- yardstick of the job's slices)
	a.count_h = (ev.cand == nil) or nil
	return a
end

local function check_args(args, built, created, u)
	return {
		surface = args.stamp_surface, plan_surface = args.plan_surface,
		force = args.force, built = built, result = args.result,
		targets = args.targets, u = u,
		ins_ips = built.ins_ips, long_ips = built.long_ips,
		created = created,
	}
end

local function check(args, built, created, u)
	return verify.check(check_args(args, built, created, u))
end

local function measure(args, built, entities)
	return metrics.compute{
		surface = args.stamp_surface, area = built.area, entities = entities,
		blocked = built.plan and built.plan.blocked, routes = built.routes,
		pipes = built.pipes, global_power = built.gp, pole = built.pole,
	}
end

local function log_bug(key, what)
	log("AETHER-ARCHITECT-JOBS bug [" .. tostring(key) .. "] " .. tostring(what))
end

-- verify failures that are bugs: never repaired, never shipped (logged)
local BUG = {
	["compact.geometry_mismatch"] = true, ["compact.slots"] = true,
	["geometry.overlaps"] = true, ["geometry.outside"] = true,
	["plan.failed_unexpected"] = true, ["plan.overflow"] = true,
}

-- Fault injectors (test modes "compact-faultslot", "compact-faultprice",
-- "compact-faulttail"):
-- each mutates one evaluated candidate's build so that the verifier check
-- it targets must fire, and returns what it changed, or nil when the build
-- offered no site for the fault. Every entity they create joins `created`,
-- so it is removed with the build. ("compact-faultgeom" works through the
-- candidate: layout.geometry records its first block one row taller.)
local FAULT = {}

-- V13: one recorded slot's inserter replaced by another one. "faultslot"
-- leaves the slot record alone (V13's name check must fire); "faultprice"
-- puts a burner inserter there AND renames the record to it, so the names
-- agree and only V13's price check (the inserter's throughput against the
-- solver's price for that slot) can catch it
local function fault_slot(args, built, created, price)
	local s = args.stamp_surface
	for _, sl in ipairs((built.plan and built.plan.slots) or {}) do
		local e = s.find_entities_filtered{ type = "inserter",
			position = { sl.x + 0.5, sl.y + 0.5 } }[1]
		if e and e.valid and not (price and e.name == "burner-inserter") then
			local name = (e.name == "burner-inserter") and "inserter" or "burner-inserter"
			local spec = { name = name, position = e.position, direction = e.direction,
				force = e.force }
			e.destroy()
			local ne = s.create_entity(spec)
			if ne then
				created[#created + 1] = ne
				if price then sl.name = name end
				return sl.kind .. " slot " .. sl.x .. "," .. sl.y .. " -> " .. name
					.. (price and " (record renamed)" or "")
			end
		end
	end
	return nil
end
function FAULT.faultslot(args, built, created)
	return fault_slot(args, built, created, false)
end
function FAULT.faultprice(args, built, created)
	return fault_slot(args, built, created, true)
end

-- V7: a second belt input into one input-row tail: a belt pointing into it
-- from a side or from behind, never from its front. Pass 1 uses free cells
-- only; when no tail has one (a near row's tail sits between the far row
-- or its chest, the inserter row and the feeding route), pass 2 first
-- clears one of this build's own chests or poles there, pass 3 one of its
-- inserters (V13 may then fire as well; V7 must fire in any case)
local INTO = {
	{ dx = 0, dy = -1, face = defines.direction.south },
	{ dx = 0, dy = 1, face = defines.direction.north },
	{ dx = -1, dy = 0, face = defines.direction.east },
	{ dx = 1, dy = 0, face = defines.direction.west },
}
local AHEAD = {
	[defines.direction.north] = { 0, -1 }, [defines.direction.south] = { 0, 1 },
	[defines.direction.east] = { 1, 0 }, [defines.direction.west] = { -1, 0 },
}
local CLEAR = {
	{ ["container"] = true, ["infinity-container"] = true, ["electric-pole"] = true },
	{ ["inserter"] = true },
}
function FAULT.faulttail(args, built, created)
	local s = args.stamp_surface
	local a = built.area
	local mine = {}
	for _, e in ipairs(created) do
		if e.valid and e.unit_number then mine[e.unit_number] = true end
	end
	local function inputs(e)
		local ok, bn = pcall(function() return e.belt_neighbours end)
		return (ok and bn and bn.inputs) and #bn.inputs or 0
	end
	for pass = 1, 3 do
		for _, sk in ipairs((built.plan and built.plan.sinks) or {}) do
			local c = (sk.cells or {})[1]
			if c and not sk.item:match("^drain/") then
				local e = s.find_entities_filtered{ type = "transport-belt",
					position = { c.x + 0.5, c.y + 0.5 } }[1]
				if e and e.valid then
					local ahead = AHEAD[e.direction] or { 0, 0 }
					for _, d in ipairs(INTO) do
						if inputs(e) >= 2 then break end
						local nx, ny = c.x + d.dx, c.y + d.dy
						local pos = { nx + 0.5, ny + 0.5 }
						if not (d.dx == ahead[1] and d.dy == ahead[2])
							and nx >= a.left_top.x and ny >= a.left_top.y
							and nx < a.right_bottom.x and ny < a.right_bottom.y then
							if pass > 1 then
								for _, o in ipairs(s.find_entities_filtered{ area = {
									{ nx + 0.1, ny + 0.1 }, { nx + 0.9, ny + 0.9 } } }) do
									if o.valid and o.unit_number and mine[o.unit_number]
										and CLEAR[pass - 1][o.type] then
										o.destroy()
									end
								end
							end
							if s.can_place_entity{ name = e.name, position = pos,
								direction = d.face, force = e.force } then
								local ne = s.create_entity{ name = e.name, position = pos,
									direction = d.face, force = e.force }
								if ne then created[#created + 1] = ne end
							end
						end
					end
					if inputs(e) >= 2 then
						return sk.item .. " tail " .. c.x .. "," .. c.y .. ": "
							.. inputs(e) .. " belt inputs (pass " .. pass .. ")"
					end
				end
			end
		end
	end
	return nil
end

-- P0 / P2: one evaluation -> record, STAGED (stage S3): a
-- sliced job runs one stage per slice, run_sync all of them in one call;
-- both run the same statements in the same order, so they give the same
-- record. Stages:
--   "build"    pipeline.build_begin, then build_step per slice: gen,
--              stamp, route (a budget of A* expansions per slice in a
--              sliced job, resumable), emit, pipe, prune
--   "check_a"  the test modes' faults ("evalerror" raises here, right
--              after the build), then verify's first part (plan, route,
--              belts)
--   "check_f"  verify's feeds group
--   "check_b"  verify's last part (geometry, power, fluids, compact)
--   "metrics"  metrics.compute and the record
--   "remove"   whatever the evaluation built is removed (also after a Lua
--              error in any stage: each runs under pcall, and the error
--              is the record's), the budget is charged
-- Between slices the candidate stands on the lab, and nothing of it moves
-- (its inserters are disabled, pipeline.lua's `deact`). ev is plain
-- data plus LuaEntity references (created, deact), all of it in storage.
-- The record keeps what the repair ladder reads (the verify groups, the
-- router's failed sinks and unmerged items, the plan's sinks); digest()
-- drops it.
local function ev_new(job, cand, kind, exp_cap, l2, di, bulk, rescue)
	-- "compact-faultgeom": the candidate is built from a geometry whose
	-- first block is one row taller than stamp lays it out (V2)
	local bc = cand
	if cand and kind == "faultgeom" then
		bc = copy(cand)
		bc.fault = "geometry-offset"
	end
	return { cand = cand, bc = bc, kind = kind, exp_cap = exp_cap, l2 = l2,
		di = di, bulk = bulk, rescue = rescue,
		created = {}, deact = job.sliced and {} or nil, stage = "build",
		rec = { key = cand and cand.key or "classic", cand = cand, ok = false } }
end

local EV = {}

-- Routing cannot move the stamped machines, inserters or required ports.
-- Their occupied tiles bound the footprint of this candidate from below.
local function stamp_area_floor(ev)
	local x0, y0, x1, y1 = math.huge, math.huge, -math.huge, -math.huge
	for _, e in ipairs(ev.created) do
		if e.valid and (e.type == "assembling-machine" or e.type == "furnace" or e.type == "inserter") then
			local b = e.bounding_box
			x0, y0 = math.min(x0, b.left_top.x), math.min(y0, b.left_top.y)
			x1, y1 = math.max(x1, b.right_bottom.x), math.max(y1, b.right_bottom.y)
		end
	end
	for _, p in ipairs(ev.bs.plan.supply_ports or {}) do
		x0, y0 = math.min(x0, p.x), math.min(y0, p.y)
		x1, y1 = math.max(x1, p.x + 1), math.max(y1, p.y + 1)
	end
	if x1 < x0 then return 0 end
	return (math.ceil(x1 - 0.01) - math.floor(x0 + 0.01))
		* (math.ceil(y1 - 0.01) - math.floor(y0 + 0.01))
end

function EV.build(job, args, P, ev, budget)
	local ea = eval_args(args, ev)
	if not ev.bs then ev.bs = P.build_begin(ea, ev.bc) end
	local built = P.build_step(ea, ev.bs, budget)
	if job.area_limit and ev.bs.stage == "route" and not ev.bs.rs then
		local bound = stamp_area_floor(ev)
		if bound > job.area_limit then
			ev.rec.area_floor, ev.rec.W, ev.rec.H = bound, ev.bs.width, ev.bs.height
			ev.stage = "remove"
			return
		end
	end
	if built then
		ev.built = built
		ev.bs = nil
		ev.stage = "check_a"
	end
end

function EV.check_a(job, args, P, ev)
	local rec, cand, kind, built = ev.rec, ev.cand, ev.kind, ev.built
	if kind == "evalerror" then
		error("compact-evalerror: injected fault after the build", 0)
	end
	if not ev.vs and cand and FAULT[kind] then
		rec.fault = FAULT[kind](args, built, ev.created) or false
	elseif cand and kind == "faultgeom" then
		rec.fault = "G block 1 one row taller than stamped"
	end
	ev.vs = verify.check_a(check_args(args, built, ev.created, job.st.u), ev.vs, job.sliced)
	if ev.vs.progress_belts then return end
	ev.stage = "check_f"
end

function EV.check_f(job, args, P, ev)
	if not verify.check_f(check_args(args, ev.built, ev.created, job.st.u), ev.vs, job.sliced) then return end
	ev.stage = "check_b"
end

function EV.check_b(job, args, P, ev)
	ev.v = verify.check_b(check_args(args, ev.built, ev.created, job.st.u), ev.vs, job.sliced)
	if not ev.v then return end
	ev.entities, ev.vs = ev.vs.ents, nil
	ev.stage = "metrics"
end

function EV.metrics(job, args, P, ev)
	local rec, cand, kind, built, v = ev.rec, ev.cand, ev.kind, ev.built, ev.v
	local m = (not cand or v.ok) and measure(args, built, ev.entities)
	ev.entities, ev.v = nil, nil
	rec.ok = v.ok
	rec.verify = verify.digest(v)
	rec.groups = v.groups
	rec.fails = v.failures
	rec.lane_worst = v.groups.compact.lane_worst
	-- the V5 / V14 offenders, for the report (what the ladder saw)
	local gc = v.groups.compact
	if (gc.lane_slack or 0) > 0 then rec.lane_slack_at = gc.lane_slack_at end
	if (gc.trunk_cover or 0) > 0 then rec.trunk_cover_at = gc.trunk_cover_at end
	if m then
		rec.A, rec.T = m.A, m.T
		rec.real_w, rec.real_h = m.real_w, m.real_h
		rec.supply_ports = #(built.plan.supply_ports or {})
		rec.connections = rec.supply_ports + #(built.plan.item_exports or {})
			+ #(built.plan.fluid_exports or {}) + #(built.plan.waste_ports or {})
			+ #(built.plan.heat and built.plan.heat.ports or {})
		rec.logistics, rec.equipment = m.n.logistics, m.n.equipment
	end
	rec.rate_error = 0
	for _, target in pairs(built.plan.target_rates or {}) do
		if target.expected and target.requested > 0 then
			rec.rate_error = math.max(rec.rate_error, math.abs(target.expected / target.requested - 1))
		end
	end
	-- Classic does not promise the extra Compact lane reserve. Its physical
	-- routing, geometry, feeds, power and thermal checks still matter here.
	rec.comparable_classic = not cand
	for _, failure in ipairs(v.failures) do
		if failure.group ~= "compact" or failure.counter ~= "lane_slack" then
			rec.comparable_classic = false
			break
		end
	end
	rec.usable_classic = rec.comparable_classic
		and (not rec.lane_worst or rec.lane_worst * job.st.u <= 1.00005)
	rec.W, rec.H, rec.WH = built.w, built.h, built.w * built.h
	rec.pred_area = built.geometry and built.geometry.pred_area
	rec.west_excluded = built.geometry and built.geometry.west_excluded
	rec.expansions = built.routes and built.routes.expansions
	rec.budget_exhausted = built.routes and built.routes.budget_exhausted
	rec.failed_sinks = built.routes and built.routes.failed_sinks
	rec.unmerged_items = built.routes and built.routes.unmerged_items
	rec.unmerged = rec.unmerged_items -- digest-visible copy (strip drops the heavy one)
	rec.unmerged_west = built.routes and built.routes.unmerged_west
	rec.sinks = built.plan and built.plan.sinks
	-- the blocks whose pipe sinks the piper could not reach ("fluid to
	-- x,y": the repair ladder's channel below), the exact pole plan
	-- (stamp: block poles, fill-ins, relays; prune: redundant poles taken
	-- back, wires added)
	local blks, seen = {}, {}
	for _, u in ipairs((built.pipes and built.pipes.unpiped) or {}) do
		local x, y = tostring(u):match("to (%-?%d+),(%-?%d+)$")
		if x then
			for _, ps in ipairs((built.plan and built.plan.pipe_sinks) or {}) do
				if ps.x == tonumber(x) and ps.y == tonumber(y) and ps.blk
					and not seen[ps.blk] then
					seen[ps.blk] = true
					blks[#blks + 1] = ps.blk
				end
			end
		end
	end
	table.sort(blks)
	rec.unpiped_blks = blks
	if cand then
		local pp = built.plan and built.plan.pole_plan
		if pp then
			rec.pole_plan = { block = pp.block, fills = pp.fills, relays = pp.relays,
				failed = pp.failed,
				pruned = built.redundant and built.redundant.pruned or nil,
				wires = built.redundant and built.redundant.wires or nil }
		end
	end
	rec.pipe_pops = built.pipe_pops
	rec.route_hwork = built.route_hwork
	rec.prune_work = built.prune_work
	if not cand then
		rec.route_pass_expansions = built.routes and built.routes.pass_expansions
		rec.routes_complete = built.routes and built.routes.routed == built.routes.total
			and built.routes.unmerged == 0 and built.routes.build_failed == 0
	end
	if cand and (built.plan.geometry_mismatch or 0) > 0 then
		log_bug(rec.key, "geometry mismatch x" .. built.plan.geometry_mismatch)
		rec.bug = "geometry mismatch"
	end
	-- S11 debug: the DI stamp's identity-miss detail rides the record
	if cand and built.plan and built.plan.di_dbg then
		rec.di_dbg = built.plan.di_dbg
	end
	-- A direct-insertion candidate is eligible only if it places a joined block.
	if cand and cand.di then
		rec.di_fused = built.plan and built.plan.di_groups
			and #built.plan.di_groups > 0 or false
	end
	-- A bulk candidate is eligible only if it places a bulk inserter. Record
	-- which steps use them so a repair can restore the configured inserters.
	if cand and cand.bulk then
		rec.bulk_n = built.plan and built.plan.bulk_n or 0
		rec.bulk_fused = (rec.bulk_n or 0) > 0
		local seen = {}
		rec.bulk_steps = {}
		for _, sl in ipairs((built.plan and built.plan.slots) or {}) do
			if sl.bulk and not seen[sl.si] then
				seen[sl.si] = true
				rec.bulk_steps[#rec.bulk_steps + 1] = sl.si
			end
		end
		table.sort(rec.bulk_steps)
		if rec.bulk_steps[1] == nil then rec.bulk_steps = nil end
	end
	if cand and not rec.bug then
		for _, f in ipairs(v.failures) do
			if BUG[f.group .. "." .. f.counter] then
				rec.bug = f.group .. "." .. f.counter
				log_bug(rec.key, rec.bug .. "=" .. tostring(f.n))
				break
			end
		end
	end
	-- "compact-repairerror": a seed's evaluation fails with a repairable
	-- failure (route.unrouted without a failed sink: west + 1), so the
	-- ladder builds a repaired candidate, and that one raises inside
	-- layout.geometry (run_sync marks it)
	if kind == "repairerror" and cand and not rec.bug then
		rec.ok = false
		rec.injected = true
		rec.failed_sinks = {}
		table.insert(rec.fails, 1, { group = "route", counter = "unrouted", n = 1 })
		table.insert(rec.verify.failures, 1, "route.unrouted=1 (injected)")
	end
	-- A kept stamp without an export must not be modified to measure its labels.
	local measure_bounds = not cand and (job.sliced or args.blueprint)
		or cand and rec.ok and job.sliced and args.keep
	ev.stage = measure_bounds and "bounds" or "remove"
end

local function blueprint_bounds(args, built, created, progress)
	local w, h, _, panels = supply.prepare(args.stamp_surface, args.force, built.area,
		built.plan, built.belt_set, created, args.russian, progress)
	for _, panel in ipairs(panels or {}) do created[#created + 1] = panel end
	return w, h
end

-- Include the same external panels as a separately delivered Classic blueprint.
function EV.bounds(job, args, P, ev)
	ev.rec.export_w, ev.rec.export_h = blueprint_bounds(args, ev.built, ev.created, job.sliced and ev)
	if ev.rec.export_w == false then return end
	ev.stage = "remove"
end

-- the last stage: returns the record
function EV.remove(job, args, P, ev)
	local rec, cand, kind, st = ev.rec, ev.cand, ev.kind, job.st
	if not destroy_created(ev.created, job.sliced and ev) then return end
	if ev.err then
		rec.ok = false
		rec.error = ev.err
		rec.bug = "lua error"
		log_bug(rec.key, rec.error)
	end
	-- what the build created (P0's sizes the route slices)
	rec.n_created = #ev.created
	-- Charge shared-belt candidates to a separate budget, including repairs
	-- that remove the shared belt.
	if ev.rescue then
		-- Use a separate budget for retries with a larger routing cap.
		st.resevals = st.resevals + 1
		st.resexp = st.resexp + (rec.expansions or 0)
	elseif ev.di then
		-- Give direct-insertion candidates their own budget, even with bulk inserters.
		st.dievals = st.dievals + 1
		st.diexp = st.diexp + (rec.expansions or 0)
	elseif ev.bulk then
		-- Give bulk variants a separate budget so they cannot cut short the ordinary search.
		st.buevals = st.buevals + 1
		st.buexp = st.buexp + (rec.expansions or 0)
	elseif ev.l2 then
		st.l2evals = st.l2evals + 1
		st.l2exp = st.l2exp + (rec.expansions or 0)
	else
		st.evals = st.evals + 1
		st.exp = st.exp + (rec.expansions or 0)
	end
	-- a profiled job (jobs.lua): the evaluation's work, next to its slices'
	-- AETHER-ARCHITECT-TIMING lines (log text only)
	if args.profile then
		log("AETHER-ARCHITECT-TIMING-EVAL " .. args.profile .. " e" .. st.evals .. " "
			.. rec.key .. " exp=" .. tostring(rec.expansions) .. " pops="
			.. tostring(rec.pipe_pops) .. " created=" .. rec.n_created)
	end
	if kind == "forcefail" or compact.FORCE_FAIL then
		rec.ok = false
		rec.forced = true
	end
	-- fault modes: a candidate whose build offered no site for the fault is
	-- failed like forcefail, so every plan of the mode must ship classic;
	-- a faulted candidate that still verifies would win and show up there
	if cand and (FAULT[kind] or kind == "faultgeom") and not rec.fault
		and not rec.bug then
		rec.ok = false
		rec.forced = true
	end
	return rec
end

-- the evaluation's next stage (one slice); its record once it is done
local function ev_step(job, args, P, ev, budget)
	if ev.stage == "remove" then return EV.remove(job, args, P, ev) end
	local okp, err = pcall(EV[ev.stage], job, args, P, ev, budget)
	if not okp then
		-- a Lua error in any stage is the evaluation's:
		-- the record says so, what it built goes
		ev.err = tostring(err)
		ev.bs, ev.built, ev.vs, ev.v = nil, nil, nil, nil
		ev.stage = "remove"
	end
	-- run_sync goes straight on; a sliced job removes in its own slice
	if ev.stage == "remove" and not job.sliced then
		return EV.remove(job, args, P, ev)
	end
	return nil
end

-- The repair ladder's next candidate for a failed record, or nil (no
-- repair applies, or every applicable one is capped: abandon the seed).
-- Returns the new candidate, the list of reasons and the list of actions.
-- THE REPAIR MAP (S4 adds the channels and the poles). The
-- failing sink's slot and block come from the stamp's sink tags, a failed
-- pipe's block from its pipe sink (rec.unpiped_blks), the boundaries'
-- keys and rows from the candidate's geometry (rec.chan_info):
--   near / prime tail unrouted or unfed            west + 1
--   far tail unrouted or unfed                    channel above + 1, then west + 1
--   spur sink unrouted or unfed on large plans     four rows at its approach,
--                                                  then west + 1
--   drain sink unrouted or unfed                   east + 1
--   two inputs on a tail (V7)                      west + 1
--   unmerged item, stranded row, lane overload,
--   trunk lane slack (V5)                          east + 1 (the heads' side)
--   fluid unpiped                                  the channel below the
--                                                  consumer block + 1, then
--                                                  west + 1
--   power (unconnected consumer, split grid,
--   removable pole) with exact poles               poles = "classic"
--   trunk coverage (V14)                           the consuming steps'
--                                                  rows greedy
-- then, when nothing above applies or everything is capped, the steps'
-- chest pairs off (demotion), then the seed is abandoned.
function compact.repair(cand, rec, m)
	if rec.ok or rec.bug or rec.forced or not rec.groups then
		return nil
	end
	-- failures no corridor fixes fall through to the demotion rung
	local west, east, poles = false, false, false
	local chan = {}
	local spur_room = false
	local why, acts = {}, {}
	local ci = rec.chan_info
	local b1 = ci and cand.chan and cand.chan.profile ~= "classic"
	-- the boundary above / below block b: its key in cand.chan.over and
	-- its rows now
	local function above(b)
		local blk = ci and b and ci.blocks[b]
		if not blk then return nil end
		return blk.key, blk.c_above
	end
	local function below(b)
		local blk = ci and b and ci.blocks[b]
		if not blk then return nil end
		local nxt = ci.blocks[b + 1]
		if nxt then return nxt.key, nxt.c_above end
		return "bottom", ci.bottom
	end
	-- a boundary one row taller, else (capped, or not a B1 candidate) the
	-- west margin
	local function raise(k, v, spur)
		local wide_spur = spur and m.large
		local cap = wide_spur and 4 or compact.CHANNEL_CAP
		if b1 and k and v < cap then
			chan[k] = math.max(chan[k] or 0, wide_spur and cap or v + 1)
			spur_room = spur_room or wide_spur
		else
			west = true
		end
	end
	local function sink_fail(slot, blk, dir)
		if slot == "drain" then
			east = true
		elseif slot == "spur" then
			local key, rows
			if dir == defines.direction.north then
				key, rows = below(blk)
			else
				key, rows = above(blk)
			end
			raise(key, rows, true)
		elseif slot == "far" then
			raise(above(blk))
		else
			west = true
		end
	end
	local groups = rec.groups
	for _, f in ipairs(rec.fails or {}) do
		local k = f.group .. "." .. f.counter
		if k == "route.unrouted" then
			for _, fs in ipairs(rec.failed_sinks or {}) do
				if not rec.budget_exhausted or (fs.slot == "spur"
					and (fs.reason == "no-path" or fs.reason == "blocked-approach")) then
					sink_fail(fs.slot, fs.blk, fs.dir)
				end
			end
			if not rec.failed_sinks or not rec.failed_sinks[1] then
				west = true
			end
		elseif k == "belts.sinks_unfed" then
			for _, u in ipairs(groups.belts.sinks_unfed_at or {}) do
				local sk = rec.sinks and u.sink and rec.sinks[u.sink]
				sink_fail(sk and sk.slot, sk and sk.blk, sk and sk.dir)
			end
		elseif k == "compact.tails" then
			west = true
		elseif k == "route.unmerged" or k == "belts.stranded_sources"
			or k == "route.lane_overloads" then
			-- Widen the margin on the side the blocked output actually faces.
			if k == "route.unmerged" and (rec.unmerged_west or 0) > 0
				and (cand.west or m.margin) < m.wcap then
				west = true
			else
				east = true
			end
		elseif k == "compact.lane_slack" then
			-- a trunk lane can be relieved by a merge elsewhere; a row's or
			-- a sink's own load is fixed by the row caps (not a corridor)
			local trunk = false
			for _, at in ipairs(groups.compact.lane_slack_at or {}) do
				if at.kind == "trunk" then trunk = true end
			end
			if trunk then east = true end
		elseif k == "route.unpiped" or k == "fluids.unpiped" then
			local any = false
			for _, b in ipairs(rec.unpiped_blks or {}) do
				raise(below(b))
				any = true
			end
			if not any then west = true end
		elseif f.group == "power" then
			poles = true
		end
		why[#why + 1] = k .. "=" .. tostring(f.n)
	end
	if rec.budget_exhausted and not spur_room then return nil end
	local c = copy(cand)
	local changed = false
	-- Fix a missing spur corridor before retrying the same geometry with other costs.
	if not spur_room and (c.costs == "tidy" or c.costs == "tidy2") and rec.groups
		and rec.groups.route and (rec.groups.route.unrouted or 0) > 0 then
		c.costs = "classic"
		acts[#acts + 1] = "costs=classic"
		c.key = compact.key(c)
		return c, why, acts
	end
	-- a split or uncovered grid: the classic pole rows for this candidate
	if poles and c.poles == "exact" then
		c.poles = "classic"
		changed = true
		acts[#acts + 1] = "poles=classic"
	end
	local keys = {}
	for k in pairs(chan) do keys[#keys + 1] = k end
	table.sort(keys)
	for _, k in ipairs(keys) do
		c.chan.over = c.chan.over or {}
		c.chan.over[k] = chan[k]
		changed = true
		acts[#acts + 1] = "chan " .. k .. "=" .. chan[k]
	end
	local w0 = c.west or m.margin
	local e0 = c.east or m.margin
	if west and w0 < m.wcap then
		c.west = w0 + 1
		changed = true
		acts[#acts + 1] = "west=" .. c.west
	end
	if east and e0 < m.ecap then
		c.east = e0 + 1
		changed = true
		acts[#acts + 1] = "east=" .. c.east
	end
	-- V14 trunk coverage is a row-size problem, not a corridor: the steps
	-- consuming the short items keep greedy rows (balanced off, per step)
	for _, si in ipairs(rec.cover_consumers or {}) do
		c.demote[si] = c.demote[si] or {}
		if c.balanced and not c.demote[si].balanced then
			c.demote[si].balanced = true
			changed = true
			acts[#acts + 1] = "greedy " .. si
		end
	end
	-- a producer row that cannot join its trunk, or a
	-- trunk bin its rows leave short, once the corridor rungs above have
	-- nothing left to widen: lane-planned rows everywhere (layout
	-- row_plan's lane / f_out; the per-step forecast already lane-plans
	-- the steps it can see failing). Last, not first: ahead of the
	-- corridors it spent the rounds an east-widened winner needed
	-- (sw-superconductor-10 3184 -> 3876, r022p)
	local gr, gc = rec.groups.route or {}, rec.groups.compact or {}
	if not changed and not c.lanes and ((gr.unmerged or 0) > 0
		or (gr.lane_overloads or 0) > 0 or (gc.trunk_cover or 0) > 0
		or (gc.flow_short or 0) > 0) then
		c.lanes = true
		changed = true
		acts[#acts + 1] = "lanes"
	end
	if not changed then
		-- 3. demotions: the steps' chest pairs off (the only structural
		-- feature with a per-step switch so far)
		if c.chest_pair and rec.chest_steps then
			for _, si in ipairs(rec.chest_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].chest_pair then
					c.demote[si].chest_pair = true
					changed = true
					acts[#acts + 1] = "chest_pair off " .. si
				end
			end
		end
	end
	if not changed then
		-- 4. per-step pairs off (S6c): lane failures the corridor rungs
		-- could not relieve, step by step - dropping one step's pair
		-- geometry is cheaper than the all-or-nothing rung below
		if c.pairs and rec.pair_steps then
			for _, si in ipairs(rec.pair_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].pairs then
					c.demote[si].pairs = true
					changed = true
					acts[#acts + 1] = "pairs off " .. si
				end
			end
		end
	end
	if not changed and c.pairs then
		-- 5. mirrored pairs off (S6): a lane failure the corridor rungs
		-- could not relieve - pair geometry is the last structural
		-- feature left to drop before abandoning the seed
		c.pairs = false
		changed = true
		acts[#acts + 1] = "pairs off"
	end
	if not changed then
		-- 5a. per-step spur pairs off (S8a): a spur pair the corridor
		-- rungs could not feed/route - dropping one step's spur pairing
		-- is cheaper than the all-or-nothing rung below (mirrors the
		-- pairs rung; layout.all_row_plans honours demote[si].spur_pair)
		if c.spur_pair and rec.spur_pair_steps then
			for _, si in ipairs(rec.spur_pair_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].spur_pair then
					c.demote[si].spur_pair = true
					changed = true
					acts[#acts + 1] = "spur_pair off " .. si
				end
			end
		end
	end
	if not changed and c.spur_pair then
		-- 5b. spur pairs off (S8a): every spur step returns to single
		-- rows before the whole pairs feature goes
		c.spur_pair = false
		changed = true
		acts[#acts + 1] = "spur_pair off"
	end
	if not changed then
		-- 5c. per-step lane2 packs off (S10): a packed far row the
		-- corridor/routing rungs could not feed - unpacking one step's
		-- third ingredient back onto its own spur row is cheaper than
		-- the whole-feature rung below (layout.step_geometry honours
		-- demote[si].lane2; D-005 lesson: per-step first)
		if c.lane2 and rec.lane2_steps then
			for _, si in ipairs(rec.lane2_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].lane2 then
					c.demote[si].lane2 = true
					changed = true
					acts[#acts + 1] = "lane2 off " .. si
				end
			end
		end
	end
	if not changed and c.lane2 then
		-- 5d. lane2 off (S10, D-005): without a whole-feature rung the
		-- feature is unremovable mid-search; every packed step returns
		-- to its spur row before the tracks/pairs features go
		c.lane2 = false
		changed = true
		acts[#acts + 1] = "lane2 off"
	end
	if not changed then
		-- 5e. per-step DI fusions off (S11): a fused band the corridor/
		-- routing rungs could not feed - un-fusing one P/C pair back to
		-- belt geometry is cheaper than the whole-feature rung below
		-- (layout.di_scan honours demote[si].di; D-005 lesson: per-step
		-- first)
		if c.di and rec.di_steps then
			for _, si in ipairs(rec.di_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].di then
					c.demote[si].di = true
					changed = true
					acts[#acts + 1] = "di off " .. si
				end
			end
		end
	end
	if not changed and c.di then
		-- 5f. DI off (S11): without a whole-feature rung the feature is
		-- unremovable mid-search; every fused pair returns to belt
		-- geometry before the tracks/pairs features go
		c.di = false
		changed = true
		acts[#acts + 1] = "di off"
	end
	if not changed then
		-- 5g. per-step bulk off (S12): a bulk-stamped slot the
		-- corridor/routing rungs could not feed - returning one step's
		-- near/di slots to the configured class is cheaper than the
		-- whole-feature rung below (layout.stamp's bulk_for honours
		-- demote[si].bulk; D-005 lesson: per-step first)
		if c.bulk and rec.bulk_steps then
			for _, si in ipairs(rec.bulk_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].bulk then
					c.demote[si].bulk = true
					changed = true
					acts[#acts + 1] = "bulk off " .. si
				end
			end
		end
	end
	if not changed and c.bulk then
		-- 5h. bulk off (S12): without a whole-feature rung the feature
		-- is unremovable mid-search; every bulk-stamped slot returns to
		-- the configured inserter before the tracks/pairs features go
		c.bulk = false
		changed = true
		acts[#acts + 1] = "bulk off"
	end
	if not changed and c.tracks then
		-- 6. tracks off (S7c): the tracked internal flows return east;
		-- the margin shrinks back and the classic channel rows come
		-- between the blocks again
		c.tracks = false
		changed = true
		acts[#acts + 1] = "tracks off"
	end
	if not changed and c.fluid_manifold then
		-- 6b. fluid manifold off (S8b): a fluid failure the corridor rungs
		-- could not relieve - the plan returns to per-block header/flank/
		-- riser geometry (the classic fluid anatomy)
		c.fluid_manifold = false
		changed = true
		acts[#acts + 1] = "fluid_manifold off"
	end
	if not changed and rec.exit_steps then
		-- 7. exit rungs (S7c pre-work taxonomy, D-002): targets whose
		-- producer row has no exit belt (targets_without_exit) and
		-- steps whose flow grew extra exits - the failing step's rows
		-- go greedy (balanced off) so the head's run-out and the trunk
		-- bins re-size away from the stuck geometry
		for _, si in ipairs(rec.exit_steps) do
			c.demote[si] = c.demote[si] or {}
			if not c.demote[si].balanced then
				c.demote[si].balanced = true
				changed = true
				acts[#acts + 1] = "greedy-exit " .. si
			end
		end
	end
	if not changed then
		-- 8. per-step west flow off (S7b): a lane or routing failure the
		-- corridor and pairs rungs could not relieve - one step's
		-- output returns to east geometry before the whole feature goes
		if c.flow == "west" and rec.flow_steps then
			for _, si in ipairs(rec.flow_steps) do
				c.demote[si] = c.demote[si] or {}
				if not c.demote[si].flow then
					c.demote[si].flow = true
					changed = true
					acts[#acts + 1] = "flow off " .. si
				end
			end
		end
	end
	if not changed and c.flow == "west" then
		-- 9. west flow off (S7b): every output runs east again
		c.flow = "east"
		changed = true
		acts[#acts + 1] = "flow off"
	end
	if not changed then return nil end
	c.key = compact.key(c)
	return c, why, acts
end

-- P4: the winner rebuilt, re-verified and measured; `created` collects
-- what it builds (the caller removes it if P4 fails). Called inside pcall;
-- kind "p4error" injects a Lua error after the rebuild
local function build_final(args, P, cand, created, kind, u)
	local fa = shallow(args)
	fa.keep = true
	fa.trace = true
	fa.blueprint = nil
	fa.mode = "compact"
	fa.created = created
	local built = P.build_one(fa, cand)
	if kind == "p4error" then
		error("compact-p4error: injected fault after the final rebuild", 0)
	end
	local v = check(args, built, created, u or compact.LANE_U)
	local m = measure(args, built)
	return built, v, m
end

-- the shipped compact build: the caller's blueprint, then (keep = false)
-- the build removed again, exactly what it created
local function deliver(args, built, created, progress)
	if args.blueprint and not (progress and progress.remove_next) then
		local w, h, err = supply.blueprint(args.blueprint, args.stamp_surface, args.force, built.area, built.plan, args.keep,
			built.belt_set, created, args.russian, progress)
		if w == false then return false end
		if not w then error(err or "external display placement failed", 0) end
		supply.set_icons(args.blueprint, args.targets, true)
		if w and h then built.w, built.h = w, h end
	end
	return args.keep or destroy_created(created, progress)
end

-- Rank only verified candidates. A smaller area can pay for extra logistics,
-- but charging for these costs keeps narrow, connection-heavy layouts honest.
local PRACTICAL_MARGIN = 0.02
local function practical_cost(rec, ref)
	local function ratio(value, baseline)
		return math.log((1 + (value or 0)) / (1 + (baseline or 0)))
	end
	local function aspect(r)
		return math.max(r.real_w, r.real_h) / math.max(1, math.min(r.real_w, r.real_h))
	end
	return ratio(rec.A, ref.A)
		+ 0.22 * ratio(math.max(rec.real_w, rec.real_h), math.max(ref.real_w, ref.real_h))
		+ 0.16 * ratio(aspect(rec), aspect(ref))
		+ 0.50 * ratio(rec.connections or rec.supply_ports, ref.connections or ref.supply_ports)
		+ 0.40 * ratio(rec.logistics, ref.logistics)
		+ 0.20 * ratio(rec.equipment, ref.equipment)
		+ 2 * math.max(0, (rec.rate_error or 0) - 0.05)
end

local function select_winner(recs, a_cap)
	local ref = recs[1]
	local eligible = {}
	for _, r in ipairs(recs) do
		-- An option must actually change the stamped layout to be eligible.
		if r.ok and r.A and r.cand
				and (not a_cap or r.A <= a_cap)
				and (not ref.usable_classic or practical_cost(r, ref) < -PRACTICAL_MARGIN)
				and not (r.cand.di and r.di_fused == false)
				and not (r.cand and r.cand.bulk
					and r.bulk_fused == false) then
			eligible[#eligible + 1] = r
		end
	end
	if #eligible == 0 then return nil end
	local amin = math.huge
	for _, r in ipairs(eligible) do
		if r.A < amin then amin = r.A end
	end
	-- Mirrored spur and direct-insertion variants compete against unpaired
	-- footprints. Lane packing has a separate area margin.
	local unpaired_min
	for _, r in ipairs(eligible) do
		if r.cand and not r.cand.spur_pair and not r.cand.lane2
			and not r.cand.di then
			if not unpaired_min or r.A < unpaired_min then
				unpaired_min = r.A
			end
		end
	end
	local nolane2_min, plain_cost
	for _, r in ipairs(eligible) do
		if r.cand and not r.cand.lane2 then
			if ref.A then plain_cost = math.min(plain_cost or math.huge, practical_cost(r, ref)) end
			if not nolane2_min or r.A < nolane2_min then
				nolane2_min = r.A
			end
		end
	end
	-- A direct-insertion layout must fit within the best verified area without it.
	local nodi_min
	for _, r in ipairs(eligible) do
		if r.cand and not r.cand.di then
			if not nodi_min or r.A < nodi_min then
				nodi_min = r.A
			end
		end
	end
	local eligible2 = {}
	for _, r in ipairs(eligible) do
		if not (r.cand and (r.cand.spur_pair and unpaired_min
				and r.A > unpaired_min + 1e-9
			or r.cand.lane2 and nolane2_min
				and r.A > nolane2_min * (1 - compact.L2_MARGIN) + 1e-9
				and (not plain_cost or practical_cost(r, ref) + compact.L2_MARGIN >= plain_cost)
			or r.cand.di and nodi_min
				and r.A > nodi_min + 1e-9)) then
			eligible2[#eligible2 + 1] = r
		end
	end
	if eligible2[1] then
		eligible = eligible2
		-- (a margin-filtered lane2 arm may have been the minimum)
		amin = math.huge
		for _, r in ipairs(eligible) do
			if r.A < amin then amin = r.A end
		end
	end
	local winner, best_cost
	for _, r in ipairs(eligible) do
		local cost = ref.A and practical_cost(r, ref) or math.log(r.A)
		if not winner or cost < best_cost or (cost == best_cost
			and (r.T > winner.T or (r.T == winner.T and r.key < winner.key))) then
			winner, best_cost = r, cost
		end
	end
	return winner, amin, #eligible
end

local function digest(rec)
	return { key = rec.key, ok = rec.ok, A = rec.A, T = rec.T, W = rec.W,
		H = rec.H, real_w = rec.real_w, real_h = rec.real_h,
		lane_worst = rec.lane_worst, expansions = rec.expansions,
		supply_ports = rec.supply_ports, connections = rec.connections, logistics = rec.logistics,
		equipment = rec.equipment, rate_error = rec.rate_error,
		failures = rec.verify and rec.verify.failures or nil,
		unmerged = rec.unmerged,
		area_floor = rec.area_floor, error = rec.error, bug = rec.bug, forced = rec.forced,
		forced_win = rec.forced_win, seed = rec.seed, round = rec.round,
		pred = rec.pred, safe = rec.safe,
		budget_exhausted = rec.budget_exhausted,
		lane_slack_at = rec.lane_slack_at, trunk_cover_at = rec.trunk_cover_at,
		fault = rec.fault, injected = rec.injected, pole_plan = rec.pole_plan,
		p3 = rec.p3, west_excluded = rec.west_excluded,
		di_dbg = rec.di_dbg, di_fused = rec.di_fused,
		bulk_n = rec.bulk_n, bulk_fused = rec.bulk_fused }
end

local function evals_for(machines)
	for _, b in ipairs(compact.BUDGET) do
		if machines <= b[1] then return b[2] end
	end
	return compact.BUDGET[#compact.BUDGET][2]
end

-- what the demotion rungs act on, from the candidate's geometry: its
-- chest-paired steps (A8), the steps consuming the items a failed trunk
-- coverage (V14) named, and every block's channel boundary (its key in
-- cand.chan.over and its rows: the channel repairs)
local function demotion_targets(args, P, cand, rec)
	local G = layout.geometry(args.result.steps, P.compact_ctx(args, cand))
	local chest = {}
	if cand.chest_pair then
		for si, geo in ipairs(G.geos) do
			if geo.chest_pair then chest[#chest + 1] = si end
		end
	end
	-- S6c: the steps whose rows ship as mirrored pairs (the ladder's
	-- per-step pairs demotion targets; layout.all_row_plans honours
	-- demote[si].pairs)
	local pair_steps = {}
	if cand.pairs then
		local seen = {}
		for _, b in ipairs(G.blocks) do
			if b.kind == "pair" and not seen[b.si] then
				seen[b.si] = true
				pair_steps[#pair_steps + 1] = b.si
			end
		end
		table.sort(pair_steps)
	end
	-- S8a: the steps whose rows ship as MIRRORED PAIRS WITH A SPUR (the
	-- ladder's per-step spur-pairs demotion targets; layout.all_row_plans
	-- honours demote[si].spur_pair). Only spur steps' pair blocks count:
	-- with the flag off no spur step ever pairs (pairable's spur branch),
	-- so this list is empty and the rung is inert.
	local spur_pair_steps = {}
	if cand.spur_pair then
		local seen = {}
		for _, b in ipairs(G.blocks) do
			if b.kind == "pair" and not seen[b.si] then
				local geo = G.geos[b.si]
				if geo and geo.spur then
					seen[b.si] = true
					spur_pair_steps[#spur_pair_steps + 1] = b.si
				end
			end
		end
		table.sort(spur_pair_steps)
	end
	-- S10: the steps whose far rows carry the packed third ingredient
	-- (the ladder's per-step lane2 demotion targets; layout.step_geometry
	-- honours demote[si].lane2). Only packed steps count: with the flag
	-- off no step packs, the list is empty and the rung is inert.
	local lane2_steps = {}
	-- S11: the fused-pair steps (the ladder's per-step DI demotion
	-- targets; layout.di_scan honours demote[si].di). With the flag
	-- off no pair fuses, the list is empty and the rung is inert.
	local di_steps = {}
	if cand.lane2 then
		local seen = {}
		for si, geo in ipairs(G.geos) do
			if geo.lane2 and not seen[si] then
				seen[si] = true
				lane2_steps[#lane2_steps + 1] = si
			end
		end
		table.sort(lane2_steps)
	end
	if cand.di and G.di then
		for si in pairs(G.di) do
			di_steps[#di_steps + 1] = si
		end
		table.sort(di_steps)
	end
	-- S7b: the steps whose blocks ship as west-flowing outputs (the
	-- ladder's per-step flow demotion targets; layout.geometry honours
	-- demote[si].flow)
	local flow_steps = {}
	if cand.flow == "west" then
		local seen = {}
		for _, b in ipairs(G.blocks) do
			if b.flow == "west" and not seen[b.si] then
				seen[b.si] = true
				flow_steps[#flow_steps + 1] = b.si
			end
		end
		table.sort(flow_steps)
	end
	-- S7c (D-002 exit rungs): the steps producing a target item whose
	-- exits failed verify - belts.targets_without_exit names them, and
	-- belts.extra_exits indicts every target item's producer (the
	-- count carries no per-item detail). These steps' rows go greedy.
	local exit_steps = {}
	do
		local blts = rec.groups and rec.groups.belts
		local want = {}
		if blts and (blts.targets_without_exit or {})[1] then
			for _, nm in ipairs(blts.targets_without_exit) do
				want["item/" .. nm] = true
			end
		elseif blts and (blts.extra_exits or 0) > 0 then
			for _, t in ipairs(args.targets or {}) do
				if t.name and t.kind ~= "fluid" then
					want[(t.kind or "item") .. "/" .. t.name] = true
				end
			end
		end
		if next(want) then
			local seen = {}
			for si, geo in ipairs(G.geos) do
				for _, nm in ipairs(geo.out_names or {}) do
					if want[nm] and not seen[si] then
						seen[si] = true
						exit_steps[#exit_steps + 1] = si
					end
				end
			end
			table.sort(exit_steps)
		end
	end
	local items, seen = {}, {}
	for _, at in ipairs(rec.trunk_cover_at or {}) do
		if at.item and not seen[at.item] then
			seen[at.item] = true
			items[#items + 1] = at.item
		end
	end
	table.sort(items)
	local chan = { blocks = {}, bottom = G.bottom }
	for i, b in ipairs(G.blocks) do
		chan.blocks[i] = { key = b.key, c_above = b.c_above }
	end
	return chest[1] and chest or nil, layout.belt_consumers(G.geos, items),
		chan, pair_steps[1] and pair_steps or nil,
		flow_steps[1] and flow_steps or nil,
		exit_steps[1] and exit_steps or nil,
		spur_pair_steps[1] and spur_pair_steps or nil,
		lane2_steps[1] and lane2_steps or nil,
		di_steps[1] and di_steps or nil
end

----------------------------------------------------------------- engine

-- The engine is a JOB: its state between steps is plain
-- data (numbers, strings, booleans and tables of them; no functions), plus
-- the LuaEntity lists of the build standing on the lab, so the GUI keeps
-- it in `storage` and runs one step per slice (scripts/jobs.lua), and it
-- survives save/load and joins mid-job.
--
--   compact.job_new(args)            -> job (args: pipeline.build's args;
--                                       only args.mode and args.result
--                                       are read, and the job keeps
--                                       neither of them)
--   compact.job_step(job, args, P)   -> nil while the job runs; the shipped
--                                       build (built, with built.compact)
--                                       from the step that finishes it
--   compact.job_final(job)           -> true when the next step delivers
--                                       (it alone uses args.blueprint)
--   compact.job_label(job)           -> the next step's phase and stage
--                                       ("P2.route"), for the profiler
--   compact.job_abort(job, surface)  -> removes what the job has standing
--                                       on the lab (cancelled or failed)
--   compact.run_sync(args, P)        -> every step in one call
--
-- Each step advances one stage, one recipe batch, or one batch of widths.
-- The belt router budgets search and placement independently.
-- A pipe stage spends at most
-- job.budget.pops search steps (piper.lua's resumable route), a prune
-- stage job.budget.prune work units (layout.prune_step); the classic
-- reference's work sizes all three. A job started by scripts/jobs.lua is SLICED
-- (job.sliced): the budgets apply, a candidate's inserters are
-- built disabled while it stands between slices, and an evaluation's
-- removal gets its own slice. run_sync runs the same steps in one call
-- without budgets. Every step runs the same statements in the same order
-- either way, so the job ships what run_sync ships.
--
-- Phases: "P0" the classic reference; "PF" the identity candidate (the
-- p4fail / p4error test modes); "P1" the seeds, P1_CHUNK widths a step;
-- "P2" one seed or repaired candidate (an evaluation); "P4" selection and
-- the final build; "identity" is a single-step job; "done".

compact.P1_CHUNK = 2 -- widths P1 enumerates per step
-- The work one slice of a sliced job may do. The yardstick is the classic
-- reference's whole build (the gate's 1 x), in A* expansions of the
-- engine's router: its expansions, its heuristic's distance computations
-- as the classic router makes them (unmemoised, SLICE_H per expansion),
-- SLICE_ENTITY per entity it created, SLICE_POP per pipe search step
-- (frontier pop) and its pole prune's work (layout.prune_step's units).
-- Measured on the corpus and the sweep: an entity costs about 3
-- expansions, a pipe pop ~100. A pipe or prune slice takes a share, and at
-- least the MIN. Before the reference is known (its own build) the
-- budgets come from its build so far and grow every slice: prune
-- slices start at the share of its stamp's entities, pipe slices at
-- the share of everything it did before (its routing, piping and pruning
-- ARE the classic build's; doubling keeps the largest slice near half of
-- any of them and the slices few)
compact.SLICE_H = 50
compact.SLICE_ENTITY = 3
compact.SLICE_POP = 100
compact.SLICE_SHARE = 4
compact.SLICE_EXP_MIN = 50
compact.SLICE_POPS_MIN = 10
compact.SLICE_POPS_MAX = 96
compact.STATIC_CHUNK = 250 -- recipes per slice (P0.static)
local PRUNE_SLICE_WORK = 2400

-- evaluation records keep what the repair ladder reads only until the
-- ladder has read it: the selection, P4 and the report need none of these
local HEAVY = { "groups", "fails", "sinks", "failed_sinks", "unmerged_items",
	"chest_steps", "cover_consumers", "chan_info", "unpiped_blks",
	"pair_steps", "flow_steps", "exit_steps", "spur_pair_steps",
	"lane2_steps", "di_steps", "bulk_steps" }
local function strip(rec)
	for _, k in ipairs(HEAVY) do rec[k] = nil end
	return rec
end

function compact.job_new(args)
	local mode = args.mode or ""
	-- the modes pipeline.build sends to the engine, and only those: any
	-- other mode (also an unknown "compact-..." one) is one step, the
	-- classic build, so a job of any mode ships what pipeline.build ships
	local kind = compact.MODES[mode]
	if not kind then
		return { kind = "classic", slices = 0, phase = "classic",
			st = { evals = 0, exp = 0 } }
	end
	-- debug test mode "compact-seed<N>": P2 runs seed N alone (with its
	-- repairs) and its last candidate ships as built, verified or not
	-- (like compact-identity), so its map can be looked at
	local seed_n = (kind == "seed")
		and (tonumber(mode:match("^compact%-seed(%d+)$"))
			or tonumber(mode:match("^compact%-seed(%d+)%-l2$"))
			or tonumber(mode:match("^compact%-seed(%d+)%-di$"))
			or tonumber(mode:match("^compact%-seed(%d+)%-bulk$"))) or nil
	-- calibration test mode "compact-u<NN>": the engine with lane slack
	-- u = NN / 100 (verify V5 and every candidate) instead of LANE_U
	local u = compact.LANE_U
	local u_pct = tonumber(mode:match("^compact%-u(%d+)$"))
	if u_pct then u = u_pct / 100 end
	local job = { kind = kind, seed_n = seed_n, u = u, slices = 0,
		-- The standard Compact search considers direct insertion in P0.
		resolve = (mode == "compact") or nil,
		-- Force shared far belts for this diagnostic search.
		force_lane2 = (mode == "compact-anatprobe-lane2"
			or mode:match("^compact%-seed%d+%-l2$")) and true or nil,
		-- Force direct insertion for this diagnostic search.
		force_di = (mode == "compact-anatprobe-di"
			or mode == "compact-anatprobe-bulkdi"
			or mode:match("^compact%-seed%d+%-di$")) and true or nil,
		-- Force bulk inserters for this diagnostic search.
		force_bulk = (mode == "compact-anatprobe-bulk"
			or mode == "compact-anatprobe-bulkdi"
			or mode == "compact-anatprobe-bulkcfg"
			or mode:match("^compact%-seed%d+%-bulk$")) and true or nil,
		-- S12 rate-MISS diagnostic: the bulk kind's search (same
		-- enumeration, same BULK_SEEDS budget) with the CONFIGURED
		-- class standing in for the bulk class (PHASE.P0 swaps
		-- static.bulk), so the bulk winner's geometry ships with the
		-- configured inserters - the A/B that separates "bulk entity
		-- live behaviour" from "geometry the extra budget reached"
		bulk_cfg = (mode == "compact-anatprobe-bulkcfg") or nil,
		st = { evals = 0, exp = 0, l2evals = 0, l2exp = 0,
			dievals = 0, diexp = 0, buevals = 0, buexp = 0,
			resevals = 0, resexp = 0, u = u } }
	-- drill fields stay classic in both modes (decision 13.5)
	for _, s in ipairs(args.result.steps) do
		if s.kind == "mine" then
			job.phase = "mine"
			return job
		end
	end
	if kind == "identity" then
		job.phase = "identity"
		return job
	end
	local machines = 0
	for _, s in ipairs(args.result.steps) do machines = machines + (s.count or 0) end
	job.machines = machines
	job.max_evals = evals_for(machines)
	job.phase = "P0"
	return job
end

-- the final build's steps that use the caller's blueprint
local DELIVER = { deliver = true, cdeliver = true }

function compact.job_final(job)
	if job.phase == "mine" then return job.mine and job.mine.stage == "finish" end
	if job.phase == "identity" or job.phase == "classic" then
		return true
	end
	if job.phase ~= "P4" then return false end
	if not job.p4 then return job.kind == "seed" end
	return DELIVER[job.p4.step] or false
end

-- the next step's phase and stage, e.g. "P2.route" (the slice profiler's
-- label, scripts/jobs.lua)
function compact.job_label(job)
	if job.mine then return "mine." .. job.mine.stage end
	local ev, p4 = job.ev, job.p4
	if ev then
		local s = ev.stage
		if s == "build" then s = ev.bs and ev.bs.stage or "gen" end
		if s == "check_b" then s = s .. "-" .. (ev.vs.b_step or "scan") end
		return job.phase .. "." .. s
	end
	if p4 then
		local s = p4.step
		if (s == "build" or s == "classic") and p4.bs then s = s .. "-" .. p4.bs.stage end
		if s == "check_b" then s = s .. "-" .. (p4.vs.b_step or "scan") end
		return "P4." .. s
	end
	if job.phase == "P0" and not job.static then return "P0.static" end
	if job.phase == "P1" then
		local p1 = job.p1
		return "P1." .. ((not p1 and "begin") or (p1.enumerated and "finish") or "widths")
	end
	return job.phase
end

-- the largest build area the job has evaluated (W x H at the caller's
-- origin), for a caller cleaning up after an error the engine did not
-- contain
function compact.job_extent(job)
	local w, h = 0, 0
	for _, r in ipairs(job.recs or {}) do
		if (r.W or 0) > w then w = r.W end
		if (r.H or 0) > h then h = r.H end
	end
	return w, h
end

-- a cancelled or failed job: whatever it has standing on the lab goes (the
-- evaluation in flight, the final build in progress). `surface`: the stamp
-- surface, for the classic final build (untraced, so removed by its area,
-- as the classic build itself clears it)
function compact.job_abort(job, surface)
	if job.mine and job.mine.cleared and surface and surface.valid then
		for _, e in pairs(surface.find_entities_filtered{area = job.mine.area}) do e.destroy() end
	end
	local ev, p4 = job.ev, job.p4
	if ev and ev.created then destroy_created(ev.created) end
	if p4 then
		if p4.created then destroy_created(p4.created) end
		local bs, built = p4.bs, p4.built
		local area = (built and built.area) or (bs and bs.stage ~= "gen"
			and (bs.stage ~= "stamp" or bs.cleared) and bs.area)
		if not p4.created and area and surface and surface.valid then
			for _, e in pairs(surface.find_entities_filtered{ area = area }) do
				if e.valid then e.destroy() end
			end
		end
	end
	job.ev, job.p4 = nil, nil
end

local function exp_cap(job, l2, di, bulk, rescue)
	if rescue then
		return math.min((job.max_exp_res or 0) - job.st.resexp,
			job.per_eval * compact.RESCUE_FACTOR)
	end
	if bulk and not di then
		-- S12: the bulk arms ride their OWN budget line (di+bulk arms
		-- count as DI arms - the di line is the scarcer feature)
		return math.min((job.max_exp_bu or 0) - job.st.buexp, job.per_eval)
	end
	if di then
		return math.min((job.max_exp_di or 0) - job.st.diexp, job.per_eval)
	end
	if l2 then
		return math.min((job.max_exp_l2 or 0) - job.st.l2exp, job.per_eval)
	end
	return math.min(job.max_exp - job.st.exp, job.per_eval)
end

-- a slice's budget for the pipe and prune stages (sliced jobs only; nil:
-- no limit). Before the classic reference is known (its own build, `bs`
-- in progress, `created` its entities so far): see SLICE_SHARE
local function slice_budget(job, created, bs)
	if not job.sliced then return nil end
	if job.budget then return job.budget end
	local n = compact.SLICE_ENTITY * (created and #created or 0)
	local w = (bs and bs.routes and bs.routes.expansions or 0)
		+ math.ceil((bs and bs.route_hwork or 0) / compact.SLICE_H) + n
	local base = math.max(compact.SLICE_EXP_MIN, math.ceil(n / compact.SLICE_SHARE))
	return {
		pops = math.min(compact.SLICE_POPS_MAX, math.max(compact.SLICE_POPS_MIN,
			math.ceil(w / (compact.SLICE_SHARE * compact.SLICE_POP)))
			* 2 ^ math.min(30, bs and bs.pipe_calls or 0)),
		prune = math.min(PRUNE_SLICE_WORK, base * 2 ^ math.min(30, bs and bs.prune_calls or 0)) }
end

-- the args every engine step builds with: the job's static context
-- (pipeline.static, once per job) and the fast searches (the same layouts)
local function job_args(job, args)
	local a = shallow(args)
	a.static = job.static
	-- every engine stamp clears at least the largest area evaluated so
	-- far (recs[1] is the classic reference): a smaller candidate's stamp
	-- must not leave an earlier, wider build standing on the scratch
	if job.recs and #job.recs > 0 then
		local w, h = compact.job_extent(job)
		a.clear_area = { left_top = { x = args.origin.x, y = args.origin.y },
			right_bottom = { x = args.origin.x + w, y = args.origin.y + h } }
	end
	a.fast = true
	return a
end

-- a kept final build's inserters, disabled while it was built (pipeline.lua
-- `deact`), work again
local function reactivate(list)
	for _, e in ipairs(list or {}) do
		if e.valid then e.disabled_by_script = false end
	end
end

local PHASE = {}

function PHASE.classic(job, args, P)
	job.phase = "done"
	return P.build_one(args, nil)
end

function PHASE.mine(job, args, P)
	job.mine = job.mine or P.build_begin(args)
	local built = P.build_step(args, job.mine, slice_budget(job))
	if not built then return end
	job.phase, job.mine = "done", nil
	built.compact = { mode = engine_kind(job.kind) and "engine" or job.kind,
		winner = "classic", evals = 0,
		reason = "mining plans use the classic field" }
	return built
end

function PHASE.identity(job, args, P)
	job.phase = "done"
	-- test mode: the compact-identity candidate ships as built, so its
	-- blueprint can be compared with classic (verified and reported).
	-- A Lua error is this mode's result (the hash gate must see it):
	-- the half-built candidate is removed, then the error goes on
	local kind, u = job.kind, job.u
	local cand = compact.identity()
	local created = {}
	local okp, built, v, m = pcall(build_final, args, P, cand, created, kind, u)
	if not okp then
		destroy_created(created)
		error(built, 0)
	end
	deliver(args, built, created)
	built.compact = { mode = kind, winner = "compact", key = cand.key,
		reason = "compact-identity test mode: shipped unverified",
		ok = v.ok, verify = verify.digest(v),
		lane_worst = v.groups.compact.lane_worst,
		geometry_mismatch = built.plan.geometry_mismatch,
		A = m.A, T = m.T, evals = 1 }
	return built
end

-- P0: the classic reference; its A* expansions X0 size the budget, its
-- work the route slices
function PHASE.P0(job, args, P)
	local st, kind = job.st, job.kind
	job.large = job.machines > 80
	-- The solver already priced each inserter. Ordinary plans need only the
	-- direct-insertion marks. Recalculate typed flows when their use changes.
	if job.resolve and not job.resolved and args.result and not args.result.composition_member
		and not args.result.material_shared and args.result.material_policy ~= "auto" then
		job.resolved = true
		local F = compact.FEATURES
		local res = args.result
		if not res.flow_v and res.edges and res.requested and res.surplus and res.missing and res.raw then
			if F.di and not res.di_groups then solver.mark_direct(res) end
			return
		end
		local p2 = copy(args.prefs or {})
		p2.anatomy = true
		p2.lane2 = F.lane2 and true or nil
		p2.di = F.di and true or nil
		local okr, r2 = pcall(P.solve, { plan_surface = args.plan_surface,
			force = args.force, targets = args.targets, prefs = p2,
			material_routing = args.result.flow_v == 1 })
		if okr and type(r2) == "table" and r2.steps then
			for k in pairs(res) do res[k] = nil end
			for k, v in pairs(r2) do res[k] = v end
		end
		return
	end
	if not job.static then
		-- the force's context, once per job. A sliced job reads the
		-- force's recipes STATIC_CHUNK a slice (on a small plan reading
		-- them all costs about as much as the whole classic build)
		if not job.sliced then
			job.static = P.static(args)
		else
			if not job.static_scan then
				job.static_scan = P.static_begin(args)
				return
			end
			if P.static_step(args, job.static_scan, compact.STATIC_CHUNK) then
				job.static = P.static_of(args, job.static_scan.items)
				job.static_scan = nil
			end
			return
		end
	end
	-- S12 rate-MISS diagnostic (bulkcfg kind only): the configured class
	-- stands in for the bulk class. Every bulk consumer (bulk_for's
	-- derated cover check, the selection guard's bulk_n, verify V13 and
	-- anatomy.audit's class/rate re-check) reads static.bulk, so the
	-- swap keeps them consistent; the stamps place the configured
	-- inserter where the bulk kind places the bulk class.
	if job.bulk_cfg and not job.static.bulk_cfg then
		local s = job.static
		local ins = args.prefs and args.prefs.inserter
		s.bulk = (ins and s.ins_ips) and { name = ins, ips = s.ins_ips,
			bonus = 0, cfg = true } or nil
		s.bulk_cfg = true
	end
	if not job.ev then job.ev = ev_new(job, nil, kind, nil) end
	local ref = ev_step(job, job_args(job, args), P, job.ev,
		slice_budget(job, job.ev.created, job.ev.bs))
	if not ref then return end
	job.ev = nil
	job.recs = { strip(ref) }
	local max_evals = job.max_evals
	local X0 = ref.expansions or 0
	-- The Classic router reaches its sinks with fewer expansions than tidy
	-- costs. Switch the initial candidates sooner on routing-heavy plans.
	job.expensive_routes = job.machines >= 32 and X0 >= 300 * job.machines
	job.max_exp = math.max(compact.EXP_PER_EVAL * max_evals * X0,
		compact.EXP_FLOOR)
	job.per_eval = math.max(compact.EVAL_FACTOR * X0, compact.EVAL_FLOOR)
	if job.expensive_routes then job.per_eval = math.max(job.per_eval, 150000) end
	-- A complete reference can serve as fallback. Failed passes in that
	-- reference should not give every large candidate millions of extra steps.
	if job.large and ref.routes_complete and ref.route_pass_expansions then
		job.per_eval = math.min(job.per_eval,
			math.max(8 * ref.route_pass_expansions, compact.EVAL_FLOOR))
	end
	local W0 = X0 + math.ceil((ref.route_hwork or 0) / compact.SLICE_H)
		+ compact.SLICE_ENTITY * (ref.n_created or 0)
		+ compact.SLICE_POP * (ref.pipe_pops or 0)
	W0 = W0 + (ref.prune_work or 0)
	job.budget = {
		pops = math.min(compact.SLICE_POPS_MAX, math.max(compact.SLICE_POPS_MIN,
			math.ceil(W0 / (compact.SLICE_SHARE * compact.SLICE_POP)))),
		prune = math.min(PRUNE_SLICE_WORK, math.max(compact.SLICE_EXP_MIN, math.ceil(W0 / compact.SLICE_SHARE))) }
	if args.profile then
		log("AETHER-ARCHITECT-TIMING-BUDGET " .. args.profile .. " pops=" .. job.budget.pops
			.. " prune=" .. job.budget.prune .. " hwork=" .. tostring(ref.route_hwork))
	end
	-- S9: the anatprobe IS the engine search (its solve merely priced
	-- through the twin) — it reports mode "engine" so its record is
	-- field-for-field comparable with a compact run
	job.report = { mode = engine_kind(kind) and "engine" or kind,
		repairs = {}, rejected = {}, candidates = {},
		classic_w = ref.export_w or ref.classic_w, classic_h = ref.export_h or ref.classic_h,
		A_classic = ref.A, T_classic = ref.T, ok_classic = ref.ok,
		epsilon = compact.EPSILON, lane_u = st.u,
		machines = job.machines,
		budget = { evals = max_evals, expansions = job.max_exp, per_eval = job.per_eval },
		skipped = {} }
	if kind == "p4fail" or kind == "p4error" then
		-- test modes: the identity candidate wins whatever it verified, so
		-- the P4 fallback runs on every plan
		job.forced_identity = true
		job.phase = "PF"
	else
		job.phase = "P1"
	end
end

function PHASE.PF(job, args, P)
	if not job.ev then job.ev = ev_new(job, compact.identity(), job.kind, nil) end
	local rec = ev_step(job, job_args(job, args), P, job.ev, slice_budget(job, job.ev.created))
	if not rec then return end
	job.ev = nil
	job.recs[2] = strip(rec)
	job.phase = "P4"
end

-- P2's next seed to evaluate, in seed order; the seeds the budget or the
-- prediction skips are recorded on the way. None left: P4
local function advance(job)
	local p, st, report, kind = job.p2, job.st, job.report, job.kind
	while true do
		p.si = p.si + 1
		local seed = job.seeds[p.si]
		if not seed then
			p.c = nil
			-- flood plans ship the classic router: no tidy band (S5;
			-- the flag rides the per-job feature copy, not the module)
			job.phase = (compact.FEATURES.tidy
				and not (job.p1 and job.p1.F.flood)) and "P3" or "P4"
			return
		end
		if seed.rescue then
			if st.resevals >= (job.max_evals_res or 0)
					or st.resexp >= (job.max_exp_res or 0) then
				report.skipped[#report.skipped + 1] = { key = seed.cand.key,
					why = "budget (rescue)" }
			else
				p.c, p.round, p.prev_sig = seed.cand, 0, nil
				job.phase = "P2"
				return
			end
		elseif kind == "seed" and p.si ~= job.seed_n then
			-- debug mode: only seed N
		elseif seed.cand.lane2 then
			if st.l2evals >= (job.max_evals_l2 or 0) - 1
					or st.l2exp >= (job.max_exp_l2 or 0) then
				report.skipped[#report.skipped + 1] = { key = seed.cand.key,
					why = "budget" }
			else
				p.c, p.round, p.prev_sig = seed.cand, 0, nil
				job.phase = "P2"
				return
			end
		elseif seed.cand.di then
			-- S11: the fused arms gate on their OWN budget line
			if st.dievals >= (job.max_evals_di or 0) - 1
					or st.diexp >= (job.max_exp_di or 0) then
				report.skipped[#report.skipped + 1] = { key = seed.cand.key,
					why = "budget" }
			else
				p.c, p.round, p.prev_sig = seed.cand, 0, nil
				job.phase = "P2"
				return
		end
		elseif seed.cand.bulk then
			-- S12: the bulk arms gate on their OWN budget line (a
			-- di+bulk twin was already taken by the di branch above)
			if st.buevals >= (job.max_evals_bu or 0) - 1
					or st.buexp >= (job.max_exp_bu or 0) then
				report.skipped[#report.skipped + 1] = { key = seed.cand.key,
					why = "budget" }
			else
				p.c, p.round, p.prev_sig = seed.cand, 0, nil
				job.phase = "P2"
				return
			end
		elseif st.evals >= job.max_evals - 1 - (job.p3_reserve or 0)
			or st.exp >= job.max_exp then
			report.skipped[#report.skipped + 1] = { key = seed.cand.key,
				why = "budget" }
		elseif kind ~= "seed" and job.best_pred
			and seed.pred > compact.SKIP * job.best_pred then
			report.skipped[#report.skipped + 1] = { key = seed.cand.key,
				why = "pred " .. seed.pred .. " > " .. compact.SKIP .. " x " .. job.best_pred }
		else
			p.c, p.round, p.prev_sig = seed.cand, 0, nil
			job.phase = "P2"
			return
		end
	end
end

-- Retry only when routing reached its budget and more routing work can
-- address every failure.
local RESCUE_CURABLE = { "route.", "belts.", "feeds.unfed_ingredients",
	"feeds.no_output", "compact.flow_short", "compact.trunk_cover",
	"compact.lane_" }
local function rescue_badness(r)
	if r.ok or r.bug or r.error or r.forced or not r.budget_exhausted
		or not r.cand or not (r.verify and r.verify.failures) then
		return nil
	end
	local bad = 0
	for _, f in ipairs(r.verify.failures) do
		local curable = false
		for _, pre in ipairs(RESCUE_CURABLE) do
			if f:sub(1, #pre) == pre then curable = true break end
		end
		if not curable then return nil end
		if f:sub(1, 6) == "route." then
			bad = bad + (tonumber(f:match("=(%d+)")) or 1)
		end
	end
	return bad
end

-- Keep spoilable inputs out of the retry. The static checks cannot tell
-- whether spoilage will jam the new routes in play.
local function plan_spoils(args)
	for _, s in ipairs(args.result.steps) do
		if s.kind == "spoil" then return true end
		local rp = s.recipe and prototypes.recipe[s.recipe]
		if rp then
			for _, list in ipairs({ rp.ingredients or {}, rp.products or {} }) do
				for _, it in ipairs(list) do
					if it.type == "item" and protos.spoil_closure(it.name)[1] then
						return true
					end
				end
			end
		end
	end
	return false
end

-- P2/P3 are over: into the rescue seeds when nothing verified, else P4
local function enter_rescue(job, args)
	if job.rescue_done or not engine_kind(job.kind) then
		job.phase = "P4"
		return
	end
	job.rescue_done = true
	if plan_spoils(args) then
		job.phase = "P4"
		return
	end
	local list = {}
	for i = 2, #job.recs do
		local r = job.recs[i]
		if r.ok then
			job.phase = "P4"
			return
		end
		local bad = rescue_badness(r)
		if bad then list[#list + 1] = { r = r, bad = bad } end
	end
	if not list[1] then
		job.phase = "P4"
		return
	end
	table.sort(list, function(a, b)
		if a.bad ~= b.bad then return a.bad < b.bad end
		local aa, ab = a.r.A or math.huge, b.r.A or math.huge
		if aa ~= ab then return aa < ab end
		return a.r.key < b.r.key
	end)
	job.max_evals_res = compact.RESCUE_EVALS
	job.max_exp_res = math.min(compact.RESCUE_EXP_MAX,
		job.per_eval * compact.RESCUE_FACTOR * compact.RESCUE_SEEDS)
	local first = #job.seeds
	local seen = {}
	for i = 1, math.min(#list, compact.RESCUE_SEEDS) do
		local c = copy(list[i].r.cand)
		c.rescue = true
		c.key = compact.key(c)
		if not seen[c.key] then
			seen[c.key] = true
			job.seeds[#job.seeds + 1] = { cand = c, pred = list[i].r.pred or 0,
				rescue = true }
		end
	end
	job.p2.si = first
	advance(job)
end

local function p1_done(job, seeds, facts, m, pred_ref, n_all)
	if job.resolve and (job.expensive_routes or job.large) then
		-- Expensive searches spent most of their time retrying tidy routes with
		-- the classic costs. Start with those costs and keep polish in P3.
		if job.expensive_routes then
			for _, seed in ipairs(seeds) do
				seed.cand.costs = "classic"
				seed.cand.key = compact.key(seed.cand)
			end
		end
		-- The structural families already have independent budgets. Visit
		-- the smallest forecast first to establish a physical area limit.
		table.sort(seeds, function(a, b)
			if (a.short or false) ~= (b.short or false) then return not a.short end
			if a.wide ~= b.wide then return a.wide == true end
			if a.rank and b.rank and a.rank ~= b.rank then return a.rank < b.rank end
			if a.pred ~= b.pred then return a.pred < b.pred end
			return a.cand.key < b.cand.key
		end)
	end
	local report = job.report
	report.seeds = {}
	for _, s in ipairs(seeds) do
		report.seeds[#report.seeds + 1] = { key = s.cand.key, pred = s.pred,
			W = s.W, H = s.H, safe = s.safe, short = s.short }
	end
	report.widths = facts.widths
	report.enumerated = n_all
	report.margins = { west = m.west, east = m.east, cap = m.wcap,
		classic = facts.margin }
	job.seeds = seeds
	-- Mirrored variants need additional evaluation and routing budgets.
	-- Leave budgets unchanged when no mirrored candidate was retained.
	local paired = 0
	local l2kept = 0
	local dikept = 0
	local bukept = 0
	if engine_kind(job.kind) then
		for _, s in ipairs(seeds) do
			if s.cand.spur_pair then paired = paired + 1 end
			if s.cand.lane2 then l2kept = l2kept + 1 end
			if s.cand.di then dikept = dikept + 1 end
			-- S12: bulk arms ride their own budget line (a di+bulk
			-- twin counts on both counts but CHARGES the di line -
			-- EV.remove's order; counting it here too only sizes the
			-- bu line generously, never shrinks another)
			if s.cand.bulk then bukept = bukept + 1 end
		end
	end
	if paired > 0 then
		-- Budget for each retained mirrored variant twice: its first evaluation
		-- and another pass with alternate routing costs.
		local base = job.max_evals
		job.max_evals = base + 2 * paired
		job.p3_reserve = paired
		local X0 = (job.recs and job.recs[1] and job.recs[1].expansions) or 0
		job.max_exp = math.max(compact.EXP_PER_EVAL * job.max_evals * X0,
			math.ceil(compact.EXP_FLOOR * job.max_evals / base))
	end
	if l2kept > 0 then
		-- Keep the shared-belt budget separate. Allow a larger starting budget
		-- when this job's earlier evaluations took more routing work.
		job.max_evals_l2 = 2 * l2kept
		local X0 = (job.recs and job.recs[1] and job.recs[1].expansions) or 0
		job.max_exp_l2 = math.max(
			compact.EXP_PER_EVAL * job.max_evals_l2 * X0,
			compact.EXP_FLOOR * job.max_evals_l2)
		if job.st.evals > 0 then
			job.max_exp_l2 = math.max(job.max_exp_l2,
				math.ceil(job.st.exp / job.st.evals * job.max_evals_l2))
		end
	end
	if dikept > 0 then
		-- Size the separate direct-insertion budget using this job's routing work.
		job.max_evals_di = 2 * dikept
		local X0 = (job.recs and job.recs[1] and job.recs[1].expansions) or 0
		job.max_exp_di = math.max(
			compact.EXP_PER_EVAL * job.max_evals_di * X0,
			compact.EXP_FLOOR * job.max_evals_di)
		local ev_all = job.st.evals + job.st.l2evals
		if ev_all > 0 then
			job.max_exp_di = math.max(job.max_exp_di,
				math.ceil((job.st.exp + job.st.l2exp) / ev_all
					* job.max_evals_di))
		end
	end
	if bukept > 0 then
		-- Size the separate bulk budget using this job's routing work.
		job.max_evals_bu = 2 * bukept
		local X0 = (job.recs and job.recs[1] and job.recs[1].expansions) or 0
		job.max_exp_bu = math.max(
			compact.EXP_PER_EVAL * job.max_evals_bu * X0,
			compact.EXP_FLOOR * job.max_evals_bu)
		local ev_all = job.st.evals + job.st.l2evals + job.st.dievals
		if ev_all > 0 then
			job.max_exp_bu = math.max(job.max_exp_bu,
				math.ceil((job.st.exp + job.st.l2exp + job.st.diexp)
					/ ev_all * job.max_evals_bu))
		end
	end
	if report.budget then
		report.budget.evals = job.max_evals + (job.max_evals_l2 or 0)
			+ (job.max_evals_di or 0) + (job.max_evals_bu or 0)
		report.budget.expansions = job.max_exp + (job.max_exp_l2 or 0)
			+ (job.max_exp_di or 0) + (job.max_exp_bu or 0)
	end
	-- the repair ladder's corridors and caps
	job.fm = { margin = facts.margin, wcap = m.wcap, ecap = m.ecap, large = job.large }
	job.best_pred = job.recs[1].ok and pred_ref or nil
	job.p2 = { si = 0 }
	advance(job)
end

-- P1: enumerate (pure geometry): seeds_begin, then P1_CHUNK widths a
-- step, then seeds_finish, each a step of its own (the same seeds as one
-- call of compact.seeds). A Lua error here is a bug: logged, no seed, and
-- the classic reference decides alone
function PHASE.P1(job, args, P)
	local res
	local okp1, err = pcall(function()
		if not job.p1 then
			-- Limit fault-injection tests to ordinary seeds. Their injected failures
			-- would repeat on mirrored variants and delay the fallback test.
			local F = compact.FEATURES
			if not engine_kind(job.kind) then
				-- Fault tests keep the unpaired variant.
				F = copy(F)
				F.spur_cross = false
			end
			if job.force_lane2 then
				if F == compact.FEATURES then F = copy(F) end
				F.lane2 = true
				-- Re-enable variant selection so this test can build its shared-belt candidate.
				F.spur_cross = true
			end
			if job.force_di then
				-- Allow this test to try direct insertion even when ordinary fault tests
				-- skip variant selection.
				if F == compact.FEATURES then F = copy(F) end
				F.di = true
				F.spur_cross = true
			end
			if job.force_bulk then
				-- Bulk tests require an available bulk inserter. They need no geometry probe.
				if F == compact.FEATURES then F = copy(F) end
				F.bulk = true
			end
			job.p1 = compact.seeds_begin(job_args(job, args), P, F, job.u)
			job.di_why = job.p1.di_why
			return
		end
		if not job.p1.enumerated then
			job.p1.enumerated = compact.seeds_chunk(args, job.p1, compact.P1_CHUNK)
			return
		end
		local seeds, facts, m, pred_ref, n_all = compact.seeds_finish(args, job.p1)
		if job.resolve and job.expensive_routes then
			-- Try a wider corridor in each family before spending several full
			-- routes on one-tile repairs.
			local first = {}
			for _, seed in ipairs(seeds) do
				local c = seed.cand
				local family = c.di and "di" or c.bulk and "bulk" or c.lane2 and "lanes"
					or c.spur_pair and "paired" or "ordinary"
				if not seed.safe and not seed.short and not first[family] then
					first[family] = true
					c.west = math.max(c.west, facts.margin)
					c.east = math.min(m.ecap, math.max(c.east, m.east + 1))
					c.key = compact.key(c)
					local G = p1_geometry(args, job.p1, c)
					seed.pred, seed.W, seed.H = G.pred_area, G.W, G.H
					seed.rank, seed.wide = seed_rank(seed), true
					seed.short = G.cover_short[1] and true or nil
				end
			end
		end
		res = { seeds = seeds, facts = facts, m = m, pred_ref = pred_ref,
			n_all = n_all }
	end)
	if not okp1 then
		job.p1 = nil
		log_bug("P1", err)
		job.report.bug = "P1 Lua error: " .. tostring(err)
		p1_done(job, {}, { widths = {}, margin = 0 },
			{ west = 0, east = 0, wcap = 0, ecap = 0 }, nil, 0)
	elseif res then
		job.p1 = nil
		p1_done(job, res.seeds, res.facts, res.m, res.pred_ref, res.n_all)
	end
end

-- P2: one evaluation (a seed or its repaired candidate) -> record, over
-- several steps (ev_step); then the repair ladder picks the seed's next
-- candidate, or the seed is done and the next one is picked
function PHASE.P2(job, args, P)
	local p, st, report, kind = job.p2, job.st, job.report, job.kind
	local seed = job.seeds[p.si]
	local c = p.c
	local a = job_args(job, args)
	if not job.ev then
		job.ev = ev_new(job, c, kind,
			exp_cap(job, seed.cand.lane2, seed.cand.di, seed.cand.bulk,
				seed.rescue),
			seed.cand.lane2, seed.cand.di, seed.cand.bulk, seed.rescue)
	end
	local rec = ev_step(job, a, P, job.ev, slice_budget(job, job.ev.created))
	if not rec then return end
	job.ev = nil
	rec.seed, rec.pred, rec.safe, rec.round = p.si, seed.pred, seed.safe, p.round
	job.recs[#job.recs + 1] = rec
	local c2, why, acts
	if not rec.ok and p.round < compact.ROUNDS
		and (seed.rescue and (st.resevals < (job.max_evals_res or 0)
				and st.resexp < (job.max_exp_res or 0))
			or not seed.rescue and seed.cand.di and (st.dievals < (job.max_evals_di or 0) - 1
			and st.diexp < (job.max_exp_di or 0))
			or not seed.rescue and seed.cand.bulk and not seed.cand.di
				and (st.buevals < (job.max_evals_bu or 0) - 1
					and st.buexp < (job.max_exp_bu or 0))
			or not seed.rescue and seed.cand.lane2
				and (st.l2evals < (job.max_evals_l2 or 0) - 1
				and st.l2exp < (job.max_exp_l2 or 0))
			or (not seed.rescue and not seed.cand.lane2 and not seed.cand.di
				and not seed.cand.bulk
				and st.evals < job.max_evals - 1
				and st.exp < job.max_exp)) then
		repeat
			-- bugs (a Lua error, a geometry mismatch, an overlap ...)
			-- are never repaired: the seed is abandoned. Its candidate
			-- may be the very thing that raised (a Lua error inside
			-- layout.geometry), so nothing below may touch it again
			if rec.bug or rec.error or rec.area_floor then break end
			-- a round that left every failure exactly as it was did
			-- not touch the cause: abandon the seed (budget)
			local sig = rec.verify and table.concat(rec.verify.failures, ";")
			if p.prev_sig and sig == p.prev_sig then break end
			p.prev_sig = sig
			-- the ladder's own geometry work runs under pcall too: a
			-- Lua error here is a bug of this seed (logged, the seed
			-- abandoned), never the end of the build (classic ships
			-- at worst)
			local okr, r2, rwhy, racts = pcall(function()
				-- Collect the failing steps and connections that a repair can change.
				rec.chest_steps, rec.cover_consumers, rec.chan_info,
					rec.pair_steps, rec.flow_steps, rec.exit_steps,
					_, rec.lane2_steps, rec.di_steps =
					demotion_targets(a, P, c, rec)
				return compact.repair(c, rec, job.fm)
			end)
			if not okr then
				log_bug(c.key, "repair ladder: " .. tostring(r2))
				rec.bug = "lua error (repair ladder)"
				rec.error = tostring(r2)
				break
			end
			c2, why, acts = r2, rwhy, racts
		until true
	end
	strip(rec)
	if c2 then
		-- test mode: every repaired candidate raises in
		-- layout.geometry (its build, the ladder, the prediction)
		if kind == "repairerror" then c2.fault = "geometry-error" end
		p.round = p.round + 1
		report.repairs[#report.repairs + 1] = { from = c.key, to = c2.key,
			why = why, acts = acts }
		p.c = c2
		return
	end
	-- Stop once a complex plan has a substantial verified improvement.
	-- The final rebuild still goes through every verification group.
	local ref = job.recs[1]
	if job.resolve and job.expensive_routes and ref.comparable_classic
		and rec.ok and rec.A <= ref.A * 0.70
		and (not c.bulk or rec.bulk_fused) and (not c.di or rec.di_fused)
		and (rec.rate_error or 0) <= 0.05
		and practical_cost(rec, ref) < (ref.usable_classic and -PRACTICAL_MARGIN or 0.15) then
		report.search_stop = "verified practical improvement"
		job.phase = "P4"
		return
	end
	-- the seed is done: a verified layout tightens the skip rule
	if job.large and job.resolve and rec.ok and rec.A and
		(not c.bulk or rec.bulk_fused) and (not c.di or rec.di_fused) then
		-- A plain layout within the lane2 margin can displace a packed winner.
		local limit = rec.A * (1 + compact.EPSILON) / (c.lane2 and (1 - compact.L2_MARGIN) or 1)
		job.area_limit = math.min(job.area_limit or limit, limit)
	end
	if rec.ok and rec.pred_area and (not job.best_pred or rec.pred_area < job.best_pred) then
		job.best_pred = rec.pred_area
	end
	advance(job)
end

-- P3 evaluates alternative routing costs for promising candidates. Each
-- variant uses the same verification and job budget as the main search.
function PHASE.P3(job, args, P)
	local st, report = job.st, job.report
	if not job.p3 then
		local recs = job.recs
		local ref = recs[1]
		local cap = (ref and ref.ok and ref.A) or nil
		local eligible = {}
		for _, r in ipairs(recs) do
			if r.ok and r.A and r.cand then eligible[#eligible + 1] = r end
		end
		-- S8m (s8r-esw): the band anchors on the UNPAIRED verified A's.
		-- A spur pair's verified A is systematically below its unpaired
		-- twin, so a flat min shrank the band past the unpaired seed
		-- whose tidy2/aligned polish IS the s7d winner (sw-rail-1:
		-- pair verified 576, band 593 < the 594 seed that polishes to
		-- 572; the variant never got injected). A paired arm below the
		-- unpaired min is inside the band anyway (its A is smaller);
		-- plans with only paired arms verified keep the old min (no
		-- unpaired record -> the classic cap sizes the band).
		local amin = math.huge
		for _, r in ipairs(eligible) do
			if not r.cand.spur_pair and not r.cand.lane2
				and not r.cand.di and r.A < amin then amin = r.A end
		end
		if amin == math.huge then
			for _, r in ipairs(eligible) do
				if r.A < amin then amin = r.A end
			end
		end
		local list = {}
		if #eligible > 0 then
			local lim = (1 + compact.EPSILON) * amin
			if cap and cap < lim then lim = cap end
			local seen = {}
			for _, r in ipairs(recs) do seen[r.key] = true end
			for _, r in ipairs(eligible) do
				if r.A <= lim + 1e-9 then
					local c = copy(r.cand)
					c.costs = "tidy2"
					c.heads = compact.FEATURES.heads and "aligned" or "free"
					c.branch = "aligned"
					c.key = compact.key(c)
					if not seen[c.key] then
						seen[c.key] = true
						list[#list + 1] = c
					end
				end
				-- Also try Classic routing costs. On some candidates, those costs can
				-- produce a smaller routed area than the tidy profile.
				local t = copy(r.cand)
				t.costs = "classic"
				t.key = compact.key(t)
				if not seen[t.key] then
					seen[t.key] = true
					list[#list + 1] = t
				end
			end
		end
		job.p3 = { list = list, i = 1 }
	end
	local p = job.p3
	while true do
		if p.i >= #p.list then
			job.p3 = nil
			enter_rescue(job, args)
			return
		end
		local l2v = p.list[p.i].lane2 and true or nil
		local div = p.list[p.i].di and true or nil
		local buv = p.list[p.i].bulk and not div and true or nil
		if div and (st.dievals >= (job.max_evals_di or 0) - 1
				or st.diexp >= (job.max_exp_di or 0))
			or buv and (st.buevals >= (job.max_evals_bu or 0) - 1
				or st.buexp >= (job.max_exp_bu or 0))
			or l2v and (st.l2evals >= (job.max_evals_l2 or 0) - 1
				or st.l2exp >= (job.max_exp_l2 or 0))
			or not l2v and not div and not buv
				and (st.evals >= job.max_evals - 1
				or st.exp >= job.max_exp) then
			report.skipped[#report.skipped + 1] = {
				key = p.list[p.i].key, why = "budget (P3)" }
			p.i = p.i + 1
		else
			if not job.ev then
				job.ev = ev_new(job, p.list[p.i], job.kind,
					exp_cap(job, l2v, div, buv), l2v, div, buv)
			end
			local rec = ev_step(job, job_args(job, args), P, job.ev,
				slice_budget(job, job.ev.created))
			if not rec then return end
			job.ev = nil
			rec.p3 = true
			job.recs[#job.recs + 1] = strip(rec)
			p.i = p.i + 1
		end
	end
end

-- P4 ------------------------------------------------------------------------
-- Rank verified candidates by practical cost. Break ties by tidiness and
-- candidate key. Rebuild the selected layout over several steps.
--   compact winner: "build" (the winner rebuilt: keep, traced, no
--     blueprint; "p4error" raises after it), "check_a", "check_f",
--     "check_b", "metrics" (re-verified and measured; a Lua error in any of them, or
--     a result that differs from the winner's evaluation, is a bug: the
--     rebuild goes and classic ships), "deliver" (the caller's blueprint;
--     without keep the rebuild goes, with keep it is switched on again)
--   classic (no compact winner, or its rebuild failed): "classic" (the
--     classic build with the caller's own mode and trace, kept for the
--     moment), "cdeliver" (the caller's blueprint, then without keep the
--     area cleared, exactly as the classic build does it)
-- run_sync runs the same steps in one call.

local function finish_report(job)
	local report, st = job.report, job.st
	report.evals = st.evals + st.l2evals + st.dievals + st.buevals
	report.budget_left = { evals = job.max_evals - st.evals
		+ (job.max_evals_l2 or 0) - st.l2evals
		+ (job.max_evals_di or 0) - st.dievals
		+ (job.max_evals_bu or 0) - st.buevals,
		expansions = job.max_exp - st.exp
			+ (job.max_exp_l2 or 0) - st.l2exp
			+ (job.max_exp_di or 0) - st.diexp
			+ (job.max_exp_bu or 0) - st.buexp }
	report.l2 = { evals = st.l2evals, expansions = st.l2exp,
		cap = job.max_evals_l2, exp_cap = job.max_exp_l2 }
	report.di = { evals = st.dievals, expansions = st.diexp,
		cap = job.max_evals_di, exp_cap = job.max_exp_di,
		-- S11 debug evidence: the probe's first stamp-side rejection
		-- (layout.di_pair), nil when the probe fused a pair
		rejected = job.di_why and job.di_why.why or nil }
	-- Include the bulk budget in the report only when the job evaluated bulk variants.
	if (st.buevals or 0) > 0 or (st.buexp or 0) > 0 then
		report.bulk = { evals = st.buevals, expansions = st.buexp,
			cap = job.max_evals_bu, exp_cap = job.max_exp_bu }
	end
	if job.max_evals_res then
		report.evals = report.evals + st.resevals
		report.rescue = { evals = st.resevals, expansions = st.resexp,
			cap = job.max_evals_res, exp_cap = job.max_exp_res }
	end
end

-- debug mode "compact-seed<N>": seed N's last candidate ships as built
-- (unverified), in one step; nil when no candidate of it was evaluated
local function p4_seed(job, args, P)
	local kind, st, report, recs, u = job.kind, job.st, job.report, job.recs, job.u
	local last = recs[#recs]
	if not (last and last.cand) then return nil end
	job.phase = "done"
	local created = {}
	local okp, built, v, m = pcall(build_final, args, P, last.cand, created,
		kind, u)
	if not okp then
		destroy_created(created)
		error(built, 0)
	end
	deliver(args, built, created)
	for _, r in ipairs(recs) do
		report.candidates[#report.candidates + 1] = digest(r)
	end
	report.winner, report.key = "compact", last.cand.key
	report.reason = "compact-seed" .. job.seed_n .. " test mode: shipped unverified"
	report.ok, report.final = v.ok, verify.digest(v)
	report.A, report.T = m.A, m.T
	-- S11: the budget lines (l2/di counters) ride the seed-debug
	-- record too - the smokes read report.di to prove the knob ran.
	-- evals keeps the seed path's own accounting (the shipped
	-- final build counts as one)
	finish_report(job)
	report.evals = st.evals + st.l2evals + st.dievals + 1
	built.compact = report
	return built
end

local function p4_select(job)
	local report, recs = job.report, job.recs
	local ref = recs[1]
	local winner, amin, band_n
	if job.forced_identity then
		winner = recs[2]
		winner.forced_win = true
	elseif job.kind ~= "seed" then
		report.band_cap = (ref.usable_classic and ref.A) or nil
		winner, amin, band_n = select_winner(recs, report.band_cap)
	end
	report.A_min, report.band = amin, band_n
	-- Keep the winner's bulk inserter count in the report for diagnostics.
	if winner then
		report.bulk_n, report.bulk_fused = winner.bulk_n, winner.bulk_fused
	end
	for _, r in ipairs(recs) do
		report.candidates[#report.candidates + 1] = digest(r)
		if not r.ok then
			report.rejected[#report.rejected + 1] = { key = r.key,
				failures = r.forced and { "forced" }
					or (r.verify and r.verify.failures) or { r.error } }
		end
	end
	if not winner or winner.cand == nil then
		job.p4 = { step = "classic", deact = job.sliced and {} or nil,
			reason = ref.usable_classic and "no practical improvement over Classic"
				or "no candidate passed verification" }
	else
		job.p4 = { step = "build", winner = winner, created = {},
			deact = job.sliced and {} or nil }
	end
end

local P4 = {}

-- the compact winner's rebuild args (build_final's: keep, traced, no
-- blueprint, compact mode, its own created list)
local function final_args(job, args, p4)
	local fa = job_args(job, args)
	fa.keep = true
	fa.trace = true
	fa.blueprint = nil
	fa.mode = "compact"
	fa.created = p4.created
	fa.deact = p4.deact
	return fa
end

function P4.build(job, args, P, p4)
	local fa = final_args(job, args, p4)
	if not p4.bs then p4.bs = P.build_begin(fa, p4.winner.cand) end
	local built = P.build_step(fa, p4.bs, slice_budget(job, p4.created))
	if not built then return end
	p4.built, p4.bs = built, nil
	if job.kind == "p4error" then
		error("compact-p4error: injected fault after the final rebuild", 0)
	end
	p4.step = "check_a"
end

function P4.check_a(job, args, P, p4)
	p4.vs = verify.check_a(check_args(args, p4.built, p4.created,
		job.u or compact.LANE_U), p4.vs, job.sliced)
	if p4.vs.progress_belts then return end
	p4.step = "check_f"
end

function P4.check_f(job, args, P, p4)
	if not verify.check_f(check_args(args, p4.built, p4.created,
		job.u or compact.LANE_U), p4.vs, job.sliced) then return end
	p4.step = "check_b"
end

function P4.check_b(job, args, P, p4)
	p4.v = verify.check_b(check_args(args, p4.built, p4.created,
		job.u or compact.LANE_U), p4.vs, job.sliced)
	if not p4.v then return end
	p4.entities, p4.vs = p4.vs.ents, nil
	p4.step = "metrics"
end

function P4.metrics(job, args, P, p4)
	local m = measure(args, p4.built, p4.entities)
	p4.entities = nil
	p4.m = { A = m.A, T = m.T, real_w = m.real_w, real_h = m.real_h }
	p4.step = "decide"
end

-- the rebuild re-verified (or failed): deliver it, or ship classic
local function p4_decide(job, p4)
	local st, report, kind = job.st, job.report, job.kind
	local winner = p4.winner
	st.evals = st.evals + 1
	local why
	if p4.err then
		-- a Lua error in the rebuild, its verify or its metrics
		why = "Lua error: " .. p4.err
	elseif kind == "p4fail" then
		why = "re-verification forced to fail (compact-p4fail)"
	elseif not p4.v.ok or p4.m.A > winner.A then
		-- the rebuild differs from its evaluation: non-determinism
		why = "the rebuild differs from its evaluation (ok=" .. tostring(p4.v.ok)
			.. ", A " .. tostring(p4.m.A) .. " vs " .. tostring(winner.A) .. ")"
	elseif p4.m.A < winner.A then
		-- a rebuild that re-verified on its own and came out
		-- SMALLER is shipped (it is a verified layout, and never larger
		-- than the evaluated winner, so G-AREA holds); recorded
		report.p4_smaller = { key = winner.key, A_eval = winner.A, A_final = p4.m.A }
	end
	if why then
		-- a bug, never shipped: remove the rebuild, ship classic exactly
		-- as today (the caller's own flags)
		log_bug(winner.key, "P4: " .. why)
		destroy_created(p4.created)
		-- If the rebuild fails verification, try other verified candidates up to
		-- `P4_RETRIES`. Fault-injection tests go directly to Classic.
		if kind ~= "p4fail" and kind ~= "p4error"
				and (job.p4_retries or 0) < compact.P4_RETRIES then
			job.p4_retries = (job.p4_retries or 0) + 1
			winner.ok = false
			report.p4_retry = report.p4_retry or {}
			report.p4_retry[#report.p4_retry + 1] = { key = winner.key, why = why }
			local w = select_winner(job.recs, report.band_cap)
			if w and w.cand ~= nil then
				report.bulk_n, report.bulk_fused = w.bulk_n, w.bulk_fused
				job.p4 = { step = "build", winner = w, created = {},
					deact = p4.deact and {} or nil }
				return
			end
		end
		job.p4 = { step = "classic", deact = p4.deact and {} or nil,
			reason = "final rebuild of " .. winner.key .. " failed: " .. why,
			bug = p4.err and "P4 Lua error" or "P4 mismatch" }
		return
	end
	p4.final = verify.digest(p4.v)
	p4.v = nil
	p4.step = "deliver"
end

function P4.deliver(job, args, P, p4)
	local report = job.report
	local built, m = p4.built, p4.m
	local w, h
	if not args.blueprint and report.classic_w then
		if args.keep then
			w, h = p4.winner.export_w, p4.winner.export_h
		elseif p4.remove_next then
			w, h = built.w, built.h
		else
			w, h = blueprint_bounds(args, built, p4.created, job.sliced and p4)
			if w == false then return end
			if w then built.w, built.h = w, h end
		end
	end
	if not deliver(args, built, p4.created, job.sliced and p4) then return end
	if args.keep then reactivate(p4.deact) end
	report.winner = "compact"
	report.key = p4.winner.key
	report.reason = "best verified practical layout"
	report.A, report.T = m.A, m.T
	if args.blueprint then w, h = built.w, built.h end
	if w and h and report.classic_w and report.classic_h and report.classic_w * report.classic_h > 0 then
		report.area_percent = 100 * w * h / (report.classic_w * report.classic_h)
	end
	report.real_w, report.real_h = m.real_w, m.real_h
	report.final = p4.final
	finish_report(job)
	built.compact = report
	P.material_presentation(built, args.result, "compact",
		args.result.material_routing == "enabled" and true or nil, report.reason)
	job.phase = "done"
	job.p4 = nil
	return built
end

function P4.classic(job, args, P, p4)
	-- the caller's own mode and trace (no created list: classic's tracing
	-- exactly as asked); kept until "cdeliver" makes the blueprint
	local ca = job_args(job, args)
	ca.keep = true
	ca.blueprint = nil
	-- the classic fallback clears exactly its own area, like a plain
	-- classic run: the enlarged eval-clear is a compact-surface concern
	-- (stamps must not inherit residue); a rebuild that cleared more
	-- would ship a blueprint without the residue the baseline carries
	ca.clear_area = nil
	ca.deact = p4.deact
	if not p4.bs then p4.bs = P.build_begin(ca, nil) end
	local built = P.build_step(ca, p4.bs, slice_budget(job))
	if not built then return end
	p4.built, p4.bs = built, nil
	job.st.evals = job.st.evals + 1
	p4.step = "cdeliver"
end

function P4.cdeliver(job, args, P, p4)
	local report = job.report
	local built = p4.built
	local ref = job.recs[1]
	-- classic's own finish: the blueprint, then without keep the area
	-- cleared (pipeline.lua's finish)
	if args.blueprint then
		local w, h, err = supply.blueprint(args.blueprint, args.stamp_surface, args.force, built.area, built.plan,
			args.keep, built.belt_set, nil, args.russian, job.sliced and p4)
		if w == false then return end
		if not w then error(err or "external display placement failed", 0) end
		supply.set_icons(args.blueprint, args.targets, false)
		if w and h then built.w, built.h = w, h end
	end
	if not args.keep then
		P.clear_area(args.stamp_surface, built.area)
	else
		reactivate(p4.deact)
	end
	report.winner = "classic"
	report.key = "classic"
	report.reason = p4.reason
	P.material_presentation(built, args.result, "classic",
		built.presentation and built.presentation.material_verified, p4.reason)
	if p4.bug then report.bug = p4.bug end
	report.A, report.T = ref.A, ref.T
	finish_report(job)
	built.compact = report
	job.phase = "done"
	job.p4 = nil
	return built
end

-- the compact rebuild's steps run under pcall: an error is the rebuild's
-- (P4 falls back to classic); the classic steps do not (an error there is
-- the job's, as in classic mode)
local GUARDED = { build = true, check_a = true, check_f = true, check_b = true,
	metrics = true }

function PHASE.P4(job, args, P)
	if not job.p4 then
		if job.kind == "seed" then
			local built = p4_seed(job, args, P)
			if built then return built end
		end
		p4_select(job)
	end
	local p4 = job.p4
	local step = p4.step
	if GUARDED[step] then
		local okp, err = pcall(P4[step], job, args, P, p4)
		if not okp then
			p4.err = tostring(err)
			p4.bs, p4.vs = nil, nil
			p4.step = "decide"
		end
		-- the decision is cheap: it follows its last step at once
		if p4.step == "decide" then p4_decide(job, p4) end
		return nil
	end
	return P4[step](job, args, P, p4)
end

function compact.job_step(job, args, P)
	local f = PHASE[job.phase]
	if not f then error("compact job step in phase " .. tostring(job.phase), 0) end
	job.slices = job.slices + 1
	return f(job, args, P)
end

-- the whole job in one call: the harness, the remote interface and the
-- GUI's Debug button
function compact.run_sync(args, P)
	local job = compact.job_new(args)
	while true do
		local ok, built = pcall(compact.job_step, job, args, P)
		if not ok then
			compact.job_abort(job, args.stamp_surface)
			error(built, 0)
		end
		if built then return built end
	end
end

return compact
