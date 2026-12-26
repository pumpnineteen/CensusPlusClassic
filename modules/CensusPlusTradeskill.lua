local addonName, addonTable = ...
local CPp = addonTable.CPp or {}

local TRADE = {}
addonTable.TRADE = TRADE

local TABLE_KEY      = "NamePending"
local MAX_AGE        = 14 * 86400   -- same 14-day TTL as the failed-query and LFG pending tables
local SWEEP_INTERVAL = 1800
local UNPARSED_KEEP  = 5

local stats = {
	seen = 0,      -- names offered to Add()
	added = 0,     -- new names stored this session
	repeated = 0,  -- already pending, sighting count bumped
	known = 0,     -- already in the main DB, ignored
	bad = 0,       -- failed name validation
	own = 0,       -- your own crafts, ignored
	unparsed = 0,  -- tradeskill lines we could not extract a name from
}
TRADE.stats = stats

local unparsed = {} -- ring of the last raw lines that did not parse
local sweepStarted = false
local USE_PLAYERNAME = false

----------------------------------------------------------------------
-- Parsing
----------------------------------------------------------------------
-- Build Lua patterns from the client's own localized format strings, e.g.
-- "%s creates %s." -> "^(.-) creates (.-)%.$", so this follows the client's wording.
local function BuildPattern(globalName)
	local fmt = _G[globalName]
	if type(fmt) ~= "string" then return nil end
	local p = (fmt:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")) -- escape magic characters (not %)
	p = (p:gsub("%%%d%$s", "(.-)"))                            -- positional %1$s
	p = (p:gsub("%%s", "(.-)"))
	return "^" .. p .. "$"
end

local otherPatterns, ownPatterns = {}, {}
local function InitPatterns()
	wipe(otherPatterns); wipe(ownPatterns)
	local p = BuildPattern("TRADESKILL_LOG_THIRDPERSON")
	if p then otherPatterns[#otherPatterns + 1] = p end
	p = BuildPattern("TRADESKILL_LOG_FIRSTPERSON")
	if p then ownPatterns[#ownPatterns + 1] = p end
end

-- The captured sender may be wrapped in a player hyperlink and/or color codes,
-- e.g. "|Hplayer:First Last:123|h[First Last]|h". Reduce it to the plain name.
local function StripName(s)
	if s:find("|H", 1, true) then
		s = s:match("|h%[(.-)%]|h") or s:match("|Hplayer:([^:|]+)") or s
	end
	s = s:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", "")
	return s
end

-- Returns name, or nil + reason ("own" | "unparsed")
local function ExtractName(text, playerName)
	if USE_PLAYERNAME and type(playerName) == "string" and playerName ~= "" then
		return playerName
	end
	if type(text) ~= "string" then return nil, "unparsed" end

	for _, p in ipairs(ownPatterns) do
		if text:match(p) then return nil, "own" end
	end
	for _, p in ipairs(otherPatterns) do
		local name = text:match(p)
		if name and name ~= "" then return StripName(name) end
	end
	return nil, "unparsed"
end

-- Same rules as the WHO/LFG paths: Forever allows the space in "First Last".
local function CleanName(n)
	if type(n) ~= "string" or n == "" then return nil end
	local isForever = CPp.IsForever and CPp:IsForever()
	if not isForever then
		local dash = n:find("-", 1, true)
		if dash then n = n:sub(1, dash - 1) end
	end
	local pattern = isForever and "[0-9|:]" or "[0-9| :]"
	if n:find(pattern) then return nil end
	return n
end

----------------------------------------------------------------------
-- Lookup helpers
----------------------------------------------------------------------
-- The main DB nests race > class > name and we know neither: scan them all (~100 lookups).
local function FindAnyClass(factionDb, name)
	for _, raceDb in pairs(factionDb) do
		for _, classDb in pairs(raceDb) do
			if classDb[name] then return true end
		end
	end
	return false
end

local function GetTable(db, serverKey, faction, create)
	local t = db[TABLE_KEY]
	if not t then
		if not create then return nil end
		t = {}; db[TABLE_KEY] = t
	end
	local r = t[serverKey]
	if not r then
		if not create then return nil end
		r = {}; t[serverKey] = r
	end
	local f = r[faction]
	if not f and create then f = {}; r[faction] = f end
	return f
end

----------------------------------------------------------------------
-- Public API
----------------------------------------------------------------------
function TRADE:Add(name, src)
	stats.seen = stats.seen + 1

	name = CleanName(name)
	if not name then stats.bad = stats.bad + 1; return false end
	if name == UnitName("player") then stats.own = stats.own + 1; return false end

	-- On Forever the server key is the ruleset: file nothing until it's resolved.
	if CPp.IsServerKeyKnown and not CPp.IsServerKeyKnown() then return false end
	local faction = UnitFactionGroup("player")
	if not faction or faction == "Neutral" then return false end

	local db = _G.CensusPlus_Database
	local serverKey = CensusPlus_GetUniqueRealmName and CensusPlus_GetUniqueRealmName()
	if not (db and serverKey) then return false end

	local realmDb = db["Servers"] and db["Servers"][serverKey]
	local factionDb = realmDb and realmDb[faction]
	if factionDb and FindAnyClass(factionDb, name) then
		stats.known = stats.known + 1
		return false
	end

	local pending = GetTable(db, serverKey, faction, true)
	local now = time()
	local rec = pending[name]
	if rec then
		rec.lastSeen = now
		rec.n = (rec.n or 1) + 1
		stats.repeated = stats.repeated + 1
	else
		pending[name] = { firstSeen = now, lastSeen = now, n = 1, src = src or "ts" }
		stats.added = stats.added + 1
	end
	return true
end

-- Total pending names for the current server key (all factions), plus a per-source breakdown.
function TRADE:Count()
	local db = _G.CensusPlus_Database
	local serverKey = CensusPlus_GetUniqueRealmName and CensusPlus_GetUniqueRealmName()
	local total, bySrc = 0, {}
	local t = db and serverKey and db[TABLE_KEY] and db[TABLE_KEY][serverKey]
	if t then
		for _, names in pairs(t) do
			for _, rec in pairs(names) do
				total = total + 1
				local s = rec.src or "?"
				bySrc[s] = (bySrc[s] or 0) + 1
			end
		end
	end
	return total, bySrc
end

-- Drop names that now exist in the real DB (a WHO sweep found them), and stale ones.
function TRADE:Sweep()
	local db = _G.CensusPlus_Database
	local t = db and db[TABLE_KEY]
	if not (t and db["Servers"]) then return 0, 0 end

	local now = time()
	local resolved, expired = 0, 0
	for serverKey, byFaction in pairs(t) do
		local realmDb = db["Servers"][serverKey]
		for faction, names in pairs(byFaction) do
			local factionDb = realmDb and realmDb[faction]
			for name, rec in pairs(names) do -- clearing existing fields during traversal is safe in Lua
				if factionDb and FindAnyClass(factionDb, name) then
					names[name] = nil
					resolved = resolved + 1
				elseif (now - (rec.lastSeen or 0)) > MAX_AGE then
					names[name] = nil
					expired = expired + 1
				end
			end
		end
	end
	return resolved, expired
end

----------------------------------------------------------------------
-- Events
----------------------------------------------------------------------
function CPp:CHAT_MSG_TRADESKILLS(event, ...)
	local text = select(1, ...)
	local playerName = select(2, ...)
	local name, reason = ExtractName(text, playerName)
	if name then
		TRADE:Add(name, "ts")
	elseif reason == "own" then
		stats.own = stats.own + 1
	else
		stats.unparsed = stats.unparsed + 1
		unparsed[#unparsed + 1] = tostring(text):sub(1, 200)
		if #unparsed > UNPARSED_KEEP then table.remove(unparsed, 1) end
	end
end

function TRADE:AutoSweep()
    if not sweepStarted then
		sweepStarted = true
		InitPatterns()
		C_Timer.After(30, function() TRADE:Sweep() end)
		C_Timer.NewTicker(SWEEP_INTERVAL, function() TRADE:Sweep() end)
	end
end

----------------------------------------------------------------------
-- Slash: /cpnames [list [n] | unparsed | sweep]
----------------------------------------------------------------------
SLASH_CPNAMES1 = "/cpnames"
SlashCmdList["CPNAMES"] = function(msg)
	local cmd, arg = (msg or ""):lower():match("^%s*(%S*)%s*(%S*)")

	if cmd == "sweep" then
		local r, e = TRADE:Sweep()
		print(("CensusPlus names sweep: %d resolved, %d expired, %d pending"):format(r, e, (TRADE:Count())))

	elseif cmd == "unparsed" then
		if #unparsed == 0 then print("CensusPlus names: no unparsed lines") end
		for i, line in ipairs(unparsed) do print(i, line) end

	elseif cmd == "list" then
		local db = _G.CensusPlus_Database
		local serverKey = CensusPlus_GetUniqueRealmName and CensusPlus_GetUniqueRealmName()
		local t = db and serverKey and db[TABLE_KEY] and db[TABLE_KEY][serverKey]
		local all = {}
		if t then
			for _, names in pairs(t) do
				for name, rec in pairs(names) do all[#all + 1] = { name = name, rec = rec } end
			end
		end
		table.sort(all, function(a, b) return (a.rec.lastSeen or 0) > (b.rec.lastSeen or 0) end)
		for i = 1, math.min(tonumber(arg) or 10, #all) do
			print(("  %s  x%d  [%s]"):format(all[i].name, all[i].rec.n or 1, all[i].rec.src or "?"))
		end

	else
		local total, bySrc = TRADE:Count()
		local parts = {}
		for s, c in pairs(bySrc) do parts[#parts + 1] = s .. "=" .. c end
		print(("CensusPlus names: %d pending (%s)"):format(total, table.concat(parts, ", ")))
		print(("  session: seen=%d added=%d repeated=%d known=%d bad=%d own=%d unparsed=%d"):format(
			stats.seen, stats.added, stats.repeated, stats.known, stats.bad, stats.own, stats.unparsed))
	end
end
