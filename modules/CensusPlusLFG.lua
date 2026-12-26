local addonName, addonTable = ...
local CPp = (addonTable and addonTable.CPp) or {}
local checksum = LibStub and LibStub:GetLibrary("LibChecksum-1.0", true)

local LFG = (addonTable and addonTable.LFG) or {}

----------------------------------------------------------------------
-- Tunables
----------------------------------------------------------------------
local THROTTLE_SECONDS      = 120          -- min seconds between reads of the same listing
local DRAIN_PER_TICK        = 5            -- listings processed per ticker tick
local DRAIN_INTERVAL        = 0.1          -- seconds between ticks
local PENDING_MAX_AGE       = 14 * 86400   -- drop pending names not re-seen for 14 days
local SWEEP_INTERVAL        = 1800         -- seconds between pending sweeps
local LASTCHECKED_WIPE_AT   = 5000         -- safety valve for the throttle table

----------------------------------------------------------------------
-- State (session only)
----------------------------------------------------------------------
local lastChecked, lastCheckedCount = {}, 0   -- [searchResultID] = GetTime() of last read
local queue, queued = {}, {}                  -- FIFO of searchResultIDs, plus a dedupe set
local qHead, qTail = 1, 0
local tableIDs = {}                           -- IDs from the last GetSearchResults() payload
local drainTicker
local sweepStarted = false

local realmName

function LFG:SetRealmName()
    realmName = CensusPlus_GetUniqueRealmName() or "UNKNOWN"
    if realmName == "UNKNOWN" or realmName == "FOREVER_UNKNOWN" then
        C_Timer.After(5, function() SetRealmName() end)
    end
end

local function IsValidRealmName()
    return realmName and realmName ~= "UNKNOWN" and realmName ~= "FOREVER_UNKNOWN"
end

LFG.stats = {
	received = 0,        -- LFG_LIST_SEARCH_RESULTS_RECEIVED count
	updated = 0,         -- LFG_LIST_SEARCH_RESULT_UPDATED count
	updatedOutside = 0,  -- UPDATED for IDs that were NOT in the last search payload (tests the 200 cap)
	throttled = 0,       -- enqueues skipped by the lastChecked throttle
	groups = 0,          -- listings actually read
	players = 0,         -- members read
	matched = 0,         -- members found in the main DB (refreshed)
	newPending = 0,      -- members added to the pending table
	skippedCross = 0,    -- listings skipped because crossFactionListing
	badName = 0,         -- members skipped by name validation
	errors = 0,          -- pcall failures while processing a listing
}
local stats = LFG.stats

----------------------------------------------------------------------
-- Helpers
----------------------------------------------------------------------
local function IsEnabled()
	local db = _G.CensusPlus_Database
	return db and db["Info"] and db["Info"]["LFGCollect"] ~= false
end

-- Same validation rules as the WHO path: Forever allows the space in "First Last".
local function CleanName(n)
	if type(n) ~= "string" or n == "" then return nil end
	local isForever = CPp.IsForever and CPp:IsForever()
	if not isForever then
		local dash = n:find("-", 1, true)
		if dash then n = n:sub(1, dash - 1) end -- the WHO path also drops the realm suffix
	end
	local pattern = isForever and "[0-9|:]" or "[0-9| :]"
	if n:find(pattern) then return nil end
	return n
end

local function MapClass(c)
	local female = _G.CENSUSPlusFemale
	if female and female[c] ~= nil then return female[c] end
	return c
end

-- The main DB nests by race, but LFG doesn't give race: scan the races (class is known).
local function FindEntry(factionDb, class, name)
	for race, raceDb in pairs(factionDb) do
		local classDb = raceDb[class]
		local entry = classDb and classDb[name]
		if entry then return entry, race end
	end
end

local function GetPendingLFG(realmName, faction)
	local db = _G.CensusPlus_Database
	local p = db["LFGPending"]
	if not p then p = {}; db["LFGPending"] = p end
	local r = p[realmName]
	if not r then r = {}; p[realmName] = r end
	local f = r[faction]
	if not f then f = {}; r[faction] = f end
	return f
end

----------------------------------------------------------------------
-- Per-member handling
----------------------------------------------------------------------
local function HandlePlayer(p, realmName, faction, factionDb, today, now)
	stats.players = stats.players + 1

	local name = CleanName(p.name)
	local level = tonumber(p.level)
	local class = p.className and MapClass(p.className)
	if not name or not level or level < 1 or not class then
		stats.badName = stats.badName + 1
		return
	end

	local entry, race = FindEntry(factionDb, class, name)
	if entry then
		entry[1] = level
		entry[3] = today
		-- entry[4] covers race/class/name/level/guild/lastSeen/sex, so it must be regenerated.
		if checksum and entry[4] and entry[5] ~= nil then
			entry[4] = checksum:generate(
				realmName .. faction .. race .. class .. name .. level .. (entry[2] or "") .. today .. entry[5]
			)
		end
		stats.matched = stats.matched + 1

		-- If it was waiting in the pending table, it has been resolved.
		local pend = _G.CensusPlus_Database["LFGPending"]
		local pf = pend and pend[realmName] and pend[realmName][faction]
		if pf then pf[name] = nil end
		return
	end

	local pending = GetPendingLFG(realmName, faction)
	local rec = pending[name]
	if not rec then
		pending[name] = { level = level, class = class, firstSeen = now, lastSeen = now }
		stats.newPending = stats.newPending + 1
	else
		rec.level = level
		rec.class = class
		rec.lastSeen = now
	end
end

----------------------------------------------------------------------
-- Per-listing handling
----------------------------------------------------------------------
local function ProcessGroup(id)
	local db = _G.CensusPlus_Database
	if not (db and db["Servers"] and C_LFGList and C_LFGList.GetSearchResultInfo) then return end

	local faction = UnitFactionGroup("player")
	if not faction or faction == "Neutral" then return end

	local info = C_LFGList.GetSearchResultInfo(id)
	if not info then return end -- expired/unknown ID: nothing to read

	-- Cross-faction listings may contain members of the other faction, which would
	-- be looked up (and filed) under the wrong faction.
	if info.crossFactionListing then
		stats.skippedCross = stats.skippedCross + 1
		return
	end

	-- NOTE: isDelisted is deliberately NOT checked; delisted listings still return full member data.
	local n = info.numMembers or 0
	if n < 1 then return end

	-- On Forever the server key is the ruleset; until it's resolved, file nothing (see CensusPlusRuleset.lua).
	if CPp.IsServerKeyKnown and not CPp.IsServerKeyKnown() then return end

	if not IsValidRealmName() then return end
	local realmDb = db["Servers"][realmName]
	local factionDb = realmDb and realmDb[faction] or {}
	local today = CensusPlus_DetermineServerDate() .. ""
	local now = time()

	stats.groups = stats.groups + 1
	for i = 1, n do
		local p = C_LFGList.GetSearchResultPlayerInfo(id, i)
		if p then
			HandlePlayer(p, realmName, faction, factionDb, today, now)
		end
	end
end

----------------------------------------------------------------------
-- Queue + throttle
----------------------------------------------------------------------
local function Drain()
	for _ = 1, DRAIN_PER_TICK do
		if qHead > qTail then break end
		local id = queue[qHead]
		queue[qHead] = nil
		qHead = qHead + 1
		queued[id] = nil

		-- Mark as checked when actually read, so a burst of events can't re-read it.
		if lastChecked[id] == nil then lastCheckedCount = lastCheckedCount + 1 end
		lastChecked[id] = GetTime()

		local ok = pcall(ProcessGroup, id)
		if not ok then stats.errors = stats.errors + 1 end
	end

	if qHead > qTail then
		qHead, qTail = 1, 0
		if drainTicker then drainTicker:Cancel(); drainTicker = nil end
		if lastCheckedCount > LASTCHECKED_WIPE_AT then
			wipe(lastChecked)
			lastCheckedCount = 0
		end
	end
end

local function Enqueue(id)
	if type(id) ~= "number" or queued[id] then return end

	local t = lastChecked[id]
	if t and (GetTime() - t) < THROTTLE_SECONDS then
		stats.throttled = stats.throttled + 1
		return
	end

	queued[id] = true
	qTail = qTail + 1
	queue[qTail] = id
	if not drainTicker then
		drainTicker = C_Timer.NewTicker(DRAIN_INTERVAL, Drain)
	end
end

----------------------------------------------------------------------
-- Pending maintenance
----------------------------------------------------------------------
function LFG:CountPendingLFG()
	local db = _G.CensusPlus_Database
	local p = db and db["LFGPending"]
	local c = 0
	if p then
		for _, byFaction in pairs(p) do
			for _, names in pairs(byFaction) do
				for _ in pairs(names) do c = c + 1 end
			end
		end
	end
	return c
end

-- Remove pending names that now exist in the real DB (a WHO sweep found them), and stale ones.
function LFG:Sweep()
	local db = _G.CensusPlus_Database
	local pend = db and db["LFGPending"]
	if not (pend and db["Servers"]) then return 0, 0 end

	local now = time()
	local resolved, expired = 0, 0
	for realmName, byFaction in pairs(pend) do
		for faction, names in pairs(byFaction) do
			local realmDb = db["Servers"][realmName]
			local factionDb = realmDb and realmDb[faction]
			for name, rec in pairs(names) do -- clearing existing fields during traversal is safe in Lua
				if factionDb and FindEntry(factionDb, rec.class, name) then
					names[name] = nil
					resolved = resolved + 1
				elseif (now - (rec.lastSeen or 0)) > PENDING_MAX_AGE then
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
function CPp:LFG_LIST_SEARCH_RESULT_UPDATED(event, arg1)
    stats.updated = stats.updated + 1
    -- Diagnostic for the 200-result payload cap: does UPDATED fire for IDs outside it?
    if next(tableIDs) and not tableIDs[arg1] then
        stats.updatedOutside = stats.updatedOutside + 1
    end
    if IsEnabled() then Enqueue(arg1) end
end

function CPp:LFG_LIST_SEARCH_RESULTS_RECEIVED(event)
    stats.received = stats.received + 1
    -- Fresh search: IDs may be reused for different groups, so forget the throttle.
    wipe(lastChecked)
    lastCheckedCount = 0
    wipe(tableIDs)
    local _, ids = C_LFGList.GetSearchResults()
    if ids then
        for _, id in ipairs(ids) do tableIDs[id] = true end
        if IsEnabled() then
            for _, id in ipairs(ids) do Enqueue(id) end
        end
    end
end

function CPp:CHAT_MSG_CHANNEL(event, ...)
	local text = select(1, ...)
	local playerName = select(2, ...)
	local guid = select(12, ...)
	if guid then
		local class, _, race, _, _, name, realm = GetPlayerInfoByGUID(guid)
		-- print ("XXX", playerName, class, race, name, realm)
	end
	-- print("===", text, ">", playerName ,"<", guid)
	if type(payload) == "table" then
		for k,v in pairs(payload) do
			print(k,v)
		end
	end
end

function LFG:AutoSweep()
    if not sweepStarted then
        sweepStarted = true
        C_Timer.After(30, function() LFG:Sweep() end)
        C_Timer.NewTicker(SWEEP_INTERVAL, function() LFG:Sweep() end)
    end
end

----------------------------------------------------------------------
-- Slash command: /cplfg [status|sweep|on|off]
----------------------------------------------------------------------
SLASH_CPLFG1 = "/cplfg"
SlashCmdList["CPLFG"] = function(msg)
	msg = (msg or ""):lower():match("^%s*(%S*)")
	local db = _G.CensusPlus_Database
	if msg == "on" or msg == "off" then
		if db and db["Info"] then db["Info"]["LFGCollect"] = (msg == "on") end
		print("CensusPlus LFG collection: " .. msg)
	elseif msg == "sweep" then
		local r, e = LFG:Sweep()
		print(("CensusPlus LFG sweep: %d resolved, %d expired, %d pending"):format(r, e, LFG:CountPendingLFG()))
	else
		print(("CensusPlus LFG [%s] pending=%d"):format(IsEnabled() and "on" or "off", LFG:CountPendingLFG()))
		print(("  events: received=%d updated=%d updatedOutsidePayload=%d throttled=%d"):format(
			stats.received, stats.updated, stats.updatedOutside, stats.throttled))
		print(("  read: groups=%d players=%d matched=%d newPending=%d"):format(
			stats.groups, stats.players, stats.matched, stats.newPending))
		print(("  skipped: crossFaction=%d badName=%d errors=%d"):format(
			stats.skippedCross, stats.badName, stats.errors))
	end
end


addonTable.CPp = CPp
addonTable.LFG = LFG