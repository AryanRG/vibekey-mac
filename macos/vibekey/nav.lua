-- Modal Agent Navigator HUD for Vibe Key.
-- Closed by default (zero active eventtaps). Plain scroll & keys pass through
-- untouched when closed. Opens threads strictly via t3.openThread (no send/approve).
local M = {}

local MAX_VISIBLE_ROWS = 7
local DISCRETE_SCROLL_THRESHOLD = 1 -- one dial notch, one thread
local CONTINUOUS_SCROLL_THRESHOLD = 18.0
local RESIDUAL_SUPPRESS_SECONDS = 0.18
local CACHE_FRESH_SECONDS = 30

local KEY = {
    RETURN = 36,
    KP_ENTER = 76,
    TAB = 48,
    ESCAPE = 53,
    UP = 126,
    DOWN = 125,
    D = 2,
    N = 45,
    F16 = 106, -- AU05 mic, × and ✓ (receiver mapping)
    F17 = 64,
    F18 = 79,
}

local BADGE_COLORS = {
    needs_input = { hex = "#F59E0B", alpha = 1.0 },
    blocked = { hex = "#EF4444", alpha = 1.0 },
    waiting = { hex = "#14B8A6", alpha = 1.0 },
    finished = { hex = "#22C55E", alpha = 1.0 },
    running = { hex = "#3B82F6", alpha = 1.0 },
    other = { hex = "#94A3B8", alpha = 1.0 },
}

local function fallbackCompareThreadState(oldThread, freshThread)
    local oldLabel = (oldThread and (oldThread.statusLabel or oldThread.status)) or "Unknown"
    if freshThread == nil then
        return "vanished", { oldLabel = oldLabel, newLabel = "Removed", resolved = false }
    end
    if oldThread and oldThread.threadId and freshThread.threadId
        and oldThread.threadId ~= freshThread.threadId then
        return "vanished", { oldLabel = oldLabel, newLabel = "Thread ID mismatch", resolved = false }
    end
    local newLabel = freshThread.statusLabel or freshThread.status or "Unknown"
    local changed = (oldThread.waitingForInput == true) ~= (freshThread.waitingForInput == true)
        or (oldThread.blockedOnThreadWait == true) ~= (freshThread.blockedOnThreadWait == true)
        or (oldThread.status or "") ~= (freshThread.status or "")
        or (oldThread.settled == true) ~= (freshThread.settled == true)
        or (oldThread.archived == true) ~= (freshThread.archived == true)
        or oldLabel ~= newLabel
    if changed then
        return "changed", { oldLabel = oldLabel, newLabel = newLabel, resolved = false }
    end
    return "ok", { oldLabel = oldLabel, newLabel = newLabel, resolved = false }
end

local function truncate(s, maxLen)
    s = tostring(s or "")
    if #s <= maxLen then return s end
    return s:sub(1, math.max(1, maxLen - 1)) .. "…"
end

local function safeEventType(ev)
    if not ev then return nil end
    local ok, val = pcall(function() return ev:getType() end)
    return ok and val or nil
end

local function safeKeyCode(ev)
    if not ev then return nil end
    local ok, val = pcall(function() return ev:getKeyCode() end)
    return ok and val or nil
end

local function safeFlags(ev)
    if not ev then return {} end
    local ok, val = pcall(function() return ev:getFlags() end)
    if ok and type(val) == "table" then return val end
    return {}
end

local function safeIsRepeat(hs, ev)
    if not (ev and ev.getProperty and hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.properties) then
        return false
    end
    local prop = hs.eventtap.event.properties.keyboardEventAutorepeat
    if prop == nil then return false end
    local ok, val = pcall(function() return ev:getProperty(prop) end)
    return ok and val ~= nil and val ~= 0
end

local function safeScrollInfo(hs, ev)
    local isContinuous = false
    local delta = 0
    if not ev then return false, 0 end

    if ev.getProperty and hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.properties then
        local props = hs.eventtap.event.properties
        if props.scrollWheelEventIsContinuous ~= nil then
            local okC, valC = pcall(function() return ev:getProperty(props.scrollWheelEventIsContinuous) end)
            if okC and valC and valC ~= 0 then
                isContinuous = true
            end
        end
        local deltaProp = isContinuous and props.scrollWheelEventPointDeltaAxis1 or props.scrollWheelEventDeltaAxis1
        if deltaProp ~= nil then
            local okD, valD = pcall(function() return ev:getProperty(deltaProp) end)
            if okD and type(valD) == "number" then
                delta = valD
            end
        end
    end

    if delta == 0 and ev.getDeltaY then
        local ok, val = pcall(function() return ev:getDeltaY() end)
        if ok and type(val) == "number" then
            delta = val
        end
    end

    return isContinuous, delta
end

function M.new(hs, deps)
    deps = deps or {}
    local t3 = deps.t3
    local compareThreadState = (deps.t3Mod and deps.t3Mod.compareThreadState)
        or (t3 and t3.compareThreadState)
        or fallbackCompareThreadState
    local isBusyOrOtherModal = deps.isBusyOrOtherModal or function() return false end
    local openVoiceTarget = deps.openVoiceTarget or function() end
    local onStateChange = deps.onStateChange or function() end
    local notify = deps.notify or function() end
    local invertScroll = (deps.invertScroll == true)
    local nowFn = deps.now or function()
        if hs and hs.timer and hs.timer.secondsSinceEpoch then
            return hs.timer.secondsSinceEpoch()
        end
        return os.time()
    end

    local eventTypes = (hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.types) or {
        keyDown = 10,
        keyUp = 11,
        scrollWheel = 22,
    }
    local watcherEvents = (hs and hs.application and hs.application.watcher) or {
        activated = 5,
        deactivated = 6,
    }

    local state = {
        open = false,
        mode = "closed",
        filter = "allActive",
        classified = { all = {}, attention = {}, allActive = {} },
        selectedIndex = 1,
        scrollOffset = 0,
        warning = nil,
        pendingReconfirm = nil,
        error = nil,
        lastOpened = nil,
    }

    local opGen = 0
    local canvas = nil
    local tap = nil
    local appWatcher = nil
    local ownerBundleID = nil
    local scrollAccumDiscrete = 0
    local scrollAccumContinuous = 0
    local swallowKeyUpCodes = {}
    local residualSuppressUntil = {}
    local residualTimer = nil

    local function currentList()
        if not state.classified then return {} end
        local list = state.classified[state.filter]
        if type(list) ~= "table" then return {} end
        return list
    end

    local function clampSelection()
        local list = currentList()
        if #list == 0 then
            state.selectedIndex = 1
            state.scrollOffset = 0
            return
        end
        if state.selectedIndex < 1 then state.selectedIndex = 1 end
        if state.selectedIndex > #list then state.selectedIndex = #list end
        if state.selectedIndex - 1 < state.scrollOffset then
            state.scrollOffset = state.selectedIndex - 1
        elseif state.selectedIndex > state.scrollOffset + MAX_VISIBLE_ROWS then
            state.scrollOffset = state.selectedIndex - MAX_VISIBLE_ROWS
        end
        local maxOffset = math.max(0, #list - MAX_VISIBLE_ROWS)
        if state.scrollOffset > maxOffset then state.scrollOffset = maxOffset end
        if state.scrollOffset < 0 then state.scrollOffset = 0 end
    end

    local function selectedThread()
        local list = currentList()
        return list[state.selectedIndex]
    end

    local function emitState()
        pcall(onStateChange, state.mode, state.open)
    end

    local function destroyCanvas()
        if canvas then
            pcall(function() canvas:delete() end)
            canvas = nil
        end
    end

    local function render()
        if not state.open then
            destroyCanvas()
            return
        end
        if not (hs and hs.canvas and hs.canvas.new) then
            return
        end

        local list = currentList()
        local visibleCount = math.min(#list, MAX_VISIBLE_ROWS)
        local rowHeight = 46
        local headerHeight = 52
        local footerHeight = 40
        local warningHeight = state.warning and 42 or 0
        local bodyHeight = (visibleCount > 0) and (visibleCount * rowHeight) or 76
        local width = 700
        local height = headerHeight + warningHeight + bodyHeight + footerHeight + 12

        local frame = { x = 320, y = 200, w = width, h = height }
        if hs.screen and hs.screen.mainScreen then
            local ok, scr = pcall(hs.screen.mainScreen)
            if ok and scr and scr.frame then
                local sf = scr:frame()
                if sf then
                    frame.x = math.floor(sf.x + (sf.w - width) / 2)
                    frame.y = math.floor(sf.y + (sf.h - height) / 3)
                end
            end
        end

        if not canvas then
            local ok, c = pcall(hs.canvas.new, frame)
            if not ok or not c then return end
            canvas = c
            pcall(function() canvas:level(hs.canvas.windowLevels.overlay) end)
            pcall(function() canvas:behavior({ "canJoinAllSpaces", "stationary", "ignoresCycle" }) end)
            pcall(function() canvas:clickActivating(false) end)
        else
            pcall(function() canvas:frame(frame) end)
        end

        local elements = {}
        -- Background
        elements[#elements + 1] = {
            type = "rectangle",
            action = "strokeAndFill",
            roundedRectRadii = { xRadius = 14, yRadius = 14 },
            fillColor = { hex = "#0F141E", alpha = 0.94 },
            strokeColor = { hex = "#2B3648", alpha = 1.0 },
            strokeWidth = 1.2,
            frame = { x = 0, y = 0, w = width, h = height },
        }

        -- Header title
        elements[#elements + 1] = {
            type = "text",
            text = "THREADS",
            textSize = 12,
            textColor = { hex = "#94A3B8", alpha = 1.0 },
            frame = { x = 20, y = 16, w = 180, h = 24 },
        }

        -- Filter pill
        local filterLabel = (state.filter == "attention") and "Waiting on you" or "All open"
        local pillColor = (state.filter == "attention") and { hex = "#F59E0B", alpha = 0.22 } or { hex = "#3B82F6", alpha = 0.22 }
        local pillTextColor = (state.filter == "attention") and { hex = "#FBBF24", alpha = 1.0 } or { hex = "#60A5FA", alpha = 1.0 }
        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            roundedRectRadii = { xRadius = 8, yRadius = 8 },
            fillColor = pillColor,
            frame = { x = 168, y = 14, w = 132, h = 24 },
        }
        elements[#elements + 1] = {
            type = "text",
            text = filterLabel,
            textSize = 11,
            textAlignment = "center",
            textColor = pillTextColor,
            frame = { x = 168, y = 18, w = 132, h = 18 },
        }

        -- Count
        local countText = (state.mode == "loading") and "Loading…" or (tostring(#list) .. (#list == 1 and " thread" or " threads"))
        if state.mode == "confirming" then
            countText = "Verifying…"
        end
        elements[#elements + 1] = {
            type = "text",
            text = countText,
            textSize = 12,
            textAlignment = "right",
            textColor = { hex = "#CBD5E1", alpha = 0.85 },
            frame = { x = width - 160, y = 16, w = 140, h = 22 },
        }

        -- Divider
        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            fillColor = { hex = "#1E293B", alpha = 1.0 },
            frame = { x = 0, y = headerHeight - 1, w = width, h = 1 },
        }

        local yCursor = headerHeight + 4

        -- Inline warning banner
        if state.warning then
            local bg = (state.warning.level == "red") and { hex = "#7F1D1D", alpha = 0.85 } or { hex = "#78350F", alpha = 0.85 }
            local fg = (state.warning.level == "red") and { hex = "#FECACA", alpha = 1.0 } or { hex = "#FDE68A", alpha = 1.0 }
            elements[#elements + 1] = {
                type = "rectangle",
                action = "fill",
                roundedRectRadii = { xRadius = 8, yRadius = 8 },
                fillColor = bg,
                frame = { x = 16, y = yCursor + 2, w = width - 32, h = 34 },
            }
            elements[#elements + 1] = {
                type = "text",
                text = truncate(state.warning.text, 92),
                textSize = 12,
                textColor = fg,
                frame = { x = 28, y = yCursor + 10, w = width - 56, h = 22 },
            }
            yCursor = yCursor + warningHeight
        end

        -- Rows
        if visibleCount == 0 then
            local emptyMsg = "No matching threads"
            if state.mode == "loading" then
                emptyMsg = "Reading thread metadata…"
            elseif state.mode == "error" then
                emptyMsg = state.error or "Could not load threads"
            elseif state.filter == "attention" then
                emptyMsg = "Nothing is waiting on you · Tab for all open threads"
            end
            elements[#elements + 1] = {
                type = "text",
                text = emptyMsg,
                textSize = 13,
                textAlignment = "center",
                textColor = { hex = "#94A3B8", alpha = 1.0 },
                frame = { x = 24, y = yCursor + 26, w = width - 48, h = 26 },
            }
            yCursor = yCursor + bodyHeight
        else
            for i = 1, visibleCount do
                local idx = state.scrollOffset + i
                local t = list[idx]
                local isSelected = (idx == state.selectedIndex)
                local ry = yCursor + (i - 1) * rowHeight

                if isSelected then
                    elements[#elements + 1] = {
                        type = "rectangle",
                        action = "fill",
                        roundedRectRadii = { xRadius = 8, yRadius = 8 },
                        fillColor = { hex = "#1E293B", alpha = 0.95 },
                        frame = { x = 12, y = ry + 2, w = width - 24, h = rowHeight - 4 },
                    }
                end

                local projText = truncate(t.projectName or t.projectId or "", 20)
                local titleText = truncate(t.title or t.threadId or "", 46)
                local badgeColor = BADGE_COLORS[t.category] or BADGE_COLORS.other

                elements[#elements + 1] = {
                    type = "text",
                    text = projText,
                    textSize = 11,
                    textColor = { hex = "#94A3B8", alpha = 1.0 },
                    frame = { x = 24, y = ry + 14, w = 136, h = 20 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = titleText,
                    textSize = 13,
                    textColor = isSelected and { hex = "#F8FAFC", alpha = 1.0 } or { hex = "#CBD5E1", alpha = 1.0 },
                    frame = { x = 168, y = ry + 13, w = 380, h = 22 },
                }
                elements[#elements + 1] = {
                    type = "rectangle",
                    action = "fill",
                    roundedRectRadii = { xRadius = 7, yRadius = 7 },
                    fillColor = { hex = badgeColor.hex, alpha = 0.2 },
                    frame = { x = width - 134, y = ry + 12, w = 108, h = 22 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(t.statusLabel or "Idle", 14),
                    textSize = 11,
                    textAlignment = "center",
                    textColor = badgeColor,
                    frame = { x = width - 134, y = ry + 15, w = 108, h = 18 },
                }
            end
            yCursor = yCursor + bodyHeight
        end

        -- Footer
        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            fillColor = { hex = "#1E293B", alpha = 1.0 },
            frame = { x = 0, y = yCursor + 2, w = width, h = 1 },
        }
        elements[#elements + 1] = {
            type = "text",
            text = "Turn to browse · press the dial or ✓ to open · × back to chat",
            textSize = 11,
            textAlignment = "center",
            textColor = { hex = "#64748B", alpha = 1.0 },
            frame = { x = 16, y = yCursor + 12, w = width - 32, h = 20 },
        }

        pcall(function()
            canvas:replaceElements(elements)
            canvas:show()
        end)
    end

    local function stopResidualTimer()
        if residualTimer then
            pcall(function() residualTimer:stop() end)
            residualTimer = nil
        end
    end

    local function stopTap()
        if tap then
            pcall(function() tap:stop() end)
            tap = nil
        end
    end

    local function stopWatchers()
        stopResidualTimer()
        stopTap()
        residualSuppressUntil = {}
        if appWatcher then
            pcall(function() appWatcher:stop() end)
            appWatcher = nil
        end
    end

    local function armResidualSuppress(codes)
        stopResidualTimer()
        local now = nowFn()
        for code, expiry in pairs(residualSuppressUntil) do
            if now > expiry then
                residualSuppressUntil[code] = nil
            end
        end
        local added = false
        if type(codes) == "table" then
            local expiry = now + RESIDUAL_SUPPRESS_SECONDS
            for _, code in ipairs(codes) do
                if code ~= nil then
                    residualSuppressUntil[code] = expiry
                    added = true
                end
            end
        end
        if not added or not tap or not (hs and hs.timer and hs.timer.doAfter) then
            residualSuppressUntil = {}
            stopTap()
            return
        end
        residualTimer = hs.timer.doAfter(RESIDUAL_SUPPRESS_SECONDS, function()
            residualTimer = nil
            if not state.open then
                residualSuppressUntil = {}
                stopTap()
            else
                local tNow = nowFn()
                for code, expiry in pairs(residualSuppressUntil) do
                    if tNow > expiry then
                        residualSuppressUntil[code] = nil
                    end
                end
            end
        end)
    end

    local function consumeResidualKeyUp(ev)
        local evType = safeEventType(ev)
        if evType ~= eventTypes.keyUp then
            return false
        end
        local keyCode = safeKeyCode(ev)
        local expiry = keyCode ~= nil and residualSuppressUntil[keyCode] or nil
        if expiry == nil then
            return false
        end
        residualSuppressUntil[keyCode] = nil
        return nowFn() <= expiry
    end

    local function closeInternal(nextMode, suppressCodes)
        opGen = opGen + 1
        if appWatcher then
            pcall(function() appWatcher:stop() end)
            appWatcher = nil
        end
        destroyCanvas()
        state.open = false
        state.mode = nextMode or "closed"
        state.warning = nil
        state.pendingReconfirm = nil
        state.error = nil
        scrollAccumDiscrete = 0
        scrollAccumContinuous = 0
        swallowKeyUpCodes = {}
        ownerBundleID = nil
        if type(suppressCodes) == "table" and #suppressCodes > 0 then
            armResidualSuppress(suppressCodes)
        else
            stopResidualTimer()
            residualSuppressUntil = {}
            stopTap()
        end
        emitState()
    end

    local function cancel()
        if not state.open then return false end
        closeInternal("closed")
        return true
    end

    local function stepSelection(delta)
        local list = currentList()
        if #list == 0 then return false end
        local nextIdx = state.selectedIndex + delta
        if nextIdx < 1 then nextIdx = 1 end
        if nextIdx > #list then nextIdx = #list end
        if nextIdx ~= state.selectedIndex then
            state.selectedIndex = nextIdx
            state.warning = nil
            state.pendingReconfirm = nil
            clampSelection()
            render()
        end
        return true
    end

    local function selectIndex(i)
        local list = currentList()
        if #list == 0 then return false end
        local idx = math.max(1, math.min(#list, tonumber(i) or 1))
        if idx ~= state.selectedIndex then
            state.warning = nil
            state.pendingReconfirm = nil
        end
        state.selectedIndex = idx
        clampSelection()
        render()
        return true
    end

    local function toggleFilter()
        state.filter = (state.filter == "attention") and "allActive" or "attention"
        state.selectedIndex = 1
        state.scrollOffset = 0
        state.warning = nil
        state.pendingReconfirm = nil
        clampSelection()
        render()
        return state.filter
    end

    local function confirmSelected(triggerKeyCode)
        if not state.open then return false end
        if state.mode == "confirming" then return false end
        local selected = selectedThread()
        if not selected then return false end
        if not (t3 and t3.refreshThread) then
            state.warning = { text = "Cannot verify thread status (not opened)", level = "red" }
            render()
            return false
        end

        local gen = opGen
        state.mode = "confirming"
        emitState()
        render()

        t3.refreshThread(selected, function(fresh, err)
            if gen ~= opGen or not state.open then
                return
            end
            if err then
                state.mode = "browse"
                state.warning = {
                    text = "Could not verify thread status (" .. tostring(err) .. ") · not opened",
                    level = "red",
                }
                emitState()
                render()
                return
            end

            local cmp, info = compareThreadState(selected, fresh)
            if cmp == "vanished" then
                state.mode = "browse"
                state.pendingReconfirm = nil
                state.warning = {
                    text = "Thread no longer exists (not opened)",
                    level = "red",
                }
                emitState()
                render()
                return
            end

            if cmp == "changed" then
                local reconfirmed = state.pendingReconfirm
                    and state.pendingReconfirm.threadId == selected.threadId
                    and state.pendingReconfirm.newLabel == info.newLabel
                if not reconfirmed then
                    state.mode = "browse"
                    state.pendingReconfirm = {
                        threadId = selected.threadId,
                        newLabel = info.newLabel,
                    }
                    state.warning = {
                        text = "Status changed (" .. tostring(info.oldLabel) .. " → " .. tostring(info.newLabel) .. ") · press again to open",
                        level = "amber",
                    }
                    emitState()
                    render()
                    return
                end
            end

            local exitCodes = {}
            local seen = {}
            if triggerKeyCode ~= nil then
                seen[triggerKeyCode] = true
                exitCodes[#exitCodes + 1] = triggerKeyCode
            end
            for code in pairs(swallowKeyUpCodes) do
                if not seen[code] then
                    seen[code] = true
                    exitCodes[#exitCodes + 1] = code
                end
            end

            local target = fresh or selected
            state.lastOpened = target
            closeInternal("closed", exitCodes)
            local ok, openErr = t3.openThread(target)
            if not ok then
                notify("Could not open thread: " .. tostring(openErr or "unknown"))
            end
        end)

        return true
    end

    local function handleScroll(ev)
        if not state.open then return false end
        local isContinuous, delta = safeScrollInfo(hs, ev)
        if delta == 0 then return true end
        if invertScroll then delta = -delta end

        -- Positive delta scrolls up (previous row); negative delta scrolls down (next row).
        if isContinuous then
            scrollAccumContinuous = scrollAccumContinuous + delta
            if scrollAccumContinuous <= -CONTINUOUS_SCROLL_THRESHOLD then
                scrollAccumContinuous = 0
                stepSelection(1)
            elseif scrollAccumContinuous >= CONTINUOUS_SCROLL_THRESHOLD then
                scrollAccumContinuous = 0
                stepSelection(-1)
            end
        else
            scrollAccumDiscrete = scrollAccumDiscrete + delta
            if scrollAccumDiscrete <= -DISCRETE_SCROLL_THRESHOLD then
                scrollAccumDiscrete = 0
                stepSelection(1)
            elseif scrollAccumDiscrete >= DISCRETE_SCROLL_THRESHOLD then
                scrollAccumDiscrete = 0
                stepSelection(-1)
            end
        end

        return true
    end

    local function handleKey(ev)
        if not state.open then
            return consumeResidualKeyUp(ev)
        end
        local evType = safeEventType(ev)
        local keyCode = safeKeyCode(ev)
        local flags = safeFlags(ev)

        if evType == eventTypes.keyUp then
            if keyCode ~= nil and swallowKeyUpCodes[keyCode] then
                swallowKeyUpCodes[keyCode] = nil
                return true
            end
            return false
        end

        if evType ~= eventTypes.keyDown then
            return false
        end

        local isRepeat = safeIsRepeat(hs, ev)
        local hasCmd = flags.cmd == true
        local hasShift = flags.shift == true
        local hasAlt = flags.alt == true
        local hasCtrl = flags.ctrl == true

        -- Escape cancels cleanly.
        if keyCode == KEY.F18 then return false end -- the main tap turns ✓ into Return
        if keyCode == KEY.ESCAPE or keyCode == KEY.F17 then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                closeInternal("closed", { keyCode })
            end
            return true
        end

        -- The mic key (or Cmd+Shift+D) switches to Voice Target cleanly.
        if keyCode == KEY.F16
            or (keyCode == KEY.D and hasCmd and hasShift and not hasCtrl and not hasAlt) then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                closeInternal("closed", { keyCode })
                openVoiceTarget()
            end
            return true
        end

        -- Dial press (stored as Cmd+N) opens the selection, as in the app switcher.
        if keyCode == KEY.N and hasCmd and not hasShift and not hasCtrl and not hasAlt then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                confirmSelected(keyCode)
            end
            return true
        end

        -- Pass through other Command shortcuts (e.g. Cmd+Tab will trigger focus-loss cancel).
        if hasCmd then
            return false
        end

        if keyCode == KEY.UP then
            swallowKeyUpCodes[keyCode] = true
            stepSelection(-1)
            return true
        end
        if keyCode == KEY.DOWN then
            swallowKeyUpCodes[keyCode] = true
            stepSelection(1)
            return true
        end
        if keyCode == KEY.TAB then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                toggleFilter()
            end
            return true
        end
        if keyCode == KEY.RETURN or keyCode == KEY.KP_ENTER then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                confirmSelected(keyCode)
            end
            return true
        end

        -- Typing means you are back in the chat: close and let the key through.
        closeInternal("closed")
        return false
    end

    local function startWatchers()
        stopWatchers()
        if hs and hs.application and hs.application.frontmostApplication then
            local ok, app = pcall(hs.application.frontmostApplication)
            if ok and app and app.bundleID then
                ownerBundleID = app:bundleID()
            end
        end

        if hs and hs.eventtap and hs.eventtap.new then
            local ok, newTap = pcall(hs.eventtap.new, {
                eventTypes.scrollWheel,
                eventTypes.keyDown,
                eventTypes.keyUp,
            }, function(ev)
                if not state.open then
                    return consumeResidualKeyUp(ev)
                end
                local evType = safeEventType(ev)
                if evType == eventTypes.scrollWheel then
                    return handleScroll(ev)
                end
                return handleKey(ev)
            end)
            if ok and newTap then
                tap = newTap
                pcall(function() tap:start() end)
            end
        end

        if hs and hs.application and hs.application.watcher and hs.application.watcher.new then
            local ok, watcher = pcall(hs.application.watcher.new, function(_, eventType, appObj)
                if not state.open then return end
                local bid = nil
                if appObj and appObj.bundleID then
                    local bOk, bVal = pcall(function() return appObj:bundleID() end)
                    if bOk then bid = bVal end
                end
                if eventType == watcherEvents.activated and ownerBundleID and bid and bid ~= ownerBundleID then
                    cancel()
                elseif eventType == watcherEvents.deactivated and (not ownerBundleID or bid == ownerBundleID) then
                    cancel()
                end
            end)
            if ok and watcher then
                appWatcher = watcher
                pcall(function() appWatcher:start() end)
            end
        end
    end

    local function open(openOpts)
        openOpts = openOpts or {}
        if state.open then
            return true
        end

        local busy, reason = isBusyOrOtherModal()
        if busy then
            notify("Threads unavailable: " .. tostring(reason or "busy"))
            return false, reason or "busy"
        end

        opGen = opGen + 1
        local gen = opGen

        state.open = true
        state.mode = "loading"
        state.filter = openOpts.filter or "allActive"
        state.selectedIndex = 1
        state.scrollOffset = 0
        state.warning = nil
        state.pendingReconfirm = nil
        state.error = nil
        scrollAccumDiscrete = 0
        scrollAccumContinuous = 0
        swallowKeyUpCodes = {}

        local usedFreshCache = false
        if t3 and t3.getCached then
            local cached = t3.getCached()
            if cached and cached.classified then
                state.classified = cached.classified
                if type(cached.fetchedAt) == "number" and (nowFn() - cached.fetchedAt) <= CACHE_FRESH_SECONDS then
                    state.mode = "browse"
                    usedFreshCache = true
                end
                clampSelection()
            end
        end

        startWatchers()
        emitState()
        render()

        if not (t3 and t3.fetchAllThreads) then
            if not usedFreshCache then
                state.mode = "error"
                state.error = "T3 metadata client unavailable"
                emitState()
                render()
            end
            return true
        end

        t3.fetchAllThreads(function(classified, err)
            if gen ~= opGen or not state.open then
                return
            end
            if err then
                if not usedFreshCache then
                    state.mode = "error"
                    state.error = tostring(err)
                    emitState()
                    render()
                end
                return
            end
            if usedFreshCache and state.mode ~= "browse" then
                return
            end
            local prevThread = selectedThread()
            local prevThreadId = prevThread and prevThread.threadId or nil
            state.classified = classified or { all = {}, attention = {}, allActive = {} }
            state.mode = "browse"
            if prevThreadId then
                local list = currentList()
                for idx, item in ipairs(list) do
                    if item.threadId == prevThreadId then
                        state.selectedIndex = idx
                        break
                    end
                end
            end
            clampSelection()
            emitState()
            render()
        end)

        return true
    end

    local function isOpen()
        return state.open == true
    end

    local function getState()
        local list = currentList()
        return {
            open = state.open,
            mode = state.mode,
            filter = state.filter,
            count = #list,
            selectedIndex = state.selectedIndex,
            selected = selectedThread(),
            scrollOffset = state.scrollOffset,
            warning = state.warning,
            pendingReconfirm = state.pendingReconfirm,
            error = state.error,
            lastOpened = state.lastOpened,
            classified = state.classified,
        }
    end

    return {
        open = open,
        close = cancel,
        cancel = cancel,
        isOpen = isOpen,
        getState = getState,
        handleKey = handleKey,
        handleScroll = handleScroll,
        confirmSelected = confirmSelected,
        selectIndex = selectIndex,
        toggleFilter = toggleFilter,
    }
end

return M
