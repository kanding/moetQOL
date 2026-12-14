local ADDON_NAME = ...
local ADDON_VERSION = (C_AddOns and C_AddOns.GetAddOnMetadata and C_AddOns.GetAddOnMetadata(ADDON_NAME, "Version"))
    or (_G.GetAddOnMetadata and _G.GetAddOnMetadata(ADDON_NAME, "Version")) or "unknown"

--OPTIONS
local CENTER_SPELL_SIZE = 22 -- default icon width/height, changeable in the options
local CENTER_SPELL_MIN_SIZE = 8
local CENTER_SPELL_MAX_SIZE = 64
local CENTER_SPELL_SPACING = 2
local CENTER_SPELL_MAX = 3
local PARTY_CONFIRM_WINDOW = 0.5 -- seconds after a party heal cast to wait for aura changes
local PARTY_EARLY_WINDOW = 0.1   -- aura changes this soon before the cast event also count
--

-- Spells that hit the target and the rest of their party
local PARTY_SPELL_IDS = {
    48438,   -- Wild Growth
    1238215, -- Wild Growth (WoW: Forever)
}

local charDB
local optionsFrame
local centerSpellFrames = {}   -- [CompactUnitFrame] = icon container, or false when not a raid/party frame
local unitStates = {}          -- [unit] = { [entry] = { expirationTime, duration, icon, simulated } }
local unitGUIDs = {}           -- [unit] = GUID the unit's states belong to
local pendingCastTargets = {}  -- [castGUID] = { target, time } from UNIT_SPELLCAST_SENT
local pendingPartyCasts = {}   -- party heal casts waiting for aura changes on party members
local recentAuraEvents = {}    -- [unit] = time of the last UNIT_AURA
local partySpellNames

local function InitCharDB()
    _G.moetAurasCharDB = _G.moetAurasCharDB or {}
    charDB = _G.moetAurasCharDB
    if charDB.centerSpells == nil then charDB.centerSpells = {} end
    if charDB.showRadial == nil then charDB.showRadial = true end
    if charDB.showText == nil then charDB.showText = true end
    if charDB.spellDurations == nil then charDB.spellDurations = {} end
    if charDB.iconWidth == nil then charDB.iconWidth = CENTER_SPELL_SIZE end
    if charDB.iconHeight == nil then charDB.iconHeight = CENTER_SPELL_SIZE end
end

local function GetSpellNameAndIcon(spell)
    if C_Spell and C_Spell.GetSpellInfo then
        local info = C_Spell.GetSpellInfo(spell)
        if info then return info.name, info.iconID end
    elseif GetSpellInfo then
        local name, _, icon = GetSpellInfo(spell)
        return name, icon
    end
end

local function IsSecret(value)
    return issecretvalue and issecretvalue(value)
end

---------------------------------------------------
-- AURA TRACKING
---------------------------------------------------
local function EntryMatchesSpell(entry, spellId, name)
    if type(entry.spell) == "number" then
        return entry.spell == spellId
    end
    return entry.spell == name
end

local function FindEntryForCast(spellID)
    if not spellID or IsSecret(spellID) then return end

    local name = GetSpellNameAndIcon(spellID)
    for _, entry in ipairs(charDB.centerSpells) do
        if EntryMatchesSpell(entry, spellID, name) then return entry end
    end
end

-- True when the game hides this spell's aura data from addons (on WoW: Forever even out of combat)
local function IsSpellAuraRestricted(spell)
    if not C_Secrets or not C_Secrets.ShouldSpellAuraBeSecret then return false end
    local restricted = C_Secrets.ShouldSpellAuraBeSecret(spell)
    return IsSecret(restricted) or restricted == true
end

local function AreAurasRestricted()
    if not C_Secrets or not C_Secrets.ShouldAurasBeSecret then return false end
    local ok, restricted = pcall(C_Secrets.ShouldAurasBeSecret)
    return not ok or IsSecret(restricted) or restricted == true
end

local function QueryEntryAura(unit, entry)
    local spell = entry.spell
    if entry.ownOnly or type(spell) ~= "number" then
        local name = type(spell) == "number" and GetSpellNameAndIcon(spell) or spell
        if not name then return end

        local suffix = entry.ownOnly and "|PLAYER" or ""
        return C_UnitAuras.GetAuraDataBySpellName(unit, name, "HELPFUL"..suffix)
            or C_UnitAuras.GetAuraDataBySpellName(unit, name, "HARMFUL"..suffix)
    end
    return C_UnitAuras.GetUnitAuraBySpellID(unit, spell)
end

-- Returns aura, known. known is false when the game hides the data, so a missing aura proves nothing
local function LookupEntryAura(unit, entry, castSpellID)
    if AreAurasRestricted() or IsSpellAuraRestricted(entry.spell)
        or (castSpellID and IsSpellAuraRestricted(castSpellID)) then
        return nil, false
    end

    local ok, aura = pcall(QueryEntryAura, unit, entry)
    if not ok then return nil, false end
    if not aura then return nil, true end

    if IsSecret(aura.expirationTime) or IsSecret(aura.duration) then return nil, false end
    if type(entry.spell) == "number" and aura.spellId ~= entry.spell then
        if IsSecret(aura.spellId) then return nil, false end
        return nil, true
    end
    return aura, true
end

local function GetUnitStates(unit)
    local states = unitStates[unit] or {}
    unitStates[unit] = states

    -- The frame now shows someone else, so the old simulated auras no longer apply
    local guid = UnitGUID(unit)
    if not IsSecret(guid) and unitGUIDs[unit] ~= guid then
        unitGUIDs[unit] = guid
        wipe(states)
    end
    return states
end

-- Reads real aura data where allowed. While the data is hidden, the last known/simulated state is kept
local function RefreshUnit(unit)
    local states = GetUnitStates(unit)

    local current = {}
    for _, entry in ipairs(charDB.centerSpells) do
        current[entry] = true
        local existing = states[entry]
        local aura, known = LookupEntryAura(unit, entry, existing and existing.castSpellID)
        if aura then
            states[entry] = {
                expirationTime = aura.expirationTime,
                duration = aura.duration,
                icon = not IsSecret(aura.icon) and aura.icon or nil,
            }
            if aura.duration > 0 then
                charDB.spellDurations[tostring(entry.spell)] = aura.duration
            end
        elseif known then
            states[entry] = nil
        end
    end

    for entry in pairs(states) do
        if not current[entry] then states[entry] = nil end
    end
end

---------------------------------------------------
-- DISPLAY
---------------------------------------------------
local function FormatRemaining(remaining)
    if remaining >= 60 then
        return string.format("%dm", math.ceil(remaining / 60))
    end
    return string.format("%d", math.ceil(remaining))
end

local function UpdateCenterSpellText(self, elapsed)
    self.elapsed = self.elapsed + elapsed
    if self.elapsed < 0.1 then return end
    self.elapsed = 0

    local remaining = self.expirationTime - GetTime()
    self.text:SetText(remaining > 0 and FormatRemaining(remaining) or "")
end

local function CreateCenterSpellContainer(frame)
    local container = CreateFrame("Frame", nil, frame)
    container:SetSize(1, 1)
    container:SetPoint("CENTER")
    container:SetFrameLevel(frame:GetFrameLevel() + 10)
    container.icons = {}
    return container
end

local function CreateCenterSpellIcon(container)
    local icon = CreateFrame("Frame", nil, container)
    icon.elapsed = 0

    icon.texture = icon:CreateTexture(nil, "ARTWORK")
    icon.texture:SetAllPoints()

    icon.cooldown = CreateFrame("Cooldown", nil, icon, "CooldownFrameTemplate")
    icon.cooldown:SetAllPoints()
    icon.cooldown:SetReverse(true)
    icon.cooldown:SetDrawEdge(false)
    icon.cooldown:SetHideCountdownNumbers(true)

    -- Own frame so the text draws above the cooldown swipe
    local textFrame = CreateFrame("Frame", nil, icon)
    textFrame:SetAllPoints()
    textFrame:SetFrameLevel(icon.cooldown:GetFrameLevel() + 1)
    icon.text = textFrame:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
    icon.text:SetPoint("CENTER")

    tinsert(container.icons, icon)
    return icon
end

-- Crops the square spell icon to the icon's shape so it doesn't stretch
local function ApplyIconSize(icon)
    local width, height = charDB.iconWidth, charDB.iconHeight
    icon:SetSize(width, height)

    local crop = 0.84 -- trims the default icon border
    local cropX, cropY = crop, crop
    if width > height then
        cropY = crop * height / width
    elseif height > width then
        cropX = crop * width / height
    end
    icon.texture:SetTexCoord(0.5 - cropX / 2, 0.5 + cropX / 2, 0.5 - cropY / 2, 0.5 + cropY / 2)
end

local function SetCenterSpellIcon(icon, entry, state)
    ApplyIconSize(icon)
    local _, spellIcon = GetSpellNameAndIcon(entry.spell)
    icon.texture:SetTexture(state.icon or spellIcon or 134400) -- question mark icon

    local hasDuration = state.duration > 0
    local showRadial = hasDuration and charDB.showRadial
    local showText = hasDuration and charDB.showText

    if showRadial then
        icon.cooldown:SetCooldown(state.expirationTime - state.duration, state.duration)
    end
    icon.cooldown:SetShown(showRadial and true or false)

    icon.expirationTime = state.expirationTime
    icon.elapsed = 1
    icon.text:SetShown(showText and true or false)
    icon:SetScript("OnUpdate", showText and UpdateCenterSpellText or nil)
    icon:Show()
end

local function RenderFrame(frame, container)
    local unit = frame.displayedUnit or frame.unit
    local states = unit and unitStates[unit]
    local shown = 0

    if states then
        for _, entry in ipairs(charDB.centerSpells) do
            if shown >= CENTER_SPELL_MAX then break end
            local state = states[entry]
            if state then
                shown = shown + 1
                local icon = container.icons[shown] or CreateCenterSpellIcon(container)
                SetCenterSpellIcon(icon, entry, state)
            end
        end
    end

    for i, icon in ipairs(container.icons) do
        if i > shown then
            icon:Hide()
            icon:SetScript("OnUpdate", nil)
        else
            icon:ClearAllPoints()
            icon:SetPoint("CENTER", container, "CENTER", (i - (shown + 1) / 2) * (charDB.iconWidth + CENTER_SPELL_SPACING), 0)
        end
    end
end

local function GetGroupFrameContainer(frame)
    if not frame or (frame.IsForbidden and frame:IsForbidden()) then return end

    local container = centerSpellFrames[frame]
    if container == nil then
        local name = frame:GetName()
        local isGroupFrame = name and (name:find("^CompactRaid") or name:find("^CompactParty"))
        container = isGroupFrame and CreateCenterSpellContainer(frame) or false
        centerSpellFrames[frame] = container
    end
    return container
end

local function RenderUnit(unit)
    for frame, container in pairs(centerSpellFrames) do
        if container and (frame.displayedUnit or frame.unit) == unit then
            RenderFrame(frame, container)
        end
    end
end

local function IsUnitShown(unit)
    for frame, container in pairs(centerSpellFrames) do
        if container and (frame.displayedUnit or frame.unit) == unit then return true end
    end
    return false
end

local function GetShownUnits(visibleOnly)
    local units = {}
    for frame, container in pairs(centerSpellFrames) do
        local unit = container and (frame.displayedUnit or frame.unit)
        if unit and (not visibleOnly or frame:IsVisible()) then units[unit] = true end
    end
    return units
end

local function RefreshAllCenterSpells()
    for unit in pairs(GetShownUnits()) do
        RefreshUnit(unit)
        RenderUnit(unit)
    end
end

local function OnFrameUpdateAll(frame)
    if not charDB then return end

    local container = GetGroupFrameContainer(frame)
    if not container then return end

    local unit = frame.displayedUnit or frame.unit
    if unit then RefreshUnit(unit) end
    RenderFrame(frame, container)
end

---------------------------------------------------
-- OWN CAST SIMULATION
---------------------------------------------------
local function FindShownUnitByName(target)
    if not target or IsSecret(target) or target == "" then return end

    for unit in pairs(GetShownUnits(true)) do
        local fullName = GetUnitName(unit, true)
        if not IsSecret(fullName) and (fullName == target or UnitName(unit) == target) then
            return unit
        end
    end
end

-- Real aura data from the game always wins. Only when the game hides it are our own casts
-- tracked, using in-game signals (cast events, UNIT_AURA, spell tooltips), never range/LoS guesses
local function SafeBool(value, fallback)
    if IsSecret(value) or value == nil then return fallback end
    return value and true or false
end

local function IsSameUnit(a, b)
    return a == b or SafeBool(UnitIsUnit(a, b), false)
end

local function IsPartySpell(spellID)
    if not partySpellNames then
        partySpellNames = {}
        for _, id in ipairs(PARTY_SPELL_IDS) do
            local name = GetSpellNameAndIcon(id)
            if name then partySpellNames[name] = true end
        end
    end
    local name = GetSpellNameAndIcon(spellID)
    return name and partySpellNames[name] or false
end

local function GetSubgroup(unit)
    if not IsInRaid() then return 1 end
    for i = 1, GetNumGroupMembers() do
        if IsSameUnit(unit, "raid"..i) then
            local _, _, subgroup = GetRaidRosterInfo(i)
            if not IsSecret(subgroup) then return subgroup end
            return
        end
    end
end

local function GetPartyCandidates(target)
    local candidates = {}
    local subgroup = GetSubgroup(target)
    if not subgroup then return candidates end

    for unit in pairs(GetShownUnits(true)) do
        if not IsSameUnit(unit, target) and GetSubgroup(unit) == subgroup then
            candidates[unit] = true
        end
    end
    return candidates
end

-- Reads e.g. "Heals the target for 2,026 over 15 sec." from the spell tooltip
local function GetDescriptionDuration(spellID)
    if not C_Spell or not C_Spell.GetSpellDescription then return end
    local description = C_Spell.GetSpellDescription(spellID)
    if not description or IsSecret(description) then return end

    local seconds = description:match("over ([%d%.]+) sec") or description:match("([%d%.]+) sec")
    if seconds then return tonumber(seconds) end
    local minutes = description:match("([%d%.]+) min")
    if minutes then return tonumber(minutes) and tonumber(minutes) * 60 end
end

local function GetCastDuration(entry, spellID)
    return charDB.spellDurations[tostring(entry.spell)] or GetDescriptionDuration(spellID)
end

local function SimulateAura(unit, cast)
    local states = GetUnitStates(unit)
    local existing = states[cast.entry]

    -- Refreshing a HoT on WoW: Forever restarts it at full duration
    states[cast.entry] = {
        expirationTime = cast.time + cast.duration,
        duration = cast.duration,
        icon = existing and existing.icon,
        castSpellID = cast.spellID,
        simulated = true,
    }
    RenderUnit(unit)
end

-- Party heals don't say who they hit, so a party member only counts once an aura
-- change shows up on them right as the cast lands
local function ConfirmPartyCast(unit, cast)
    for candidate in pairs(cast.candidates) do
        if IsSameUnit(unit, candidate) then
            cast.candidates[candidate] = nil
            SimulateAura(candidate, cast)
        end
    end
end

local function OnUnitAura(unit)
    local now = GetTime()
    recentAuraEvents[unit] = now

    for i = #pendingPartyCasts, 1, -1 do
        local cast = pendingPartyCasts[i]
        if now - cast.time > PARTY_CONFIRM_WINDOW then
            tremove(pendingPartyCasts, i)
        else
            ConfirmPartyCast(unit, cast)
        end
    end
end

local function OnPlayerCastSucceeded(castGUID, spellID)
    if IsSecret(castGUID) then return end

    local now = GetTime()
    local sent = pendingCastTargets[castGUID]
    for guid, info in pairs(pendingCastTargets) do
        if guid == castGUID or now - info.time > 10 then pendingCastTargets[guid] = nil end
    end

    local entry = FindEntryForCast(spellID)
    if not entry or not sent then return end
    if not IsSpellAuraRestricted(spellID) and not IsSpellAuraRestricted(entry.spell) then return end

    local target = FindShownUnitByName(sent.target)
    local duration = GetCastDuration(entry, spellID)
    if not target or not duration or duration <= 0 then return end

    local cast = { entry = entry, spellID = spellID, duration = duration, time = now }
    SimulateAura(target, cast)
    if not IsPartySpell(spellID) then return end

    cast.candidates = GetPartyCandidates(target)
    -- The aura change may arrive just before the cast event
    for unit, time in pairs(recentAuraEvents) do
        if now - time <= PARTY_EARLY_WINDOW then ConfirmPartyCast(unit, cast) end
    end
    if next(cast.candidates) then tinsert(pendingPartyCasts, cast) end
end

local function ExpireCenterSpells()
    if not charDB then return end

    local now = GetTime()
    for unit, states in pairs(unitStates) do
        local dead = UnitIsDeadOrGhost(unit)
        if IsSecret(dead) then dead = false end

        local changed = false
        for entry, state in pairs(states) do
            if dead or (state.duration > 0 and state.expirationTime <= now) then
                states[entry] = nil
                changed = true
            end
        end
        if changed then RenderUnit(unit) end
    end
end

local function HookCenterSpells()
    if not C_UnitAuras or not C_UnitAuras.GetAuraDataBySpellName or not C_UnitAuras.GetUnitAuraBySpellID then
        print("moetAuras: Aura tracking is not supported by this game client.")
        return
    end

    -- UpdateAll runs on unit assignment/login and lets us discover the group frames
    if CompactUnitFrame_UpdateAll then
        hooksecurefunc("CompactUnitFrame_UpdateAll", OnFrameUpdateAll)
    end

    local events = CreateFrame("FRAME")
    events:RegisterEvent("UNIT_AURA")
    events:RegisterEvent("PLAYER_REGEN_ENABLED")
    events:RegisterUnitEvent("UNIT_SPELLCAST_SENT", "player")
    events:RegisterUnitEvent("UNIT_SPELLCAST_SUCCEEDED", "player")
    events:SetScript("OnEvent", function(_, event, ...)
        if event == "UNIT_SPELLCAST_SENT" then
            local _, target, castGUID = ...
            if castGUID and not IsSecret(castGUID) then
                pendingCastTargets[castGUID] = { target = target, time = GetTime() }
            end
        elseif event == "UNIT_SPELLCAST_SUCCEEDED" then
            local _, castGUID, spellID = ...
            OnPlayerCastSucceeded(castGUID, spellID)
        elseif event == "PLAYER_REGEN_ENABLED" then
            RefreshAllCenterSpells()
        else
            local unit = ...
            if not unit or IsSecret(unit) then return end
            OnUnitAura(unit)
            if IsUnitShown(unit) then
                RefreshUnit(unit)
                RenderUnit(unit)
            end
        end
    end)
    events:Hide()

    C_Timer.NewTicker(0.2, ExpireCenterSpells)
end

---------------------------------------------------
-- OPTIONS
---------------------------------------------------
local function CreateOptionsFrame()
    local f = CreateFrame("Frame", "moetAurasOptionsFrame", UIParent, "BasicFrameTemplateWithInset")
    f:SetSize(340, 155)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)

    local title = f:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    title:SetPoint("TOP", 0, -5)
    title:SetText("moetAuras "..ADDON_VERSION)

    local header = f:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    header:SetPoint("TOPLEFT", 15, -35)
    header:SetText("Raid/Party Center Spells")

    local function CreateCheckbox(label, x, y)
        local checkbox = CreateFrame("CheckButton", nil, f, "UICheckButtonTemplate")
        checkbox:SetSize(24, 24)
        checkbox:SetPoint("TOPLEFT", x, y)
        local text = checkbox:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        text:SetPoint("LEFT", checkbox, "RIGHT", 2, 0)
        text:SetText(label)
        return checkbox
    end

    local function CreateSettingCheckbox(label, key, x)
        local checkbox = CreateCheckbox(label, x, -53)
        checkbox:SetChecked(charDB[key])
        checkbox:SetScript("OnClick", function(self)
            charDB[key] = self:GetChecked() and true or false
            RefreshAllCenterSpells()
        end)
    end
    CreateSettingCheckbox("Show radial", "showRadial", 12)
    CreateSettingCheckbox("Show duration text", "showText", 140)

    local function CreateSizeInput(label, key, x)
        local text = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        text:SetPoint("TOPLEFT", x, -88)
        text:SetText(label)

        local box = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
        box:SetSize(36, 20)
        box:SetPoint("LEFT", text, "RIGHT", 10, 0)
        box:SetAutoFocus(false)
        box:SetNumeric(true)
        box:SetMaxLetters(2)
        box:SetText(charDB[key])

        local function Apply(self)
            local value = tonumber(self:GetText())
            if value then
                value = math.max(CENTER_SPELL_MIN_SIZE, math.min(CENTER_SPELL_MAX_SIZE, value))
                if value ~= charDB[key] then
                    charDB[key] = value
                    RefreshAllCenterSpells()
                end
            end
            self:SetText(charDB[key])
        end
        box:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)
        box:SetScript("OnEscapePressed", function(self)
            self:SetText(charDB[key])
            self:ClearFocus()
        end)
        box:SetScript("OnEditFocusLost", Apply)
    end
    CreateSizeInput("Icon width", "iconWidth", 18)
    CreateSizeInput("Icon height", "iconHeight", 146)

    local sizeHint = f:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    sizeHint:SetPoint("TOPRIGHT", -18, -88)
    sizeHint:SetText(CENTER_SPELL_MIN_SIZE.."-"..CENTER_SPELL_MAX_SIZE)

    local input = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    input:SetSize(150, 20)
    input:SetPoint("TOPLEFT", 22, -117)
    input:SetAutoFocus(false)

    local ownOnlyCheckbox = CreateCheckbox("Own only", 178, -115)

    local addButton = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    addButton:SetSize(60, 22)
    addButton:SetPoint("TOPRIGHT", -15, -116)
    addButton:SetText("Add")

    local rows = {}
    local function RefreshSpellList()
        for i, entry in ipairs(charDB.centerSpells) do
            local row = rows[i]
            if not row then
                row = CreateFrame("Frame", nil, f)
                row:SetSize(300, 20)
                row:SetPoint("TOPLEFT", 18, -145 - (i - 1) * 22)

                row.icon = row:CreateTexture(nil, "ARTWORK")
                row.icon:SetSize(18, 18)
                row.icon:SetPoint("LEFT")

                row.remove = CreateFrame("Button", nil, row, "UIPanelButtonTemplate")
                row.remove:SetSize(22, 20)
                row.remove:SetPoint("RIGHT")
                row.remove:SetText("X")
                row.remove:SetScript("OnClick", function(self)
                    table.remove(charDB.centerSpells, self:GetParent().index)
                    RefreshSpellList()
                    RefreshAllCenterSpells()
                end)

                row.label = row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
                row.label:SetPoint("LEFT", row.icon, "RIGHT", 6, 0)
                row.label:SetPoint("RIGHT", row.remove, "LEFT", -4, 0)
                row.label:SetJustifyH("LEFT")

                rows[i] = row
            end

            local spell = entry.spell
            local name, icon = GetSpellNameAndIcon(spell)
            local label = type(spell) == "number" and (name or "Unknown spell").." ("..spell..")" or spell
            if entry.ownOnly then
                label = label.." |cff999999- own only|r"
            end
            row.index = i
            row.icon:SetTexture(icon or 134400) -- question mark icon
            row.label:SetText(label)
            row:Show()
        end

        for i = #charDB.centerSpells + 1, #rows do
            rows[i]:Hide()
        end
        f:SetHeight(155 + #charDB.centerSpells * 22)
    end

    local function AddSpell()
        local text = strtrim(input:GetText())
        if text == "" then return end

        local spellID = tonumber(text)
        local name = GetSpellNameAndIcon(spellID or text)
        if spellID and not name then
            print("moetAuras: No spell found with ID "..spellID)
            return
        end
        -- Prefer the client's spelling so aura name lookups match exactly
        local spell = spellID or name or text

        for _, existing in ipairs(charDB.centerSpells) do
            if tostring(existing.spell):lower() == tostring(spell):lower() then
                print("moetAuras: "..spell.." is already in the list.")
                return
            end
        end

        tinsert(charDB.centerSpells, { spell = spell, ownOnly = ownOnlyCheckbox:GetChecked() and true or false })
        input:SetText("")
        input:ClearFocus()
        RefreshSpellList()
        RefreshAllCenterSpells()
    end
    addButton:SetScript("OnClick", AddSpell)
    input:SetScript("OnEnterPressed", AddSpell)
    input:SetScript("OnEscapePressed", input.ClearFocus)

    RefreshSpellList()

    f:Hide()
    tinsert(UISpecialFrames, f:GetName())
    return f
end

local function ToggleOptionsFrame()
    optionsFrame = optionsFrame or CreateOptionsFrame()
    optionsFrame:SetShown(not optionsFrame:IsShown())
end

---------------------------------------------------
-- INIT
---------------------------------------------------
local addonLoadedEvents = CreateFrame("FRAME")
addonLoadedEvents:RegisterEvent("ADDON_LOADED")
addonLoadedEvents:SetScript("OnEvent", function(self, _, name)
    if name ~= ADDON_NAME then return end
    self:UnregisterEvent("ADDON_LOADED")

    InitCharDB()
    HookCenterSpells()

    SLASH_MOETAURAS1 = "/mauras"
    SLASH_MOETAURAS2 = "/moetauras"
    SlashCmdList.MOETAURAS = ToggleOptionsFrame
end)
addonLoadedEvents:Hide()
