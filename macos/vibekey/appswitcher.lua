-- Native macOS app switching. The Dock owns the app list, highlights and activation.
-- Only translate AU05 gestures while our own Cmd-Tab session is active.
local M = {}

M.REPLAY_TAG = 0x564B4153 -- "VKAS"
M.MODES = {
    off = true,
    hold_chord = true,
    momentary_chord = true,
}

local DEFAULT_CONFIG = {
    mode = "off",
    timeoutSeconds = 6.0,
    holdThresholdSeconds = 0.35,
    momentaryWindowSeconds = 0.42,
    scrollThreshold = 1,
    pixelThreshold = 18,
    residualSuppressSeconds = 0.18,
}

local MSG_VOICE_BUSY = "Finish recording before switching apps"

local function safeCall(obj, method, ...)
    if not obj then return nil end
    local fn = obj[method]
    if type(fn) ~= "function" then return nil end
    local ok, res = pcall(fn, obj, ...)
    if ok then return res end
    return nil
end

-- Posting a Cmd-Tab pair with the modifier set keeps the Dock open without
-- requiring a physical key hold. Always balance it, including on cancellation.
local function nativeDock(hs)
    local event = hs.eventtap.event
    local function post(key, down, flags)
        local e = event.newKeyEvent(flags, key, down)
        e:setProperty(event.properties.eventSourceUserData, M.REPLAY_TAG)
        e:post()
    end
    local function chord(key)
        post(key,true,{"cmd"})
        post(key,false,{"cmd"})
    end
    local dock
    local function panel()
        if not dock or not dock:isValid() then
            local app = hs.application.get("com.apple.dock")
            if not app then return end
            dock = hs.axuielement.applicationElement(app)
            dock:setTimeout(0.08)
        end
        for _, list in ipairs(dock.AXChildren or {}) do
            if list.AXSubrole == "AXProcessSwitcherList" then return list end
        end
    end
    return {
        visible = function() return panel() ~= nil end,
        selection = function()
            local list = panel()
            if not list then return end
            local selected = (list.AXSelectedChildren or {})[1]
            for i, item in ipairs(list.AXChildren or {}) do
                if item == selected then return i, item end
            end
        end,
        show = function() chord("tab") end,
        step = function(delta) chord(delta < 0 and "left" or "right") end,
        finish = function(confirm)
            if not confirm then pcall(chord, "escape") end
            post("cmd", false, {})
        end
    }
end

function M.new(hs, deps)
    hs = hs or _G.hs
    deps = deps or {}

    local momentaryWin = deps.momentaryWindowSeconds or DEFAULT_CONFIG.momentaryWindowSeconds
    local doubleTapWin = deps.doubleTapWindowSeconds
    if doubleTapWin == nil then
        doubleTapWin = momentaryWin
    end
    if doubleTapWin > momentaryWin then
        doubleTapWin = momentaryWin
    end

    local cfg = {
        timeoutSeconds = deps.timeoutSeconds or DEFAULT_CONFIG.timeoutSeconds,
        holdThresholdSeconds = deps.holdThresholdSeconds or DEFAULT_CONFIG.holdThresholdSeconds,
        momentaryWindowSeconds = momentaryWin,
        doubleTapWindowSeconds = doubleTapWin,
        scrollThreshold = deps.scrollThreshold or DEFAULT_CONFIG.scrollThreshold,
        pixelThreshold = deps.pixelThreshold or DEFAULT_CONFIG.pixelThreshold,
        residualSuppressSeconds = deps.residualSuppressSeconds or DEFAULT_CONFIG.residualSuppressSeconds,

    }

    local currentMode = M.MODES[deps.mode] and deps.mode or DEFAULT_CONFIG.mode

    -- Resolve keycodes & event constants safely (with macOS defaults for minimal stubs).
    local keymap = (hs and hs.keycodes and hs.keycodes.map) or {}
    local KEY_N = keymap.n or 45
    local KEY_RETURN = keymap["return"] or 36
    local KEY_KP_ENTER = keymap.padenter or 76
    local KEY_ESCAPE = keymap.escape or 53
    local KEY_CROSS = keymap.f17 or 64
    local KEY_CHECK = keymap.f18 or 79 -- the main tap turns this into Return
    local KEY_UP = keymap.up or 126
    local KEY_DOWN = keymap.down or 125
    local KEY_LEFT = keymap.left or 123
    local KEY_RIGHT = keymap.right or 124

    local function getEventConsts()
        local evMod = hs and hs.eventtap and hs.eventtap.event
        local types = (evMod and evMod.types) or {}
        local props = (evMod and evMod.properties) or {}
        return types, props
    end

    -- Runtime state
    local started = false
    local tap = nil
    local appWatcher = nil
    local tapWatchdog = nil
    local dock = deps.dock or nativeDock(hs)
    local ownsCommand, seenPanel = false, false
    local launchTimer, panelTimer, origin
    local queuedSteps = 0
    local openGen = 0
    local chordGen = 0
    local holdTimer = nil
    local momentaryTimer = nil
    local idleTimer = nil
    local residualCleanupTimer = nil

    local chordPending = nil -- { mode = "hold", downAt = t, origin = { pid = ..., bundleID = ... } | nil }
    local momentaryPending = nil -- { downAt = t, origin = { pid = ..., bundleID = ... } | nil }
    local swallowEntryKeyUp = false
    local swallowMomentaryKeyUp = false
    local residualSuppressUntil = {} -- [keyCode] = timestamp

    local scrollAccumLines = 0
    local scrollAccumPx = 0

    local observedHoldChord = false
    local stats = {
        replays = 0,
        replaysDropped = 0,
    }

    local state = {
        open = false,
        trigger = nil,
        openedAt = nil,
        expiresAt = nil,
        lastAction = nil,
        lastCancelReason = nil,
    }

    local self = {}

    local function now()
        if deps.now then
            local ok, t = pcall(deps.now)
            if ok and type(t) == "number" then return t end
        end
        if hs and hs.timer and hs.timer.secondsSinceEpoch then
            local ok, t = pcall(hs.timer.secondsSinceEpoch)
            if ok and type(t) == "number" then return t end
        end
        return os.time()
    end

    local function stopTimer(t)
        if t and t.stop then
            pcall(function() t:stop() end)
        end
        return nil
    end

    local function doAfter(seconds, fn)
        if hs and hs.timer and hs.timer.doAfter then
            local ok, t = pcall(hs.timer.doAfter, seconds, fn)
            if ok then return t end
        end
        return nil
    end

    local function doEvery(seconds, fn)
        if hs and hs.timer and hs.timer.doEvery then
            local ok, t = pcall(hs.timer.doEvery, seconds, fn)
            if ok then return t end
        end
        return nil
    end

    local function notify(msg)
        if not msg or msg == "" then return end
        if deps.notify then
            pcall(deps.notify, msg)
            return
        end
        if hs and hs.alert and hs.alert.show then
            pcall(hs.alert.show, msg, 1.8)
        end
    end

    local function emitStateChange(reason)
        if deps.onStateChange then
            pcall(deps.onStateChange, reason, self.getState())
        end
    end

    -- Fail-safe dependency gates (never switch/hijack if a gate check throws).
    local function isVoiceBusy()
        if not deps.isVoiceBusy then return false end
        local ok, busy = pcall(deps.isVoiceBusy)
        if not ok then return true end
        return busy == true
    end

    local function isOtherModalOpen()
        if not deps.isOtherModalOpen then return false end
        local ok, busy = pcall(deps.isOtherModalOpen)
        if not ok then return true end
        return busy == true
    end

    local function isReceiverPresent()
        if not deps.isReceiverPresent then return false end
        local ok, present = pcall(deps.isReceiverPresent)
        if not ok then return false end
        return present == true
    end

    local function canUseChordMode()
        if currentMode == "off" then return false end
        if isReceiverPresent() ~= true then return false end
        if isVoiceBusy() then return false end
        if isOtherModalOpen() then return false end
        return true
    end

    local function getFrontmostIdentity()
        if not (hs and hs.application and hs.application.frontmostApplication) then
            return nil
        end
        local ok, frontApp = pcall(hs.application.frontmostApplication)
        if not ok or not frontApp then return nil end
        local pid = safeCall(frontApp, "pid")
        local bundleID = safeCall(frontApp, "bundleID")
        if bundleID == "" then bundleID = nil end
        if pid == nil and bundleID == nil then return nil end
        return { pid = pid, bundleID = bundleID }
    end

    local function captureOrigin()
        return getFrontmostIdentity()
    end

    local function hasOriginIdentity(origin)
        return type(origin) == "table" and (origin.pid ~= nil or (origin.bundleID ~= nil and origin.bundleID ~= ""))
    end

    local function identityMatches(origin, candidate)
        if not hasOriginIdentity(origin) then return true end
        if type(candidate) ~= "table" then return false end
        if origin.pid ~= nil and candidate.pid ~= nil then
            return origin.pid == candidate.pid
        end
        if origin.bundleID ~= nil and origin.bundleID ~= ""
            and candidate.bundleID ~= nil and candidate.bundleID ~= "" then
            return origin.bundleID == candidate.bundleID
        end
        return false
    end

    -- -----------------------------------------------------------------------
    -- Residual KeyUp Suppression & EventTap Lifecycle
    -- -----------------------------------------------------------------------

    local function hasActiveResidualSuppression(t)
        t = t or now()
        for kc, untilAt in pairs(residualSuppressUntil) do
            if t <= untilAt then
                return true
            else
                residualSuppressUntil[kc] = nil
            end
        end
        return false
    end

    local function shouldTapBeActive()
        if state.open then return true end
        if started and hasActiveResidualSuppression() then return true end
        if started and currentMode ~= "off" then return true end
        return false
    end

    local function syncTap()
        if shouldTapBeActive() then
            if tap then
                if tap.isEnabled and not tap:isEnabled() then
                    pcall(function() tap:start() end)
                end
                return
            end
            if not (hs and hs.eventtap and hs.eventtap.new) then return end
            local types = getEventConsts()
            local listenTypes = {}
            if types.keyDown then table.insert(listenTypes, types.keyDown) end
            if types.keyUp then table.insert(listenTypes, types.keyUp) end
            if types.flagsChanged then table.insert(listenTypes, types.flagsChanged) end
            if types.scrollWheel then table.insert(listenTypes, types.scrollWheel) end
            if #listenTypes == 0 then return end
            local ok, created = pcall(hs.eventtap.new, listenTypes, function(ev)
                return self.handleEvent(ev)
            end)
            if ok and created then
                tap = created
                pcall(function() tap:start() end)
            end
        else
            if tap then
                pcall(function() tap:stop() end)
                tap = nil
            end
        end
    end

    local function armResidualSuppress(keyCodes, duration)
        local dur = duration or cfg.residualSuppressSeconds
        local untilAt = now() + dur
        for _, kc in ipairs(keyCodes) do
            if kc ~= nil and (not residualSuppressUntil[kc] or residualSuppressUntil[kc] < untilAt) then
                residualSuppressUntil[kc] = untilAt
            end
        end
        if currentMode == "off" and not state.open then
            residualCleanupTimer = stopTimer(residualCleanupTimer)
            residualCleanupTimer = doAfter(dur + 0.02, function()
                residualCleanupTimer = nil
                if not hasActiveResidualSuppression() then
                    syncTap()
                end
            end)
        end
    end

    local function clearPendingChords()
        chordGen = chordGen + 1
        holdTimer = stopTimer(holdTimer)
        momentaryTimer = stopTimer(momentaryTimer)
        chordPending = nil
        momentaryPending = nil
        swallowMomentaryKeyUp = false
    end

    -- -----------------------------------------------------------------------
    -- Synthetic Single Cmd+N Replay (Tagged with REPLAY_TAG: Zero Loop!)
    -- -----------------------------------------------------------------------

    local function replayCmdN(origin)
        if state.open or isVoiceBusy() or isOtherModalOpen() then
            stats.replaysDropped = stats.replaysDropped + 1
            state.lastAction = "replay_dropped"
            return false
        end
        if hasOriginIdentity(origin) then
            local current = getFrontmostIdentity()
            if not identityMatches(origin, current) then
                stats.replaysDropped = stats.replaysDropped + 1
                state.lastAction = "replay_dropped"
                return false
            end
        end

        stats.replays = stats.replays + 1
        if deps.postReplayCmdN then
            pcall(deps.postReplayCmdN, M.REPLAY_TAG)
            return true
        end
        local ok = pcall(function()
            if not (hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.newKeyEvent) then
                return
            end
            local evMod = hs.eventtap.event
            local userDataProp = evMod.properties and evMod.properties.eventSourceUserData
            local downEv = evMod.newKeyEvent({ "cmd" }, "n", true)
            local upEv = evMod.newKeyEvent({ "cmd" }, "n", false)
            if downEv then
                if userDataProp and downEv.setProperty then
                    downEv:setProperty(userDataProp, M.REPLAY_TAG)
                end
                if downEv.post then downEv:post() end
            end
            if upEv then
                if userDataProp and upEv.setProperty then
                    upEv:setProperty(userDataProp, M.REPLAY_TAG)
                end
                if upEv.post then upEv:post() end
            end
        end)
        return ok
    end

    -- -----------------------------------------------------------------------
    -- Native switcher lifecycle
    local function close(confirm, reason)
        openGen = openGen + 1
        launchTimer = stopTimer(launchTimer)
        panelTimer = stopTimer(panelTimer)
        idleTimer = stopTimer(idleTimer)
        state.open = false
        state.expiresAt = nil
        state.lastAction = confirm and "confirmed" or "cancelled"
        state.lastCancelReason = not confirm and reason or nil
        scrollAccumLines, scrollAccumPx, queuedSteps = 0, 0, 0
        swallowEntryKeyUp = false
        if ownsCommand then
            ownsCommand = false
            local ok = pcall(dock.finish, confirm)
            if not ok then notify("Could not release the app switcher") end
        end
        seenPanel, origin = false, nil
        armResidualSuppress({ KEY_N, KEY_RETURN, KEY_KP_ENTER, KEY_ESCAPE })
        syncTap()
        emitStateChange(state.lastAction)
    end

    function self.cancel(reason)
        clearPendingChords()
        if not state.open then return false end
        close(false, reason or "cancel")
        return true
    end

    -- Drop a first dial press that is still waiting for a second one.
    function self.cancelPending()
        if not (chordPending or momentaryPending) then return false end
        clearPendingChords()
        armResidualSuppress({ KEY_N })
        return true
    end

    local function resetIdleTimeout()
        idleTimer = stopTimer(idleTimer)
        local gen = openGen
        state.expiresAt = now() + cfg.timeoutSeconds
        idleTimer = doAfter(cfg.timeoutSeconds, function()
            if gen == openGen and state.open then self.cancel("timeout") end
        end)
    end

    local function allowed()
        return not isVoiceBusy() and not isOtherModalOpen()
            and not (hs.eventtap.isSecureInputEnabled and hs.eventtap.isSecureInputEnabled())
            and (not origin or identityMatches(origin,getFrontmostIdentity()))
    end

    local function visible()
        local ok, result = pcall(dock.visible)
        return ok and result == true
    end

    local function updatePanel()
        if not state.open then return end
        if not allowed() then self.cancel("context_changed"); return end
        if not visible() then
            if seenPanel then
                -- Dock already dismissed itself (e.g. a mouse selection). Don't
                -- send Escape to a different app after the switcher disappears.
                close(true,"dismissed")
            elseif now()-state.openedAt > 1.2 then
                self.cancel("dock_unavailable")
            end
            return
        end
        seenPanel = true
        while queuedSteps ~= 0 do
            local delta = queuedSteps < 0 and -1 or 1
            queuedSteps = queuedSteps - delta
            if not pcall(dock.step,delta) then self.cancel("event_error");return end
        end
    end

    local function show()
        if not state.open then return end
        launchTimer = nil
        if not allowed() or visible() then self.cancel("context_changed");return end
        local mods = hs.eventtap.checkKeyboardModifiers and hs.eventtap.checkKeyboardModifiers() or {}
        -- Don't let the final modifier-up of the incoming Cmd-N / Ctrl-Opt-A
        -- immediately select an app. Wait until the physical chord has ended.
        if mods.ctrl or mods.alt or mods.shift or mods.cmd then
            if now()-state.openedAt > 1.5 then self.cancel("modifiers_held");return end
            launchTimer = doAfter(0.03,show)
            return
        end
        state.openedAt = now()
        ownsCommand = true
        if not pcall(dock.show) then self.cancel("event_error");return end
        panelTimer = doEvery(0.10,updatePanel)
        updatePanel()
    end

    function self.open(opts)
        opts = opts or {}
        if state.open then return true end
        clearPendingChords()
        if isVoiceBusy() then notify(MSG_VOICE_BUSY);return false,"voice_busy" end
        if not allowed() or visible() then return false,"other_modal_open" end
        openGen = openGen + 1
        origin = captureOrigin()
        state.open = true
        state.openedAt = now()
        state.trigger = opts.trigger or "manual"
        state.lastAction = "opened"
        queuedSteps = opts.initialDirection == -1 and -2 or 0
        resetIdleTimeout()
        syncTap()
        emitStateChange("open")
        if deps.dock then show() else launchTimer = doAfter(0.06,show) end
        return true
    end

    function self.step(delta)
        if not state.open then return end
        resetIdleTimeout()
        queuedSteps = math.min(12,math.max(-12,queuedSteps + delta))
        if ownsCommand then updatePanel() end
    end

    function self.confirm()
        if not state.open then return false,"not_open" end
        if not allowed() or not ownsCommand or not visible() then
            self.cancel("unavailable")
            return false,"unavailable"
        end
        local ok, index = pcall(dock.selection)
        if not ok or not index then self.cancel("no_selection");return false,"no_selection" end
        close(true,"confirm")
        return true
    end

    local function getProp(ev, propId)
        if not ev or not propId or not ev.getProperty then return nil end
        local ok, val = pcall(function() return ev:getProperty(propId) end)
        if ok then return val end
        return nil
    end

    local function isReplayedEvent(ev, props)
        local userDataProp = props.eventSourceUserData or 42
        local tag = getProp(ev, userDataProp)
        return tag == M.REPLAY_TAG
    end

    local function isAutoRepeat(ev, props)
        local repProp = props.keyboardEventAutorepeat
        if not repProp then return false end
        local val = getProp(ev, repProp)
        return val ~= nil and val ~= 0
    end

    local function isExactCmdN(ev)
        if safeCall(ev, "getKeyCode") ~= KEY_N then return false end
        local f = safeCall(ev, "getFlags") or {}
        return f.cmd == true and not f.alt and not f.ctrl and not f.shift and not f.fn
    end

    local function extractScrollInfo(ev, props)
        local lineDelta = getProp(ev, props.scrollWheelEventDeltaAxis1) or 0
        local pointDelta = getProp(ev, props.scrollWheelEventPointDeltaAxis1) or 0
        local isContinuous = (getProp(ev, props.scrollWheelEventIsContinuous) or 0) ~= 0
        return lineDelta, pointDelta, isContinuous
    end

    local function handleOpenScroll(ev, props)
        local lineDelta, pointDelta, isContinuous = extractScrollInfo(ev, props)
        resetIdleTimeout()

        if isContinuous or (lineDelta == 0 and pointDelta ~= 0) then
            if pointDelta ~= 0 then
                if (scrollAccumPx > 0 and pointDelta < 0) or (scrollAccumPx < 0 and pointDelta > 0) then
                    scrollAccumPx = 0
                end
                scrollAccumPx = scrollAccumPx + pointDelta
                if math.abs(scrollAccumPx) >= cfg.pixelThreshold then
                    local dir = scrollAccumPx < 0 and 1 or -1
                    scrollAccumPx = 0
                    self.step(dir)
                end
            end
        elseif lineDelta ~= 0 then
            if (scrollAccumLines > 0 and lineDelta < 0) or (scrollAccumLines < 0 and lineDelta > 0) then
                scrollAccumLines = 0
            end
            scrollAccumLines = scrollAccumLines + lineDelta
            if math.abs(scrollAccumLines) >= cfg.scrollThreshold then
                local dir = scrollAccumLines < 0 and 1 or -1
                scrollAccumLines = 0
                self.step(dir)
            end
        end
        return true
    end

    function self.handleEvent(ev)
        if not ev then return false end
        local types, props = getEventConsts()

        -- 1. ALWAYS pass our own synthetic REPLAY_TAG events straight through ONCE!
        if isReplayedEvent(ev, props) then
            return false
        end

        local et = safeCall(ev, "getType")
        if not et then return false end

        -- 2. Modifier release tracking (never swallow flagsChanged itself).
        if types.flagsChanged and et == types.flagsChanged then
            if chordPending or swallowEntryKeyUp or swallowMomentaryKeyUp then
                local f = safeCall(ev, "getFlags") or {}
                if not f.cmd then
                    armResidualSuppress({ KEY_N })
                end
            end
            return false
        end

        -- 3. OPEN-STATE MODAL HANDLING
        if state.open then
            if types.scrollWheel and et == types.scrollWheel then
                return handleOpenScroll(ev, props)
            end

            local kc = safeCall(ev, "getKeyCode")
            if types.keyUp and et == types.keyUp then
                if kc == KEY_N and swallowEntryKeyUp then
                    swallowEntryKeyUp = false
                    return true
                end
                if kc == KEY_N or kc == KEY_RETURN or kc == KEY_KP_ENTER or (kc == KEY_ESCAPE or kc == KEY_CROSS)
                    or kc == KEY_UP or kc == KEY_DOWN or kc == KEY_LEFT or kc == KEY_RIGHT then
                    return true
                end
                return false
            end

            if types.keyDown and et == types.keyDown then
                local isRep = isAutoRepeat(ev, props)

                -- Swallow autorepeats of entry Cmd+N (even if Cmd was dropped slightly early).
                if kc == KEY_N and isRep then
                    return true
                end

                if kc == KEY_CHECK then return false end

                if (kc == KEY_ESCAPE or kc == KEY_CROSS) then
                    if not isRep then self.cancel("escape") end
                    return true
                end

                if kc == KEY_RETURN or kc == KEY_KP_ENTER then
                    if not isRep then self.confirm() end
                    return true
                end

                if isExactCmdN(ev) then
                    if not isRep then
                        swallowEntryKeyUp = false
                        self.confirm()
                    end
                    return true
                end

                if kc == KEY_UP or kc == KEY_LEFT then
                    self.step(-1)
                    return true
                end

                if kc == KEY_DOWN or kc == KEY_RIGHT then
                    self.step(1)
                    return true
                end

                -- Do not let accidental keys such as Q or H reach the Dock
                -- with our synthetic Command flag set.
                self.cancel("unexpected_key")
                return true
            end

            return false
        end

        -- 4. CLOSED-STATE RESIDUAL KEYUP & ENTRY-KEYUP CLEANUP
        local t = now()
        if types.keyUp and et == types.keyUp then
            local kc = safeCall(ev, "getKeyCode")

            if kc == KEY_N and chordPending then
                local elapsed = t - chordPending.downAt
                local origin = chordPending.origin
                clearPendingChords()
                if elapsed < cfg.holdThresholdSeconds then
                    replayCmdN(origin)
                else
                    if not isVoiceBusy() and not isOtherModalOpen() then
                        self.open({ trigger = "hold_chord_release" })
                    end
                end
                return true
            end

            if kc == KEY_N and swallowMomentaryKeyUp then
                swallowMomentaryKeyUp = false
                return true
            end

            if kc == KEY_N and swallowEntryKeyUp then
                swallowEntryKeyUp = false
                return true
            end

            local supUntil = kc and residualSuppressUntil[kc]
            if supUntil then
                if t <= supUntil then
                    return true
                else
                    residualSuppressUntil[kc] = nil
                end
            end

            return false
        end

        -- Fast exit in "off" mode when closed (ZERO hijacking!).
        if currentMode == "off" then
            return false
        end

        -- 5. CLOSED-STATE SCROLL HANDLING (ONLY while a chord/momentary window is active!)
        if types.scrollWheel and et == types.scrollWheel then
            if not chordPending and not momentaryPending then
                return false
            end
            local lineDelta, pointDelta = extractScrollInfo(ev, props)
            local raw = (lineDelta ~= 0) and lineDelta or pointDelta
            if raw == 0 then
                return false
            end
            local dir = raw < 0 and 1 or -1

            if chordPending then
                clearPendingChords()
                observedHoldChord = true
                swallowEntryKeyUp = true
                self.open({ trigger = "hold_chord_scroll", initialDirection = dir })
                return true
            end

            if momentaryPending then
                local needSwallow = swallowMomentaryKeyUp
                clearPendingChords()
                if needSwallow then
                    swallowEntryKeyUp = true
                end
                self.open({ trigger = "momentary_chord_scroll", initialDirection = dir })
                return true
            end

            return false
        end

        -- 6. CLOSED-STATE KEYDOWN HANDLING (hold_chord & momentary_chord)
        if types.keyDown and et == types.keyDown then
            local kc = safeCall(ev, "getKeyCode")
            local isRep = isAutoRepeat(ev, props)

            -- Consume autorepeat of N while holding or swallowing entry key.
            if kc == KEY_N and isRep and (chordPending or momentaryPending or swallowEntryKeyUp or swallowMomentaryKeyUp) then
                return true
            end

            -- Escape cancels a pending chord cleanly without leaking Cmd+N.
            if (kc == KEY_ESCAPE or kc == KEY_CROSS) and (chordPending or momentaryPending) then
                clearPendingChords()
                armResidualSuppress({ KEY_N, KEY_ESCAPE })
                return true
            end

            if not isExactCmdN(ev) or isRep then
                return false
            end

            -- Safety gates: receiver present, voice NOT busy, no other modal open.
            if not canUseChordMode() then
                return false
            end

            if currentMode == "hold_chord" then
                clearPendingChords()
                chordPending = { mode = "hold", downAt = t, origin = captureOrigin() }
                local gen = chordGen
                holdTimer = doAfter(cfg.holdThresholdSeconds, function()
                    if gen ~= chordGen or not chordPending or state.open then return end
                    clearPendingChords()
                    swallowEntryKeyUp = true
                    if not isVoiceBusy() and not isOtherModalOpen() then
                        self.open({ trigger = "hold_chord_timer" })
                    else
                        armResidualSuppress({ KEY_N })
                    end
                end)
                return true
            end

            if currentMode == "momentary_chord" then
                -- Second Cmd+N within doubleTapWindowSeconds -> open HUD, ZERO Cmd+N leak!
                if momentaryPending then
                    local elapsed = t - momentaryPending.downAt
                    if elapsed <= cfg.doubleTapWindowSeconds then
                        clearPendingChords()
                        swallowEntryKeyUp = true
                        self.open({ trigger = "momentary_chord_double_tap" })
                        return true
                    else
                        clearPendingChords()
                    end
                end

                -- First Cmd+N: swallow keyDown + matching keyUp, start replay window.
                clearPendingChords()
                swallowMomentaryKeyUp = true
                momentaryPending = { downAt = t, origin = captureOrigin() }
                local gen = chordGen
                momentaryTimer = doAfter(cfg.momentaryWindowSeconds, function()
                    if gen ~= chordGen or not momentaryPending or state.open then return end
                    local origin = momentaryPending.origin
                    clearPendingChords()
                    replayCmdN(origin)
                end)
                return true
            end
        end

        return false
    end

    -- -----------------------------------------------------------------------
    -- Public Lifecycle, Mode & Inspection API
    -- -----------------------------------------------------------------------

    function self.isOpen()
        return state.open == true
    end

    function self.getMode()
        return currentMode
    end

    function self.setMode(mode)
        if not M.MODES[mode] then
            return false, "invalid_mode"
        end
        if currentMode == mode then
            syncTap()
            return true
        end
        clearPendingChords()
        swallowEntryKeyUp = false
        currentMode = mode
        syncTap()
        emitStateChange("mode")
        return true
    end

    function self.getState()
        return {
            open = state.open,
            mode = currentMode,
            selectedIndex = state.open and dock.selection() or nil,
            visible = state.open and visible() or false,
            trigger = state.trigger,
            remainingSeconds = math.max(0,(state.expiresAt or 0)-now()),
            chordPending = chordPending ~= nil,
            momentaryPending = momentaryPending ~= nil,
            swallowEntryKeyUp = swallowEntryKeyUp,
            swallowMomentaryKeyUp = swallowMomentaryKeyUp,
            lastAction = state.lastAction,
            lastCancelReason = state.lastCancelReason,
            lastConfirmedPid = state.lastConfirmedPid,
            lastConfirmedName = state.lastConfirmedName,
        }
    end

    function self.getStatus()
        local tapActive = false
        if tap then
            tapActive = (not tap.isEnabled) or (tap:isEnabled() == true)
        end
        return {
            started = started,
            open = state.open,
            mode = currentMode,
            tapActive = tapActive,
            observedHoldChord = observedHoldChord,
            native = true,
            visible = state.open and visible() or false,
            receiverPresent = isReceiverPresent(),
            voiceBusy = isVoiceBusy(),
            otherModalOpen = isOtherModalOpen(),
            replays = stats.replays,
            replaysDropped = stats.replaysDropped,
            momentaryWindowSeconds = cfg.momentaryWindowSeconds,
            doubleTapWindowSeconds = cfg.doubleTapWindowSeconds,

            warning = state.warning,
        }
    end

    function self.start()
        if started then return true end
        started = true


        if hs and hs.application and hs.application.watcher and hs.application.watcher.new then
            local W = hs.application.watcher
            local ok, w = pcall(W.new, function(_, eventType, app)
                if not app then return end
                local pid = safeCall(app, "pid")
                if eventType == W.activated then
                    local pendingEntry = chordPending or momentaryPending
                    if pendingEntry then
                        local bundleID = safeCall(app, "bundleID")
                        if bundleID == "" then bundleID = nil end
                        local activatedId = (pid ~= nil or bundleID ~= nil)
                            and { pid = pid, bundleID = bundleID } or nil
                        if not hasOriginIdentity(pendingEntry.origin)
                            or not identityMatches(pendingEntry.origin, activatedId) then
                            local needSuppress = (chordPending ~= nil) or swallowMomentaryKeyUp or swallowEntryKeyUp
                            clearPendingChords()
                            if needSuppress then
                                armResidualSuppress({ KEY_N })
                            end
                            stats.replaysDropped = stats.replaysDropped + 1
                            state.lastAction = "replay_dropped"
                        end
                    end
                    if state.open and not allowed() then
                        if ownsCommand and not visible() then close(true,"dismissed")
                        else self.cancel("app_changed") end
                    end
                end
            end)
            if ok and w then
                appWatcher = w
                pcall(function() appWatcher:start() end)
            end
        end

        syncTap()

        tapWatchdog = doEvery(5, function()
            if tap and shouldTapBeActive() and tap.isEnabled and not tap:isEnabled() then
                pcall(function() tap:start() end)
            end
        end)

        emitStateChange("start")
        return true
    end

    function self.stop()
        started = false
        clearPendingChords()
        if state.open then self.cancel("stopped") end
        residualCleanupTimer = stopTimer(residualCleanupTimer)
        tapWatchdog = stopTimer(tapWatchdog)
        residualSuppressUntil = {}
        swallowEntryKeyUp = false
        swallowMomentaryKeyUp = false

        if tap then
            pcall(function() tap:stop() end)
            tap = nil
        end
        if appWatcher then
            pcall(function() appWatcher:stop() end)
            appWatcher = nil
        end

        emitStateChange("stop")
        return true
    end

    return self
end

return M
