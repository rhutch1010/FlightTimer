local addonName, ns = ...

local FlightTimer = {}
ns.FlightTimer = FlightTimer

local DEFAULT_MAP_SECONDS_PER_UNIT = 850
local PENDING_TIMEOUT_SEC = 4.0
local MIN_RECORD_SECONDS = 5
local MAX_SAVED_FLIGHT_AGE = 1800 -- 30 minutes max for /reload recovery

local db
local mapSecondsPerUnit = DEFAULT_MAP_SECONDS_PER_UNIT
local tooltipHandled = false
local taxiFrameHooked = false
local flightMapHooked = false

local pendingFlight = nil
local activeFlight = nil
local watchPendingUntil = 0

local bar
local eventFrame
local OnUpdateHandler

local function RefreshUpdateScript()
    if not eventFrame then
        return
    end
    if watchPendingUntil > 0 or activeFlight ~= nil then
        eventFrame:SetScript("OnUpdate", OnUpdateHandler)
    else
        eventFrame:SetScript("OnUpdate", nil)
    end
end

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cff4fc3f7FlightTimer:|r " .. tostring(msg))
end

local function GetFaction()
    local faction = UnitFactionGroup("player")
    return faction or "Neutral"
end

local function NormalizeShortName(fullName)
    if type(fullName) ~= "string" then
        return nil
    end
    local short = fullName:match("^%s*(.-)%s*,") or fullName:match("^%s*(.-)%s*$")
    if not short or short == "" then
        return nil
    end
    return ns.NameAliases[short] or short
end

local function FormatTooltipTime(seconds)
    local total = math.max(0, math.floor(seconds + 0.5))
    local mins = math.floor(total / 60)
    local secs = total % 60
    if mins > 0 then
        return string.format("%dm %02ds", mins, secs)
    end
    return string.format("%ds", secs)
end

local function FormatBarTime(seconds)
    local total = math.max(0, math.ceil(seconds))
    local mins = math.floor(total / 60)
    local secs = total % 60
    return string.format("%d:%02d", mins, secs)
end

local function IsAddOnLoadedSafe(name)
    if C_AddOns and C_AddOns.IsAddOnLoaded then
        return C_AddOns.IsAddOnLoaded(name)
    elseif IsAddOnLoaded then
        return IsAddOnLoaded(name)
    end
    return false
end

--------------------------------------------------------------------------------
-- Database & Duration Estimation
--------------------------------------------------------------------------------

local function EnsureDB()
    if type(FlightTimerDB) ~= "table" then
        FlightTimerDB = {}
    end
    if type(FlightTimerDB.times) ~= "table" then
        FlightTimerDB.times = {}
    end
    db = FlightTimerDB
end

local function GetLearnedTime(faction, srcFull, dstFull)
    if not db or not db.times or not srcFull or not dstFull then
        return nil
    end
    local factionTable = db.times[faction]
    if not factionTable then
        return nil
    end
    local srcTable = factionTable[srcFull]
    if srcTable and type(srcTable[dstFull]) == "number" then
        return srcTable[dstFull]
    end
    return nil
end

local function SaveLearnedTime(faction, srcFull, dstFull, seconds)
    if not db or not srcFull or not dstFull then
        return
    end
    db.times[faction] = db.times[faction] or {}
    db.times[faction][srcFull] = db.times[faction][srcFull] or {}
    db.times[faction][srcFull][dstFull] = seconds
end

local function GetDefaultTime(faction, srcFull, dstFull)
    local defaults = ns.DefaultTimes and ns.DefaultTimes[faction]
    if not defaults then
        return nil
    end
    local srcShort = NormalizeShortName(srcFull)
    local dstShort = NormalizeShortName(dstFull)
    if not srcShort or not dstShort then
        return nil
    end
    local srcTable = defaults[srcShort]
    if srcTable and type(srcTable[dstShort]) == "number" then
        return srcTable[dstShort]
    end
    return nil
end

local function GetKnownDirectTime(faction, srcFull, dstFull)
    local learned = GetLearnedTime(faction, srcFull, dstFull)
    if learned then
        return learned, false
    end
    local defaultSec = GetDefaultTime(faction, srcFull, dstFull)
    if defaultSec then
        return defaultSec, false
    end
    return nil, false
end

local function EstimateLegByDistance(slotA, slotB)
    if not slotA or not slotB or not TaxiNodePosition then
        return nil
    end
    local x1, y1 = TaxiNodePosition(slotA)
    local x2, y2 = TaxiNodePosition(slotB)
    if not x1 or not y1 or not x2 or not y2 then
        return nil
    end
    local dx = x2 - x1
    local dy = y2 - y1
    local dist = math.sqrt(dx * dx + dy * dy)
    if dist <= 0 then
        return nil
    end
    return math.max(15, math.floor(dist * mapSecondsPerUnit + 0.5))
end

local function FindCurrentTaxiNode()
    if not NumTaxiNodes or not TaxiNodeGetType or not TaxiNodeName then
        return nil, nil
    end
    local count = NumTaxiNodes()
    for i = 1, count do
        if TaxiNodeGetType(i) == "CURRENT" then
            return i, TaxiNodeName(i)
        end
    end
    return nil, nil
end

local function CalibrateMapScale()
    if not NumTaxiNodes or not TaxiNodePosition or not TaxiNodeGetType or not TaxiNodeName then
        return
    end
    local curSlot, curFull = FindCurrentTaxiNode()
    if not curSlot or not curFull then
        return
    end
    local curX, curY = TaxiNodePosition(curSlot)
    if not curX or not curY then
        return
    end

    local faction = GetFaction()
    local totalSeconds = 0
    local totalDist = 0
    local count = NumTaxiNodes()

    for i = 1, count do
        if i ~= curSlot and TaxiNodeGetType(i) == "REACHABLE" then
            local hops = (GetNumRoutes and GetNumRoutes(i)) or 1
            if hops == 1 then
                local dstFull = TaxiNodeName(i)
                local known = GetKnownDirectTime(faction, curFull, dstFull)
                if known and known > 0 then
                    local x, y = TaxiNodePosition(i)
                    if x and y then
                        local dx = x - curX
                        local dy = y - curY
                        local dist = math.sqrt(dx * dx + dy * dy)
                        if dist > 0.01 then
                            totalSeconds = totalSeconds + known
                            totalDist = totalDist + dist
                        end
                    end
                end
            end
        end
    end

    if totalDist > 0.02 then
        mapSecondsPerUnit = totalSeconds / totalDist
    else
        mapSecondsPerUnit = DEFAULT_MAP_SECONDS_PER_UNIT
    end
end

-- Returns: durationSeconds (or nil), isEstimated (boolean), numHops (number)
local function GetFlightDuration(srcSlot, srcFull, dstSlot, dstFull)
    local faction = GetFaction()
    local numHops = 1
    if dstSlot and GetNumRoutes then
        local routes = GetNumRoutes(dstSlot)
        if type(routes) == "number" and routes > 0 then
            numHops = routes
        end
    end

    -- 1. Exact learned duration for the full route
    local learned = GetLearnedTime(faction, srcFull, dstFull)
    if learned then
        return learned, false, numHops
    end

    -- 2. Built-in default for the route
    local defaultSec = GetDefaultTime(faction, srcFull, dstFull)
    if defaultSec then
        return defaultSec, false, numHops
    end

    -- 3. Multi-hop sum via TaxiGetNodeSlot
    if dstSlot and numHops > 1 and TaxiGetNodeSlot and TaxiNodeName then
        local sum = 0
        local allResolved = true
        for routeIdx = 1, numHops do
            local hopSrcSlot = TaxiGetNodeSlot(dstSlot, routeIdx, true)
            local hopDstSlot = TaxiGetNodeSlot(dstSlot, routeIdx, false)
            local hopSrcName = hopSrcSlot and TaxiNodeName(hopSrcSlot)
            local hopDstName = hopDstSlot and TaxiNodeName(hopDstSlot)

            local legSec = nil
            if hopSrcName and hopDstName then
                legSec = GetKnownDirectTime(faction, hopSrcName, hopDstName)
                if not legSec then
                    legSec = GetKnownDirectTime(faction, hopDstName, hopSrcName)
                end
            end
            if not legSec then
                legSec = EstimateLegByDistance(hopSrcSlot, hopDstSlot)
            end

            if legSec then
                sum = sum + legSec
            else
                allResolved = false
                break
            end
        end

        if allResolved and sum > 0 then
            return math.floor(sum + 0.5), true, numHops
        end
    end

    -- 4. Reverse direct route as an estimate
    local reverseSec = GetKnownDirectTime(faction, dstFull, srcFull)
    if reverseSec then
        return reverseSec, true, numHops
    end

    -- 5. Calibrated map-distance estimate
    local distEst = EstimateLegByDistance(srcSlot, dstSlot)
    if distEst then
        return distEst, true, numHops
    end

    return nil, false, numHops
end

--------------------------------------------------------------------------------
-- Flight Master Tooltip Hooks (Supports TaxiFrame and FlightMapFrame)
--------------------------------------------------------------------------------

local function AppendFlightTimeToTooltip(slotIndex, fallbackDstName)
    if tooltipHandled then
        return
    end
    if not GameTooltip or not GameTooltip:IsShown() then
        return
    end

    if slotIndex and TaxiNodeGetType then
        local nodeType = TaxiNodeGetType(slotIndex)
        if nodeType ~= "REACHABLE" then
            return
        end
    end

    local srcSlot, srcFull = FindCurrentTaxiNode()
    local dstFull = (slotIndex and TaxiNodeName and TaxiNodeName(slotIndex)) or fallbackDstName
    if not srcFull or not dstFull or srcFull == dstFull then
        return
    end

    local seconds, isEst, numHops = GetFlightDuration(srcSlot, srcFull, slotIndex, dstFull)

    local valueText
    local r, g, b
    if seconds then
        local prefix = isEst and "~" or ""
        local hopSuffix = (numHops and numHops > 1) and string.format(" (%d hops)", numHops) or ""
        valueText = prefix .. FormatTooltipTime(seconds) .. hopSuffix
        if isEst then
            r, g, b = 1.0, 0.85, 0.35
        else
            r, g, b = 1.0, 1.0, 1.0
        end
    else
        valueText = "Unknown (will record)"
        r, g, b = 0.7, 0.7, 0.7
    end

    GameTooltip:AddDoubleLine("Flight Time:", valueText, 0.31, 0.76, 0.97, r, g, b)
    tooltipHandled = true
    GameTooltip:Show()
end

local function RecordPendingFlight(slotIndex, fallbackDstName)
    local srcSlot, srcFull = FindCurrentTaxiNode()
    local dstFull = (slotIndex and TaxiNodeName and TaxiNodeName(slotIndex)) or fallbackDstName
    if not dstFull then
        return
    end
    if srcFull and dstFull == srcFull then
        return
    end

    local duration, isEst = nil, false
    if srcFull then
        duration, isEst = GetFlightDuration(srcSlot, srcFull, slotIndex, dstFull)
    end

    pendingFlight = {
        srcFull = srcFull,
        dstFull = dstFull,
        dstShort = NormalizeShortName(dstFull) or dstFull,
        duration = duration,
        isEstimated = isEst,
        clickedAt = GetTime(),
    }
    watchPendingUntil = GetTime() + PENDING_TIMEOUT_SEC
    RefreshUpdateScript()
end

local function HookExistingFlightMapPins()
    if not FlightMapFrame or not FlightMapFrame.EnumeratePinsByTemplate then
        return
    end
    local ok, iter = pcall(FlightMapFrame.EnumeratePinsByTemplate, FlightMapFrame, "FlightMap_FlightPointPinTemplate")
    if not ok or not iter then
        return
    end
    for pin in iter do
        if pin and not pin._ftHooked then
            pin._ftHooked = true
            pin:HookScript("OnEnter", function(self)
                local data = self.taxiNodeData
                if not data then
                    return
                end
                if Enum and Enum.FlightPathState and data.state ~= Enum.FlightPathState.Reachable then
                    return
                end
                AppendFlightTimeToTooltip(data.slotIndex, data.name)
            end)
        end
    end
end

local function TryInstallTaxiHooks()
    if not taxiFrameHooked and type(TaxiNodeOnButtonEnter) == "function" then
        taxiFrameHooked = true
        hooksecurefunc("TaxiNodeOnButtonEnter", function(button)
            if not button or not button.GetID then
                return
            end
            local slotIndex = button:GetID()
            AppendFlightTimeToTooltip(slotIndex)
        end)
    end

    if not flightMapHooked and FlightMap_FlightPointPinMixin then
        flightMapHooked = true
        if type(FlightMap_FlightPointPinMixin.OnMouseEnter) == "function" then
            hooksecurefunc(FlightMap_FlightPointPinMixin, "OnMouseEnter", function(self)
                local data = self and self.taxiNodeData
                if not data then
                    return
                end
                if Enum and Enum.FlightPathState and data.state ~= Enum.FlightPathState.Reachable then
                    return
                end
                AppendFlightTimeToTooltip(data.slotIndex, data.name)
            end)
        end
        if type(FlightMap_FlightPointPinMixin.OnClick) == "function" then
            hooksecurefunc(FlightMap_FlightPointPinMixin, "OnClick", function(self)
                local data = self and self.taxiNodeData
                if not data then
                    return
                end
                if Enum and Enum.FlightPathState and data.state ~= Enum.FlightPathState.Reachable then
                    return
                end
                RecordPendingFlight(data.slotIndex, data.name)
            end)
        end
    end
end

--------------------------------------------------------------------------------
-- In-Flight Timer Bar UI
--------------------------------------------------------------------------------

local function ApplySavedPosition()
    if not bar then
        return
    end
    bar:ClearAllPoints()
    if db and type(db.pos) == "table" and db.pos.point then
        bar:SetPoint(db.pos.point, UIParent, db.pos.relativePoint or db.pos.point, db.pos.x or 0, db.pos.y or 0)
    else
        bar:SetPoint("TOP", UIParent, "TOP", 0, -140)
    end
end

local function CreateTimerBar()
    if bar then
        return bar
    end

    bar = CreateFrame("Frame", "FlightTimerBar", UIParent, "BackdropTemplate")
    bar:SetSize(240, 26)
    bar:SetFrameStrata("MEDIUM")
    bar:SetClampedToScreen(true)
    bar:SetMovable(true)
    bar:EnableMouse(true)
    bar:RegisterForDrag("LeftButton")

    bar:SetBackdrop({
        bgFile = "Interface\\Buttons\\WHITE8x8",
        edgeFile = "Interface\\Buttons\\WHITE8x8",
        edgeSize = 1,
        insets = { left = 1, right = 1, top = 1, bottom = 1 },
    })
    bar:SetBackdropColor(0.06, 0.07, 0.10, 0.88)
    bar:SetBackdropBorderColor(0.32, 0.36, 0.44, 0.95)

    local status = CreateFrame("StatusBar", nil, bar)
    status:SetPoint("TOPLEFT", bar, "TOPLEFT", 2, -2)
    status:SetPoint("BOTTOMRIGHT", bar, "BOTTOMRIGHT", -2, 2)
    status:SetStatusBarTexture("Interface\\TargetingFrame\\UI-StatusBar")
    status:SetStatusBarColor(0.18, 0.56, 0.88, 0.95)
    status:SetMinMaxValues(0, 1)
    status:SetValue(1)
    bar.status = status

    local bgFill = status:CreateTexture(nil, "BACKGROUND")
    bgFill:SetAllPoints(status)
    bgFill:SetColorTexture(0.12, 0.14, 0.18, 0.75)

    local timeText = status:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    timeText:SetPoint("RIGHT", status, "RIGHT", -8, 0)
    timeText:SetJustifyH("RIGHT")
    bar.timeText = timeText

    local destText = status:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    destText:SetPoint("LEFT", status, "LEFT", 8, 0)
    destText:SetPoint("RIGHT", timeText, "LEFT", -8, 0)
    destText:SetJustifyH("LEFT")
    destText:SetWordWrap(false)
    bar.destText = destText

    bar:SetScript("OnDragStart", function(self)
        self:StartMoving()
    end)

    bar:SetScript("OnDragStop", function(self)
        self:StopMovingOrSizing()
        local point, _, relativePoint, x, y = self:GetPoint()
        if db then
            db.pos = {
                point = point,
                relativePoint = relativePoint,
                x = math.floor((x or 0) + 0.5),
                y = math.floor((y or 0) + 0.5),
            }
        end
    end)

    bar:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_BOTTOM")
        GameTooltip:AddLine("FlightTimer", 0.31, 0.76, 0.97)
        if activeFlight and activeFlight.srcFull and activeFlight.dstFull then
            local srcShort = NormalizeShortName(activeFlight.srcFull) or activeFlight.srcFull
            GameTooltip:AddLine(srcShort .. " -> " .. activeFlight.dstShort, 1, 1, 1)
        end
        GameTooltip:AddLine("Left-drag to move", 0.75, 0.75, 0.75)
        GameTooltip:Show()
    end)

    bar:SetScript("OnLeave", function()
        GameTooltip:Hide()
    end)

    ApplySavedPosition()
    bar:Hide()
    return bar
end

--------------------------------------------------------------------------------
-- Flight Lifecycle (Start / Update / End)
--------------------------------------------------------------------------------

local function EndFlight()
    if not activeFlight then
        return
    end

    local flight = activeFlight
    activeFlight = nil
    if db then
        db.activeFlight = nil
    end

    if bar then
        bar:Hide()
    end
    RefreshUpdateScript()

    if flight.isTest or flight.earlyLanding then
        return
    end

    local elapsed = GetTime() - flight.startTime
    if flight.srcFull and flight.dstFull and elapsed >= MIN_RECORD_SECONDS then
        local recorded = math.floor(elapsed + 0.5)
        local faction = GetFaction()
        local prevLearned = GetLearnedTime(faction, flight.srcFull, flight.dstFull)
        SaveLearnedTime(faction, flight.srcFull, flight.dstFull, recorded)

        if not prevLearned or flight.isEstimated or math.abs(prevLearned - recorded) >= 3 then
            local srcShort = NormalizeShortName(flight.srcFull) or flight.srcFull
            Print(string.format("Recorded %s -> %s (%s).", srcShort, flight.dstShort, FormatTooltipTime(recorded)))
        end
    end
end

local function BeginFlight(flightInfo)
    CreateTimerBar()

    activeFlight = {
        srcFull = flightInfo.srcFull,
        dstFull = flightInfo.dstFull,
        dstShort = flightInfo.dstShort or "In Flight",
        duration = flightInfo.duration,
        isEstimated = flightInfo.isEstimated or false,
        startTime = flightInfo.startTime or GetTime(),
        serverStartTime = flightInfo.serverStartTime or (GetServerTime and GetServerTime()) or time(),
        earlyLanding = false,
        isTest = flightInfo.isTest or false,
    }

    if not activeFlight.isTest and db then
        db.activeFlight = {
            srcFull = activeFlight.srcFull,
            dstFull = activeFlight.dstFull,
            dstShort = activeFlight.dstShort,
            duration = activeFlight.duration,
            isEstimated = activeFlight.isEstimated,
            serverStartTime = activeFlight.serverStartTime,
        }
    end

    bar.destText:SetText(activeFlight.dstShort)
    if activeFlight.duration and activeFlight.duration > 0 then
        bar.status:SetStatusBarColor(0.18, 0.56, 0.88, 0.95)
        bar.status:SetMinMaxValues(0, activeFlight.duration)
        bar.status:SetValue(activeFlight.duration)
    else
        bar.status:SetStatusBarColor(0.82, 0.58, 0.16, 0.95)
        bar.status:SetMinMaxValues(0, 1)
        bar.status:SetValue(1)
    end

    bar:Show()
    RefreshUpdateScript()
end

local function CheckFlightStart()
    if activeFlight and not activeFlight.isTest then
        return
    end
    if not UnitOnTaxi("player") then
        return
    end

    watchPendingUntil = 0
    local now = GetTime()

    if pendingFlight and (now - pendingFlight.clickedAt) <= (PENDING_TIMEOUT_SEC + 1) then
        local info = pendingFlight
        pendingFlight = nil
        BeginFlight(info)
        return
    end

    -- Fallback: try to recover from a /reload mid-flight
    if db and type(db.activeFlight) == "table" and db.activeFlight.serverStartTime then
        local nowServer = (GetServerTime and GetServerTime()) or time()
        local age = nowServer - db.activeFlight.serverStartTime
        if age >= 0 and age < MAX_SAVED_FLIGHT_AGE then
            BeginFlight({
                srcFull = db.activeFlight.srcFull,
                dstFull = db.activeFlight.dstFull,
                dstShort = db.activeFlight.dstShort,
                duration = db.activeFlight.duration,
                isEstimated = db.activeFlight.isEstimated,
                startTime = now - age,
                serverStartTime = db.activeFlight.serverStartTime,
            })
            return
        end
    end

    -- Generic fallback if addon was loaded mid-flight with no saved state
    BeginFlight({
        dstShort = "In Flight",
        duration = nil,
        isEstimated = false,
        startTime = now,
    })
end

local function UpdateFlightBar()
    if not activeFlight or not bar or not bar:IsShown() then
        return
    end

    local elapsed = GetTime() - activeFlight.startTime

    if activeFlight.isTest then
        local remaining = activeFlight.duration - elapsed
        if remaining <= 0 then
            EndFlight()
            return
        end
        bar.status:SetValue(remaining)
        bar.timeText:SetText(FormatBarTime(remaining))
        return
    end

    if not UnitOnTaxi("player") then
        EndFlight()
        return
    end

    if activeFlight.duration and activeFlight.duration > 0 then
        local remaining = activeFlight.duration - elapsed
        if remaining > 0 then
            bar.status:SetValue(remaining)
            local prefix = activeFlight.isEstimated and "~" or ""
            bar.timeText:SetText(prefix .. FormatBarTime(remaining))
        else
            bar.status:SetValue(0)
            bar.timeText:SetText("Landing...")
        end
    else
        bar.timeText:SetText("Rec " .. FormatBarTime(elapsed))
    end
end

--------------------------------------------------------------------------------
-- Slash Commands
--------------------------------------------------------------------------------

SLASH_FLIGHTTIMER1 = "/ft"
SLASH_FLIGHTTIMER2 = "/flighttimer"

SlashCmdList["FLIGHTTIMER"] = function(msg)
    local cmd = (msg or ""):lower():match("^%s*(%S*)")
    if cmd == "test" then
        BeginFlight({
            dstShort = "Test Flight (Drag Me)",
            duration = 15,
            isEstimated = false,
            isTest = true,
        })
        Print("Started 15s test timer. Drag the bar to reposition it.")
    elseif cmd == "reset" or cmd == "resetpos" then
        if db then
            db.pos = nil
        end
        ApplySavedPosition()
        Print("Timer bar position reset to default.")
    elseif cmd == "clear" then
        if db then
            db.times = {}
        end
        Print("Cleared all recorded flight times (built-in defaults remain).")
    else
        Print("Commands:")
        Print("  /ft test  - Preview the flight bar for 15s (drag to move)")
        Print("  /ft reset - Reset timer bar position")
        Print("  /ft clear - Clear your recorded flight times")
    end
end

--------------------------------------------------------------------------------
-- Events & Startup
--------------------------------------------------------------------------------

eventFrame = CreateFrame("Frame")
eventFrame:RegisterEvent("ADDON_LOADED")
eventFrame:RegisterEvent("PLAYER_ENTERING_WORLD")
eventFrame:RegisterEvent("TAXIMAP_OPENED")
eventFrame:RegisterEvent("TAXIMAP_CLOSED")
eventFrame:RegisterEvent("PLAYER_CONTROL_LOST")
eventFrame:RegisterEvent("PLAYER_CONTROL_GAINED")

eventFrame:SetScript("OnEvent", function(_, event, arg1)
    if event == "ADDON_LOADED" then
        if arg1 == addonName then
            EnsureDB()
            CreateTimerBar()

            if GameTooltip then
                GameTooltip:HookScript("OnTooltipCleared", function()
                    tooltipHandled = false
                end)
                GameTooltip:HookScript("OnHide", function()
                    tooltipHandled = false
                end)
            end

            if type(TakeTaxiNode) == "function" then
                hooksecurefunc("TakeTaxiNode", function(slotIndex)
                    RecordPendingFlight(slotIndex)
                end)
            end

            if type(TaxiRequestEarlyLanding) == "function" then
                hooksecurefunc("TaxiRequestEarlyLanding", function()
                    if activeFlight then
                        activeFlight.earlyLanding = true
                    end
                end)
            end

            TryInstallTaxiHooks()
            if IsAddOnLoadedSafe("Blizzard_FlightMap") then
                TryInstallTaxiHooks()
            end
        elseif arg1 == "Blizzard_FlightMap" then
            TryInstallTaxiHooks()
        end
    elseif event == "PLAYER_ENTERING_WORLD" then
        TryInstallTaxiHooks()
        if UnitOnTaxi("player") then
            CheckFlightStart()
        elseif activeFlight and not activeFlight.isTest then
            EndFlight()
        elseif db then
            db.activeFlight = nil
        end
    elseif event == "TAXIMAP_OPENED" then
        TryInstallTaxiHooks()
        HookExistingFlightMapPins()
        if C_Timer and C_Timer.After then
            C_Timer.After(0, HookExistingFlightMapPins)
        end
        CalibrateMapScale()
    elseif event == "TAXIMAP_CLOSED" then
        tooltipHandled = false
    elseif event == "PLAYER_CONTROL_LOST" then
        CheckFlightStart()
    elseif event == "PLAYER_CONTROL_GAINED" then
        if activeFlight and not activeFlight.isTest and not UnitOnTaxi("player") then
            EndFlight()
        end
    end
end)

OnUpdateHandler = function()
    if watchPendingUntil > 0 then
        if UnitOnTaxi("player") then
            CheckFlightStart()
        elseif GetTime() > watchPendingUntil then
            watchPendingUntil = 0
            pendingFlight = nil
            RefreshUpdateScript()
        end
    end

    if activeFlight then
        UpdateFlightBar()
    end
end
