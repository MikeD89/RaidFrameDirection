-- RaidFrameDirection
-- Mirrors the layout of Blizzard's compact raid/party frames so they grow
-- right-to-left and/or bottom-to-top instead of Blizzard's fixed
-- left-to-right / top-to-bottom.
--
-- How it works: after Blizzard anchors its frames we re-anchor them.
--  * Groups / unit frames in the raid container are reflected about the
--    container's top-left corner, so group 1 stays put and the rest grow
--    left / up from it.
--  * Members inside a group (and the party frame) have their anchor points
--    mirrored within the group's box (LEFT<->RIGHT, TOP<->BOTTOM).
-- We remember the anchors we set and only act when Blizzard re-anchors a
-- frame or the setting changes.
-- Protected frames cannot be moved in combat, so work is deferred until
-- combat ends.

local ADDON = ...
local DEFAULTS = { horizontal = "LTR", vertical = "TTB", holdInCombat = true }

local HSWAP = {
    LEFT = "RIGHT", RIGHT = "LEFT",
    TOPLEFT = "TOPRIGHT", TOPRIGHT = "TOPLEFT",
    BOTTOMLEFT = "BOTTOMRIGHT", BOTTOMRIGHT = "BOTTOMLEFT",
}
local VSWAP = {
    TOP = "BOTTOM", BOTTOM = "TOP",
    TOPLEFT = "BOTTOMLEFT", BOTTOMLEFT = "TOPLEFT",
    TOPRIGHT = "BOTTOMRIGHT", BOTTOMRIGHT = "TOPRIGHT",
}

-- Our bookkeeping lives here, never on Blizzard's frame tables (avoids taint).
-- Memory: the checks run often, so they allocate nothing in the steady state.
-- Each frame gets one state table, created once and reused; anchors are
-- stored flat (5 slots per point) and compared directly, not as strings.
local state = setmetatable({}, { __mode = "k" })
local watched = setmetatable({}, { __mode = "k" })     -- frames whose SetPoint we hook
local isGroupCache = setmetatable({}, { __mode = "k" })
local selfSetting = setmetatable({}, { __mode = "k" }) -- true while WE move a frame
local scratch = {}                                     -- reused anchor buffer
local pendingAfterCombat = false
local dirty = false        -- Blizzard re-anchored something; fix before next draw
local debugMode = false
local flipCount = 0
local abs = math.abs
local select = select

local db

local function WantFlips()
    return db.horizontal == "RTL", db.vertical == "BTT"
end

local function FlipPoint(p, h, v)
    if h then p = HSWAP[p] or p end
    if v then p = VSWAP[p] or p end
    return p
end

local function GetState(frame)
    local st = state[frame]
    if not st then
        st = { n = -1, h = false, v = false, hasBase = false, dx = 0, dy = 0 }
        state[frame] = st
    end
    return st
end

-- Are the frame's anchors still exactly the ones recorded in st?
local function Matches(frame, parent, st)
    local n = frame:GetNumPoints()
    if n ~= st.n then return false end
    for i = 1, n do
        local p, rel, rp, x, y = frame:GetPoint(i)
        local o = (i - 1) * 5
        if p ~= st[o + 1] or (rel or parent) ~= st[o + 2] or (rp or p) ~= st[o + 3]
            or abs((x or 0) - st[o + 4]) > 0.01 or abs((y or 0) - st[o + 5]) > 0.01 then
            return false
        end
    end
    return true
end

local function Record(frame, parent, st)
    local n = frame:GetNumPoints()
    st.n = n
    for i = 1, n do
        local p, rel, rp, x, y = frame:GetPoint(i)
        local o = (i - 1) * 5
        st[o + 1], st[o + 2], st[o + 3], st[o + 4], st[o + 5] = p, rel or parent, rp or p, x or 0, y or 0
    end
end

-- Copy anchors into scratch; nil if any anchor leaves this container
-- (we only touch anchors to the parent or a sibling).
local function ReadLocal(frame, parent)
    local n = frame:GetNumPoints()
    if not n or n == 0 then return nil end
    for i = 1, n do
        local p, rel, rp, x, y = frame:GetPoint(i)
        rel = rel or parent
        if rel ~= parent and (not rel.GetParent or rel:GetParent() ~= parent) then
            return nil
        end
        local o = (i - 1) * 5
        scratch[o + 1], scratch[o + 2], scratch[o + 3], scratch[o + 4], scratch[o + 5] = p, rel, rp or p, x or 0, y or 0
    end
    return n
end

local function CanMove(frame)
    if frame:IsForbidden() then return false end
    if InCombatLockdown() and frame:IsProtected() then
        pendingAfterCombat = true
        return false
    end
    return true
end

local function ProcessFrame(frame, parent, wantH, wantV)
    if not frame.GetNumPoints or not CanMove(frame) then return end

    local st = GetState(frame)
    local matched = Matches(frame, parent, st)
    local curH, curV = false, false
    if matched then curH, curV = st.h, st.v end   -- else: fresh Blizzard anchors

    local dh, dv = curH ~= wantH, curV ~= wantV
    if not dh and not dv then
        if not matched then
            Record(frame, parent, st)
            st.h, st.v = wantH, wantV
        end
        return
    end

    local n = ReadLocal(frame, parent)
    if not n then return end

    selfSetting[frame] = true
    frame:ClearAllPoints()
    for i = 1, n do
        local o = (i - 1) * 5
        local x, y = scratch[o + 4], scratch[o + 5]
        if dh then x = -x end
        if dv then y = -y end
        frame:SetPoint(FlipPoint(scratch[o + 1], dh, dv), scratch[o + 2], FlipPoint(scratch[o + 3], dh, dv), x, y)
    end
    selfSetting[frame] = nil
    flipCount = flipCount + 1

    Record(frame, parent, st)
    st.h, st.v = wantH, wantV
end

local function OnBlizzardMove(frame)
    if not selfSetting[frame] then dirty = true end
end

-- Hook the frame's own anchoring so any Blizzard re-layout, whatever code path
-- it comes from, is corrected in the same frame instead of being drawn first.
local function Watch(frame)
    if watched[frame] or not frame.SetPoint then return end
    watched[frame] = true
    hooksecurefunc(frame, "SetPoint", OnBlizzardMove)
    hooksecurefunc(frame, "ClearAllPoints", OnBlizzardMove)
end

-- Top level of the raid container (groups, or unit frames in combined mode).
-- The container resizes with its contents but keeps its TOPLEFT fixed, so
-- mirroring inside it still grows rightwards. Instead we reflect each item
-- about the container's top-left corner: the first slot (group 1 / frame 1)
-- stays where Blizzard puts it and everything after extends left / up.
-- Offset right / down from the parent's TOPLEFT, in the frame's own units.
local function ComputeBase(frame, parent)
    local l, t = frame:GetLeft(), frame:GetTop()
    local pl, pt = parent:GetLeft(), parent:GetTop()
    if not (l and t and pl and pt) then return nil end
    local k = parent:GetEffectiveScale() / frame:GetEffectiveScale()
    return l - pl * k, pt * k - t
end

local function ProcessTopLevel(frame, parent, wantH, wantV)
    if not CanMove(frame) then return end

    local st = GetState(frame)
    local matched = Matches(frame, parent, st)
    if matched and st.h == wantH and st.v == wantV then return end

    if not matched then
        -- Fresh Blizzard anchors. If nothing is flipped, leave them alone.
        st.hasBase = false
        if not wantH and not wantV then
            Record(frame, parent, st)
            st.h, st.v = false, false
            return
        end
    end
    if not st.hasBase then
        local n = ReadLocal(frame, parent)
        if not n then return end
        local dx, dy
        if n == 1 and scratch[1] == "TOPLEFT" and scratch[2] == parent and scratch[3] == "TOPLEFT" then
            -- Blizzard's usual case: read the offset from the anchor itself.
            -- (Querying GetLeft/GetTop forces a layout recalculation per frame,
            -- which caused a visible hitch on every roster change.)
            dx, dy = scratch[4], -scratch[5]
        else
            dx, dy = ComputeBase(frame, parent)
            if not dx then return end
        end
        st.dx, st.dy, st.hasBase = dx, dy, true
    end

    local x = wantH and -st.dx or st.dx
    local y = wantV and st.dy or -st.dy
    selfSetting[frame] = true
    frame:ClearAllPoints()
    frame:SetPoint("TOPLEFT", parent, "TOPLEFT", x, y)
    selfSetting[frame] = nil
    flipCount = flipCount + 1

    Record(frame, parent, st)
    st.h, st.v = wantH, wantV
end

local function IsGroup(frame)
    local g = isGroupCache[frame]
    if g == nil then
        local name = frame.GetName and frame:GetName()
        g = (name and name:match("^CompactRaidGroup%d+$")) and true or false
        isGroupCache[frame] = g
    end
    return g
end

local function IsUnitFrame(frame)
    return frame.unit ~= nil or frame.displayedUnit ~= nil
end

-- Children are walked as varargs, so no table is built per pass.

-- Inside a group (or the party frame), whose size is fixed: mirror the
-- members and title within the group's own box.
local function ProcessInnerList(parent, wantH, wantV, ...)
    for i = 1, select("#", ...) do
        local child = select(i, ...)
        if not child:IsForbidden() then
            Watch(child)
            ProcessFrame(child, parent, wantH, wantV)
        end
    end
end

local function ProcessInner(parent, wantH, wantV)
    if parent and parent.GetChildren then
        ProcessInnerList(parent, wantH, wantV, parent:GetChildren())
    end
end

local function ProcessContainerList(container, wantH, wantV, ...)
    for i = 1, select("#", ...) do
        local child = select(i, ...)
        if not child:IsForbidden() then
            local group = IsGroup(child)
            if group or IsUnitFrame(child) then
                Watch(child)
                ProcessTopLevel(child, container, wantH, wantV)
            end
            if group then ProcessInner(child, wantH, wantV) end
        end
    end
end

local function ProcessContainer(container, wantH, wantV)
    if container and container.GetChildren then
        ProcessContainerList(container, wantH, wantV, container:GetChildren())
    end
end

local function ApplyAll(wantH, wantV)
    -- Raid container: individual unit frames (combined mode) or group frames.
    ProcessContainer(CompactRaidFrameContainer, wantH, wantV)
    -- Raid-style party frames.
    ProcessInner(CompactPartyFrame, wantH, wantV)
end

local applying = false
local function Apply()
    if not db then return end
    if applying then dirty = true return end
    if InCombatLockdown() then
        pendingAfterCombat = true
        return
    end
    applying = true
    local wantH, wantV = WantFlips()
    local ok, err = pcall(ApplyAll, wantH, wantV)
    applying = false
    if not ok then geterrorhandler()(err) end
end

-- Layout hooks fix things synchronously (same frame, before it is drawn).
local function Schedule()
    Apply()
end

-- Anything flagged by the hooks is fixed in OnUpdate, which still runs before
-- the frame is rendered. The same OnUpdate keeps a once-a-second safety check
-- (plain counter, no C_Timer, so it creates no garbage).
local driver = CreateFrame("Frame")
local elapsedAcc = 0
local started = false
driver:SetScript("OnUpdate", function(_, elapsed)
    if dirty then
        dirty = false
        Apply()
    end
    if not started then return end
    elapsedAcc = elapsedAcc + elapsed
    if elapsedAcc < 1 then return end
    elapsedAcc = 0
    Apply()
    if debugMode then
        if flipCount > 0 then
            print(string.format("|cff33ff99RaidFrameDirection|r debug: %d frame flips in the last second", flipCount))
        end
        if UpdateAddOnMemoryUsage and GetAddOnMemoryUsage then
            UpdateAddOnMemoryUsage()
            print(string.format("|cff33ff99RaidFrameDirection|r debug: %.0f KB", GetAddOnMemoryUsage(ADDON)))
        end
    end
    flipCount = 0
end)

local function InstallHooks()
    -- Outermost layout calls: fix synchronously once Blizzard has finished.
    for _, fname in ipairs({
        "CompactRaidFrameContainer_LayoutFrames",
        "CompactRaidFrameContainer_TryUpdate",
        "CompactPartyFrame_UpdateLayout",
        "CompactPartyFrame_RefreshMembers",
    }) do
        if type(_G[fname]) == "function" then hooksecurefunc(fname, Schedule) end
    end
    -- Inner steps run many times per layout: only flag them, so we do one
    -- pass (in OnUpdate, before the next draw) instead of one per step.
    for _, fname in ipairs({
        "CompactRaidGroup_UpdateLayout",
        "CompactRaidGroup_UpdateUnits",
        "FlowContainer_DoLayout",
    }) do
        if type(_G[fname]) == "function" then hooksecurefunc(fname, function() dirty = true end) end
    end
    for _, pair in ipairs({
        { CompactRaidFrameContainer, "LayoutFrames" },
        { CompactRaidFrameContainer, "TryUpdate" },
        { CompactPartyFrame, "UpdateLayout" },
        { CompactPartyFrame, "RefreshMembers" },
    }) do
        local obj, method = pair[1], pair[2]
        if obj and type(obj[method]) == "function" then hooksecurefunc(obj, method, Schedule) end
    end
    -- Roster changes: Blizzard creates or reassigns unit frames, which may not
    -- be watched yet. Flag them so OnUpdate fixes them before the next draw
    -- (these fire mid-layout, so we mark dirty rather than apply right away).
    local function MarkDirty() dirty = true end
    for _, fname in ipairs({
        "CompactUnitFrame_SetUnit",
        "CompactRaidGroup_GenerateForGroup",
        "CompactRaidFrameContainer_AddUnitFrame",
        "CompactRaidFrameContainer_AddGroups",
        "CompactRaidFrameContainer_AddPlayers",
    }) do
        if type(_G[fname]) == "function" then hooksecurefunc(fname, MarkDirty) end
    end
    for _, c in ipairs({ CompactRaidFrameContainer, CompactPartyFrame }) do
        if c then
            hooksecurefunc(c, "SetSize", MarkDirty)
            hooksecurefunc(c, "SetWidth", MarkDirty)
            hooksecurefunc(c, "SetHeight", MarkDirty)
        end
    end
    -- Start the once-a-second safety check (see the driver's OnUpdate).
    started = true
end

---------------------------------------------------------------------------
-- Combat hold
---------------------------------------------------------------------------
-- Blizzard's raid container re-lays out every frame on these events, and in
-- combat its secure code may do so while addons may not move the frames back,
-- so the layout would snap to Blizzard's default until combat ends. While in
-- combat we unregister them from the container (a plain C call: it does not
-- touch Blizzard's Lua tables, so no taint) and register them again after.
-- Unit frames keep updating health and names; only re-sorting and frames for
-- people who join mid-fight wait until a roster update after combat.
local HOLD_EVENTS = { "GROUP_ROSTER_UPDATE", "UNIT_PET", "LFG_UPDATE" }
local held = {}

local function HoldLayout()
    local c = CompactRaidFrameContainer
    if not c or not db.holdInCombat then return end
    local wantH, wantV = WantFlips()
    if not wantH and not wantV then return end
    for _, e in ipairs(HOLD_EVENTS) do
        if c:IsEventRegistered(e) and pcall(c.UnregisterEvent, c, e) then
            held[e] = true
        end
    end
end

local function ReleaseLayout()
    local c = CompactRaidFrameContainer
    if not c then return end
    for e in pairs(held) do
        pcall(c.RegisterEvent, c, e)
        held[e] = nil
    end
end

---------------------------------------------------------------------------
-- Options panel
---------------------------------------------------------------------------

local panel, category
local radios = {}

local function RefreshPanel()
    for _, r in ipairs(radios) do
        r:SetChecked(db[r.key] == r.value)
    end
end

local function SetOption(key, value)
    db[key] = value
    if panel then RefreshPanel() end
    Apply()
    if InCombatLockdown() then
        print("|cff33ff99RaidFrameDirection|r: will apply when combat ends.")
    end
end

local function MakeRadio(parent, key, value, label, x, y)
    local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
    cb:SetPoint("TOPLEFT", x, y)
    cb.key, cb.value = key, value
    local text = cb:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    text:SetPoint("LEFT", cb, "RIGHT", 2, 0)
    text:SetText(label)
    cb:SetScript("OnClick", function() SetOption(key, value) end)
    radios[#radios + 1] = cb
    return cb
end

local function BuildPanel()
    panel = CreateFrame("Frame")
    panel.name = "RaidFrameDirection"

    local title = panel:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
    title:SetPoint("TOPLEFT", 16, -16)
    title:SetText("RaidFrameDirection")

    local sub = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -8)
    sub:SetWidth(560)
    sub:SetJustifyH("LEFT")
    sub:SetText("Choose which way Blizzard's raid and party frames grow. Use Edit Mode's raid frame "
        .. "settings to choose horizontal or vertical groups; this addon sets which way they run.")

    local h = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    h:SetPoint("TOPLEFT", 16, -80)
    h:SetText("Horizontal")
    MakeRadio(panel, "horizontal", "LTR", "Left to right", 20, -100)
    MakeRadio(panel, "horizontal", "RTL", "Right to left", 20, -128)

    local v = panel:CreateFontString(nil, "ARTWORK", "GameFontNormal")
    v:SetPoint("TOPLEFT", 16, -170)
    v:SetText("Vertical")
    MakeRadio(panel, "vertical", "TTB", "Top to bottom", 20, -190)
    MakeRadio(panel, "vertical", "BTT", "Bottom to top", 20, -218)

    local hold = CreateFrame("CheckButton", nil, panel, "UICheckButtonTemplate")
    hold:SetPoint("TOPLEFT", 16, -258)
    local holdText = hold:CreateFontString(nil, "ARTWORK", "GameFontHighlight")
    holdText:SetPoint("LEFT", hold, "RIGHT", 2, 0)
    holdText:SetText("Keep the layout during combat")
    local holdNote = panel:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
    holdNote:SetPoint("TOPLEFT", hold, "BOTTOMLEFT", 30, 0)
    holdNote:SetWidth(540)
    holdNote:SetJustifyH("LEFT")
    holdNote:SetText("Pauses Blizzard's raid re-sorting while in combat, which would otherwise undo the direction "
        .. "until combat ends. Players who join mid-fight appear after combat.")
    hold:SetScript("OnClick", function(self) db.holdInCombat = self:GetChecked() and true or false end)
    hold:SetScript("OnShow", function(self) self:SetChecked(db.holdInCombat) end)

    local hint = panel:CreateFontString(nil, "ARTWORK", "GameFontDisable")
    hint:SetPoint("TOPLEFT", 16, -330)
    hint:SetText("Slash: /rfd ltr | rtl | ttb | btt | reset | status | dump | debug")

    panel:SetScript("OnShow", RefreshPanel)

    if Settings and Settings.RegisterCanvasLayoutCategory then
        category = Settings.RegisterCanvasLayoutCategory(panel, panel.name)
        Settings.RegisterAddOnCategory(category)
    elseif InterfaceOptions_AddCategory then
        InterfaceOptions_AddCategory(panel)
    end
end

local function OpenPanel()
    if category and Settings and Settings.OpenToCategory then
        Settings.OpenToCategory(category:GetID())
    elseif InterfaceOptionsFrame_OpenToCategory then
        InterfaceOptionsFrame_OpenToCategory(panel)
        InterfaceOptionsFrame_OpenToCategory(panel)
    end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------

local LABELS = { LTR = "left to right", RTL = "right to left", TTB = "top to bottom", BTT = "bottom to top" }

SLASH_RAIDFRAMEDIRECTION1 = "/rfd"
SLASH_RAIDFRAMEDIRECTION2 = "/raidframedirection"
SlashCmdList.RAIDFRAMEDIRECTION = function(msg)
    msg = (msg or ""):lower():gsub("^%s+", ""):gsub("%s+$", "")
    if msg == "ltr" or msg == "rtl" then
        SetOption("horizontal", msg:upper())
    elseif msg == "ttb" or msg == "btt" then
        SetOption("vertical", msg:upper())
    elseif msg == "reset" then
        SetOption("horizontal", DEFAULTS.horizontal)
        SetOption("vertical", DEFAULTS.vertical)
    elseif msg == "dump" then
        local function P(...) print("|cff33ff99RFD|r", ...) end
        for _, c in ipairs({ CompactRaidFrameContainer, CompactPartyFrame }) do
            if c then
                local point, rel, relPoint, x, y = c:GetPoint(1)
                P(c:GetName(), c:IsShown() and "shown" or "hidden",
                    string.format("size %.0fx%.0f", c:GetWidth(), c:GetHeight()),
                    "point", tostring(point), rel and rel.GetName and rel:GetName() or tostring(rel),
                    tostring(relPoint), string.format("%.0f,%.0f", x or 0, y or 0))
                local n = 0
                for _, ch in ipairs({ c:GetChildren() }) do
                    if ch:IsShown() and n < 12 then
                        n = n + 1
                        local dx, dy = ComputeBase(ch, c)
                        P("  ", ch:GetName() or "?", IsGroup(ch) and "group" or IsUnitFrame(ch) and "unit" or "other",
                            dx and string.format("at %.0f,%.0f", dx, dy) or "no rect")
                    end
                end
            end
        end
        return
    elseif msg == "debug" then
        debugMode = not debugMode
        print("|cff33ff99RaidFrameDirection|r debug " .. (debugMode and "on" or "off"))
        return
    elseif msg == "status" then
        -- falls through to the status print below
    else
        OpenPanel()
        return
    end
    print(string.format("|cff33ff99RaidFrameDirection|r: %s, %s.",
        LABELS[db.horizontal], LABELS[db.vertical]))
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

local ev = CreateFrame("Frame")
ev:RegisterEvent("ADDON_LOADED")
ev:RegisterEvent("PLAYER_LOGIN")
ev:RegisterEvent("PLAYER_ENTERING_WORLD")
ev:RegisterEvent("GROUP_ROSTER_UPDATE")
ev:RegisterEvent("PLAYER_REGEN_ENABLED")
ev:RegisterEvent("PLAYER_REGEN_DISABLED")
pcall(ev.RegisterEvent, ev, "EDIT_MODE_LAYOUTS_UPDATED")

ev:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" and arg1 == ADDON then
        RaidFrameDirectionDB = RaidFrameDirectionDB or {}
        db = RaidFrameDirectionDB
        for k, v in pairs(DEFAULTS) do
            if db[k] == nil then db[k] = v end
        end
        BuildPanel()
    elseif event == "PLAYER_LOGIN" then
        InstallHooks()
        Schedule()
    elseif event == "PLAYER_REGEN_DISABLED" then
        if db then HoldLayout() end
    elseif event == "PLAYER_REGEN_ENABLED" then
        ReleaseLayout()
        if pendingAfterCombat then
            pendingAfterCombat = false
            Schedule()
        end
    elseif db then
        Schedule()
    end
end)
