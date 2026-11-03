-- The host's phone on the guest: notifications and the clients' chats (the messenger). The guest's game has smartphone and
-- dialogue subsystems of its own, and nothing reached them: the host's quests, darknet and clients push notifications
-- there (SmartphoneSubsystem:PushNotification: a new order, a new message, ...), and the chats are the dialogue
-- subsystem's state (ChartStates: the chart, the cue reached, the cues' times, the replies chosen, what was read;
-- DialoguesByClient; unread, active and pending dialogues).
-- Each notification the host's game pushes goes to the guest (NTF display tags text), whose phone pushes the same text
-- with the same tags: its popup, its unread counters (the metadata a click acts on stays behind: the app opens on its
-- first screen). The dialogue state goes whole (DLG: B, S a chart state per line, F field text, E) when its outline
-- changes (a cue reached, read, a status, the lists), checked every second; the guest imports it and rebuilds the
-- messenger's lists. What the guest does in a chat goes to the host (DLGDO read|commit id [choice]): reading happens here
-- too, a reply only there (this game's call gets an empty id: the dialogue would run on here, on timers of its own).
local util = require("coop_util")
local net = require("coop_net")
local export = require("coop_export")

local phone = {}

local GUID_STRUCT = "/Script/CoreUObject.Guid"
local STATE_STRUCT = "/Script/CashCleanerSim.DialogueChartState"
local TAG_CONTAINER_STRUCT = "/Script/GameplayTags.GameplayTagContainer"
local HOLDER_CLASS = "/Script/LucidCore.GameplayTagsHolder"
local DIALOGUE_FIELDS = { "DialoguesByClient", "UnreadDialogues", "ActiveDialogues", "PendingDialogues" }
local SCAN_INTERVAL = 1.0
local NOTES_KEPT = 50 -- notifications waiting for a guest

local guestMode = false

function phone.setGuest(isGuest)
    guestMode = isGuest
end

local function guidText(guid)
    return string.format("(A=%d,B=%d,C=%d,D=%d)", guid.A, guid.B, guid.C, guid.D)
end

-- Host ------------------------------------------------------------------------------------------

-- notifications pushed since the last tick; guest controller address -> the dialogue outline it has
local host = { notes = {}, sent = {}, nextScan = 0 }

-- What changes when a chat changes: per dialogue the cue reached, the cue read, the status and the times kept; the lists.
local function outline(ds)
    local parts = {}
    ds.ChartStates:ForEach(function(key, value)
        local state = value:get()
        local times = 0
        state.CueTimestamps:ForEach(function() times = times + 1 end)
        parts[#parts + 1] = string.format("%d:%d:%d:%s:%d", key:get().A, state.cueIndex, state.PlayerReadIndex, tostring(state.Status), times)
    end)
    for _, list in ipairs({ "UnreadDialogues", "ActiveDialogues", "PendingDialogues" }) do
        local ids = {}
        ds[list]:ForEach(function(_, element) ids[#ids + 1] = tostring(element:get().A) end)
        parts[#parts + 1] = list .. "=" .. table.concat(ids, ",")
    end
    return table.concat(parts, " ")
end

local function dialogueLines(ds)
    local guid, state = StaticFindObject(GUID_STRUCT), StaticFindObject(STATE_STRUCT)
    local lines = { "B" }
    -- a chart state per line: the whole map grows past a message with the chats
    ds.ChartStates:ForEach(function(key, value)
        lines[#lines + 1] = "S (" .. export.fields(guid, key:get()) .. "," .. export.fields(state, value:get()) .. ")"
    end)
    local reflection = ds:GetClass():Reflection()
    for _, name in ipairs(DIALOGUE_FIELDS) do
        lines[#lines + 1] = "F " .. name .. " " .. export.value(reflection:GetProperty(name), ds[name])
    end
    lines[#lines + 1] = "E"
    return lines
end

function phone.hostTick(world, guestControllers, now)
    util.forgetGone(host.sent, guestControllers)
    local notes = host.notes
    host.notes = {}
    for _, pc in ipairs(guestControllers) do
        for _, note in ipairs(notes) do net.toGuest(pc, "NTF", note) end
    end
    if now < host.nextScan then return end
    host.nextScan = now + SCAN_INTERVAL
    local ds = util.findInWorld("DialogueSubsystem", world)
    if not ds then return end
    util.keepClassLoaded(ds)
    local current = outline(ds)
    local lines = nil
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        if host.sent[key] ~= current then
            host.sent[key] = current
            lines = lines or dialogueLines(ds)
            net.toGuestBatched(pc, "DLG", lines, "\n")
        end
    end
end

-- The guest read a chat or chose a reply.
net.on("DLGDO", function(sender, payload)
    local action, a, b, c, d, rest = payload:match("^(%a+) %(A=(%-?%d+),B=(%-?%d+),C=(%-?%d+),D=(%-?%d+)%) ?(.*)$")
    local ds = action and util.findInWorld("DialogueSubsystem", sender:GetWorld())
    if not ds then return end
    local id = { A = tonumber(a), B = tonumber(b), C = tonumber(c), D = tonumber(d) }
    if action == "read" then
        ds:MarkDialogueRead(id)
    elseif action == "commit" and tonumber(rest) then
        ds:CommitPlayerCue(id, tonumber(rest))
        util.log("guest replied in a chat (option " .. rest .. ")")
    end
    host.nextScan = 0 -- the guest sees the result with the next tick
end)

-- Guest -----------------------------------------------------------------------------------------

local incoming = nil -- the dialogue state coming in: { states = { entry text, ... }, fields = name -> text }
local emptied = {} -- the ids of the guest's replies, emptied for the call here, innermost last

local function live(widget)
    return widget:IsValid() and widget:GetFullName():find("/Engine/Transient", 1, true) ~= nil
end

local function tagHolder(ss)
    local path = util.pathOf(ss) .. ".CoopNotificationTags"
    local holder = StaticFindObject(path)
    if not holder:IsValid() then holder = StaticConstructObject(StaticFindObject(HOLDER_CLASS), ss, FName("CoopNotificationTags")) end
    return holder
end

net.on("NTF", function(_, payload)
    local display, tags, text = payload:match("^([01])\t([^\t]*)\t(.*)$")
    local ss = display and FindFirstOf("SmartphoneSubsystem")
    if not ss or not ss:IsValid() then return end
    util.keepClassLoaded(ss)
    local holder = tagHolder(ss)
    export.import(holder, "GameplayTags", tags)
    ss:PushNotification(FText and FText(text) or text, holder.GameplayTags, {}, display == "1")
end)

local function applyDialogues(state)
    local ds = FindFirstOf("DialogueSubsystem")
    if not ds or not ds:IsValid() then return end
    util.keepClassLoaded(ds)
    export.import(ds, "ChartStates", "(" .. table.concat(state.states, ",") .. ")")
    for name, text in pairs(state.fields) do export.import(ds, name, text) end
    for _, className in ipairs({ "W_Messanger_ContactsList_C", "W_Messanger_Chat_C" }) do
        for _, widget in ipairs(util.findAll(className)) do
            if live(widget) then pcall(function() widget:Rebuild() end) end
        end
    end
end

net.on("DLG", function(_, payload)
    for line in payload:gmatch("[^\n]+") do
        local kind, rest = line:match("^(%u) ?(.*)$")
        if kind == "B" then
            incoming = { states = {}, fields = {} }
        elseif incoming and kind == "S" then
            incoming.states[#incoming.states + 1] = rest
        elseif incoming and kind == "F" then
            local name, text = rest:match("^(%S+) ?(.*)$")
            if name then incoming.fields[name] = text end
        elseif incoming and kind == "E" then
            local state = incoming
            incoming = nil
            local ok, err = pcall(applyDialogues, state)
            if not ok then util.log("chats not taken: " .. tostring(err)) end
        end
    end
end)

local function localController()
    for _, pc in ipairs(util.findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

function phone.registerHooks()
    -- The host's game pushes a notification: the guests get it with the next tick.
    RegisterHook("/Script/CashCleanerSim.SmartphoneSubsystem:PushNotification", function(_, message, tags, _, display)
        if guestMode then return end
        local ok, err = pcall(function()
            local note = (display:get() and "1" or "0") .. "\t" .. export.fields(StaticFindObject(TAG_CONTAINER_STRUCT), tags:get())
                .. "\t" .. message:get():ToString()
            if #host.notes < NOTES_KEPT then host.notes[#host.notes + 1] = note end
        end)
        if not ok then util.log("notification not kept: " .. tostring(err)) end
    end)
    -- The guest read a chat: here, and at the host.
    RegisterHook("/Script/CashCleanerSim.DialogueSubsystem:MarkDialogueRead", function(_, id)
        if not guestMode then return end
        local pc = localController()
        if pc then net.toHost(pc, "DLGDO", "read " .. guidText(id:get())) end
    end)
    -- The guest chose a reply: only at the host; the id goes back once the call is over (as coop_quests' ids).
    RegisterHook("/Script/CashCleanerSim.DialogueSubsystem:CommitPlayerCue", function(_, id, choice)
        if not guestMode then return end
        local guid = id:get()
        local pc = localController()
        if pc then net.toHost(pc, "DLGDO", "commit " .. guidText(guid) .. " " .. tostring(choice:get())) end
        table.insert(emptied, { guid = guid, guid.A, guid.B, guid.C, guid.D })
        guid.A, guid.B, guid.C, guid.D = 0, 0, 0, 0
    end, function()
        local saved = table.remove(emptied)
        if saved then saved.guid.A, saved.guid.B, saved.guid.C, saved.guid.D = saved[1], saved[2], saved[3], saved[4] end
    end)
end

function phone.reset()
    host.notes, host.sent, host.nextScan = {}, {}, 0
    incoming, emptied = nil, {}
end

return phone
