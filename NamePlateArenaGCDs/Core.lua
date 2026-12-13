local addonName, addon = ...

local instantCastBuffsTable = addon.instantCastBuffsTable or {}
local hasteBuffsTable = addon.hasteBuffsTable or {}
local spellTable = addon.spellTable or {}

local floor = math.floor
local GetTime = GetTime
local UnitClass = UnitClass
local UnitAura = UnitAura
local UnitName = UnitName
local UnitGUID = UnitGUID
local UnitExists = UnitExists
local UnitCastingInfo = UnitCastingInfo
local UnitChannelInfo = UnitChannelInfo
local GetSpellInfo = GetSpellInfo
local WorldFrame = WorldFrame

local ADDON_PREFIX = "|cff00ffccNP Arena GCDs|r: "

local defaultConfig = {
    enabled = true,
    iconSize = 27,
    offsetX = 116,
    offsetY = 0,
    scanInterval = 0.05,
    updateInterval = 0.03,
    cooldownSwipeAlpha = 1.0,
    enableCooldownReverse = false,
    hideSweepAnimation = false,
    showCountdownText = true,
    iconZoom = 8,
    fontSize = 11,
    testMode = false,
    plateGrace = 0.35,
}

local arenaUnits = { "arena1", "arena2", "arena3", "arena4", "arena5" }
local trackedUnits = { "arena1", "arena2", "arena3", "arena4", "arena5", "test" }
local arenaUnit = {}
for _, unit in ipairs(arenaUnits) do arenaUnit[unit] = true end
local unitClasses = {}
local unitGUIDs = {}
local gcdState = {}
local displayFrames = {}
local nameplateByArenaUnit = {}
local nameplateAnchorByArenaUnit = {}
local plateLastSeen = {}
local nameToArenaUnit = {}
local matchedPlates = {}
local pendingClears = {}
local observedCasts = {}
local scanElapsed, updateElapsed = 0, 0
local needsScan, watchingInterrupts = false, false

local scannerFrame = CreateFrame("Frame", "NamePlateArenaGCDsScanner", UIParent)
local eventFrame = CreateFrame("Frame", "NamePlateArenaGCDsEvents", UIParent)
scannerFrame:Hide()

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage(ADDON_PREFIX .. tostring(msg))
end

local function CopyDefaults(src, dst)
    if not dst then dst = {} end
    for k, v in pairs(src) do
        if type(v) == "table" then
            if type(dst[k]) ~= "table" then dst[k] = {} end
            CopyDefaults(v, dst[k])
        elseif dst[k] == nil then
            dst[k] = v
        end
    end
    return dst
end

local function InitConfig()
    NamePlateArenaGCDsDB = CopyDefaults(defaultConfig, NamePlateArenaGCDsDB or {})
end

local function ForgetPlate(unitId)
    nameplateByArenaUnit[unitId] = nil
    nameplateAnchorByArenaUnit[unitId] = nil
    plateLastSeen[unitId] = nil
end

local function DetermineGCD(unitClass, spellName, unitId)
    if unitClass == "Hunter" then
        if spellName == "Readiness" then return 1.0 end
        return 1.5
    end

    if unitClass == "Shaman" then
        if spellName == "Lava Lash" or spellName == "Stormstrike" then return 1.5 end
    end

    if unitClass == "Warrior" then
        if spellName == "Overpower" or spellName == "Revenge" then return 1.0 end
        return 1.5
    end

    if unitClass == "Rogue" then return 1.0 end

    if unitClass == "Druid" and hasteBuffsTable["Druid"] and hasteBuffsTable["Druid"]["Cat Form"] and hasteBuffsTable["Druid"]["Cat Form"][unitId] then
        return 1.0
    end

    if unitClass == "Warlock" and spellName == "Shadowfury" then return 0.5 end

    if unitClass == "Paladin" then
        if spellName:match("^Judgement") or spellName == "Shield of Righteousness" then return 1.5 end
    end

    if hasteBuffsTable["Heroism"] and hasteBuffsTable["Heroism"][unitId] then
        return 1.0
    end

    local hasteBuffs = hasteBuffsTable[unitClass]
    if hasteBuffs then
        for buffName, buffData in pairs(hasteBuffs) do
            if type(buffData) == "table" and buffData.spells then
                if buffData.spells[spellName] and buffData[unitId] then
                    return 1.0
                end
            elseif type(buffData) == "table" and buffData[unitId] then
                if unitClass == "Paladin" then return 1.2 end
                return 1.0
            end
        end
    end

    if unitClass == "Death Knight" then return 1.5 end

    return 1.3
end

local function ApplyIconZoom(f)
    if not f or not f.icon then return end

    local cfg = NamePlateArenaGCDsDB or defaultConfig
    local zoom = tonumber(cfg.iconZoom) or 0
    if zoom < 0 then zoom = 0 end
    if zoom > 45 then zoom = 45 end

    local crop = zoom / 100
    f.icon:SetTexCoord(crop, 1 - crop, crop, 1 - crop)
end

local function CreateDisplayFrame(unitId, index)
    local cfg = NamePlateArenaGCDsDB
    local f = CreateFrame("Frame", "NamePlateArenaGCDsFrame" .. index, UIParent)
    f:SetSize(cfg.iconSize, cfg.iconSize)
    f:SetFrameStrata("HIGH")
    f:Hide()

    local icon = f:CreateTexture(nil, "ARTWORK")
    icon:SetAllPoints(f)
    icon:SetTexture("Interface\\Icons\\Spell_Nature_StarFall")
    f.icon = icon
    ApplyIconZoom(f)

    local customSweep = f:CreateTexture(nil, "OVERLAY")
    customSweep:SetAllPoints(f)
    customSweep:SetTexture("Interface\\AddOns\\NamePlateArenaGCDs\\media\\Auras\\swipe")
    customSweep:SetTexCoord(1, 0.875, 0.875, 1)
    customSweep:SetAlpha(cfg.cooldownSwipeAlpha)
    if cfg.hideSweepAnimation then customSweep:Hide() end
    f.customSweep = customSweep

    local text = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    text:SetPoint("CENTER", f, "CENTER", 0, 0)
    text:SetFont("Fonts\\FRIZQT__.TTF", cfg.fontSize)
    text:SetTextColor(1, 1, 1, 1)
    f.text = text

    displayFrames[unitId] = f
    return f
end

local function ApplyDisplayConfig(key)
    -- Offsets, direction and text are read directly on the next display tick.
    if key == "offsetX" or key == "offsetY" or key == "enableCooldownReverse"
        or key == "showCountdownText" then return end
    local cfg = NamePlateArenaGCDsDB
    for _, f in pairs(displayFrames) do
        if not key or key == "iconSize" then f:SetSize(cfg.iconSize, cfg.iconSize) end
        if not key or key == "iconZoom" then ApplyIconZoom(f) end
        if not key or key == "fontSize" then
            f.text:SetFont("Fonts\\FRIZQT__.TTF", cfg.fontSize)
        end
        if not key or key == "cooldownSwipeAlpha" then
            f.customSweep:SetAlpha(cfg.cooldownSwipeAlpha)
        end
        if not key or key == "hideSweepAnimation" then
            if cfg.hideSweepAnimation then f.customSweep:Hide() else f.customSweep:Show() end
        end
    end
end

-- Interrupts only affect casts that have started and are awaiting confirmation.
local function UpdateInterruptListener()
    local needed = false
    for _, state in pairs(gcdState) do
        if state.tentative then
            needed = true
            break
        end
    end
    if needed == watchingInterrupts then return end
    watchingInterrupts = needed
    if needed then
        eventFrame:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
    else
        eventFrame:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
    end
end

local function HideDisplay(f)
    if f:IsShown() then f:Hide() end
    if f.anchorPlate then
        f:ClearAllPoints()
        f.anchorPlate, f.anchorAnchor = nil, nil
    end
end

local function ClearGCD(unitId)
    local state = gcdState[unitId]
    if not state then return end
    gcdState[unitId] = nil
    pendingClears[unitId] = nil
    HideDisplay(displayFrames[unitId])
    ForgetPlate(unitId)
    if state.tentative then UpdateInterruptListener() end
    if not next(gcdState) then
        scannerFrame:Hide()
        wipe(nameToArenaUnit)
        wipe(matchedPlates)
    end
end

local function ResetTracking()
    for _, unitId in ipairs(trackedUnits) do ClearGCD(unitId) end
    wipe(unitClasses)
    wipe(unitGUIDs)
    wipe(observedCasts)
end

local function ResolveCastIcon(unitClass, spellName, spellId, fallbackIcon)
    local classSpells = spellTable[unitClass]
    local spellData = classSpells and classSpells[spellName]
    if spellData then return spellData.icon end

    local name, _, icon = GetSpellInfo(spellId or spellName)
    if not name and spellId then
        name, _, icon = GetSpellInfo(spellName)
    end
    return icon or fallbackIcon
end

local function GetLiveCastInfo(unitId, source)
    if source == "CHANNEL_START" then
        local name, _, _, icon = UnitChannelInfo(unitId)
        return name, icon
    end

    local name, _, _, icon = UnitCastingInfo(unitId)
    return name, icon
end

local function MarkObservedCast(unitId, spellName)
    local now = GetTime()
    local casts = observedCasts[unitId]
    if not casts then
        casts = {}
        observedCasts[unitId] = casts
    end
    for name, expiration in pairs(casts) do
        if expiration <= now then casts[name] = nil end
    end
    casts[spellName] = now + 10
end

local function ConfirmGCD(unitId, state)
    state.tentative = false
    pendingClears[unitId] = nil
    UpdateInterruptListener()
end

local function ProcessPendingClears()
    for unitId, request in pairs(pendingClears) do
        -- A newer cast replaces the state object, even for the same spell.
        if request == gcdState[unitId] and request.tentative then
            ClearGCD(unitId)
        else
            pendingClears[unitId] = nil
        end
    end
end

local function StartGCD(unitId, spellName, icon, duration, tentative, testName)
    local now = GetTime()
    local previous = gcdState[unitId]
    pendingClears[unitId] = nil
    gcdState[unitId] = {
        name = testName,
        guid = unitGUIDs[unitId],
        spellName = spellName,
        duration = duration,
        expiration = now + duration,
        tentative = tentative,
    }

    local f = displayFrames[unitId]
    f.icon:SetTexture(icon)
    ApplyIconZoom(f)
    f.customSweep:SetTexture("Interface\\AddOns\\NamePlateArenaGCDs\\media\\Auras\\swipe")
    f.customSweep:SetTexCoord(1, 0.875, 0.875, 1)
    f.lastSweepFrame = nil

    if tentative or (previous and previous.tentative) then UpdateInterruptListener() end
    if not previous or testName then
        -- Batch simultaneous starts into one fresh scan on the next frame.
        needsScan = true
        if not scannerFrame:IsShown() then scannerFrame:Show() end
    end
end

-- Read every relevant proc on an aura change. Stopping at the first positive
-- match can leave another spell's expired instant-cast flag set.
local function UpdateProcs(unitClass, unitId)
    local instant = instantCastBuffsTable[unitClass]
    local elementalMastery
    if instant then
        for buffName, data in pairs(instant) do
            local aura, _, _, stacks, _, duration = UnitAura(unitId, buffName)
            local active = aura ~= nil
            if buffName == "Maelstrom Weapon" then
                active = active and stacks == 5
            elseif buffName == "Elemental Mastery" then
                elementalMastery = active
                active = active and duration == 30
            end
            data[unitId] = active
        end
    end

    local heroism = UnitAura(unitId, "Heroism") or UnitAura(unitId, "Bloodlust")
    hasteBuffsTable.Heroism[unitId] = heroism ~= nil
    local haste = hasteBuffsTable[unitClass]
    if haste then
        for buffName, data in pairs(haste) do
            if buffName == "Elemental Mastery" and elementalMastery ~= nil then
                data[unitId] = elementalMastery
            else
                data[unitId] = UnitAura(unitId, buffName) ~= nil
            end
        end
    end
end

local function RefreshUnit(unitId, auraChanged)
    if not UnitExists(unitId) then return end
    local guid = UnitGUID(unitId)
    if guid and unitGUIDs[unitId] and guid ~= unitGUIDs[unitId] then
        ClearGCD(unitId)
        observedCasts[unitId] = nil
        unitClasses[unitId] = nil
    end
    if guid then unitGUIDs[unitId] = guid end
    local class = unitClasses[unitId]
    if not class then
        class = UnitClass(unitId)
        if class and class ~= "" then unitClasses[unitId] = class end
        auraChanged = true
    end
    if auraChanged and class and class ~= "" then UpdateProcs(class, unitId) end
    return class or ""
end

local function OnSpellCastStart(unitId, spellName, spellId, source)
    local unitClass = RefreshUnit(unitId)
    if not unitClass then return end
    local liveName, liveIcon = GetLiveCastInfo(unitId, source)
    spellName = spellName or liveName
    if not spellName then return end

    local icon = ResolveCastIcon(unitClass, spellName, spellId, liveIcon)
    if not icon and liveName and liveName ~= spellName then
        icon = ResolveCastIcon(unitClass, liveName, spellId, liveIcon)
        spellName = liveName
    end
    if not icon then return end

    MarkObservedCast(unitId, spellName)
    StartGCD(unitId, spellName, icon, DetermineGCD(unitClass, spellName, unitId), true)
end

local function OnSpellCastEnd(unitId, spellName, failed)
    local state = gcdState[unitId]
    if not state or not state.tentative then return end
    if spellName and state.spellName ~= spellName then return end
    if failed then
        ClearGCD(unitId)
    else
        -- STOP can precede SUCCEEDED or SPELL_INTERRUPT in the same frame.
        pendingClears[unitId] = state
    end
end

local function OnSpellInterrupted(destGUID)
    if not destGUID then return end
    for unitId, state in pairs(gcdState) do
        if state.tentative and (state.guid or UnitGUID(unitId)) == destGUID then
            ConfirmGCD(unitId, state)
            return
        end
    end
end

local function OnSpellCastSucceeded(unitId, spellName)
    if not spellName then return end
    local unitClass = RefreshUnit(unitId)
    if not unitClass then return end
    local state = gcdState[unitId]
    if state and state.tentative and state.spellName == spellName then
        ConfirmGCD(unitId, state)
        return
    end

    local casts = observedCasts[unitId]
    if casts and casts[spellName] and GetTime() < casts[spellName] then return end

    local classSpells = spellTable[unitClass]
    local spellData = classSpells and classSpells[spellName]
    if not spellData then return end
    if (spellData.castTime or 0) > 0 then
        local instant = instantCastBuffsTable[unitClass]
        if not instant then return end
        local active = false
        for _, data in pairs(instant) do
            if data[unitId] and data.spells[spellName] then
                active = true
                break
            end
        end
        if not active then return end
    end
    StartGCD(unitId, spellName, spellData.icon, DetermineGCD(unitClass, spellName, unitId), false)
end

local function RebuildArenaNameMap(now)
    wipe(nameToArenaUnit)
    for _, unitId in ipairs(arenaUnits) do
        if UnitExists(unitId) then
            local name = UnitName(unitId)
            if name and name ~= "" then nameToArenaUnit[name] = unitId end
        end
    end
    local test = gcdState.test
    if test and test.expiration > now then nameToArenaUnit[test.name] = "test" end
end

local function TextMatchesArenaName(text)
    if not text or text == "" then return end
    local exact = nameToArenaUnit[text]
    if exact then return exact end
    for name, unitId in pairs(nameToArenaUnit) do
        if string.find(text, name, 1, true) == 1 then
            local suffix = string.sub(text, #name + 1, #name + 1)
            if suffix == "-" or suffix == " " then return unitId end
        end
    end
end

local function IsUsableWorldChild(frame)
    if not frame or not frame:IsShown() then return false end
    local w, h = frame:GetWidth() or 0, frame:GetHeight() or 0
    return w >= 20 and h >= 5 and w <= 600 and h <= 250
end

-- Capture each 3.3.5 multi-return list once. Keep the existing depth limits,
-- traversal order and uppermost-bar preference, including nil-center fallback.
local function FindAnchor(depth, best, bestY, bestWidth, ...)
    for i = 1, select("#", ...) do
        local child = select(i, ...)
        if child and child:IsShown() then
            if child.GetObjectType and child:GetObjectType() == "StatusBar" then
                local w, h = child:GetWidth() or 0, child:GetHeight() or 0
                if w >= 35 and h >= 3 and w <= 450 and h <= 35 then
                    local _, y = child:GetCenter()
                    if not best or (y and (not bestY or y > bestY))
                        or (not y and not bestY and w > bestWidth) then
                        best, bestY, bestWidth = child, y, w
                    end
                end
            end
            if depth > 0 and child.GetChildren then
                best, bestY, bestWidth = FindAnchor(depth - 1, best, bestY, bestWidth, child:GetChildren())
            end
        end
    end
    return best, bestY, bestWidth
end

local function ScanRegions(...)
    for i = 1, select("#", ...) do
        local region = select(i, ...)
        if region and region.GetText then
            local unitId = TextMatchesArenaName(region:GetText())
            if unitId then return unitId end
        end
    end
end

local function ScanNames(depth, ...)
    for i = 1, select("#", ...) do
        local child = select(i, ...)
        if child and child:IsShown() then
            local unitId
            if child.GetRegions then unitId = ScanRegions(child:GetRegions()) end
            if not unitId and depth > 0 and child.GetChildren then
                unitId = ScanNames(depth - 1, child:GetChildren())
            end
            if unitId then return unitId end
        end
    end
end

local function ScanWorldChildren(...)
    for i = 1, select("#", ...) do
        local frame = select(i, ...)
        if IsUsableWorldChild(frame) then
            local unitId
            if frame.GetRegions then unitId = ScanRegions(frame:GetRegions()) end
            if not unitId and frame.GetChildren then unitId = ScanNames(1, frame:GetChildren()) end
            if unitId then matchedPlates[unitId] = frame end
        end
    end
end

local function ScanNameplates(now)
    RebuildArenaNameMap(now)
    if next(nameToArenaUnit) then ScanWorldChildren(WorldFrame:GetChildren()) end

    local grace = NamePlateArenaGCDsDB.plateGrace or 0.35
    for unitId in pairs(gcdState) do
        local frame = matchedPlates[unitId]
        if frame then
            nameplateByArenaUnit[unitId] = frame
            nameplateAnchorByArenaUnit[unitId] = FindAnchor(3, nil, nil, 0, frame) or frame
            plateLastSeen[unitId] = now
        else
            local old = nameplateByArenaUnit[unitId]
            if old then
                if not old:IsShown() or now - plateLastSeen[unitId] > grace then
                    ForgetPlate(unitId)
                else
                    -- A known different opponent on this frame overrides grace.
                    for _, other in pairs(matchedPlates) do
                        if other == old then
                            ForgetPlate(unitId)
                            break
                        end
                    end
                end
            end
        end
    end
    wipe(matchedPlates)
end

local function AnchorDisplayToPlate(unitId, plate)
    local f = displayFrames[unitId]
    if not f or not plate then return end

    local x = NamePlateArenaGCDsDB.offsetX or 0
    local y = NamePlateArenaGCDsDB.offsetY or 0
    local anchor = nameplateAnchorByArenaUnit[unitId] or plate

    if anchor.IsShown and not anchor:IsShown() then
        anchor = plate
    end

    if f.anchorPlate == plate
        and f.anchorAnchor == anchor
        and f.anchorX == x
        and f.anchorY == y then
        return
    end

    f.anchorPlate = plate
    f.anchorAnchor = anchor
    f.anchorX = x
    f.anchorY = y

    f:ClearAllPoints()
    f:SetPoint("CENTER", anchor, "CENTER", x, y)
end

local function UpdateDisplays(now)
    local cfg = NamePlateArenaGCDsDB
    for unitId, state in pairs(gcdState) do
        local f = displayFrames[unitId]
        local plate = nameplateByArenaUnit[unitId]
        if state.expiration <= now then
            ClearGCD(unitId)
        elseif not plate or not plate:IsShown() then
            HideDisplay(f)
        else
            AnchorDisplayToPlate(unitId, plate)
            local left = state.expiration - now
            local sweep = f.customSweep
            if cfg.hideSweepAnimation then
                if sweep:IsShown() then sweep:Hide() end
            else
                local ratio = math.min(left / state.duration, 1)
                local progress = cfg.enableCooldownReverse and (1 - ratio) or ratio
                local frameIndex = floor(progress * 63)
                if f.lastSweepFrame ~= frameIndex then
                    f.lastSweepFrame = frameIndex
                    local row = floor(frameIndex / 8)
                    local col = frameIndex - row * 8
                    sweep:SetTexCoord((col + 1) / 8, col / 8, row / 8, (row + 1) / 8)
                end
                local alpha = cfg.cooldownSwipeAlpha or 1
                if math.abs(sweep:GetAlpha() - alpha) > 0.00001 then sweep:SetAlpha(alpha) end
                if not sweep:IsShown() then sweep:Show() end
            end

            local text = cfg.showCountdownText and string.format("%.1f", left) or ""
            if (f.text:GetText() or "") ~= text then f.text:SetText(text) end
            if not f:IsShown() then f:Show() end
        end
    end
end

scannerFrame:SetScript("OnUpdate", function(self, elapsed)
    if next(pendingClears) then
        ProcessPendingClears()
        if not next(gcdState) then return end
    end

    local cfg = NamePlateArenaGCDsDB
    scanElapsed = scanElapsed + elapsed
    updateElapsed = updateElapsed + elapsed
    local scan = needsScan or scanElapsed >= (cfg.scanInterval or 0.05)
    local update = needsScan or updateElapsed >= (cfg.updateInterval or 0.03)
    if not scan and not update then return end

    local now = GetTime()
    if scan then
        needsScan = false
        scanElapsed = 0
        ScanNameplates(now)
    end
    if update then
        updateElapsed = 0
        UpdateDisplays(now)
    end
end)

local unitEvents = {
    "UNIT_SPELLCAST_SUCCEEDED", "UNIT_SPELLCAST_START", "UNIT_SPELLCAST_CHANNEL_START",
    "UNIT_SPELLCAST_STOP", "UNIT_SPELLCAST_CHANNEL_STOP", "UNIT_SPELLCAST_FAILED",
    "UNIT_SPELLCAST_FAILED_QUIET", "UNIT_SPELLCAST_INTERRUPTED", "UNIT_AURA",
}
local trackingUnits = false

local function SetUnitEvents(enabled)
    if trackingUnits == enabled then return end
    trackingUnits = enabled
    for _, event in ipairs(unitEvents) do
        if enabled then eventFrame:RegisterEvent(event) else eventFrame:UnregisterEvent(event) end
    end
end

local function RefreshTracking()
    if not NamePlateArenaGCDsDB.enabled then
        SetUnitEvents(false)
        ResetTracking()
        return
    end
    local _, instanceType = IsInInstance()
    if not instanceType or instanceType == "arena" then
        SetUnitEvents(true)
        return
    end
    -- Some realms expose arena units before the instance type settles.
    for _, unit in ipairs(arenaUnits) do
        if UnitExists(unit) then
            SetUnitEvents(true)
            return
        end
    end
    SetUnitEvents(false)
end

local function RunTestGCDs()
    if not NamePlateArenaGCDsDB.enabled then
        Print("enable the addon to run the test")
        return
    end
    local firedTarget = false
    local firedArena = 0

    if UnitExists("target") then
        local targetName = UnitName("target")
        if targetName and targetName ~= "" then
            ForgetPlate("test")
            StartGCD("test", "Test", "Interface\\Icons\\Spell_Nature_StarFall", 15.0, false, targetName)
            firedTarget = true
        end
    end

    for _, unitId in ipairs(arenaUnits) do
        if UnitExists(unitId) then
            StartGCD(unitId, "Test", "Interface\\Icons\\Spell_Nature_StarFall", 1.5)
            firedArena = firedArena + 1
        end
    end

    if not firedTarget and firedArena == 0 then
        Print("target something with a visible nameplate, or join arena")
    end
end

local optionsFrame = nil
local function RoundNumber(v)
    return floor((tonumber(v) or 0) + 0.5)
end

local function ApplyAndRefreshOptions()
    RefreshTracking()
    ApplyDisplayConfig()
    if optionsFrame and optionsFrame.Refresh then
        optionsFrame:Refresh()
    end
end

local function Clamp(v, minValue, maxValue)
    v = tonumber(v) or minValue
    if v < minValue then return minValue end
    if v > maxValue then return maxValue end
    return v
end

local function QuantizeSliderValue(v, minValue, maxValue, step)
    v = Clamp(v, minValue, maxValue)
    step = tonumber(step) or 1

    if step >= 1 then
        return RoundNumber(v)
    end

    local steps = floor(((v - minValue) / step) + 0.5)
    local q = minValue + (steps * step)
    return Clamp(q, minValue, maxValue)
end

local function FormatEditValue(v, step)
    v = tonumber(v) or 0
    if (tonumber(step) or 1) >= 1 then
        return tostring(RoundNumber(v))
    end
    return string.format("%.2f", v)
end

local function CreateSlider(parent, label, minValue, maxValue, step, x, y, key, suffix)
    local row = CreateFrame("Frame", nil, parent)
    row:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    row:SetWidth(430)
    row:SetHeight(44)

    local title = row:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    title:SetPoint("TOPLEFT", row, "TOPLEFT", 0, 0)
    title:SetText(label)

    local slider = CreateFrame("Slider", nil, row, "OptionsSliderTemplate")
    slider:SetPoint("TOPLEFT", row, "TOPLEFT", 0, -20)
    slider:SetWidth(315)
    slider:SetHeight(16)

    local editBox = CreateFrame("EditBox", nil, row, "InputBoxTemplate")
    editBox:SetAutoFocus(false)
    editBox:SetWidth(52)
    editBox:SetHeight(20)
    editBox:SetPoint("LEFT", slider, "RIGHT", 16, 0)
    editBox:SetJustifyH("CENTER")

    local suffixText = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    suffixText:SetPoint("LEFT", editBox, "RIGHT", 5, 0)
    suffixText:SetText(suffix or "")

    slider:SetMinMaxValues(minValue, maxValue)
    slider:SetValueStep(step)

    local settingSlider = false
    local function SetConfigValue(value, fromEditBox)
        if not NamePlateArenaGCDsDB then return end

        local newValue = QuantizeSliderValue(value, minValue, maxValue, step)
        local changed = NamePlateArenaGCDsDB[key] ~= newValue
        NamePlateArenaGCDsDB[key] = newValue

        if slider:GetValue() ~= newValue then
            settingSlider = true
            slider:SetValue(newValue)
            settingSlider = false
        end

        if not editBox:HasFocus() or fromEditBox then
            editBox:SetText(FormatEditValue(newValue, step))
            editBox:HighlightText(0, 0)
        end

        if changed then ApplyDisplayConfig(key) end
    end

    slider:SetScript("OnValueChanged", function(self, value)
        if not settingSlider then SetConfigValue(value, false) end
    end)

    editBox:SetScript("OnEnterPressed", function(self)
        SetConfigValue(self:GetText(), true)
        self:ClearFocus()
    end)

    editBox:SetScript("OnEscapePressed", function(self)
        local v = NamePlateArenaGCDsDB and NamePlateArenaGCDsDB[key] or minValue
        self:SetText(FormatEditValue(v, step))
        self:ClearFocus()
    end)

    editBox:SetScript("OnEditFocusLost", function(self)
        SetConfigValue(self:GetText(), true)
    end)

    row.slider = slider
    row.editBox = editBox
    row.key = key
    row.suffix = suffix or ""
    row.Refresh = function(self)
        local v = NamePlateArenaGCDsDB and NamePlateArenaGCDsDB[key] or minValue
        v = QuantizeSliderValue(v, minValue, maxValue, step)
        settingSlider = true
        self.slider:SetValue(v)
        settingSlider = false
        self.editBox:SetText(FormatEditValue(v, step))
        self.editBox:HighlightText(0, 0)
    end

    return row
end

local function CreateCheck(parent, label, x, y, key)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    cb:SetWidth(24)
    cb:SetHeight(24)

    local text = cb:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    text:SetPoint("LEFT", cb, "RIGHT", 4, 0)
    text:SetText(label)
    cb.label = text

    cb:SetScript("OnClick", function(self)
        if not NamePlateArenaGCDsDB then return end
        NamePlateArenaGCDsDB[key] = self:GetChecked() and true or false
        if key == "enabled" then
            RefreshTracking()
        else
            ApplyDisplayConfig(key)
        end
    end)

    cb.Refresh = function(self)
        self:SetChecked(NamePlateArenaGCDsDB and NamePlateArenaGCDsDB[key] and true or false)
    end

    return cb
end

local function CreateOptionsWindow()
    if optionsFrame then return optionsFrame end

    local f = CreateFrame("Frame", "NamePlateArenaGCDsOptionsFrame", UIParent)
    f:SetWidth(500)
    f:SetHeight(575)
    f:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
    f:SetFrameStrata("DIALOG")
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", function(self) self:StartMoving() end)
    f:SetScript("OnDragStop", function(self) self:StopMovingOrSizing() end)
    f:Hide()

    local bg = f:CreateTexture(nil, "BACKGROUND")
    bg:SetAllPoints(f)
    bg:SetTexture(0, 0, 0, 0.88)

    local border = CreateFrame("Frame", nil, f)
    border:SetPoint("TOPLEFT", f, "TOPLEFT", 4, -4)
    border:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -4, 4)
    border:SetBackdrop({
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        edgeSize = 12,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    border:SetBackdropBorderColor(0.0, 1.0, 0.8, 0.9)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOP", f, "TOP", 0, -18)
    title:SetText("NameplateArenaGCDs")

    local sub = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    sub:SetPoint("TOP", title, "BOTTOM", 0, -4)
    sub:SetText("Arena enemy GCDs anchored to nameplates")

    local close = CreateFrame("Button", nil, f, "UIPanelCloseButton")
    close:SetPoint("TOPRIGHT", f, "TOPRIGHT", -6, -6)

    f.controls = {}

    f.controls.enabled = CreateCheck(f, "Enable addon", 28, -66, "enabled")
    f.controls.text = CreateCheck(f, "Show countdown text", 28, -94, "showCountdownText")
    f.controls.hideSweep = CreateCheck(f, "Hide sweep animation", 215, -66, "hideSweepAnimation")
    f.controls.reverse = CreateCheck(f, "Reverse timer direction", 215, -94, "enableCooldownReverse")

    f.controls.size = CreateSlider(f, "Icon size", 14, 64, 1, 38, -130, "iconSize", " px")
    f.controls.zoom = CreateSlider(f, "Icon zoom", 0, 30, 1, 38, -180, "iconZoom", " %")
    f.controls.x = CreateSlider(f, "X offset", -150, 150, 1, 38, -230, "offsetX", "")
    f.controls.y = CreateSlider(f, "Y offset", -100, 100, 1, 38, -280, "offsetY", "")
    f.controls.font = CreateSlider(f, "Text size", 6, 24, 1, 38, -330, "fontSize", " px")
    f.controls.alpha = CreateSlider(f, "Timer alpha", 0, 1, 0.05, 38, -380, "cooldownSwipeAlpha", "")

    local testButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    testButton:SetWidth(100)
    testButton:SetHeight(22)
    testButton:SetPoint("TOPLEFT", f, "TOPLEFT", 38, -430)
    testButton:SetText("Test")
    testButton:SetScript("OnClick", function() RunTestGCDs() end)

    local resetButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    resetButton:SetWidth(150)
    resetButton:SetHeight(22)
    resetButton:SetPoint("LEFT", testButton, "RIGHT", 10, 0)
    resetButton:SetText("Reset Defaults")
    resetButton:SetScript("OnClick", function()
        NamePlateArenaGCDsDB = CopyDefaults(defaultConfig, {})
        ApplyAndRefreshOptions()
    end)

    local aboutBox = CreateFrame("Frame", nil, f)
    aboutBox:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 22, 18)
    aboutBox:SetWidth(456)
    aboutBox:SetHeight(106)
    aboutBox:SetBackdrop({
        bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
        edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
        tile = true,
        tileSize = 16,
        edgeSize = 10,
        insets = { left = 3, right = 3, top = 3, bottom = 3 },
    })
    aboutBox:SetBackdropColor(0.02, 0.02, 0.02, 0.75)
    aboutBox:SetBackdropBorderColor(1.0, 0.6, 0.0, 0.8)

    local aboutTitle = aboutBox:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    aboutTitle:SetPoint("TOPLEFT", aboutBox, "TOPLEFT", 10, -8)
    aboutTitle:SetText("About:")

    local authorText = aboutBox:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    authorText:SetPoint("TOPLEFT", aboutTitle, "BOTTOMLEFT", 0, -6)
    authorText:SetText("Author: Fruitdealer1337    Discord: scartino")

    local creditText = aboutBox:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    creditText:SetPoint("TOPLEFT", authorText, "BOTTOMLEFT", 0, -6)
    creditText:SetWidth(430)
    creditText:SetJustifyH("LEFT")
    creditText:SetText("Based on ArenaGCDs by Oscarforge.\n\nNameplateArenaGCDs extends the original arena GCD concept with direct nameplate anchoring, a native-looking smooth sweep animation, and support for cast and channel based GCD tracking.")

    f.Refresh = function(self)
        for _, control in pairs(self.controls) do
            if control.Refresh then control:Refresh() end
        end
    end

    optionsFrame = f
    return f
end

local function ShowOptionsWindow()
    local f = CreateOptionsWindow()
    f:Refresh()
    f:Show()
end

local function ToggleOptionsWindow()
    local f = CreateOptionsWindow()
    f:Refresh()
    if f:IsShown() then
        f:Hide()
    else
        f:Show()
    end
end

local interfaceOptionsPanel = nil
local function RegisterInterfaceOptionsPanel()
    if interfaceOptionsPanel or not InterfaceOptions_AddCategory then return end

    local panel = CreateFrame("Frame", "NamePlateArenaGCDsInterfacePanel", UIParent)
    panel.name = "NameplateArenaGCDs"

    local title = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", panel, "TOPLEFT", 16, -16)
    title:SetText("NameplateArenaGCDs")

    local description = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    description:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
    description:SetWidth(520)
    description:SetJustifyH("LEFT")
    description:SetText("Enemy arena GCDs anchored to visible nameplates. Use the button below to open the addon configuration window.")

    local button = CreateFrame("Button", nil, panel, "UIPanelButtonTemplate")
    button:SetWidth(120)
    button:SetHeight(24)
    button:SetPoint("TOPLEFT", description, "BOTTOMLEFT", 0, -18)
    button:SetText("Open Config")
    button:SetScript("OnClick", function()
        if InterfaceOptionsFrame then
            InterfaceOptionsFrame:Hide()
        end
        if GameMenuFrame then
            if HideUIPanel then
                HideUIPanel(GameMenuFrame)
            else
                GameMenuFrame:Hide()
            end
        end
        ShowOptionsWindow()
    end)

    InterfaceOptions_AddCategory(panel)
    interfaceOptionsPanel = panel
end

local function SlashHandler(msg)
    msg = string.lower(tostring(msg or ""))

    if msg == "" or msg == "config" or msg == "options" then
        ToggleOptionsWindow()
        return
    end

    Print("use /npgcd to open the config window")
end

local function InitAddon()
    InitConfig()

    for i, unitId in ipairs(trackedUnits) do
        CreateDisplayFrame(unitId, i)
    end
    RefreshTracking()

    SLASH_NAMEPLATEARENAGCDS1 = "/npgcd"
    SlashCmdList["NAMEPLATEARENAGCDS"] = SlashHandler

    RegisterInterfaceOptionsPanel()
end

eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:SetScript("OnEvent", function(self, event, ...)
    if event == "ADDON_LOADED" then
        if ... == addonName then
            self:UnregisterEvent("ADDON_LOADED")
            InitAddon()
            self:RegisterEvent("PLAYER_ENTERING_WORLD")
            self:RegisterEvent("ARENA_OPPONENT_UPDATE")
            self:RegisterEvent("ZONE_CHANGED_NEW_AREA")
        end
        return
    elseif event == "PLAYER_ENTERING_WORLD" then
        ResetTracking()
        RefreshTracking()
        return
    elseif event == "ZONE_CHANGED_NEW_AREA" then
        RefreshTracking()
        return
    elseif event == "ARENA_OPPONENT_UPDATE" then
        local unitId = ...
        if NamePlateArenaGCDsDB.enabled and arenaUnit[unitId] then
            if UnitExists(unitId) then
                SetUnitEvents(true)
                RefreshUnit(unitId, true)
            end
        end
        return
    elseif event == "COMBAT_LOG_EVENT_UNFILTERED" then
        if select(2, ...) == "SPELL_INTERRUPT" then
            -- Original 3.3.5a uses field 6. Some extensions insert two fields.
            local destGUID = select(6, ...)
            if type(destGUID) ~= "string" then destGUID = select(8, ...) end
            OnSpellInterrupted(destGUID)
        end
        return
    end

    local unitId, spellName, _, _, spellId = ...
    if not arenaUnit[unitId] then return end
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        OnSpellCastSucceeded(unitId, spellName)
    elseif event == "UNIT_SPELLCAST_START" then
        OnSpellCastStart(unitId, spellName, spellId, "START")
    elseif event == "UNIT_SPELLCAST_CHANNEL_START" then
        OnSpellCastStart(unitId, spellName, spellId, "CHANNEL_START")
    elseif event == "UNIT_AURA" then
        RefreshUnit(unitId, true)
    else
        local failed = event == "UNIT_SPELLCAST_FAILED" or event == "UNIT_SPELLCAST_FAILED_QUIET"
        OnSpellCastEnd(unitId, spellName, failed)
    end
end)
