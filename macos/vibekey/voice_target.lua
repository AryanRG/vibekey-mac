-- Teams-guarded Voice Targeting module for Vibe Key.
-- Always runs guardBeforeSpeech before every speech check/capture attempt.
-- Enforces dedicated-AU05 on-device recognition via vk-speech and never prompts
-- for permissions silently. Never auto-opens, auto-sends, or guesses among
-- ambiguous matches.
local M = {}

local MAX_VISIBLE_ROWS = 6
local DISCRETE_SCROLL_THRESHOLD = 1.5
local CONTINUOUS_SCROLL_THRESHOLD = 18.0
local BLOCKED_NOTICE_SECONDS = 2.6
local RESIDUAL_SUPPRESS_SECONDS = 0.18
local CACHE_FRESH_SECONDS = 30

local KEY = {
    RETURN = 36,
    KP_ENTER = 76,
    ESCAPE = 53,
    BACKSPACE = 51,
    UP = 126,
    DOWN = 125,
    A = 0,
    R = 15,
    N = 45,
}

local BADGE_COLORS = {
    needs_input = { hex = "#F59E0B", alpha = 1.0 },
    blocked = { hex = "#EF4444", alpha = 1.0 },
    waiting = { hex = "#14B8A6", alpha = 1.0 },
    finished = { hex = "#22C55E", alpha = 1.0 },
    running = { hex = "#3B82F6", alpha = 1.0 },
    other = { hex = "#94A3B8", alpha = 1.0 },
}

local REASON_LABELS = {
    speech_permission_required = "Speech Recognition permission not granted",
    audio_permission_required = "Microphone permission not granted",
    permission_denied = "Microphone or Speech permission denied in System Settings",
    missing_usage_descriptions = "Speech helper missing macOS Mic/Speech Info.plist usage descriptions (rebuild VibeKeySpeech.app)",
    au05_mic_absent = "Dedicated AU05 microphone not detected. Reconnect AU05 or use manual filter below",
    au05_mic_ambiguous = "Multiple AU05 microphones detected. Disconnect extras or use manual filter below",
    au05_mic_changed = "Dedicated AU05 microphone changed during capture. Reconnect AU05 and retry",
    au05_bind_failed = "Could not bind input to dedicated AU05 microphone. Check Audio MIDI Setup or use manual filter",
    on_device_unavailable = "On-device speech recognition is unavailable for this Mac",
    helper_missing = "On-device speech helper (vk-speech) is not installed",
    check_failed = "Could not inspect on-device speech status",
    no_speech = "No speech heard",
    cancelled = "Voice capture cancelled",
}

local function defaultExpandPath(path)
    if type(path) ~= "string" then return path end
    if path:sub(1, 2) == "~/" then
        local home = os.getenv("HOME") or ""
        return home .. path:sub(2)
    end
    return path
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function truncate(s, maxLen)
    s = tostring(s or "")
    if #s <= maxLen then return s end
    return s:sub(1, math.max(1, maxLen - 1)) .. "…"
end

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

local function fallbackMatchThreadsByQuery(query, threads)
    local q = trim(tostring(query or "")):lower()
    if q == "" then
        return { kind = "empty", query = tostring(query or ""), normalized = "", matches = {}, top = nil }
    end
    local matches = {}
    for _, t in ipairs(threads or {}) do
        local title = tostring(t.title or ""):lower()
        local proj = tostring(t.projectName or ""):lower()
        if title == q then
            matches[#matches + 1] = { thread = t, score = 1000, reason = "exact_title" }
        elseif title:find(q, 1, true) or proj:find(q, 1, true) then
            matches[#matches + 1] = { thread = t, score = 600, reason = "substring" }
        end
    end
    table.sort(matches, function(a, b) return a.score > b.score end)
    if #matches == 0 then
        return { kind = "none", query = tostring(query or ""), normalized = q, matches = {}, top = nil }
    end
    if #matches >= 2 and (matches[1].score - matches[2].score) < 60 then
        return { kind = "ambiguous", query = tostring(query or ""), normalized = q, matches = matches, top = matches[1] }
    end
    return { kind = "single", query = tostring(query or ""), normalized = q, matches = matches, top = matches[1] }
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

local function safeCharacters(ev)
    if not (ev and ev.getCharacters) then return "" end
    local ok, val = pcall(function() return ev:getCharacters() end)
    return (ok and type(val) == "string") and val or ""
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
    local expandPath = deps.expandPath or defaultExpandPath
    local speechBin = expandPath(deps.speechBin or "")
    local matchThreadsByQuery = (deps.t3Mod and deps.t3Mod.matchThreadsByQuery)
        or (t3 and t3.matchThreadsByQuery)
        or fallbackMatchThreadsByQuery
    local compareThreadState = (deps.t3Mod and deps.t3Mod.compareThreadState)
        or (t3 and t3.compareThreadState)
        or fallbackCompareThreadState

    local guardBeforeSpeech = deps.guardBeforeSpeech or function(_, onBlocked)
        onBlocked("guard_missing")
    end
    local startTeamsMonitor = deps.startTeamsMonitor or function() end
    local stopTeamsMonitor = deps.stopTeamsMonitor or function() end
    local verifyTeamsSafe = deps.verifyTeamsSafe
    local isBusyOrOtherModal = deps.isBusyOrOtherModal or function() return false end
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
        transcript = "",
        manualQuery = "",
        guardPassed = false,
        teamsMonitorActive = false,
        speechStatus = nil,
        unavailableReason = nil,
        matches = {},
        selectedIndex = 1,
        warning = nil,
        pendingReconfirm = nil,
        lastOpened = nil,
    }

    local opGen = 0
    local activeSpeechTask = nil
    local closeTimer = nil
    local canvas = nil
    local tap = nil
    local appWatcher = nil
    local ownerBundleID = nil
    local scrollAccumDiscrete = 0
    local scrollAccumContinuous = 0
    local swallowKeyUpCodes = {}
    local residualSuppressUntil = {}
    local residualTimer = nil

    local function emitState()
        pcall(onStateChange, state.mode, state.open)
    end

    local function stopCloseTimer()
        if closeTimer then
            pcall(function() closeTimer:stop() end)
            closeTimer = nil
        end
    end

    local function stopSpeechTask()
        if activeSpeechTask then
            pcall(function() activeSpeechTask:terminate() end)
            activeSpeechTask = nil
        end
    end

    local function stopMonitor()
        if state.teamsMonitorActive then
            state.teamsMonitorActive = false
            pcall(stopTeamsMonitor)
        end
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

    local function destroyCanvas()
        if canvas then
            pcall(function() canvas:delete() end)
            canvas = nil
        end
    end

    local function selectedCandidate()
        local entry = state.matches[state.selectedIndex]
        if type(entry) ~= "table" then return nil end
        return entry.thread or entry
    end

    local function closeInternal(suppressCodes)
        opGen = opGen + 1
        stopCloseTimer()
        stopSpeechTask()
        stopMonitor()
        if appWatcher then
            pcall(function() appWatcher:stop() end)
            appWatcher = nil
        end
        destroyCanvas()
        state.open = false
        state.mode = "closed"
        state.guardPassed = false
        state.transcript = ""
        state.manualQuery = ""
        state.speechStatus = nil
        state.unavailableReason = nil
        state.matches = {}
        state.selectedIndex = 1
        state.warning = nil
        state.pendingReconfirm = nil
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
        closeInternal()
        return true
    end

    local function render()
        if not state.open then
            destroyCanvas()
            return
        end
        if not (hs and hs.canvas and hs.canvas.new) then
            return
        end

        local width = 660
        local height = 220
        if state.mode == "disambiguate" then
            local count = math.min(#state.matches, MAX_VISIBLE_ROWS)
            height = 140 + math.max(1, count) * 44 + (state.warning and 40 or 0)
        elseif state.mode == "confirm_single" then
            height = 230 + (state.warning and 40 or 0)
        elseif state.mode == "speech_unavailable" or state.mode == "manual_input" then
            height = 248
        end

        local frame = { x = 340, y = 210, w = width, h = height }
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
        local borderHex = (state.mode == "guard_blocked") and "#EF4444"
            or (state.mode == "listening" and "#14B8A6" or "#2B3648")
        elements[#elements + 1] = {
            type = "rectangle",
            action = "strokeAndFill",
            roundedRectRadii = { xRadius = 14, yRadius = 14 },
            fillColor = { hex = "#0F141E", alpha = 0.95 },
            strokeColor = { hex = borderHex, alpha = 1.0 },
            strokeWidth = 1.4,
            frame = { x = 0, y = 0, w = width, h = height },
        }

        elements[#elements + 1] = {
            type = "text",
            text = "VOICE TARGET",
            textSize = 12,
            textColor = { hex = "#94A3B8", alpha = 1.0 },
            frame = { x = 22, y = 16, w = 160, h = 22 },
        }

        local badgeText = "ON-DEVICE"
        local badgeHex = "#14B8A6"
        if state.mode == "guarding" then
            badgeText = "TEAMS GUARD"
            badgeHex = "#F59E0B"
        elseif state.mode == "guard_blocked" then
            badgeText = "BLOCKED"
            badgeHex = "#EF4444"
        elseif state.mode == "speech_unavailable" or state.mode == "manual_input" then
            badgeText = "FALLBACK"
            badgeHex = "#F59E0B"
        elseif state.mode == "authorizing" then
            badgeText = "PERMISSION"
            badgeHex = "#3B82F6"
        end
        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            roundedRectRadii = { xRadius = 7, yRadius = 7 },
            fillColor = { hex = badgeHex, alpha = 0.22 },
            frame = { x = width - 138, y = 14, w = 114, h = 22 },
        }
        elements[#elements + 1] = {
            type = "text",
            text = badgeText,
            textSize = 11,
            textAlignment = "center",
            textColor = { hex = badgeHex, alpha = 1.0 },
            frame = { x = width - 138, y = 17, w = 114, h = 18 },
        }

        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            fillColor = { hex = "#1E293B", alpha = 1.0 },
            frame = { x = 0, y = 48, w = width, h = 1 },
        }

        local y = 62
        local footerText = "[Esc] Cancel"

        if state.mode == "guarding" then
            elements[#elements + 1] = {
                type = "text",
                text = "Checking Teams mute before speech…",
                textSize = 16,
                textAlignment = "center",
                textColor = { hex = "#F8FAFC", alpha = 1.0 },
                frame = { x = 24, y = y + 28, w = width - 48, h = 30 },
            }
        elseif state.mode == "guard_blocked" then
            elements[#elements + 1] = {
                type = "text",
                text = "Don't speak · couldn't verify Teams mute",
                textSize = 16,
                textAlignment = "center",
                textColor = { hex = "#FCA5A5", alpha = 1.0 },
                frame = { x = 24, y = y + 22, w = width - 48, h = 30 },
            }
            if state.unavailableReason and state.unavailableReason ~= "" then
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(state.unavailableReason, 76),
                    textSize = 12,
                    textAlignment = "center",
                    textColor = { hex = "#94A3B8", alpha = 1.0 },
                    frame = { x = 24, y = y + 58, w = width - 48, h = 22 },
                }
            end
        elseif state.mode == "listening" then
            elements[#elements + 1] = {
                type = "text",
                text = "Teams safe · Speak thread name… (on-device)",
                textSize = 16,
                textAlignment = "center",
                textColor = { hex = "#5EEAD4", alpha = 1.0 },
                frame = { x = 24, y = y + 28, w = width - 48, h = 30 },
            }
            footerText = "Listening locally · [Esc] Cancel"
        elseif state.mode == "authorizing" then
            elements[#elements + 1] = {
                type = "text",
                text = "Waiting for macOS Speech & Mic permission…",
                textSize = 15,
                textAlignment = "center",
                textColor = { hex = "#CBD5E1", alpha = 1.0 },
                frame = { x = 24, y = y + 28, w = width - 48, h = 28 },
            }
        elseif state.mode == "matching" then
            elements[#elements + 1] = {
                type = "text",
                text = "Matching \"" .. truncate(state.transcript, 48) .. "\"…",
                textSize = 15,
                textAlignment = "center",
                textColor = { hex = "#CBD5E1", alpha = 1.0 },
                frame = { x = 24, y = y + 28, w = width - 48, h = 28 },
            }
        elseif state.mode == "speech_unavailable" or state.mode == "manual_input" then
            local reasonText = REASON_LABELS[state.unavailableReason] or tostring(state.unavailableReason or "Speech unavailable")
            elements[#elements + 1] = {
                type = "text",
                text = "On-device speech unavailable: " .. reasonText,
                textSize = 13,
                textColor = { hex = "#FDE68A", alpha = 1.0 },
                frame = { x = 24, y = y, w = width - 48, h = 24 },
            }
            elements[#elements + 1] = {
                type = "text",
                text = "Fallback: manual filter (speech unavailable/unauthorized)",
                textSize = 11,
                textColor = { hex = "#94A3B8", alpha = 1.0 },
                frame = { x = 24, y = y + 28, w = width - 48, h = 20 },
            }
            elements[#elements + 1] = {
                type = "rectangle",
                action = "strokeAndFill",
                roundedRectRadii = { xRadius = 8, yRadius = 8 },
                fillColor = { hex = "#111827", alpha = 1.0 },
                strokeColor = { hex = "#334155", alpha = 1.0 },
                strokeWidth = 1.2,
                frame = { x = 24, y = y + 52, w = width - 48, h = 38 },
            }
            local inputDisplay = state.manualQuery ~= "" and state.manualQuery or "Type thread name to filter…"
            elements[#elements + 1] = {
                type = "text",
                text = truncate(inputDisplay, 64),
                textSize = 14,
                textColor = state.manualQuery ~= "" and { hex = "#F8FAFC", alpha = 1.0 } or { hex = "#64748B", alpha = 1.0 },
                frame = { x = 36, y = y + 61, w = width - 72, h = 22 },
            }
            elements[#elements + 1] = {
                type = "text",
                text = "[A] Authorize On-Device Speech (AU05 mic) · or type below to filter",
                textSize = 12,
                textColor = { hex = "#CBD5E1", alpha = 0.9 },
                frame = { x = 24, y = y + 102, w = width - 48, h = 22 },
            }
            footerText = "[Enter] Match · [A] Authorize · [Esc] Cancel"
        elseif state.mode == "confirm_single" or (state.mode == "confirming" and #state.matches == 1) then
            local cand = selectedCandidate()
            elements[#elements + 1] = {
                type = "text",
                text = "Heard: \"" .. truncate(state.transcript, 56) .. "\"",
                textSize = 12,
                textColor = { hex = "#94A3B8", alpha = 1.0 },
                frame = { x = 24, y = y, w = width - 48, h = 20 },
            }
            if state.warning then
                local bg = (state.warning.level == "red") and { hex = "#7F1D1D", alpha = 0.85 } or { hex = "#78350F", alpha = 0.85 }
                local fg = (state.warning.level == "red") and { hex = "#FECACA", alpha = 1.0 } or { hex = "#FDE68A", alpha = 1.0 }
                elements[#elements + 1] = {
                    type = "rectangle",
                    action = "fill",
                    roundedRectRadii = { xRadius = 8, yRadius = 8 },
                    fillColor = bg,
                    frame = { x = 24, y = y + 24, w = width - 48, h = 34 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(state.warning.text, 84),
                    textSize = 12,
                    textColor = fg,
                    frame = { x = 34, y = y + 32, w = width - 68, h = 20 },
                }
                y = y + 40
            end
            if cand then
                local badgeColor = BADGE_COLORS[cand.category] or BADGE_COLORS.other
                elements[#elements + 1] = {
                    type = "rectangle",
                    action = "fill",
                    roundedRectRadii = { xRadius = 10, yRadius = 10 },
                    fillColor = { hex = "#1E293B", alpha = 0.95 },
                    frame = { x = 24, y = y + 30, w = width - 48, h = 68 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(cand.projectName or cand.projectId or "", 40),
                    textSize = 12,
                    textColor = { hex = "#94A3B8", alpha = 1.0 },
                    frame = { x = 40, y = y + 42, w = 420, h = 18 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(cand.title or cand.threadId or "", 46),
                    textSize = 16,
                    textColor = { hex = "#F8FAFC", alpha = 1.0 },
                    frame = { x = 40, y = y + 64, w = 440, h = 24 },
                }
                elements[#elements + 1] = {
                    type = "rectangle",
                    action = "fill",
                    roundedRectRadii = { xRadius = 7, yRadius = 7 },
                    fillColor = { hex = badgeColor.hex, alpha = 0.2 },
                    frame = { x = width - 150, y = y + 53, w = 108, h = 24 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(cand.statusLabel or "Idle", 14),
                    textSize = 11,
                    textAlignment = "center",
                    textColor = badgeColor,
                    frame = { x = width - 150, y = y + 57, w = 108, h = 18 },
                }
            end
            footerText = "[Enter] Open (no send) · [R] Retry · [Esc] Cancel"
        elseif state.mode == "disambiguate" or (state.mode == "confirming" and #state.matches > 1) then
            elements[#elements + 1] = {
                type = "text",
                text = "Multiple matches for \"" .. truncate(state.transcript, 44) .. "\" · choose one:",
                textSize = 12,
                textColor = { hex = "#FDE68A", alpha = 1.0 },
                frame = { x = 24, y = y, w = width - 48, h = 20 },
            }
            local ry = y + 26
            if state.warning then
                local bg = (state.warning.level == "red") and { hex = "#7F1D1D", alpha = 0.85 } or { hex = "#78350F", alpha = 0.85 }
                local fg = (state.warning.level == "red") and { hex = "#FECACA", alpha = 1.0 } or { hex = "#FDE68A", alpha = 1.0 }
                elements[#elements + 1] = {
                    type = "rectangle",
                    action = "fill",
                    roundedRectRadii = { xRadius = 8, yRadius = 8 },
                    fillColor = bg,
                    frame = { x = 24, y = ry, w = width - 48, h = 34 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(state.warning.text, 84),
                    textSize = 12,
                    textColor = fg,
                    frame = { x = 34, y = ry + 8, w = width - 68, h = 20 },
                }
                ry = ry + 40
            end
            local count = math.min(#state.matches, MAX_VISIBLE_ROWS)
            for i = 1, count do
                local t = state.matches[i].thread or state.matches[i]
                local isSel = (i == state.selectedIndex)
                local badgeColor = BADGE_COLORS[t.category] or BADGE_COLORS.other
                if isSel then
                    elements[#elements + 1] = {
                        type = "rectangle",
                        action = "fill",
                        roundedRectRadii = { xRadius = 8, yRadius = 8 },
                        fillColor = { hex = "#1E293B", alpha = 0.95 },
                        frame = { x = 16, y = ry, w = width - 32, h = 40 },
                    }
                end
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(t.projectName or t.projectId or "", 18),
                    textSize = 11,
                    textColor = { hex = "#94A3B8", alpha = 1.0 },
                    frame = { x = 28, y = ry + 12, w = 130, h = 18 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(t.title or t.threadId or "", 42),
                    textSize = 13,
                    textColor = isSel and { hex = "#F8FAFC", alpha = 1.0 } or { hex = "#CBD5E1", alpha = 1.0 },
                    frame = { x = 164, y = ry + 11, w = 350, h = 20 },
                }
                elements[#elements + 1] = {
                    type = "text",
                    text = truncate(t.statusLabel or "Idle", 14),
                    textSize = 11,
                    textAlignment = "right",
                    textColor = badgeColor,
                    frame = { x = width - 134, y = ry + 12, w = 104, h = 18 },
                }
                ry = ry + 44
            end
            footerText = "Dial / ↑↓ Choose · [Enter] Open (no send) · [R] Retry · [Esc] Cancel"
        elseif state.mode == "no_match" then
            elements[#elements + 1] = {
                type = "text",
                text = "No matching thread for '" .. truncate(state.transcript, 46) .. "'",
                textSize = 15,
                textAlignment = "center",
                textColor = { hex = "#CBD5E1", alpha = 1.0 },
                frame = { x = 24, y = y + 28, w = width - 48, h = 28 },
            }
            footerText = "[R] Retry · [Esc] Cancel"
        end

        elements[#elements + 1] = {
            type = "rectangle",
            action = "fill",
            fillColor = { hex = "#1E293B", alpha = 1.0 },
            frame = { x = 0, y = height - 38, w = width, h = 1 },
        }
        elements[#elements + 1] = {
            type = "text",
            text = footerText,
            textSize = 11,
            textAlignment = "center",
            textColor = { hex = "#64748B", alpha = 1.0 },
            frame = { x = 16, y = height - 27, w = width - 32, h = 18 },
        }

        pcall(function()
            canvas:replaceElements(elements)
            canvas:show()
        end)
    end

    local function decodeJSON(raw)
        local trimmed = trim(raw)
        if trimmed == "" then return nil, "empty_output" end
        if not (hs and hs.json and hs.json.decode) then
            return nil, "hs_json_unavailable"
        end
        local ok, decoded = pcall(hs.json.decode, trimmed)
        if not ok or type(decoded) ~= "table" then
            return nil, "json_decode_failed"
        end
        return decoded, nil
    end

    local function helperExists()
        if speechBin == "" then return false end
        if hs and hs.fs and hs.fs.attributes then
            local ok, attr = pcall(hs.fs.attributes, speechBin)
            return ok and type(attr) == "table"
        end
        return true
    end

    local function runSpeechCheck(cb)
        if deps.speechCheck then
            deps.speechCheck(cb)
            return
        end
        if not helperExists() then
            cb({ available = false, onDevice = false, reason = "helper_missing" })
            return
        end
        if not (hs and hs.task and hs.task.new) then
            cb({ available = false, onDevice = false, reason = "check_failed" })
            return
        end
        local gen = opGen
        local ok, task = pcall(hs.task.new, speechBin, function(_, stdout)
            activeSpeechTask = nil
            if gen ~= opGen or not state.open then return end
            local decoded = decodeJSON(stdout)
            if not decoded then
                cb({ available = false, onDevice = false, reason = "check_failed" })
                return
            end
            cb(decoded)
        end, { "check" })
        if not ok or not task then
            cb({ available = false, onDevice = false, reason = "check_failed" })
            return
        end
        activeSpeechTask = task
        if not task:start() then
            activeSpeechTask = nil
            cb({ available = false, onDevice = false, reason = "check_failed" })
        end
    end

    local function runSpeechAuthorize(cb)
        if deps.speechAuthorize then
            deps.speechAuthorize(cb)
            return
        end
        if not helperExists() then
            cb({ available = false, onDevice = false, reason = "helper_missing" })
            return
        end
        if not (hs and hs.task and hs.task.new) then
            cb({ available = false, onDevice = false, reason = "check_failed" })
            return
        end
        local gen = opGen
        local ok, task = pcall(hs.task.new, speechBin, function(_, stdout)
            activeSpeechTask = nil
            if gen ~= opGen or not state.open then return end
            local decoded = decodeJSON(stdout)
            if not decoded then
                cb({ available = false, onDevice = false, reason = "check_failed" })
                return
            end
            cb(decoded)
        end, { "authorize" })
        if not ok or not task then
            cb({ available = false, onDevice = false, reason = "check_failed" })
            return
        end
        activeSpeechTask = task
        if not task:start() then
            activeSpeechTask = nil
            cb({ available = false, onDevice = false, reason = "check_failed" })
        end
    end

    local function runSpeechListen(locale, expectedUid, cb)
        local listenOpts = {
            timeout = 5,
            silence = 1.2,
            locale = (type(locale) == "string" and locale ~= "") and locale or "auto",
            expectedUid = (type(expectedUid) == "string" and expectedUid ~= "") and expectedUid or nil,
        }
        if deps.speechListen then
            deps.speechListen(listenOpts, cb)
            return
        end
        if not helperExists() then
            cb({ ok = false, error = "helper_missing", code = "helper_missing" })
            return
        end
        if not (hs and hs.task and hs.task.new) then
            cb({ ok = false, error = "listen_failed", code = "listen_failed" })
            return
        end
        local gen = opGen
        local args = {
            "listen",
            "--timeout", tostring(listenOpts.timeout),
            "--silence", tostring(listenOpts.silence),
            "--locale", listenOpts.locale,
        }
        if listenOpts.expectedUid then
            args[#args + 1] = "--expected-uid"
            args[#args + 1] = listenOpts.expectedUid
        end
        local ok, task = pcall(hs.task.new, speechBin, function(_, stdout)
            activeSpeechTask = nil
            if gen ~= opGen or not state.open then return end
            local decoded = decodeJSON(stdout)
            if not decoded then
                cb({ ok = false, error = "listen_failed", code = "listen_failed" })
                return
            end
            cb(decoded)
        end, args)
        if not ok or not task then
            cb({ ok = false, error = "listen_failed", code = "listen_failed" })
            return
        end
        activeSpeechTask = task
        if not task:start() then
            activeSpeechTask = nil
            cb({ ok = false, error = "listen_failed", code = "listen_failed" })
        end
    end

    local function applyMatchResult(transcript, threads)
        local res = matchThreadsByQuery(transcript, threads)
        state.warning = nil
        state.pendingReconfirm = nil
        state.selectedIndex = 1
        state.matches = res.matches or {}

        if res.kind == "single" then
            state.mode = "confirm_single"
        elseif res.kind == "ambiguous" then
            state.mode = "disambiguate"
        else
            state.mode = "no_match"
        end
        emitState()
        render()
    end

    local function handleTranscript(text)
        if not state.open then return false end
        local transcript = trim(tostring(text or ""))
        state.transcript = transcript
        state.warning = nil
        state.pendingReconfirm = nil

        if transcript == "" then
            state.matches = {}
            state.mode = "no_match"
            emitState()
            render()
            return true
        end

        local cached = (t3 and t3.getCached and t3.getCached()) or nil
        if cached and cached.classified
            and type(cached.fetchedAt) == "number"
            and (nowFn() - cached.fetchedAt) <= CACHE_FRESH_SECONDS then
            local pool = cached.classified.all or cached.classified.allActive or {}
            applyMatchResult(transcript, pool)
            return true
        end

        local gen = opGen
        state.mode = "matching"
        emitState()
        render()

        if t3 and t3.fetchAllThreads then
            t3.fetchAllThreads(function(classified, err)
                if gen ~= opGen or not state.open then return end
                if err then
                    local fallbackCached = (t3.getCached and t3.getCached()) or nil
                    local fallbackList = (fallbackCached and fallbackCached.classified and fallbackCached.classified.all) or {}
                    if #fallbackList > 0 then
                        applyMatchResult(transcript, fallbackList)
                    else
                        state.matches = {}
                        state.mode = "no_match"
                        state.unavailableReason = tostring(err)
                        emitState()
                        render()
                    end
                    return
                end
                local pool = (classified and (classified.all or classified.allActive)) or {}
                applyMatchResult(transcript, pool)
            end)
        else
            local fallbackCached = (t3 and t3.getCached and t3.getCached()) or nil
            local pool = (fallbackCached and fallbackCached.classified and fallbackCached.classified.all) or {}
            applyMatchResult(transcript, pool)
        end
        return true
    end

    local UNAVAILABLE_CODES = {
        speech_permission_required = true,
        audio_permission_required = true,
        permission_denied = true,
        missing_usage_descriptions = true,
        au05_mic_absent = true,
        au05_mic_ambiguous = true,
        au05_mic_changed = true,
        au05_bind_failed = true,
        on_device_unavailable = true,
        helper_missing = true,
    }

    local function runGuardedCapture()
        if not state.open then return end
        opGen = opGen + 1
        local gen = opGen
        stopCloseTimer()
        stopSpeechTask()
        stopMonitor()

        state.mode = "guarding"
        state.guardPassed = false
        state.unavailableReason = nil
        emitState()
        render()

        guardBeforeSpeech(function()
            if gen ~= opGen or not state.open then return end
            state.guardPassed = true
            runSpeechCheck(function(status)
                if gen ~= opGen or not state.open then return end
                state.speechStatus = status
                if status and status.au05InputAmbiguous == true then
                    state.unavailableReason = "au05_mic_ambiguous"
                    state.mode = "speech_unavailable"
                    emitState()
                    render()
                    return
                end
                if status and status.au05InputPresent == false then
                    state.unavailableReason = "au05_mic_absent"
                    state.mode = "speech_unavailable"
                    emitState()
                    render()
                    return
                end
                if not (status and status.available == true and status.onDevice == true) then
                    state.unavailableReason = (status and status.reason) or "check_failed"
                    state.mode = "speech_unavailable"
                    emitState()
                    render()
                    return
                end

                if type(verifyTeamsSafe) == "function" then
                    local okCall, safe, unsafeReason = pcall(verifyTeamsSafe)
                    if not okCall or safe ~= true then
                        stopMonitor()
                        state.guardPassed = false
                        state.mode = "guard_blocked"
                        state.unavailableReason = unsafeReason and tostring(unsafeReason) or "teams_unverified"
                        notify("Don't speak · couldn't verify Teams mute")
                        emitState()
                        render()
                        if hs and hs.timer and hs.timer.doAfter then
                            stopCloseTimer()
                            closeTimer = hs.timer.doAfter(BLOCKED_NOTICE_SECONDS, function()
                                if gen ~= opGen then return end
                                closeInternal()
                            end)
                        end
                        return
                    end
                end

                state.teamsMonitorActive = true
                pcall(startTeamsMonitor, function(unsafeReason)
                    if gen ~= opGen or not state.open then return end
                    notify("Voice Target canceled · Teams mute lost" .. (unsafeReason and (": " .. tostring(unsafeReason)) or ""))
                    closeInternal()
                end, { ownInputUid = status.au05InputUid })
                if gen ~= opGen or not state.open then return end

                if t3 and t3.fetchAllThreads then
                    pcall(t3.fetchAllThreads, function() end)
                end

                state.mode = "listening"
                state.unavailableReason = nil
                emitState()
                render()

                runSpeechListen(status.locale, status.au05InputUid, function(res)
                    if gen ~= opGen or not state.open then return end
                    stopMonitor()
                    if res and res.ok == true and trim(res.transcript or "") ~= "" then
                        handleTranscript(res.transcript)
                    elseif res and UNAVAILABLE_CODES[res.code] then
                        state.unavailableReason = res.code
                        state.mode = "speech_unavailable"
                        emitState()
                        render()
                    else
                        state.transcript = ""
                        state.matches = {}
                        state.mode = "no_match"
                        emitState()
                        render()
                    end
                end)
            end)
        end, function(blockReason)
            if gen ~= opGen or not state.open then return end
            stopMonitor()
            state.guardPassed = false
            state.mode = "guard_blocked"
            state.unavailableReason = blockReason and tostring(blockReason) or nil
            notify("Don't speak · couldn't verify Teams mute")
            emitState()
            render()
            if hs and hs.timer and hs.timer.doAfter then
                stopCloseTimer()
                closeTimer = hs.timer.doAfter(BLOCKED_NOTICE_SECONDS, function()
                    if gen ~= opGen then return end
                    closeInternal()
                end)
            end
        end)
    end

    local function retry()
        if not state.open then return false end
        stopSpeechTask()
        stopMonitor()
        state.transcript = ""
        state.matches = {}
        state.selectedIndex = 1
        state.warning = nil
        state.pendingReconfirm = nil
        runGuardedCapture()
        return true
    end

    local function startAuthorize()
        if not state.open then return false end
        local gen = opGen
        stopSpeechTask()
        stopMonitor()
        state.mode = "authorizing"
        emitState()
        render()
        runSpeechAuthorize(function(status)
            if gen ~= opGen or not state.open then return end
            state.speechStatus = status
            if status and status.au05InputAmbiguous == true then
                state.unavailableReason = "au05_mic_ambiguous"
                state.mode = "speech_unavailable"
                emitState()
                render()
            elseif status and status.au05InputPresent == false then
                state.unavailableReason = "au05_mic_absent"
                state.mode = "speech_unavailable"
                emitState()
                render()
            elseif status and status.available == true and status.onDevice == true then
                runGuardedCapture()
            else
                state.unavailableReason = (status and status.reason) or "permission_denied"
                state.mode = "speech_unavailable"
                emitState()
                render()
            end
        end)
        return true
    end

    local function selectIndex(i)
        if state.mode ~= "disambiguate" then return false end
        local count = #state.matches
        if count == 0 then return false end
        local idx = math.max(1, math.min(count, tonumber(i) or 1))
        if idx ~= state.selectedIndex then
            state.selectedIndex = idx
            state.warning = nil
            state.pendingReconfirm = nil
            render()
        end
        return true
    end

    local function stepSelection(delta)
        if state.mode ~= "disambiguate" then return false end
        return selectIndex(state.selectedIndex + delta)
    end

    local function confirm(triggerKeyCode)
        if not state.open then return false end
        if state.mode == "speech_unavailable" or state.mode == "manual_input" then
            if trim(state.manualQuery) ~= "" then
                return handleTranscript(state.manualQuery)
            end
            return false
        end
        if state.mode ~= "confirm_single" and state.mode ~= "disambiguate" then
            return false
        end
        local selected = selectedCandidate()
        if not selected then return false end
        if not (t3 and t3.refreshThread) then
            state.warning = { text = "Cannot verify thread status (not opened)", level = "red" }
            render()
            return false
        end

        local gen = opGen
        local prevMode = state.mode
        state.mode = "confirming"
        emitState()
        render()

        t3.refreshThread(selected, function(fresh, err)
            if gen ~= opGen or not state.open then return end
            if err then
                state.mode = prevMode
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
                state.mode = prevMode
                state.pendingReconfirm = nil
                state.warning = { text = "Thread no longer exists (not opened)", level = "red" }
                emitState()
                render()
                return
            end

            if cmp == "changed" then
                local reconfirmed = state.pendingReconfirm
                    and state.pendingReconfirm.threadId == selected.threadId
                    and state.pendingReconfirm.newLabel == info.newLabel
                if not reconfirmed then
                    state.mode = prevMode
                    state.pendingReconfirm = {
                        threadId = selected.threadId,
                        newLabel = info.newLabel,
                    }
                    state.warning = {
                        text = "Status changed (" .. tostring(info.oldLabel) .. " → " .. tostring(info.newLabel) .. ") · press Enter again to open, or Esc to cancel",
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
            closeInternal(exitCodes)
            local ok, openErr = t3.openThread(target)
            if not ok then
                notify("Could not open thread: " .. tostring(openErr or "unknown"))
            end
        end)

        return true
    end

    local function handleScroll(ev)
        if not state.open then return false end
        if state.mode ~= "disambiguate" then return true end
        local isContinuous, delta = safeScrollInfo(hs, ev)
        if delta == 0 then return true end
        if invertScroll then delta = -delta end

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
        local hasCtrl = flags.ctrl == true
        local hasAlt = flags.alt == true

        if keyCode == KEY.ESCAPE then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                closeInternal({ keyCode })
            end
            return true
        end

        -- Dial press (stored as Cmd+N) confirms, as in the app switcher.
        if keyCode == KEY.N and hasCmd and flags.shift ~= true and not hasCtrl and not hasAlt then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                confirm(keyCode)
            end
            return true
        end

        if hasCmd then
            return false
        end

        if keyCode == KEY.RETURN or keyCode == KEY.KP_ENTER then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                confirm(keyCode)
            end
            return true
        end

        if state.mode == "disambiguate" then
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
        end

        if (state.mode == "confirm_single" or state.mode == "disambiguate" or state.mode == "no_match")
            and keyCode == KEY.R and not hasCtrl and not hasAlt then
            swallowKeyUpCodes[keyCode] = true
            if not isRepeat then
                retry()
            end
            return true
        end

        if state.mode == "speech_unavailable" then
            if keyCode == KEY.A and not hasCtrl and not hasAlt and state.manualQuery == "" then
                swallowKeyUpCodes[keyCode] = true
                if not isRepeat then
                    startAuthorize()
                end
                return true
            end
        end

        if state.mode == "speech_unavailable" or state.mode == "manual_input" then
            if keyCode == KEY.BACKSPACE then
                swallowKeyUpCodes[keyCode] = true
                if #state.manualQuery > 0 then
                    state.manualQuery = state.manualQuery:sub(1, #state.manualQuery - 1)
                    render()
                end
                return true
            end
            local chars = safeCharacters(ev)
            if not hasCtrl and not hasAlt and chars ~= "" and chars:match("^[%g ]+$") then
                swallowKeyUpCodes[keyCode] = true
                state.mode = "manual_input"
                state.manualQuery = state.manualQuery .. chars
                render()
                return true
            end
        end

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

    local function open()
        if state.open then
            return true
        end

        local busy, reason = isBusyOrOtherModal()
        if busy then
            notify("Voice Target unavailable: " .. tostring(reason or "busy"))
            return false, reason or "busy"
        end

        state.open = true
        state.mode = "guarding"
        state.guardPassed = false
        state.transcript = ""
        state.manualQuery = ""
        state.speechStatus = nil
        state.unavailableReason = nil
        state.matches = {}
        state.selectedIndex = 1
        state.warning = nil
        state.pendingReconfirm = nil
        scrollAccumDiscrete = 0
        scrollAccumContinuous = 0
        swallowKeyUpCodes = {}

        startWatchers()
        runGuardedCapture()

        return true
    end

    local function isOpen()
        return state.open == true
    end

    local function getState()
        return {
            open = state.open,
            mode = state.mode,
            transcript = state.transcript,
            manualQuery = state.manualQuery,
            guardPassed = state.guardPassed,
            teamsMonitorActive = state.teamsMonitorActive,
            speechStatus = state.speechStatus,
            unavailableReason = state.unavailableReason,
            matches = state.matches,
            selectedIndex = state.selectedIndex,
            selected = selectedCandidate(),
            warning = state.warning,
            pendingReconfirm = state.pendingReconfirm,
            lastOpened = state.lastOpened,
        }
    end

    return {
        open = open,
        close = cancel,
        cancel = cancel,
        isOpen = isOpen,
        getState = getState,
        handleTranscript = handleTranscript,
        confirm = confirm,
        retry = retry,
        handleKey = handleKey,
        handleScroll = handleScroll,
        selectIndex = selectIndex,
    }
end

return M
