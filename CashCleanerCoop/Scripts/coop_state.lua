-- Mirrors the host's shared progress to guests: money and reputation (the host's player state), the
-- world events (story phases, unlocked areas) that the game checks before showing parts of its UI, and the
-- game's date and time of day (the smartphone's clock and calendar, the sun and the sky).
local util = require("coop_util")
local net = require("coop_net")

local state = {}

local TIME_INTERVAL = 2.0 -- seconds between the host's time reports
local TIME_TOLERANCE = 60 -- game seconds the guest's clock may differ before it is set (game time runs ~24x)

local function kismetMath()
    return StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
end

-- FDateTime has no reflected fields here: it is read through the math library and written as text.
local function timeText(k, value)
    return string.format("%04d.%02d.%02d-%02d.%02d.%02d", k:GetYear(value), k:GetMonth(value), k:GetDay(value),
        k:GetHour(value), k:GetMinute(value), k:GetSecond(value))
end

local function setText(owner, propertyName, text)
    local property = owner:Reflection():GetProperty(propertyName)
    property:ImportText(text, property:ContainerPtrToValuePtr(owner), 0, owner)
end

local function worldEvents(world)
    local subsystem = util.findInWorld("WorldStateSubsystem", world)
    local tags = {}
    if subsystem then
        local list = subsystem.WorldEvents.GameplayTags
        for i = 1, #list do tags[#tags + 1] = list[i].TagName:ToString() end
    end
    table.sort(tags)
    return tags, subsystem
end

-- Host ------------------------------------------------------------------------------------------

local sent = {} -- guest controller address -> last economy and events text sent

function state.hostTick(world, hostController, guestControllers)
    util.forgetGone(sent, guestControllers)
    local playerState = hostController.PlayerState
    if not playerState or not playerState:IsValid() then return end
    local economy = string.format("%d %d %d", playerState.CryptoCurrency, playerState.ReputationLevel,
        playerState.ReputationPoints)
    local events = table.concat((worldEvents(world)), ",")
    local ts, now, time = util.findInWorld("LucidTimeSubsystem", world), os.clock(), nil
    if ts then
        local k = kismetMath()
        time = timeText(k, ts.StartGameTime) .. " " .. timeText(k, ts.CurrentGameTime) .. " "
            .. tostring(k:ToUnixTimestamp(ts.CurrentGameTime))
    end
    for _, pc in ipairs(guestControllers) do
        local last = sent[pc:GetAddress()] or {}
        sent[pc:GetAddress()] = last
        if last.economy ~= economy then
            net.toGuest(pc, "ECON", economy)
            last.economy = economy
        end
        if last.events ~= events then
            net.toGuest(pc, "WEV", events)
            last.events = events
        end
        if time and (not last.timeAt or now - last.timeAt >= TIME_INTERVAL) then
            net.toGuest(pc, "TIME", time)
            last.timeAt = now
        end
    end
end

-- Guest -----------------------------------------------------------------------------------------

local pending = {}
local hostCrypto = nil -- the host's money: the one account both players spend from

net.on("ECON", function(_, payload) pending.economy = payload end)
net.on("WEV", function(_, payload) pending.events = payload end)
net.on("TIME", function(_, payload) pending.time = payload end)

-- The guest's game clock runs on its own from the year 1; it is set to the host's when they drift apart. The
-- setter takes an FDateTime, which can only be made by importing text into a property: StartGameTime carries the
-- current time for the call and gets the host's start right after.
local function applyTime(world, payload)
    local start, current, unix = payload:match("^(%S+) (%S+) (%-?%d+)$")
    local ts = util.findInWorld("LucidTimeSubsystem", world)
    if not start or not ts then return end
    if math.abs(kismetMath():ToUnixTimestamp(ts.CurrentGameTime) - tonumber(unix)) > TIME_TOLERANCE then
        setText(ts, "StartGameTime", current)
        ts:SetCurrentGameTime(ts.StartGameTime, 0)
    end
    setText(ts, "StartGameTime", start)
end

function state.guestTick(world, pc)
    if pending.economy then
        local crypto, level, points = pending.economy:match("^(%-?%d+) (%-?%d+) (%-?%d+)$")
        local playerState = pc.PlayerState
        if crypto and playerState and playerState:IsValid() then
            if pending.synced then
                playerState:SetReputationLevel(tonumber(level), true)
                playerState:SetReputationPoints(tonumber(points), true)
            else
                -- First sync after joining: the setters would announce a level-up from zero.
                playerState.ReputationLevel = tonumber(level)
                playerState.ReputationPoints = tonumber(points)
                pending.synced = true
            end
            playerState:SetCryptoCurrency(tonumber(crypto))
            hostCrypto = tonumber(crypto)
            pending.economy = nil
        end
    elseif hostCrypto then
        -- The guest's own game spends from its copy (its shop charges it); the host pays for the guest's purchases
        -- (see coop_market), and the host's account comes back here.
        local playerState = pc.PlayerState
        if playerState and playerState:IsValid() and playerState.CryptoCurrency ~= hostCrypto then
            playerState:SetCryptoCurrency(hostCrypto)
        end
    end
    if pending.events then
        local tags, subsystem = worldEvents(world)
        if subsystem then
            local have = {}
            for _, tag in ipairs(tags) do have[tag] = true end
            for tag in pending.events:gmatch("[^,]+") do
                if not have[tag] then
                    util.trace("world event " .. tag)
                    subsystem:RegisterWorldEvent({ TagName = FName(tag) })
                end
            end
            pending.events = nil
        end
    end
    if pending.time then
        applyTime(world, pending.time)
        pending.time = nil
    end
end

function state.reset()
    sent, pending, hostCrypto = {}, {}, nil
end

return state
