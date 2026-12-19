--[[ EqTweaks :: buy any amount from a vendor

  The client's shift-click split box stops at one stack. This raises the box to
  whatever money, stock and bag space allow, asks before buying, and then sends
  the purchase in pieces the server will take.

  Read from the client's own `MerchantFrame.lua`: the second argument of
  `BuyMerchantItem` counts *purchases*, not items. One purchase of arrows is two
  hundred arrows. Everything below is in purchases ("bundles") unless it says
  items.

  It extends the `qol` module, so it loads after qol.lua.
]]--

local OB = EqUI
local M = OB.modules.qol

local function Say(msg) OB.Print(msg, "QoL") end

local POPUP = "EQUI_MULTIBUY"

--[[ Between one delivery and the next request. ]]--
local PACE = 0.3

--[[ How long to wait for a purchase to arrive before giving up. Never re-sent:
     a slow server answering twice is money spent twice. ]]--
local PATIENCE = 5

local function itemId(link)
    if not link then return nil end
    local _, _, id = string.find(link, "item:(%d+)")
    return tonumber(id)
end

--[[ Name, type, subtype and stack size, or nothing for an uncached item. ]]--
local function itemFacts(id)
    if not id then return nil end
    local name, _, _, _, kind, sub, stack = GetItemInfo(id)
    return name, kind, sub, stack
end

--[[ A quiver takes only its own ammunition and a soul or herb bag takes nothing
     a vendor is likely to be asked for in bulk. Counting those as free space
     would promise room that is not there. ]]--
local function bagTakes(bag, kind, sub)
    if bag == 0 then return true end

    local link = GetInventoryItemLink("player", ContainerIDToInventoryID(bag))
    local _, bagKind, bagSub = itemFacts(itemId(link))

    if not bagKind then return true end

    if bagKind == "Quiver" then
        if kind ~= "Projectile" then return false end
        return (bagSub == "Quiver" and sub == "Arrow")
                or (bagSub == "Ammo Pouch" and sub == "Bullet")
    end

    return not (bagKind == "Container" and bagSub ~= "Bag")
end

function M:CountItem(id)
    local total = 0

    for bag = 0, 4 do
        for slot = 1, GetContainerNumSlots(bag) or 0 do
            if itemId(GetContainerItemLink(bag, slot)) == id then
                local _, count = GetContainerItemInfo(bag, slot)
                total = total + (count or 1)
            end
        end
    end

    return total
end

--[[ How many more of this item the bags will hold, in items. ]]--
function M:RoomFor(id, stack)
    local _, kind, sub = itemFacts(id)
    local room = 0

    for bag = 0, 4 do
        local takes = bagTakes(bag, kind, sub)

        for slot = 1, GetContainerNumSlots(bag) or 0 do
            local link = GetContainerItemLink(bag, slot)

            if not link then
                if takes then room = room + stack end
            elseif itemId(link) == id then
                local _, count = GetContainerItemInfo(bag, slot)
                room = room + math.max(0, stack - (count or 1))
            end
        end
    end

    return room
end

--[[ Everything known about one vendor slot, including the most purchases that
     can be made right now and what stops there being more. ]]--
function M:MultiBuyOffer(index)
    local name, _, price, bundle, available = GetMerchantItemInfo(index)
    local link = GetMerchantItemLink(index)
    local id = itemId(link)

    if not name or not id then return nil end

    bundle = math.max(1, bundle or 1)
    price = price or 0

    local _, _, _, stack = itemFacts(id)

    if not stack then
        stack = bundle

        if bundle == 1 and GetMerchantItemMaxStack then
            stack = GetMerchantItemMaxStack(index) or 1
        end
    end

    stack = math.max(1, stack)

    local limit = math.floor(self:RoomFor(id, stack) / bundle)
    local why = "your bags are full"

    if price > 0 then
        local afford = math.floor((GetMoney() or 0) / price)
        if afford < limit then limit, why = afford, "you cannot afford more" end
    end

    --[[ -1 is unlimited. ]]--
    if available and available >= 0 then
        local stocked = math.floor(available / bundle)
        if stocked < limit then limit, why = stocked, "the vendor has no more" end
    end

    return {
        index = index,
        id = id,
        link = link,
        bundle = bundle,
        price = price,
        limit = math.max(0, limit),
        why = why,
        --[[ The most one request may ask for: a stack's worth, as the client's
             own split box does. ]]--
        per = math.max(1, math.floor(stack / bundle)),
    }
end

-- ---------------------------------------------------------------------------
-- asking
-- ---------------------------------------------------------------------------

--[[ Show the split box with the real ceiling. False leaves the click to the
     client, which is right whenever there is nothing to multiply. ]]--
function M:OpenMultiBuy(button)
    if not button or not button.GetID then return false end

    local offer = self:MultiBuyOffer(button:GetID())
    if not offer then return false end

    if offer.limit <= 1 then
        Say("only " .. offer.limit * offer.bundle .. " to be had: " .. offer.why .. ".")
        return false
    end

    if self.multiBuyJob then
        Say("still buying. Close the vendor to stop.")
        return true
    end

    if button.eqStockSplit == nil then
        button.eqStockSplit = button.SplitStack or false
    end

    button.SplitStack = function(owner, items)
        OB.modules.qol:ChooseQuantity(owner:GetID(), items)
    end

    OpenStackSplitFrame(offer.limit * offer.bundle, button,
            "BOTTOMLEFT", "TOPLEFT", offer.bundle)

    return true
end

--[[ The split box's answer, in items. One purchase is an ordinary buy; more
     than one is confirmed first. ]]--
function M:ChooseQuantity(index, items)
    local offer = self:MultiBuyOffer(index)
    if not offer or not self:MerchantOpen() then return false end

    local bundles = math.min(math.floor((items or 0) / offer.bundle), offer.limit)
    if bundles < 1 then return false end

    if bundles == 1 then
        BuyMerchantItem(index, 1)
        return true
    end

    offer.wanted = bundles

    StaticPopup_Show(POPUP,
            (bundles * offer.bundle) .. " x " .. offer.link,
            offer.price > 0 and OB.Money(bundles * offer.price) or "nothing")

    --[[ Set after showing: the client runs OnCancel on a same-named box it
         replaces, which would void the new question. ]]--
    self.multiBuyPending = offer

    return true
end

-- ---------------------------------------------------------------------------
-- buying
-- ---------------------------------------------------------------------------

function M:ConfirmMultiBuy()
    local offer = self.multiBuyPending
    self.multiBuyPending = nil

    if not offer or self.multiBuyJob or not self:MerchantOpen() then return false end

    if GetMerchantItemLink(offer.index) ~= offer.link then
        Say("the vendor's list changed. Nothing bought.")
        return false
    end

    offer.left = offer.wanted
    offer.bought = 0
    offer.delay = 0
    self.multiBuyJob = offer
    self.multiBuyFrame:Show()

    return true
end

function M:EndMultiBuy(problem)
    local job = self.multiBuyJob
    if not job then return end

    self.multiBuyJob = nil
    self.multiBuyFrame:Hide()

    local got = (job.bought * job.bundle) .. " of "
            .. (job.wanted * job.bundle) .. " " .. job.link

    if problem then
        Say("stopped after " .. got .. ": " .. problem .. ".")
    elseif self:Config().vendorReport then
        Say("bought " .. (job.bought * job.bundle) .. " x " .. job.link .. ".")
    end
end

function M:CancelMultiBuy()
    self.multiBuyPending = nil
    if StaticPopup_Hide then StaticPopup_Hide(POPUP) end
    self:EndMultiBuy("the vendor window closed")
end

--[[ One frame's worth. One request is in the air at a time, and the next goes
     only once this one has shown up in the bags or left the purse. ]]--
function M:StepMultiBuy(elapsed)
    local job = self.multiBuyJob
    if not job then return end

    if not self:MerchantOpen() then
        return self:EndMultiBuy("the vendor window closed")
    end

    local sent = job.sent

    if sent then
        local cost = sent.count * job.price

        if self:CountItem(job.id) >= sent.held + sent.count * job.bundle
                or (cost > 0 and (GetMoney() or 0) <= sent.money - cost) then
            job.sent = nil
            job.bought = job.bought + sent.count
            job.left = job.left - sent.count
            job.delay = PACE

            if job.left <= 0 then self:EndMultiBuy() end
            return
        end

        sent.waited = sent.waited + elapsed

        if sent.waited >= PATIENCE then
            self:EndMultiBuy("the last purchase never arrived")
        end
        return
    end

    job.delay = job.delay - elapsed
    if job.delay > 0 then return end

    if GetMerchantItemLink(job.index) ~= job.link then
        return self:EndMultiBuy("the vendor's list changed")
    end

    --[[ Asked again every time: money, stock and space all move. ]]--
    local offer = self:MultiBuyOffer(job.index)
    local count = offer and math.min(job.left, job.per, offer.limit) or 0

    if count < 1 then
        return self:EndMultiBuy(offer and offer.why or "the item is gone")
    end

    job.sent = { count = count, held = self:CountItem(job.id),
                 money = GetMoney() or 0, waited = 0 }

    BuyMerchantItem(job.index, count)
end

-- ---------------------------------------------------------------------------
-- hooking the client
-- ---------------------------------------------------------------------------

--[[ Whether this click is the one that would have opened the split box. Shift
     with the chat line open is still "link it", and Control is still the
     dressing room. ]]--
function M:IsMultiBuyClick(mouse)
    if not OB.ModuleEnabled("qol") or not self:Config().buyAnyAmount then
        return false
    end

    if not IsShiftKeyDown() or (IsControlKeyDown and IsControlKeyDown()) then
        return false
    end

    if not self:MerchantOpen() or not self:OnMerchantTab() then return false end

    if mouse == "LeftButton" and ChatFrameEditBox
            and ChatFrameEditBox:IsVisible() then
        return false
    end

    return true
end

function M:InstallMultiBuy()
    if self.multiBuyHooked then return false end
    if type(MerchantItemButton_OnClick) ~= "function" then return false end
    if type(OpenStackSplitFrame) ~= "function" then return false end

    self.multiBuyHooked = true

    StaticPopupDialogs[POPUP] = {
        text = "Buy %s for %s?",
        button1 = "Buy",
        button2 = "Cancel",
        OnAccept = function() OB.modules.qol:ConfirmMultiBuy() end,
        OnCancel = function() OB.modules.qol.multiBuyPending = nil end,
        timeout = 0,
        whileDead = 1,
        hideOnEscape = 1,
    }

    local frame = CreateFrame("Frame", "EqTweaksMultiBuyFrame", UIParent)
    frame:Hide()
    frame:RegisterEvent("MERCHANT_SHOW")
    frame:RegisterEvent("MERCHANT_CLOSED")
    frame:SetScript("OnEvent", function() OB.modules.qol:CancelMultiBuy() end)
    frame:SetScript("OnUpdate", function() OB.modules.qol:StepMultiBuy(arg1 or 0) end)
    self.multiBuyFrame = frame

    local original = MerchantItemButton_OnClick

    MerchantItemButton_OnClick = function(mouse, ignoreModifiers)
        local m = OB.modules.qol
        local button = this

        if button and button.eqStockSplit ~= nil then
            button.SplitStack = button.eqStockSplit or nil
            button.eqStockSplit = nil
        end

        if not ignoreModifiers and m:IsMultiBuyClick(mouse)
                and m:OpenMultiBuy(button) then
            return
        end

        return original(mouse, ignoreModifiers)
    end

    return true
end
