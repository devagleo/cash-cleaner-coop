-- Message channel over PlayerController RPCs that do nothing else in a shipping build:
-- guest -> host ServerExecRPC(text); host -> guest ClientMessage(text), which only prints to the console
-- buffer, and ClientReceiveLocalizedMessage without a message class, which hands over an object reference
-- (resolved to the guest's replica) together with an integer id.
local util = require("coop_util")

local net = {}

local PREFIX = "#coop "
local MESSAGE_LIMIT = 12000
local handlers = {}
local bindHandler = nil

function net.on(kind, handler)
    handlers[kind] = handler
end

function net.onBind(handler)
    bindHandler = handler
end

function net.toGuest(pc, kind, payload)
    pc:ClientMessage(PREFIX .. kind .. " " .. payload, FName("None"), 0)
end

function net.toHost(pc, kind, payload)
    pc:ServerExecRPC(PREFIX .. kind .. " " .. payload)
end

-- Many entries in as few messages as fit: each message is a reliable RPC, and too many of them at once
-- overflow the connection's reliable buffer, while one huge string would not fit a bunch.
local function sendBatched(send, pc, kind, entries, separator)
    local chunk, size = {}, 0
    for _, entry in ipairs(entries) do
        if size + #entry > MESSAGE_LIMIT and #chunk > 0 then
            send(pc, kind, table.concat(chunk, separator))
            chunk, size = {}, 0
        end
        chunk[#chunk + 1] = entry
        size = size + #entry + 1
    end
    if #chunk > 0 then send(pc, kind, table.concat(chunk, separator)) end
end

function net.toGuestBatched(pc, kind, entries, separator)
    sendBatched(net.toGuest, pc, kind, entries, separator)
end

function net.toHostBatched(pc, kind, entries, separator)
    sendBatched(net.toHost, pc, kind, entries, separator)
end

function net.bind(pc, id, object)
    pc:ClientReceiveLocalizedMessage(nil, id, nil, nil, object)
end

local function dispatch(sender, text)
    if text:sub(1, #PREFIX) ~= PREFIX then return end
    local kind, payload = text:sub(#PREFIX + 1):match("^(%S+) ?(.*)$")
    local handler = kind and handlers[kind]
    if not handler then return end
    local ok, err = xpcall(handler, debug.traceback, sender, payload)
    if not ok then util.log("message " .. kind .. " failed: " .. tostring(err)) end
end

function net.registerHooks()
    RegisterHook("/Script/Engine.PlayerController:ServerExecRPC", function(ctx, msg)
        dispatch(ctx:get(), msg:get():ToString())
    end)
    RegisterHook("/Script/Engine.PlayerController:ClientMessage", function(ctx, text)
        dispatch(ctx:get(), text:get():ToString())
    end)
    RegisterHook("/Script/Engine.PlayerController:ClientReceiveLocalizedMessage",
        function(ctx, messageClass, id, relatedPlayer1, relatedPlayer2, object)
            local cls = messageClass:get()
            if (cls and cls:IsValid()) or not bindHandler then return end
            local ok, err = xpcall(bindHandler, debug.traceback, id:get(), object:get())
            if not ok then util.log("bind failed: " .. tostring(err)) end
        end)
end

return net
