-- The host's quests on the guest. The guest's game has a quest subsystem of its own, empty (quests come with the host's
-- save and its game mode, darknet orders from the host's generator): its HUD showed no current quest, and the phone's
-- "Task list" and DarkNET apps and the objective screens in the world showed nothing. The host sends its active and
-- available quests in the text ImportText reads back (see coop_export), as lines: Q id class list (A active,
-- V available), T tags, I field of the quest's info, R list class (a reward, a failure penalty or a cancel fee),
-- O class (an objective), G tags, F field of the last R or O, E; then L tracked-id id ... and V id ... for the lists. A
-- quest goes again when its tags or an objective's state or progress change.
-- The guest builds mirrors of them in its own subsystem, never registered nor started, so its game runs none of their
-- logic (rewards, messages, deliveries), puts them in its lists, tracks the host's tracked quest and refreshes what shows
-- quests. A mirror's tag holders get their owner's static tags directly: the game's holders read them through a binding
-- to their owner, and an objective without its "progressive" tag showed no progress bar.
-- Finished quests are plain data (FinishedQuests: what the task list shows of them), ~1.7 KB each, 66 in a save of the
-- 24th level: D id data, streamed a share per tick; the guest takes them in all at once every few seconds.
-- What the guest does with a quest on its phone (accept an order, track a quest, discard or complete one) is one of the
-- subsystem's StartQuest, TrackQuest and FinishQuest: the host does it (QDO), and this game's call gets an empty id, so
-- that it does nothing here; the host's lists bring the result.
-- The finish screen ("Quest complete!": the client, the bonuses earned, crypto and reputation counting up): the host's
-- quest subsystem calls AnimateQuestFinish(quest), which pushes W_QuestFinishedNotification onto the global
-- notifications layer and plays it for the quest; the guest's game never finishes a mirror. The host's widget, once its
-- Play has worked out the totals and the bonuses (they are gone from the quest by then), goes to the guest (QFIN id, then
-- name=text of those fields), which pushes its own, plays it for the mirror (still there: lists change a second later)
-- and puts the host's totals and bonuses into it.
-- Timers: an order's availability ("Закончится через") and a started quest's time limit are timers of the time
-- subsystem, which a quest gets when it is registered or started — a mirror has none, and its GetAvailabilityLimitRemaining
-- / GetTimeLimitRemaining (what the screens ask) said false. The host sends what its quests answer every second (QTM id
-- availability-left availability-length limit-left limit-length, "-" for none; Percent is the part gone), and the guest's
-- hooks give the mirrors' calls those values, counted down by its own clock in between.
local util = require("coop_util")
local net = require("coop_net")
local export = require("coop_export")

local quests = {}

local QUEST_CLASS = "/Script/CashCleanerSim.Quest"
local HOLDER_CLASS = "/Script/LucidCore.GameplayTagsHolder"
local FINISHED_STRUCT = "/Script/CashCleanerSim.QuestSerializedData"
local GUID_STRUCT = "/Script/CoreUObject.Guid"
local TAG_CONTAINER_STRUCT = "/Script/GameplayTags.GameplayTagContainer"
local REWARD_LISTS = { "Rewards", "FailurePenalty", "CancelFee" }
-- What starts with a quest (objects to deliver, the client's first message) would start again on the guest; rewards go
-- as objects of their own.
local INFO_SKIP = { Rewards = true, FailurePenalty = true, CancelFee = true, StartingObjects = true, StartDialogue = true }
local OBJECTIVE_SKIP = { ownerQuest = true, GameplayTags = true, StartActions = true, FinishActions = true, UberGraphFrame = true }
local REWARD_SKIP = { UberGraphFrame = true }
-- A finished quest's info keeps none of its objects (the rewards it got are data of their own); its starting objects
-- refer to generators that are its subobjects.
local FINISHED_INFO_SKIP = { StartingObjects = true, Rewards = true, FailurePenalty = true, CancelFee = true, CustomBonuses = true,
    StartDialogue = true, FinishDialogues = true }
local SCAN_INTERVAL = 1.0
local SEND_BUDGET = 12000 -- bytes of finished quests a guest gets in one host tick (four ticks a second)
local SCREEN_CHECK_INTERVAL = 2.0 -- objective screens are replicas the game can replace; new ones show nothing
local FINISHED_IMPORT_INTERVAL = 2.0
local FINISH_WIDGET_CLASS = "/Game/Core/UI/QuestFinishedNotification/W_QuestFinishedNotification.W_QuestFinishedNotification_C"
local FINISH_LAYER = "UI.Layer.GlobalNotifications"
-- what the finish screen's Play works out from the quest (the rest of its fields are where its animation is)
local FINISH_FIELDS = { TotalReputation = true, ReputationBonuses = true, TotalCrypto = true, CryptoBonuses = true,
    BonusList = true, FirstBonusLevel = true, SecondBonusLevel = true }
local FINISH_PAIRING = 10.0 -- a finish screen plays this soon after its AnimateQuestFinish, or the two are not paired

local questProperties = nil -- the native quest class's QuestId property and info struct: native classes never go

local function questTypes()
    if not questProperties then
        local reflection = StaticFindObject(QUEST_CLASS):Reflection()
        questProperties = { id = reflection:GetProperty("QuestId"), info = reflection:GetProperty("Info"):GetStruct() }
    end
    return questProperties
end

local function tagsText(holder)
    return export.value(holder:GetClass():Reflection():GetProperty("GameplayTags"), holder.GameplayTags)
end

-- Host ------------------------------------------------------------------------------------------

-- guest controller address -> { quests = id -> the signature it was sent, list = the last L line, finished = id -> true
-- for the finished quests queued for it, count = how many finished quests there were then, queue = D lines, at = next }
-- finishing: { id, at } of the quests AnimateQuestFinish was called for and screens: { text, at } of finish screens
-- played, each waiting for the other, oldest first; finishes: QFIN texts to send
local host = { nextScan = 0, sent = {}, finishing = {}, screens = {}, finishes = {}, finishHooked = false }

local function signature(quest)
    local parts = { tagsText(quest.GameplayTags) }
    quest.Objectives:ForEach(function(_, element)
        local objective = element:get()
        if objective:IsValid() then
            util.keepClassLoaded(objective)
            local ok, result = pcall(function() return objective:GetObjectiveProgress() end)
            local progress = ok and type(result) == "table" and result.Progress or -1
            parts[#parts + 1] = string.format("%s:%.4f", tostring(objective:GetState()), progress)
        end
    end)
    return table.concat(parts, " ")
end

local function definition(id, quest, list)
    local types = questTypes()
    local lines = { "Q " .. id .. " " .. util.pathOf(quest:GetClass()) .. " " .. list, "T " .. tagsText(quest.GameplayTags) }
    for _, item in ipairs(export.pairs(types.info, quest.Info, INFO_SKIP)) do lines[#lines + 1] = "I " .. item[1] .. " " .. item[2] end
    for _, list in ipairs(REWARD_LISTS) do
        quest.Info[list]:ForEach(function(_, element)
            local reward = element:get()
            if reward:IsValid() then
                util.keepClassLoaded(reward)
                lines[#lines + 1] = "R " .. list .. " " .. util.pathOf(reward:GetClass())
                for _, item in ipairs(export.pairs(reward:GetClass(), reward, REWARD_SKIP)) do
                    lines[#lines + 1] = "F " .. item[1] .. "\t" .. item[2]
                end
            end
        end)
    end
    quest.Objectives:ForEach(function(_, element)
        local objective = element:get()
        if objective:IsValid() then
            util.keepClassLoaded(objective)
            lines[#lines + 1] = "O " .. util.pathOf(objective:GetClass())
            lines[#lines + 1] = "G " .. tagsText(objective.GameplayTags)
            for _, item in ipairs(export.pairs(objective:GetClass(), objective, OBJECTIVE_SKIP)) do
                lines[#lines + 1] = "F " .. item[1] .. "\t" .. item[2]
            end
        end
    end)
    lines[#lines + 1] = "E"
    return lines
end

-- The time a quest was finished has no fields Lua can read: it goes as the text its own import reads.
local function dateText(time)
    local kismet = StaticFindObject("/Script/Engine.Default__KismetMathLibrary")
    return string.format("%04d.%02d.%02d-%02d.%02d.%02d", kismet:GetYear(time), kismet:GetMonth(time), kismet:GetDay(time),
        kismet:GetHour(time), kismet:GetMinute(time), kismet:GetSecond(time))
end

local function finishedEntries(qs)
    local struct, guid, info, entries = StaticFindObject(FINISHED_STRUCT), StaticFindObject(GUID_STRUCT), questTypes().info, {}
    qs.FinishedQuests:ForEach(function(key, value)
        local data = value:get()
        local items = {}
        for _, item in ipairs(export.pairs(struct, data, { QuestInfo = true, QuestFinishTime = true })) do
            items[#items + 1] = item[1] .. "=" .. item[2]
        end
        items[#items + 1] = "QuestInfo=" .. export.fields(info, data.QuestInfo, FINISHED_INFO_SKIP)
        items[#items + 1] = "QuestFinishTime=" .. dateText(data.QuestFinishTime)
        entries[#entries + 1] = { id = export.fields(guid, key:get()), text = "(" .. table.concat(items, ",") .. ")" }
    end)
    return entries
end

-- New finished quests go into each guest's queue.
local function queueFinished(qs, guestControllers)
    local count = 0
    qs.FinishedQuests:ForEach(function() count = count + 1 end)
    local entries = nil
    for _, pc in ipairs(guestControllers) do
        local sent = host.sent[pc:GetAddress()]
        if sent and sent.count ~= count then
            entries = entries or finishedEntries(qs)
            for _, entry in ipairs(entries) do
                if not sent.finished[entry.id] then
                    sent.finished[entry.id] = true
                    sent.queue[#sent.queue + 1] = "D " .. entry.id .. " " .. entry.text
                end
            end
            sent.count = count
        end
    end
end

local function streamFinished(pc, sent)
    local chunk, size = {}, 0
    while sent.at <= #sent.queue do
        local line = sent.queue[sent.at]
        if size > 0 and size + #line > SEND_BUDGET then break end
        chunk[#chunk + 1] = line
        size = size + #line + 1
        sent.at = sent.at + 1
    end
    if sent.at > #sent.queue then sent.queue, sent.at = {}, 1 end
    if #chunk > 0 then net.toGuestBatched(pc, "QT", chunk, "\n") end
end

local function scanQuests(qs, guestControllers)
    local types = questTypes()
    local order, current = {}, {}
    local function collect(listName, list)
        local ids = {}
        qs[listName]:ForEach(function(_, element)
            local quest = element:get()
            if quest:IsValid() then
                local id = export.value(types.id, quest.QuestId)
                local ok, sig = pcall(signature, quest)
                ids[#ids + 1] = id
                order[#order + 1] = id
                -- the list goes into the signature: an order accepted moves to the other list
                current[id] = { sig = list .. " " .. (ok and sig or "?"), quest = quest, list = list }
            end
        end)
        return ids
    end
    local active, available = collect("ActiveQuests", "A"), collect("AvailableQuests", "V")
    local listLine = "L " .. export.value(types.id, qs.TrackingQuestId) .. (#active > 0 and (" " .. table.concat(active, " ")) or "")
    local availableLine = "V" .. (#available > 0 and (" " .. table.concat(available, " ")) or "")
    local built = {}
    for _, pc in ipairs(guestControllers) do
        local sent = host.sent[pc:GetAddress()]
        local lines = {}
        for _, id in ipairs(order) do
            local entry = current[id]
            if sent.quests[id] ~= entry.sig then
                if built[id] == nil then
                    local ok, def = pcall(definition, id, entry.quest, entry.list)
                    built[id] = ok and def or false
                    if not ok then util.log("quest " .. id .. " not sent: " .. tostring(def)) end
                end
                if built[id] then
                    for _, line in ipairs(built[id]) do lines[#lines + 1] = line end
                    sent.quests[id] = entry.sig
                end
            end
        end
        for id in pairs(sent.quests) do
            if not current[id] then sent.quests[id] = nil end
        end
        if #lines > 0 or sent.list ~= listLine or sent.available ~= availableLine then
            lines[#lines + 1] = listLine
            lines[#lines + 1] = availableLine
            sent.list, sent.available = listLine, availableLine
            net.toGuestBatched(pc, "QT", lines, "\n")
        end
    end
    return current
end

-- "left length" of one of a quest's timers, or "- -": from what the quest answers (Percent is the part gone).
local function timerText(quest, getter)
    local left, part = {}, {}
    local ok, running = pcall(function() return quest[getter](quest, left, part) end)
    if not ok or not running or type(left.timeRemaining) ~= "number" then return "- -" end
    local gone = part.Percent or 0
    local length = gone < 1 and left.timeRemaining / (1 - gone) or left.timeRemaining
    return string.format("%.1f %.1f", left.timeRemaining, length)
end

-- Every quest with a running timer, all in one message (the guest replaces what it had); sent when it changes.
local function sendTimers(current, guestControllers)
    local lines = {}
    for id, entry in pairs(current) do
        local quest = entry.quest
        local availability, limit = timerText(quest, "GetAvailabilityLimitRemaining"), timerText(quest, "GetTimeLimitRemaining")
        if availability ~= "- -" or limit ~= "- -" then lines[#lines + 1] = id .. " " .. availability .. " " .. limit end
    end
    table.sort(lines)
    local text = table.concat(lines, "\n")
    for _, pc in ipairs(guestControllers) do
        local sent = host.sent[pc:GetAddress()]
        if sent.timers ~= text then
            sent.timers = text
            net.toGuest(pc, "QTM", text)
        end
    end
end

-- The oldest of the waiting entries of a list not older than FINISH_PAIRING, taken out.
local function takeRecent(list)
    local entry = table.remove(list, 1)
    while entry and os.clock() - entry.at > FINISH_PAIRING do entry = table.remove(list, 1) end
    return entry
end

-- The host's finish screens: the quest from AnimateQuestFinish, the totals and bonuses from the widget's Play. Hooks of
-- blueprints run once the blueprint is through, so when AnimateQuestFinish plays the screen itself, Play's hook runs
-- first: whichever comes first waits for the other. The widget class is loaded here, so that its Play is hooked before
-- the first finish loads it.
local function hookFinishes(qs)
    host.finishHooked = true
    host.screens = {}
    util.loadObject(FINISH_WIDGET_CLASS)
    local ok, err = pcall(RegisterHook, util.pathOf(qs:GetClass()) .. ":AnimateQuestFinish", function(_, quest)
        if guestMode then return end
        local found, id = pcall(function() return export.value(questTypes().id, quest:get().QuestId) end)
        if not found or not id then return end
        local screen = takeRecent(host.screens)
        if screen then
            host.finishes[#host.finishes + 1] = id .. "\n" .. screen.text
        else
            host.finishing[#host.finishing + 1] = { id = id, at = os.clock() }
        end
    end)
    if not ok then util.log("quest finish not hooked: " .. tostring(err)) end
    ok, err = pcall(RegisterHook, FINISH_WIDGET_CLASS .. ":Play", function(ctx)
        if guestMode then return end
        local widget = ctx:get()
        local lines = {}
        widget:GetClass():ForEachProperty(function(prop)
            local name = prop:GetFName():ToString()
            if FINISH_FIELDS[name] then
                local exported, text = pcall(function() return export.value(prop, widget[name]) end)
                if exported and text then lines[#lines + 1] = name .. "=" .. text end
            end
        end)
        local text = table.concat(lines, "\n")
        local finishing = takeRecent(host.finishing)
        if finishing then
            host.finishes[#host.finishes + 1] = finishing.id .. "\n" .. text
        else
            host.screens[#host.screens + 1] = { text = text, at = os.clock() }
        end
    end)
    if not ok then util.log("quest finish screen not hooked: " .. tostring(err)) end
end

function quests.hostTick(world, guestControllers, now)
    if #host.finishes > 0 then
        for _, pc in ipairs(guestControllers) do
            for _, text in ipairs(host.finishes) do net.toGuest(pc, "QFIN", text) end
        end
        host.finishes = {}
    end
    local present = {}
    for _, pc in ipairs(guestControllers) do
        local key = pc:GetAddress()
        present[key] = true
        host.sent[key] = host.sent[key] or { quests = {}, finished = {}, count = -1, queue = {}, at = 1 }
    end
    for key in pairs(host.sent) do
        if not present[key] then host.sent[key] = nil end
    end
    if now >= host.nextScan then
        host.nextScan = now + SCAN_INTERVAL
        local qs = util.findInWorld("QuestSubsystem", world)
        if qs then
            util.keepClassLoaded(qs)
            if not host.finishHooked then hookFinishes(qs) end
            local ok, current = pcall(scanQuests, qs, guestControllers)
            if not ok then util.log("quests not scanned: " .. tostring(current)) end
            if ok and current then
                local sentOk, err = pcall(sendTimers, current, guestControllers)
                if not sentOk then util.log("quest timers not sent: " .. tostring(err)) end
            end
            local err
            ok, err = pcall(queueFinished, qs, guestControllers)
            if not ok then util.log("finished quests not queued: " .. tostring(err)) end
        end
    end
    for _, pc in ipairs(guestControllers) do streamFinished(pc, host.sent[pc:GetAddress()]) end
end

local function findQuest(qs, id)
    local types, found, where = questTypes(), nil, nil
    for _, listName in ipairs({ "ActiveQuests", "AvailableQuests" }) do
        qs[listName]:ForEach(function(_, element)
            local quest = element:get()
            if not found and quest:IsValid() and export.value(types.id, quest.QuestId) == id then found, where = quest, listName end
        end)
    end
    return found, where
end

-- A resolution (a tag container) cannot be made from Lua: one returned by a library comes as a table, which FinishQuest
-- took for nothing. A tag holder of the mod's gets it as text, and its container goes.
local function resolutionOf(qs, text)
    local path = util.pathOf(qs) .. ".CoopResolution"
    local holder = StaticFindObject(path)
    if not holder:IsValid() then holder = StaticConstructObject(StaticFindObject(HOLDER_CLASS), qs, FName("CoopResolution")) end
    export.import(holder, "GameplayTags", text)
    return holder.GameplayTags
end

-- The guest's phone: accept (start), track, finish (discard or complete) one of the host's quests. FinishQuest takes
-- effect a moment later.
net.on("QDO", function(sender, payload)
    local action, id, rest = payload:match("^(%a+) (%S+) ?(.*)$")
    local qs = action and util.findInWorld("QuestSubsystem", sender:GetWorld())
    if not qs then return end
    util.keepClassLoaded(qs)
    local quest, where = findQuest(qs, id)
    if not quest then
        util.log("guest's " .. action .. " of a quest that is not here")
        return
    end
    local name = quest.Info.Name:ToString()
    if action == "start" and where == "AvailableQuests" then
        qs:StartQuest(quest.QuestId)
    elseif action == "track" and where == "ActiveQuests" then
        qs:TrackQuest(quest.QuestId)
    elseif action == "finish" and where == "ActiveQuests" and rest ~= "" then
        qs:FinishQuest(quest.QuestId, resolutionOf(qs, rest))
    else
        util.log("guest's " .. action .. " of " .. name .. " refused: it is in " .. where)
        return
    end
    util.log("guest's " .. action .. " of " .. name .. (rest ~= "" and (" " .. rest) or ""))
    host.nextScan = 0 -- the guest sees the result with the next tick
end)

-- For the guest's scanner (coop_scan): a quest's id as the lines carry it, and the host's quest with such an id (nil:
-- the tracked one).
function quests.idOf(quest)
    return export.value(questTypes().id, quest.QuestId)
end

function quests.hostQuest(world, id)
    local qs = util.findInWorld("QuestSubsystem", world)
    if not qs then return nil end
    util.keepClassLoaded(qs)
    id = id or export.value(qs:GetClass():Reflection():GetProperty("TrackingQuestId"), qs.TrackingQuestId)
    return (findQuest(qs, id))
end

-- Guest -----------------------------------------------------------------------------------------

-- the definition coming in and its last reward or objective; id -> a whole definition not built yet; the active and the
-- available list not applied yet, and the ids last applied in them; id -> the mirror { path, address, shape }; the host's
-- tracked id when last applied; id -> a finished quest's data and whether some came since they were last taken in
-- id -> its timers as the host last sent them ({ a, al, l, ll: left and length, nil for none; at: when they came })
local guest = { def = nil, last = nil, ready = {}, list = nil, available = nil, activeIds = {}, availableIds = {}, mirrors = {},
    hostTracked = nil, nextCheck = 0, finished = {}, finishedDirty = false, nextFinished = 0, timers = {} }
local made = 0 -- mirrors made so far (their names)
local guestMode = false
local emptied = {} -- function -> the ids the guest's calls of it had before they were emptied, innermost last

function quests.setGuest(isGuest)
    guestMode = isGuest
end

local function parse(line)
    local kind, rest = line:match("^(%u) ?(.*)$")
    local def = guest.def
    if kind == "Q" then
        local id, class, list = rest:match("^(%S+) (%S+) ?(%a*)$")
        guest.def, guest.last = { id = id, class = class, list = list, info = {}, rewards = {}, objectives = {} }, nil
    elseif kind == "L" then
        local ids = {}
        for id in rest:gmatch("%S+") do ids[#ids + 1] = id end
        guest.list = { tracked = ids[1], ids = { table.unpack(ids, 2) } }
    elseif kind == "V" then
        local ids = {}
        for id in rest:gmatch("%S+") do ids[#ids + 1] = id end
        guest.available = ids
    elseif kind == "D" then
        local id, text = rest:match("^(%S+) (.*)$")
        if id then guest.finished[id], guest.finishedDirty = text, true end
    elseif not def then
        return
    elseif kind == "T" then
        def.tags = rest
    elseif kind == "I" then
        local name, text = rest:match("^(%S+) (.*)$")
        if name then def.info[#def.info + 1] = { name, text } end
    elseif kind == "R" then
        local list, class = rest:match("^(%S+) (%S+)$")
        guest.last = { list = list, class = class, fields = {} }
        def.rewards[#def.rewards + 1] = guest.last
    elseif kind == "O" then
        guest.last = { class = rest, fields = {} }
        def.objectives[#def.objectives + 1] = guest.last
    elseif kind == "G" then
        if guest.last then guest.last.tags = rest end
    elseif kind == "F" then
        -- A tab between: a blueprint variable's name can hold spaces ("Pneumatic Mail").
        local name, text = rest:match("^([^\t]+)\t(.*)$")
        if guest.last and name then guest.last.fields[#guest.last.fields + 1] = { name, text } end
    elseif kind == "E" then
        if def.id then guest.ready[def.id] = def end
        guest.def, guest.last = nil, nil
    end
end

net.on("QT", function(_, payload)
    for line in payload:gmatch("[^\n]+") do parse(line) end
end)

-- The host's finish screen: this game's own, played for the mirror, with the host's totals and bonuses put in.
net.on("QFIN", function(_, payload)
    local id = payload:match("^([^\n]+)")
    local mirror = id and guest.mirrors[id]
    local quest = mirror and util.resolve(mirror.path, mirror.address)
    if not quest then
        util.log("quest finish screen not shown: the quest's mirror is gone")
        return
    end
    local ui = FindFirstOf("LucidUISubsystem")
    local class = util.loadObject(FINISH_WIDGET_CLASS)
    if not ui:IsValid() or not class:IsValid() then return end
    local widget = ui:PushWidgetToQueueCast(class, { TagName = FName(FINISH_LAYER) })
    if not widget or not widget:IsValid() then return end
    util.keepClassLoaded(widget)
    widget:Play(quest)
    for line in payload:gmatch("[^\n]+") do
        local name, text = line:match("^(%w+)=(.*)$")
        if name and FINISH_FIELDS[name] then
            local ok, err = pcall(export.import, widget, name, text)
            if not ok then util.log("quest finish screen: " .. name .. " not taken: " .. tostring(err)) end
        end
    end
end)

net.on("QTM", function(_, payload)
    local timers, now = {}, os.clock()
    for line in payload:gmatch("[^\n]+") do
        local id, a, al, l, ll = line:match("^(%S+) (%S+) (%S+) (%S+) (%S+)$")
        if id then timers[id] = { a = tonumber(a), al = tonumber(al), l = tonumber(l), ll = tonumber(ll), at = now } end
    end
    guest.timers = timers
end)

local function quote(path) return '"' .. path .. '"' end

local function fieldText(fields, name)
    for _, field in ipairs(fields) do
        if field[1] == name then return field[2] end
    end
    return nil
end

-- What has to match for a mirror to be filled again in place: the quest's class, its rewards' and objectives' classes.
local function shapeOf(def)
    local parts = { def.class }
    for _, reward in ipairs(def.rewards) do parts[#parts + 1] = reward.list .. ":" .. reward.class end
    for _, objective in ipairs(def.objectives) do parts[#parts + 1] = objective.class end
    return table.concat(parts, " ")
end

local function importAll(owner, fields)
    for _, field in ipairs(fields) do
        local ok, err = pcall(export.import, owner, field[1], field[2])
        if not ok then util.log("quest mirror: " .. util.className(owner) .. "." .. field[1] .. " not taken: " .. tostring(err)) end
    end
end

local function setTags(owner, tags, staticTags)
    local holder = owner.GameplayTags
    if not holder:IsValid() then
        holder = StaticConstructObject(StaticFindObject(HOLDER_CLASS), owner, FName("CoopTags"))
        owner.GameplayTags = holder
    end
    if tags then pcall(export.import, holder, "GameplayTags", tags) end
    if staticTags then pcall(export.import, holder, "StaticTags", staticTags) end
end

local function make(class, outer, name)
    local loaded = util.loadObject(class)
    util.trace("construct " .. name .. " of " .. class .. (loaded:IsValid() and "" or " (class not found)"))
    local obj = StaticConstructObject(loaded, outer, FName(name))
    util.keepClassLoaded(obj)
    return obj
end

-- Fills a mirror from a definition: one just made (fresh) gets its rewards and objectives made too, an older one of the
-- same shape gets its own filled again.
local function fill(quest, def, fresh)
    local rewards = { Rewards = {}, FailurePenalty = {}, CancelFee = {} }
    if not fresh then
        for _, list in ipairs(REWARD_LISTS) do
            quest.Info[list]:ForEach(function(_, element) rewards[list][#rewards[list] + 1] = element:get() end)
        end
    end
    local paths, used = { Rewards = {}, FailurePenalty = {}, CancelFee = {} }, { Rewards = 0, FailurePenalty = 0, CancelFee = 0 }
    for index, item in ipairs(def.rewards) do
        local list = item.list
        used[list] = used[list] + 1
        local reward = rewards[list][used[list]]
        if fresh or not reward or not reward:IsValid() then reward = make(item.class, quest, "Coop" .. list .. index) end
        importAll(reward, item.fields)
        paths[list][#paths[list] + 1] = quote(util.pathOf(reward))
    end
    for _, field in ipairs(def.info) do
        pcall(export.import, quest, "Info", "(" .. field[1] .. "=" .. field[2] .. ")")
    end
    for _, list in ipairs(REWARD_LISTS) do
        pcall(export.import, quest, "Info", "(" .. list .. "=(" .. table.concat(paths[list], ",") .. "))")
    end
    pcall(export.import, quest, "QuestId", def.id)
    local objectives = {}
    if not fresh then quest.Objectives:ForEach(function(_, element) objectives[#objectives + 1] = element:get() end) end
    for index, item in ipairs(def.objectives) do
        local objective = not fresh and objectives[index]
        if not objective or not objective:IsValid() then
            objective = make(item.class, quest, "CoopObjective" .. index)
            objectives[index] = objective
        end
        importAll(objective, item.fields)
        objective.ownerQuest = quest
        setTags(objective, item.tags, fieldText(item.fields, "StaticTags"))
    end
    if fresh then quest:SetObjectives(objectives) end
    setTags(quest, def.tags, fieldText(def.info, "GameplayTags"))
end

local function listPaths(qs, listName)
    local paths = {}
    qs[listName]:ForEach(function(_, element)
        local quest = element:get()
        if quest:IsValid() then paths[#paths + 1] = quote(util.pathOf(quest)) end
    end)
    return paths
end

local function setList(qs, listName, paths)
    export.import(qs, listName, "(" .. table.concat(paths, ",") .. ")")
end

local function apply(qs, def)
    local shape = shapeOf(def)
    local mirror = guest.mirrors[def.id]
    local quest = mirror and mirror.shape == shape and util.resolve(mirror.path, mirror.address)
    if quest then
        fill(quest, def, false)
        return
    end
    -- A name taken in this subsystem would make the engine replace that object in place.
    local outer = util.pathOf(qs)
    repeat made = made + 1 until not StaticFindObject(outer .. ".CoopQuest" .. made):IsValid()
    quest = StaticConstructObject(StaticFindObject(QUEST_CLASS), qs, FName("CoopQuest" .. made))
    fill(quest, def, true)
    guest.mirrors[def.id] = { path = util.pathOf(quest), address = quest:GetAddress(), shape = shape }
    -- In the subsystem's list right away (the one the host has it in): a mirror only Lua knows of would be collected
    -- before the lists come.
    local listName = def.list == "V" and "AvailableQuests" or "ActiveQuests"
    local paths = listPaths(qs, listName)
    paths[#paths + 1] = quote(util.pathOf(quest))
    setList(qs, listName, paths)
end

local function mirrorPaths(ids)
    local paths = {}
    for _, id in ipairs(ids) do
        local mirror = guest.mirrors[id]
        if mirror and util.resolve(mirror.path, mirror.address) then paths[#paths + 1] = quote(mirror.path) end
    end
    return paths
end

-- The host's lists in its order; mirrors of quests in neither are dropped. The host's tracked quest is tracked when the
-- host tracks another one.
local function applyLists(qs)
    if guest.list then
        guest.activeIds = guest.list.ids
        setList(qs, "ActiveQuests", mirrorPaths(guest.activeIds))
        local tracked = guest.list.tracked
        if tracked and tracked ~= guest.hostTracked then
            guest.hostTracked = tracked
            export.import(qs, "TrackingQuestId", tracked)
        end
    end
    if guest.available then
        guest.availableIds = guest.available
        setList(qs, "AvailableQuests", mirrorPaths(guest.availableIds))
    end
    local kept = {}
    for _, id in ipairs(guest.activeIds) do kept[id] = true end
    for _, id in ipairs(guest.availableIds) do kept[id] = true end
    for id in pairs(guest.mirrors) do
        if not kept[id] then guest.mirrors[id] = nil end
    end
end

local function liveWidget(widget)
    return widget:GetFullName():find("/Engine/Transient", 1, true) ~= nil
end

-- The objective screens are replicas of the host's, not initialized as game objects here: they never ask for the tracked
-- quest themselves, but show it when told it changed.
local function showOnScreens(qs, force)
    local ok, tracked = pcall(function() return qs:FindTrackingQuest() end)
    local trackedAddress = ok and tracked and tracked:IsValid() and tracked:GetAddress()
    for _, screen in ipairs(util.findAll("BP_ObjectiveScreen_C")) do
        util.keepClassLoaded(screen)
        if not screen.bHidden then
            local shown = screen.ActiveQuest
            local current = shown:IsValid() and shown:GetAddress() or false
            if force or current ~= trackedAddress then
                pcall(function() screen:OnTrackingQuestChanged(qs, qs.TrackingQuestId) end)
            end
        end
    end
end

-- The HUD's quest list and the phone's task list and DarkNET map (when open) are rebuilt from the subsystem: the
-- mirrors raise none of the events they listen to. An order's details shown in DarkNET are set up again: accepted, it
-- has no accept button.
local function refresh(qs)
    for _, widget in ipairs(util.findAll("W_VisibleHUDQuests_C")) do
        if liveWidget(widget) then pcall(function() widget:RefreashQuests() end) end
    end
    for _, app in ipairs(util.findAll("W_SmartphoneApplication_TaskTracker_C")) do
        if liveWidget(app) then pcall(function() app:SetupQuests() end) end
    end
    for _, map in ipairs(util.findAll("W_DarkNET_Map_C")) do
        if liveWidget(map) then
            pcall(function() map:OnAvailableQuestsChanged(qs) end)
            pcall(function() map:OnActiveQuestsChanged(qs) end)
        end
    end
    for _, details in ipairs(util.findAll("W_DarkNET_QuestDetails_C")) do
        if liveWidget(details) then pcall(function() details:UpdateState() end) end
    end
    showOnScreens(qs, true)
end

-- The whole map at once: ImportText replaces it.
local function applyFinished(qs)
    local items = {}
    for id, text in pairs(guest.finished) do items[#items + 1] = "(" .. id .. "," .. text .. ")" end
    export.import(qs, "FinishedQuests", "(" .. table.concat(items, ",") .. ")")
end

function quests.guestTick(world, now)
    local check = now >= guest.nextCheck
    local finished = guest.finishedDirty and now >= guest.nextFinished
    if not next(guest.ready) and not guest.list and not guest.available and not check and not finished then return end
    local qs = util.findInWorld("QuestSubsystem", world)
    if not qs then return end
    util.keepClassLoaded(qs)
    local changed = false
    if finished then
        guest.finishedDirty, guest.nextFinished = false, now + FINISHED_IMPORT_INTERVAL
        local ok, err = pcall(applyFinished, qs)
        if not ok then util.log("finished quests not taken: " .. tostring(err)) end
        changed = true
    end
    for id, def in pairs(guest.ready) do
        local ok, err = pcall(apply, qs, def)
        if not ok then util.log("quest mirror " .. id .. " not built: " .. tostring(err)) end
        changed = true
    end
    guest.ready = {}
    if guest.list or guest.available then
        local ok, err = pcall(applyLists, qs)
        if not ok then util.log("quest lists not applied: " .. tostring(err)) end
        guest.list, guest.available = nil, nil
        changed = true
    end
    if changed then
        local ok, err = pcall(refresh, qs)
        if not ok then util.log("quests not shown: " .. tostring(err)) end
    elseif check then
        guest.nextCheck = now + SCREEN_CHECK_INTERVAL
        pcall(showOnScreens, qs, false)
    end
end

function quests.reset()
    host.sent, host.nextScan, host.finishing, host.screens, host.finishes = {}, 0, {}, {}, {}
    guest.def, guest.last, guest.ready, guest.list, guest.available = nil, nil, {}, nil, nil
    guest.activeIds, guest.availableIds, guest.mirrors, guest.hostTracked = {}, {}, {}, nil
    guest.finished, guest.finishedDirty, guest.nextFinished, guest.timers = {}, false, 0, {}
    emptied = {}
end

local function localController()
    for _, pc in ipairs(util.findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

-- A quest the guest acts on is one of the host's: the host does it, and this call gets an empty id (the hook runs before
-- the game's own code, which reads the id from the same memory). A blueprint passes the id by reference, from the
-- quest itself: the id goes back once the call is over (an accepted order's mirror had lost its id, and tracking it
-- found nothing).
local function forward(fn, action, idParam, rest, keep)
    if not guestMode then return end
    local guid = idParam:get()
    local id = string.format("(A=%d,B=%d,C=%d,D=%d)", guid.A, guid.B, guid.C, guid.D)
    if not guest.mirrors[id] then return end
    local pc = localController()
    if not pc then return end
    net.toHost(pc, "QDO", action .. " " .. id .. (rest and rest ~= "" and (" " .. rest) or ""))
    if keep then return end
    emptied[fn] = emptied[fn] or {}
    table.insert(emptied[fn], { guid = guid, guid.A, guid.B, guid.C, guid.D })
    guid.A, guid.B, guid.C, guid.D = 0, 0, 0, 0
end

-- Through the id's memory kept from before the call: the parameters UE4SS gives the call-over hook are not the
-- function's (the id read as a boolean there).
local function restore(fn)
    local stack = emptied[fn]
    local saved = stack and table.remove(stack)
    if not saved then return end
    saved.guid.A, saved.guid.B, saved.guid.C, saved.guid.D = saved[1], saved[2], saved[3], saved[4]
end

-- keep: the call goes on here too (tracking the same quest the host is about to track: emptied, it untracked everything
-- until the host's list came).
local function hook(fn, action, describe, keep)
    RegisterHook("/Script/CashCleanerSim.QuestSubsystem:" .. fn, function(_, id, extra)
        local ok, err = pcall(function() forward(fn, action, id, describe and describe(extra), keep) end)
        if not ok then util.log("quest " .. action .. " not sent: " .. tostring(err)) end
    end, function()
        local ok, err = pcall(restore, fn)
        if not ok then util.log("quest id not given back after " .. fn .. ": " .. tostring(err)) end
    end)
end

-- The out parameters of the timer getters running now, innermost last (false: a call this does not answer).
local timerCalls = {}

-- A mirror's GetAvailabilityLimitRemaining / GetTimeLimitRemaining: the host's left time, counted down since it came,
-- and the part gone; true. The out parameters are written through their memory kept from before the call (as the ids
-- above).
local function timerHook(fn, left, length)
    RegisterHook("/Script/CashCleanerSim.Quest:" .. fn, function(ctx, remaining, percent)
        if not guestMode then return end
        local entry = false
        pcall(function()
            local timer = guest.timers[export.value(questTypes().id, ctx:get().QuestId)]
            if timer and timer[left] then entry = { remaining = remaining, percent = percent, timer = timer } end
        end)
        table.insert(timerCalls, entry)
        if entry then return true end
    end, function()
        local entry = table.remove(timerCalls)
        if not entry then return end
        local timer = entry.timer
        local value = math.max(0, timer[left] - (os.clock() - timer.at))
        local ok, err = pcall(function()
            entry.remaining:set(value)
            entry.percent:set(timer[length] > 0 and 1 - value / timer[length] or 1)
        end)
        if not ok then util.log("quest timer not given: " .. tostring(err)) end
        return true
    end)
end

function quests.registerHooks()
    timerHook("GetAvailabilityLimitRemaining", "a", "al")
    timerHook("GetTimeLimitRemaining", "l", "ll")
    hook("StartQuest", "start")
    hook("TrackQuest", "track", nil, true)
    hook("FinishQuest", "finish", function(resolution)
        return export.fields(StaticFindObject(TAG_CONTAINER_STRUCT), resolution:get())
    end)
end

return quests
