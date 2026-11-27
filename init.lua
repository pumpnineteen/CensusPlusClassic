local addonName, addonTable = ...

local CPp = LibStub("AceAddon-3.0"):NewAddon(
    addonName,
    "AceConsole-3.0",
    "AceEvent-3.0",
    "AceComm-3.0"
)
-- Initialize global tables
CensusPlus_Database = CensusPlus_Database or {}
CensusPlus_PerCharInfo = CensusPlus_PerCharInfo or {}

CensusPlus_Unhandled = CensusPlus_Unhandled or {};
CensusPlus_JobQueue = CensusPlus_JobQueue or {};						-- The queue of pending jobs
CensusPlus_FailedQueries = CensusPlus_FailedQueries or {}

g_stealth = false;					        -- Stealth mode switch
g_Verbose = CensusPlus_Database["Info"] and CensusPlus_Database["Info"]["Verbose"] or false -- Sync with saved variable

-- Get game version info
local gameVersion, buildNumber, _, _ = GetBuildInfo()
-- Extract major version (e.g. "1" from "1.15.6")
CensusPlus_gameMajorVersion = tonumber(string.match(gameVersion, "^(%d+)%."))

-- Default values for database
CensusPlus_Database["Info"] = CensusPlus_Database["Info"] or {
    AutoCensus = true,
    Verbose = false, 
    Stealth = false,
    PlayFinishSound = false,
    SoundFile = 1,
    AutoCensusTimer = 1800,
    CensusButtonShown = true,
    CensusButtonAnimi = true,
    CPWindow_Transparency = 0.5,
    UseLogBars = true,
    UseWorldFrameClicks = false
}

-- Default values for character settings
CensusPlus_PerCharInfo["Version"] = CensusPlus_PerCharInfo["Version"] or {}

print("Game Version: " .. gameVersion .. " (Major Version: " .. CensusPlus_gameMajorVersion .. ")")

local WOW_PROJECT_ID = _G.WOW_PROJECT_ID
local WOW_PROJECT_CLASSIC = _G.WOW_PROJECT_CLASSIC
local WOW_PROJECT_CAMELOT = _G.WOW_PROJECT_CAMELOT
local WOW_PROJECT_BURNING_CRUSADE_CLASSIC = _G.WOW_PROJECT_BURNING_CRUSADE_CLASSIC
local WOW_PROJECT_WRATH_CLASSIC = _G.WOW_PROJECT_WRATH_CLASSIC
local WOW_PROJECT_CATACLYSM_CLASSIC = _G.WOW_PROJECT_CATACLYSM_CLASSIC
local WOW_PROJECT_MISTS_CLASSIC = _G.WOW_PROJECT_MISTS_CLASSIC
local WOW_PROJECT_MAINLINE = _G.WOW_PROJECT_MAINLINE
local LE_EXPANSION_LEVEL_CURRENT = _G.LE_EXPANSION_LEVEL_CURRENT
local LE_EXPANSION_BURNING_CRUSADE =_G.LE_EXPANSION_BURNING_CRUSADE
local LE_EXPANSION_WRATH_OF_THE_LICH_KING = _G.LE_EXPANSION_WRATH_OF_THE_LICH_KING
local LE_EXPANSION_CATACLYSM = _G.LE_EXPANSION_CATACLYSM
local LE_EXPANSION_MISTS = _G.LE_EXPANSION_MISTS_OF_PANDARIA

local function IsClassicWow() --luacheck: ignore 212
    return WOW_PROJECT_ID == WOW_PROJECT_CLASSIC
end

function CPp:IsTBCWow() --luacheck: ignore 212
    return WOW_PROJECT_ID == WOW_PROJECT_BURNING_CRUSADE_CLASSIC and LE_EXPANSION_LEVEL_CURRENT == LE_EXPANSION_BURNING_CRUSADE
end

function CPp:IsWrathWow() --luacheck: ignore 212
    return WOW_PROJECT_ID == WOW_PROJECT_WRATH_CLASSIC and LE_EXPANSION_LEVEL_CURRENT == LE_EXPANSION_WRATH_OF_THE_LICH_KING
end

function CPp:IsCataWow() --luacheck: ignore 212
    return WOW_PROJECT_ID == WOW_PROJECT_CATACLYSM_CLASSIC and LE_EXPANSION_LEVEL_CURRENT == LE_EXPANSION_CATACLYSM
end

function CPp:IsMopWow()
    return WOW_PROJECT_ID == WOW_PROJECT_MISTS_CLASSIC and LE_EXPANSION_LEVEL_CURRENT == LE_EXPANSION_MISTS
end

function CPp:IsForever()
    return WOW_PROJECT_ID == WOW_PROJECT_CAMELOT
end

MAX_CHARACTER_LEVEL = 60;					-- Maximum level a PC can attain  testing only comment out for live
if CensusPlus_gameMajorVersion == 1 then
    MAX_CHARACTER_LEVEL = 60
elseif CensusPlus_gameMajorVersion == 2 then
    MAX_CHARACTER_LEVEL = 70
elseif CensusPlus_gameMajorVersion == 3 then
    MAX_CHARACTER_LEVEL = 80
elseif CensusPlus_gameMajorVersion == 4 then
    MAX_CHARACTER_LEVEL = 85
elseif CensusPlus_gameMajorVersion == 5 then
    MAX_CHARACTER_LEVEL = 90
end

-- UI Layout Constants
CP_ICON_SPACING = 6      -- Space between icons
CP_ICON_SIZE = 32       -- Size of race/class icons 
CP_LEVEL_BAR_WIDTH = 10 -- Width of level bars
CP_LEVEL_BAR_SPACING = 2 -- Space between level bars
CP_WINDOW_WIDTH = 880
CP_GUILDS_LEFT_OFFSET = 264 

CENSUSPlus_HORDE    = "Horde"
CENSUSPlus_ALLIANCE = "Alliance"
CENSUSPlus_NEUTRAL  = "Neutral"

CENSUSPLUS__VERSION = 10000 + 6

CP_DEBUG = CP_DEBUG or false


addonTable.CPp = CPp