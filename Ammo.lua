-- Gnistify ammo: when a hunter with the addon runs out of arrows or bullets,
-- every guildie with the addon sees a line in their own chat window and hears
-- haiyaa.mp3:
--   <gnist> HAIYAA! Bo Hansen er løbet tør for pile i Stranglethorn Vale!
--
-- Only the hunter's own client can see their ammo, so only it announces.
-- Counting works like the Hunter Ammo Forever addon (tested on Forever): the
-- ranged weapon decides the kind (bow/crossbow = arrows, gun = bullets), and the
-- count is the larger of the ammo slot's count and all ammo of that kind in the
-- bags (the slot only points at a bag stack). So taking ammo out of the slot by
-- hand isn't "out": it's still in the bags.
-- Detection:
--   - that count goes from a few (1..MAX_LAST) to 0. Banking or selling a big
--     stack jumps from many to 0 and is ignored.
--   - or the game says "out of ammo" (UI_ERROR_MESSAGE) while the count is 0.
-- Announced once until the hunter has ammo again, and at most once per COOLDOWN.
--
-- Message on the GnistDing prefix. Only ever append fields at the end.
--   AMMO;kind;zone   kind = "arrow", "bullet" or empty

local ns = select(2, ...)
local PREFIX = ns.PREFIX
local Readable = ns.Readable

local GNIST_ICON = "|TInterface\\AddOns\\Gnistify\\emojis\\gnist:0|t"
local SOUND = "Interface\\AddOns\\Gnistify\\haiyaa.mp3"
local AMMO_SLOT = INVSLOT_AMMO or 0
local RANGED_SLOT = INVSLOT_RANGED or 18
local MAX_LAST = 5      -- the count must fall from at most this to 0
local COOLDOWN = 60     -- seconds between announcements (mine, and each hunter's)
local GRACE = 5         -- seconds after a loading screen where bags may be incomplete

local KIND_WORDS = { arrow = "pile", bullet = "kugler" }

-- {name}, {ammo} (pile / kugler / ammo), {zone}
local AMMO_MSGS = {
    "HAIYAA! {name} er løbet tør for {ammo} i {zone}!",
    "Klik, klik... {name} har ikke flere {ammo}. HAIYAA!",
    "HAIYAA! {name} skyder med luft! Ingen {ammo} tilbage.",
    "Nogen må give {name} en håndfuld {ammo}! HAIYAA!",
    "HAIYAA! {name} glemte at købe {ammo}. Igen.",
    "{name} er tør for {ammo} i {zone}. Så må vi slå med våbnet! HAIYAA!",
    "HAIYAA! Hvem lader en hunter løbe tør for {ammo}? {name}, det gør du!",
}

-- Display ------------------------------------------------------------------

local function Show(name, kind, zone, force)
    if not GnistifyDB or not (GnistifyDB.ammo or force) then return end
    local vars = {
        name = "|cffabd473" .. name .. "|r",            -- hunter green
        ammo = KIND_WORDS[kind] or "ammo",
        zone = (zone and zone ~= "") and zone or "det fri",
    }
    DEFAULT_CHAT_FRAME:AddMessage(GNIST_ICON .. " " .. ns.Fill(ns.Pick(AMMO_MSGS), vars))
    if (GnistifyDB.ammoSound or force) and PlaySoundFile then
        PlaySoundFile(SOUND, "Master")
    end
end

-- Item helpers -------------------------------------------------------------

local GetInfoInstant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
local GetNumSlots = (C_Container and C_Container.GetContainerNumSlots) or GetContainerNumSlots

local function ClassOf(itemID)
    if not (GetInfoInstant and itemID) then return nil end
    local ok, _, _, _, _, _, classID, subID = pcall(GetInfoInstant, itemID)
    if not ok then return nil end
    return Readable(classID), Readable(subID)
end

-- "arrow" / "bullet" for ammo items (class 6), otherwise nil
local function AmmoKind(itemID)
    local c, s = ClassOf(itemID)
    if c == 6 then
        if s == 2 then return "arrow" elseif s == 3 then return "bullet" end
    end
end

-- The kind my ranged weapon shoots (class 2: 2 bow, 18 crossbow, 3 gun)
local function WeaponNeed()
    local id = GetInventoryItemID and Readable(GetInventoryItemID("player", RANGED_SLOT))
    local c, s = ClassOf(id)
    if c == 2 then
        if s == 3 then return "bullet" end
        if s == 2 or s == 18 then return "arrow" end
    end
end

local function SlotItem(bag, slot)
    if C_Container and C_Container.GetContainerItemInfo then
        local info = C_Container.GetContainerItemInfo(bag, slot)
        if info then return Readable(info.itemID), Readable(info.stackCount) or 1 end
        return
    end
    if GetContainerItemInfo then
        local _, count, _, _, _, _, link = GetContainerItemInfo(bag, slot)
        link = Readable(link)
        if link and GetInfoInstant then return GetInfoInstant(link), Readable(count) or 1 end
    end
end

-- kind, count of ammo I can shoot right now (nil kind = no ranged weapon/ammo)
local function AmmoState()
    local eid = GetInventoryItemID and Readable(GetInventoryItemID("player", AMMO_SLOT))
    local equippedKind = AmmoKind(eid)
    local kind = WeaponNeed() or equippedKind
    if not kind then return nil, 0 end
    local count = 0
    if equippedKind == kind then
        local ok, n = pcall(GetInventoryItemCount, "player", AMMO_SLOT)
        count = ok and tonumber(Readable(n)) or 0
    end
    if GetNumSlots then
        local bags = 0
        for bag = 0, (NUM_BAG_SLOTS or 4) do
            for slot = 1, (Readable(GetNumSlots(bag)) or 0) do
                local id, n = SlotItem(bag, slot)
                if id and AmmoKind(id) == kind then bags = bags + (tonumber(n) or 1) end
            end
        end
        count = math.max(count, bags)
    end
    return kind, count
end

-- My ammo ------------------------------------------------------------------

local isHunter = false
local lastCount             -- nil until the first reading after a loading screen
local lastKind              -- kind of the last reading with ammo
local graceUntil = 0
local outAnnounced = false  -- true until I have ammo again
local lastAnnounce = -COOLDOWN
local heard = {}            -- hunter -> GetTime() of their last shown AMMO message

local function Announce()
    local now = GetTime()
    if outAnnounced or now - lastAnnounce < COOLDOWN then return end
    outAnnounced, lastAnnounce = true, now
    local me = ns.Me()
    if not me then return end
    local zone = Readable(GetRealZoneText and GetRealZoneText()) or ""
    Show(me, lastKind, zone)
    if IsInGuild() and GnistifyDB.ammoSend then
        ns.SendAddon("AMMO;" .. (lastKind or "") .. ";" .. zone:gsub(";", ""))
    end
end

local function Check()
    if not isHunter then return end
    local kind, n = AmmoState()
    if not kind then lastCount = nil return end           -- no ranged weapon
    if GetTime() < graceUntil then lastCount = n return end
    if n > 0 then
        outAnnounced = false
        lastKind = kind
    elseif lastCount and lastCount > 0 and lastCount <= MAX_LAST then
        lastKind = kind
        Announce()
    end
    lastCount = n
end

-- The game's own "out of ammo" errors (only those that exist on this client),
-- plus English text as a fallback.
local function IsAmmoError(msg)
    if type(msg) ~= "string" then return false end
    for _, key in ipairs({ "SPELL_FAILED_NO_AMMO", "ERR_OUT_OF_AMMO",
        "ERR_OUT_OF_ARROWS", "ERR_OUT_OF_BULLETS", "ERR_NO_AMMO" }) do
        if _G[key] and _G[key] == msg then return true end
    end
    local low = msg:lower()
    return low:find("out of ammo", 1, true) or low:find("out of arrows", 1, true)
        or low:find("out of bullets", 1, true) or low:find("ammo needs to be", 1, true)
end

-- Events -------------------------------------------------------------------

local f = CreateFrame("Frame")
for _, event in ipairs({ "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD", "UNIT_INVENTORY_CHANGED",
    "BAG_UPDATE_DELAYED", "PLAYER_EQUIPMENT_CHANGED", "UI_ERROR_MESSAGE", "CHAT_MSG_ADDON" }) do
    pcall(f.RegisterEvent, f, event)   -- an unknown event must not break the rest
end

f:SetScript("OnEvent", function(_, event, ...)
    if event == "PLAYER_LOGIN" then
        isHunter = Readable(select(2, UnitClass("player"))) == "HUNTER"

    elseif event == "PLAYER_ENTERING_WORLD" then
        graceUntil = GetTime() + GRACE
        lastCount = nil
        if C_Timer and C_Timer.After then C_Timer.After(GRACE + 0.5, Check) end

    elseif event == "UNIT_INVENTORY_CHANGED" then
        if Readable((...)) == "player" then Check() end

    elseif event == "BAG_UPDATE_DELAYED" or event == "PLAYER_EQUIPMENT_CHANGED" then
        Check()

    elseif event == "UI_ERROR_MESSAGE" then
        if not isHunter or GetTime() < graceUntil then return end
        local a, b = ...
        if IsAmmoError(Readable(b)) or IsAmmoError(Readable(a)) then
            local kind, n = AmmoState()
            if kind and n == 0 then
                lastKind = kind
                Announce()
            end
        end

    elseif event == "CHAT_MSG_ADDON" then
        local prefix, msg, _, sender = ...
        prefix, msg = Readable(prefix), Readable(msg)
        if prefix ~= PREFIX or type(msg) ~= "string" or not msg:find("^AMMO;") then return end
        local hunter = ns.Short(sender)
        if not hunter or hunter == ns.Me() then return end   -- already shown
        local now = GetTime()
        if heard[hunter] and now - heard[hunter] < COOLDOWN then return end
        heard[hunter] = now
        local _, kind, zone = strsplit(";", msg)
        if kind ~= "arrow" and kind ~= "bullet" then kind = nil end
        Show(hunter, kind, zone)
    end
end)

-- Local preview (not in the help list): what my ammo counts as right now, then
-- the HAIYAA line and sound as if I had run out. Sends nothing to the guild.
function ns.AmmoTest()
    local kind, n = AmmoState()
    ns.Print("(test) " .. (isHunter and "Hunter" or "Ikke hunter") .. ", "
        .. (kind and (n .. " " .. KIND_WORDS[kind]) or "intet afstandsvåben/ammo"))
    Show(ns.Me() or "?", kind or lastKind, Readable(GetRealZoneText and GetRealZoneText()), true)
end
