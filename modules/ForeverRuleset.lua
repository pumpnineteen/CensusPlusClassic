local addonName, addonTable = ...
local CPp = addonTable.CPp or {}

local checksum = LibStub and LibStub:GetLibrary("LibChecksum-1.0", true)

local KEY_PREFIX = "FOREVER_"
local LEGACY_KEY = "FOREVER"
local TOKENS = { NORMAL = true, PVP = true, RP = true, RPPVP = true, HC = true }

local current

local function IsForever()
	return CPp.IsForever and CPp:IsForever() and true or false
end

local function ReadRule(name)
	local GR = _G.C_GameRules
	local E = _G.Enum and _G.Enum.GameRule
	if not (GR and GR.IsGameRuleActive and E and E[name] ~= nil) then return nil end
	local ok, v = pcall(GR.IsGameRuleActive, E[name])
	if not ok then return nil end
	return v and true or false
end

local function ReadRuleset()
	local pvp, rp, hc = ReadRule("PvPRuleset"), ReadRule("RPRuleset"), ReadRule("HardcoreRuleset")
	if pvp == nil or rp == nil then return nil end -- can't tell: API missing, don't guess
	if hc then return "HC" end
	if pvp and rp then return "RPPVP" end
	if pvp then return "PVP" end
	if rp then return "RP" end
	return "NORMAL"
end

local function Refresh()
	if not IsForever() then return end
	local r = ReadRuleset()
	if not r then return end
	if current and current ~= r then
		print(("|cffff8800CensusPlus:|r ruleset read changed %s -> %s; check with /cpruleset"):format(current, r))
	end
	current = r
end

----------------------------------------------------------------------
-- Public API
----------------------------------------------------------------------
function CPp.GetRuleset() return current end

function CPp.IsServerKeyKnown()
	if not IsForever() then return true end
	return current ~= nil
end

function CPp.GetServerKey()
    if not CPp.IsServerKeyKnown() then
        Refresh()
    end
	return KEY_PREFIX .. (current or "UNKNOWN")
end

----------------------------------------------------------------------
-- One-time migration of the legacy "FOREVER" bucket
----------------------------------------------------------------------
local function CountEntries(src)
	local n = 0
	for _, fdb in pairs(src) do
		for _, rdb in pairs(fdb) do
			for _, cdb in pairs(rdb) do
				for _ in pairs(cdb) do n = n + 1 end
			end
		end
	end
	return n
end

local function Migrate(token, confirm)
    print("CPRuleset: Migrate called with token=" .. tostring(token) .. " confirm=" .. tostring(confirm))
	local db = _G.CensusPlus_Database
	local servers = db and db["Servers"]
	if not servers then print("CPRuleset: database not loaded yet"); return end
	if not TOKENS[token] then
		print("CPRuleset: token must be one of NORMAL, PVP, RP, RPPVP, HC")
		return
	end

	local src = servers[LEGACY_KEY]
	if not src then print("CPRuleset: nothing stored under the legacy key '" .. LEGACY_KEY .. "'"); return end

	local newKey = KEY_PREFIX .. token
	if servers[newKey] then
		print("CPRuleset: " .. newKey .. " already exists; refusing to merge (a merge would be lossy)")
		return
	end

	local n = CountEntries(src)
	if not confirm then
		print(("CPRuleset dry run: would move %d characters from '%s' to '%s' and recompute their checksums."):format(n, LEGACY_KEY, newKey))
		print("  Run '/cpruleset migrate " .. token:lower() .. " confirm' to do it.")
		return
	end

	local rehashed = 0
	if checksum then
		for faction, fdb in pairs(src) do
			for race, rdb in pairs(fdb) do
				for class, cdb in pairs(rdb) do
					for name, e in pairs(cdb) do
						if e[4] and e[1] and e[3] and e[5] ~= nil then
							e[4] = checksum:generate(
								newKey .. faction .. race .. class .. name .. e[1] .. (e[2] or "") .. e[3] .. e[5]
							)
							rehashed = rehashed + 1
						end
					end
				end
			end
		end
	end

	servers[newKey] = src
	servers[LEGACY_KEY] = nil

	-- The LFG pending table (CensusPlusLFG.lua) is keyed the same way; it has no checksums.
	local pend = db["LFGPending"]
	if pend and pend[LEGACY_KEY] and not pend[newKey] then
		pend[newKey] = pend[LEGACY_KEY]
		pend[LEGACY_KEY] = nil
	end

	print(("CPRuleset: moved %d characters to %s (%d checksums regenerated)."):format(n, newKey, rehashed))

	-- Other realm-keyed tables are NOT touched: TimesPlus embeds the realm name in an appended checksum chain.
	local times = db["TimesPlus"]
	if times and times[LEGACY_KEY] then
		print("  Note: db.TimesPlus still has a '" .. LEGACY_KEY .. "' key; it was left alone (checksum chain).")
	end
end

SLASH_CPRULESET1 = "/cpruleset"
SlashCmdList["CPRULESET"] = function(msg)
	local cmd, tok, confirm = (msg or ""):lower():match("^%s*(%S*)%s*(%S*)%s*(%S*)")
    if cmd == "print" then
        Refresh()
        print(("CPRuleset: forever=%s ruleset=%s key=%s known=%s"):format(
		tostring(IsForever()), tostring(current), CPp.GetServerKey(), tostring(CPp.IsServerKeyKnown())))

	elseif cmd == "migrate" then
		Migrate((tok or ""):upper(), confirm == "confirm")
		return
	end

	-- Refresh()
	-- print(("CPRuleset: forever=%s ruleset=%s key=%s known=%s"):format(
	-- 	tostring(IsForever()), tostring(current), CPp.GetServerKey(), tostring(CPp.IsServerKeyKnown())))
	-- for _, name in ipairs({ "PvPRuleset", "RPRuleset", "HardcoreRuleset" }) do
	-- 	local E = _G.Enum and _G.Enum.GameRule
	-- 	print(("  %s: enum=%s active=%s"):format(name, tostring(E and E[name]), tostring(ReadRule(name))))
	-- end
end

addonTable.CPp = CPp