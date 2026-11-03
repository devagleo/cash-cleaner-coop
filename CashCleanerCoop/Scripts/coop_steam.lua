-- Steam invitations. Started with Steam (no -nosteam on its command line), the game's net driver is Steam's: a guest
-- connects to "steam.<host's Steam ID>:7777", no port to open. The game has no handler for invitations (its game
-- instance keeps the engine's bare OnlineSession), so the mod does what they need:
-- host: with the save running as a listen server, a Steam lobby through the engine's own session node. With it the
--   Steam overlay offers "Invite to game", and the lobby's data holds the host's P2P address (P2PADDR, P2PPORT).
-- guest: accepting an invitation starts the game with "+connect_lobby <id>", or, when the game runs, Steam tells it.
--   Lua cannot call Steamworks, so coopsteam.exe in the mod's coopsteam folder does: started by the guest's mod, it
--   reads a lobby's data on request and passes on Steam's join requests, through files there (see coopsteam.cs).
local util = require("coop_util")

local steam = {}

local HELPER_DIR = (debug.getinfo(1, "S").source:match("^@(.*[\\/])Scripts[\\/]") or "") .. "coopsteam\\"
local LOBBY_PLAYERS = 4
local CREATE_DELAY = 2 -- seconds from dropping the previous session to making the new one
local ANSWER_WAIT = 20

local enabled = nil -- with Steam: decided once, from the command line
local helperStarted, invitationRead = false, false
local lobby = nil   -- host, this world: { at = when the previous session was dropped, created = true }
local asked = nil   -- guest: { id, at } while coopsteam reads the lobby the game was started for
local pending = nil -- guest: address to join once in the main menu

local function library()
    return StaticFindObject("/Script/Engine.Default__KismetSystemLibrary")
end

local function commandLine()
    local line = library():GetCommandLine()
    return type(line) == "string" and line or line:ToString()
end

local function readFile(name)
    local file = io.open(HELPER_DIR .. name, "rb")
    if not file then return nil end
    local text = file:read("a")
    file:close()
    return text
end

-- Replaced whole, so that coopsteam never reads half a line.
local function writeFile(name, text)
    local file = io.open(HELPER_DIR .. name .. ".tmp", "wb")
    if not file then return end
    file:write(text)
    file:close()
    os.remove(HELPER_DIR .. name)
    os.rename(HELPER_DIR .. name .. ".tmp", HELPER_DIR .. name)
end

function steam.enabled()
    if enabled == nil then enabled = not commandLine():lower():find("-nosteam", 1, true) end
    return enabled
end

-- Host, every tick in the gameplay world: the lobby, once per world. A session from the previous world is dropped
-- first: the engine's sessions outlive a travel, and it refuses a second one under the same name.
function steam.hostTick(pc, now)
    if lobby and lobby.created then return end
    if not lobby then
        StaticFindObject("/Script/OnlineSubsystemUtils.Default__DestroySessionCallbackProxy"):DestroySession(pc, pc):Activate()
        lobby = { at = now }
    elseif now - lobby.at >= CREATE_DELAY then
        StaticFindObject("/Script/OnlineSubsystemUtils.Default__CreateSessionCallbackProxy")
            :CreateSession(pc, pc, LOBBY_PLAYERS, false, true):Activate()
        lobby.created = true
        util.log("Steam lobby made: friends can be invited from the Steam overlay")
    end
end

-- On a new world: a host's lobby belongs to the world it was made in (with the host back in the main menu, an
-- invitation would lead nowhere).
function steam.reset(pc)
    if lobby and lobby.created and pc then
        StaticFindObject("/Script/OnlineSubsystemUtils.Default__DestroySessionCallbackProxy"):DestroySession(pc, pc):Activate()
    end
    lobby = nil
end

-- Guest, every tick until connected: coopsteam started, the lobby of the invitation that started the game read, join
-- requests taken; the address is joined from the main menu (join refuses in a game, so it waits for the menu).
function steam.guestTick(inMenu, join, now)
    if not helperStarted then
        helperStarted = true
        -- A plain path goes to the web browser; a file: URL to Windows, which starts the program (no window).
        local url = "file:///" .. (HELPER_DIR .. "coopsteam.exe"):gsub("\\", "/"):gsub(" ", "%%20")
        util.log("starting " .. url)
        library():LaunchURL(url)
    end
    if not invitationRead then
        invitationRead = true
        local id = commandLine():match("%+connect_lobby%s+(%d+)")
        if id then
            os.remove(HELPER_DIR .. "answer.txt")
            writeFile("request.txt", "lobby " .. id)
            asked = { id = id, at = now }
            util.log("started by an invitation to Steam lobby " .. id)
        end
    end
    if asked then
        local answer = readFile("answer.txt")
        local id, address = nil, nil
        if answer then id, address = answer:match("^(%d+) (.-)%s*$") end
        if id == asked.id then
            os.remove(HELPER_DIR .. "answer.txt")
            asked = nil
            if address:match("^steam%.") then pending = address else util.log("invitation: " .. address) end
        elseif now - asked.at > ANSWER_WAIT then
            asked = nil
            util.log("invitation: no answer from coopsteam")
        end
    end
    local requested = readFile("join.txt")
    if requested then
        os.remove(HELPER_DIR .. "join.txt")
        pending = requested:match("^(%S+)")
        util.log("invitation accepted in Steam" .. (inMenu and "" or ": joining from the main menu"))
    end
    if pending and inMenu then
        util.log(join(pending))
        pending = nil
    end
end

return steam
