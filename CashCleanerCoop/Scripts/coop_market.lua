-- The shop on the phone (the black market). Each game runs its own shop (a world subsystem with no networking of its
-- own), and money is the host's account (see coop_state). A purchase the guest made in its shop was paid from the
-- guest's copy of the money and delivered to the guest alone: its delivery spawned objects only there (hidden by
-- coop_objects). The host now buys the same products in its shop, paying from the account, and its delivery reaches
-- both through replication.
local util = require("coop_util")
local net = require("coop_net")

local market = {}

local CART = 0 -- EMarketOrderStatus::Cart

local function guidText(g)
    return string.format("%08X%08X%08X%08X", g.A & 0xFFFFFFFF, g.B & 0xFFFFFFFF, g.C & 0xFFFFFFFF, g.D & 0xFFFFFFFF)
end

local function guidStruct(text)
    local function part(i)
        local v = tonumber(text:sub(i, i + 7), 16)
        if v >= 0x80000000 then v = v - 0x100000000 end
        return v
    end
    return { A = part(1), B = part(9), C = part(17), D = part(25) }
end

-- Host ------------------------------------------------------------------------------------------

-- One order per product: the host's own cart may hold what the host is choosing.
net.on("BUY", function(sender, payload)
    local shop = util.findInWorld("MarketSubsystem", sender:GetWorld())
    if not shop then return end
    for guid, count in payload:gmatch("(%x+):(%d+)") do
        local ok, err = pcall(function() shop:InstantBuy({ ProductId = guidStruct(guid), Count = tonumber(count) }, {}) end)
        util.log(ok and ("guest bought " .. count .. " of " .. guid) or ("guest purchase failed: " .. tostring(err)))
    end
end)

-- Guest -----------------------------------------------------------------------------------------

local guestMode = false

function market.setGuest(isGuest)
    guestMode = isGuest
end

local function localController()
    for _, pc in ipairs(util.findAll("PlayerController")) do
        if pc:IsLocalPlayerController() then return pc end
    end
    return nil
end

local function send(items)
    local pc = guestMode and #items > 0 and localController()
    if pc then net.toHost(pc, "BUY", table.concat(items, ",")) end
end

function market.registerHooks()
    -- The cart is the order still in the Cart state; its products go to the host before this game confirms it.
    RegisterHook("/Script/CashCleanerSim.MarketSubsystem:ConfirmCartOrder", function(ctx)
        if not guestMode then return end
        local items = {}
        ctx:get().Orders:ForEach(function(_, element)
            local order = element:get()
            if order.Status == CART then
                order.Products:ForEach(function(_, product)
                    local p = product:get()
                    items[#items + 1] = guidText(p.ProductId) .. ":" .. p.Count
                end)
            end
        end)
        send(items)
    end)
    RegisterHook("/Script/CashCleanerSim.MarketSubsystem:InstantBuy", function(_, productOrder)
        if not guestMode then return end
        local p = productOrder:get()
        send({ guidText(p.ProductId) .. ":" .. p.Count })
    end)
end

return market
