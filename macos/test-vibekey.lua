-- Comprehensive offline test suite for Vibe Key (100% fake fixtures; ZERO real recordings,
-- ZERO real clicks, ZERO Chrome/app activations, ZERO reads from ~/.hammerspoon/).
local path = debug.getinfo(1, "S").source:sub(2):match("^(.*)/") or "."
local totalPassed = 0
local function pass(label)
    totalPassed = totalPassed + 1
    -- Uncomment for verbose output: print("PASS:", label)
    assert(label)
end

local function makeStub()
    return {
        enabled = true,
        stop = function(self) self.enabled = false end,
        start = function(self) self.enabled = true; return self end,
        isEnabled = function(self) return self.enabled end,
        delete = function(self) self.enabled = false end,
    }
end

local function makeButton(props)
    local b = {
        AXRole = props.role or "AXButton",
        AXTitle = props.title or "",
        AXDescription = props.desc or "",
        AXDOMIdentifier = props.id or "",
        AXEnabled = props.enabled == nil and true or props.enabled,
        AXParent = props.parent,
    }
    if props.performAction then b.performAction = props.performAction end
    return b
end

local function makeContainer(role, children, parent)
    local c = { AXRole = role, AXChildren = children or {}, AXParent = parent }
    for _, ch in ipairs(c.AXChildren) do ch.AXParent = c end
    return c
end

local function attachSearch(node)
    local function gather(n, out, seen)
        if not n or seen[n] then return end
        seen[n] = true
        table.insert(out, n)
        for _, ch in ipairs(n.AXChildren or {}) do gather(ch, out, seen) end
    end
    node.setTimeout = function() end
    node.parameterizedAttributeValue = function(_, _, query)
        local all = {}
        gather(node, all, {})
        local matches = {}
        for _, el in ipairs(all) do
            if query.AXSearchKey == "AXButtonSearchKey" and el.AXRole == "AXButton" then
                local needle = query.AXSearchText and query.AXSearchText:lower() or nil
                local hay = ((el.AXDescription or "") .. " " .. (el.AXTitle or "")):lower()
                if not needle or hay:find(needle, 1, true) then
                    table.insert(matches, el)
                end
            elseif query.AXSearchKey == "AXTextFieldSearchKey"
                and (el.AXRole == "AXTextArea" or el.AXRole == "AXTextField") then
                table.insert(matches, el)
            elseif query.AXSearchKey == "AXStaticTextSearchKey" and el.AXRole == "AXStaticText" then
                table.insert(matches, el)
            end
        end
        return matches
    end
end

local function makeWeb(list, extraChildren, title)
    local children = {}
    for _, b in ipairs(list or {}) do table.insert(children, b) end
    for _, c in ipairs(extraChildren or {}) do table.insert(children, c) end
    local w = { AXRole = "AXWebArea", AXTitle = title or "Vibe Key / Thread A", AXChildren = children }
    for _, ch in ipairs(children) do ch.AXParent = w end
    attachSearch(w)
    return w
end

local function loadSub(name)
    -- Submodules get this folder's shared code, never the installed copy.
    local overlay = assert(loadfile(path .. "/vibekey/overlay.lua", "t", _G))()
    local env = setmetatable({ vkModules = { overlay = overlay } }, { __index = _G })
    return assert(loadfile(path .. "/vibekey/" .. name .. ".lua", "t", env))()
end

local function makeHarness(opts)
    opts = opts or {}
    local clock = 100.0
    local pendingTimers = {}
    local intervalTimers = {}
    local alerts = {}
    local activeAlerts = {}
    local nextAlertId = 0
    local keyTap, mouseTap = nil, nil
    local hitElement = opts.hitElement
    local replayedEvents = {}
    local settingsStore = opts.settings or {}
    local watcherCb = nil

    local mic = makeButton({ id = "microphone-button", title = opts.label or "Mute mic" })
    local leave = makeButton({ id = "hangup-button", title = "Leave" })
    local clicks = opts.clicks or {}

    local window = opts.window
    local app
    if not window then
        local voice = makeButton({ desc = opts.voice or "Record audio" })
        voice.performAction = function(self, action)
            assert(action == "AXPress")
            if self.AXDescription == "Stop voice input" then
                table.insert(clicks, "stop")
                self.AXDescription = "Record audio"
            else
                assert(opts.closed or opts.noCall or mic.AXTitle == "Unmute mic",
                    "voice started without verified mute")
                table.insert(clicks, "record")
                self.AXDescription = "Stop voice input"
            end
            return self
        end
        window = makeWeb({ voice }, nil, opts.windowTitle)
    end

    local meeting = makeWeb({ mic, leave })
    local teams = { AXWindows = { meeting } }
    if opts.noCall then teams.AXWindows = {} end
    if opts.multi then table.insert(teams.AXWindows, meeting) end

    app = {
        AXFocusedWindow = window,
        AXFocusedUIElement = opts.focused,
        AXMenuBar = opts.menuBar,
        bundleID = function() return opts.frontBundle or "com.t3tools.t3code" end,
    }
    mic.performAction = function(self, action)
        assert(action == "AXPress" and self.AXTitle == "Mute mic")
        table.insert(clicks, "mute")
        if opts.fail then return nil end
        if not opts.timeout then self.AXTitle = "Unmute mic" end
        if opts.lost then app.AXFocusedWindow = nil end
        return self
    end

    local eventTypes = {
        keyDown = 10, keyUp = 11, flagsChanged = 12,
        leftMouseDown = 1, leftMouseUp = 2, scrollWheel = 22,
    }
    local fake = {
        application = {
            frontmostApplication = function() return app end,
            applicationsForBundleID = function(bid)
                if bid == "com.microsoft.teams2" then
                    return opts.closed and {} or { teams }
                end
                return { app }
            end,
            watcher = {
                activated = 5, deactivated = 6, launched = 1, terminated = 2,
                new = function(cb) watcherCb = cb; return makeStub() end,
            },
        },
        axuielement = {
            applicationElement = function(a) return a end,
            systemElementAtPosition = function() return hitElement end,
        },
        audiodevice = {
            allInputDevices = function()
                if opts.inputDevices then return opts.inputDevices end
                return { { inUse = function() return opts.busy or false end } }
            end,
        },
        settings = {
            get = function(k) return settingsStore[k] end,
            set = function(k, v) settingsStore[k] = v end,
        },
        timer = {
            secondsSinceEpoch = function() return clock end,
            doAfter = function(sec, fn)
                local entry = { at = clock + (sec or 0), fn = fn, cancelled = false }
                table.insert(pendingTimers, entry)
                return { stop = function() entry.cancelled = true end }
            end,
            doEvery = function(interval, fn)
                local entry = { interval = interval, fn = fn, stopped = false }
                table.insert(intervalTimers, entry)
                return { stop = function() entry.stopped = true end }
            end,
        },
        alert = {
            show = function(text)
                nextAlertId = nextAlertId + 1
                local id = "alert_" .. nextAlertId
                activeAlerts[id] = text
                table.insert(alerts, text)
                return id
            end,
            closeSpecific = function(id) activeAlerts[id] = nil end,
        },
        keycodes = { map = { d = 2, escape = 53, n = 45, f16=106, f17=64, f18=79, ["return"] = 36 } },
        eventtap = {
            event = {
                types = eventTypes,
                properties = {
                    keyboardEventAutorepeat = 8,
                    eventSourceUserData = 42,
                    eventSourceUnixProcessID = 41,
                },
                newKeyEvent = function(mods, key, down)
                    local ev = { mods = mods, key = key, down = down, props = {} }
                    ev.setProperty = function(self, k, v) self.props[k] = v end
                    ev.post = function(self, destination)
                        table.insert(replayedEvents, self)
                        if not destination or not self.down then return end
                        assert(destination == app and self.props[42] == 0x564B4449)
                        if self.key=="delete" or self.key=="escape" then
                            assert(#self.mods==0)
                            table.insert(clicks,self.key)
                            return
                        end
                        assert(self.key=="d")
                        assert(table.concat(self.mods, "+") == "ctrl+cmd+shift")
                        -- Model T3's shortcut handler using the focused pane only.
                        local node = app.AXFocusedUIElement
                        while node and not node.parameterizedAttributeValue do node = node.AXParent end
                        assert(node and node.AXRole == "AXGroup")
                        for _,button in ipairs(node:parameterizedAttributeValue("", {AXSearchKey="AXButtonSearchKey"})) do
                            if button.AXDescription == "Record audio" or button.AXDescription == "Start voice input"
                                or button.AXDescription == "Stop voice input" then
                                if opts.onShortcut then return opts.onShortcut(button) end
                                return button:performAction("AXPress")
                            end
                        end
                        error("missing voice control")
                    end
                    return ev
                end,
            },
            new = function(types, fn)
                local stub = makeStub()
                for _, tp in ipairs(types) do
                    if tp == eventTypes.keyDown then keyTap = fn end
                    if tp == eventTypes.leftMouseDown then mouseTap = fn end
                end
                return stub
            end,
        },
    }

    local env = setmetatable({
        hs = fake,
        vkDisableRequire = true,
        vkModules = opts.vkModules,
        vkSpeechOps = opts.vkSpeechOps,
    }, { __index = _G })
    local guard = assert(loadfile(path .. "/vibekey.lua", "t", env))()
    guard.start()

    local function drainTimers(maxSteps)
        local steps = 0
        while steps < (maxSteps or 60) do
            local idx = nil
            for i, e in ipairs(pendingTimers) do
                if not e.cancelled and (not idx or e.at < pendingTimers[idx].at) then
                    idx = i
                end
            end
            if not idx then break end
            local e = table.remove(pendingTimers, idx)
            if e.at > clock then clock = e.at end
            e.fn()
            steps = steps + 1
        end
    end

    local function runWatchTicks()
        for _, it in ipairs(intervalTimers) do
            if not it.stopped and it.interval < 1 then it.fn() end
        end
    end

    local function keyEvent(evType, code, flags, isRepeat, userData)
        return {
            getType = function() return evType end,
            getKeyCode = function() return code end,
            getFlags = function() return flags or {} end,
            getProperty = function(_, prop)
                if prop == 8 then return isRepeat and 1 or 0 end
                if prop == 42 then return userData or 0 end
                return 0
            end,
        }
    end

    local function mouseEvent(evType)
        return {
            getType = function() return evType end,
            location = function() return { x = 100, y = 100 } end,
        }
    end

    local function activeAlertCount()
        local n = 0
        for _ in pairs(activeAlerts) do n = n + 1 end
        return n
    end

    return {
        guard = guard, app = app, mic = mic, window = window, teams = teams, meeting = meeting,
        clicks = clicks, alerts = alerts, replayedEvents = replayedEvents,
        activeAlertCount = activeAlertCount,
        keyTap = function(...) return keyTap(...) end,
        mouseTap = function(...) return mouseTap and mouseTap(...) end,
        keyEvent = keyEvent, mouseEvent = mouseEvent, eventTypes = eventTypes,
        drainTimers = drainTimers, watch = runWatchTicks,
        advance = function(sec) clock = clock + sec end,
        setHitElement = function(el) hitElement = el end,
        setFrontBundle = function(bid)
            opts.frontBundle = bid
            if watcherCb then watcherCb(nil, 5, { bundleID = function() return bid end }) end
        end,
    }
end

local function makeCiteAndComposerWindow(opts)
    opts = opts or {}
    local clicks = {}
    local guardCheck = opts.guardCheck or function() return true end

    local citeTextarea = {
        AXRole = "AXTextArea",
        AXDescription = "Comment on selected text",
        AXPlaceholderValue = "Add an optional comment...",
    }
    local citeVoice = makeButton({
        desc = opts.citeVoiceDesc or "Start voice input",
        enabled = opts.citeVoiceEnabled == nil and true or opts.citeVoiceEnabled,
    })
    citeVoice.performAction = function(self, action)
        assert(action == "AXPress")
        if self.AXDescription == "Stop voice input" then
            table.insert(clicks, "cite_stop")
            self.AXDescription = "Start voice input"
        else
            assert(guardCheck(), "cite voice started without verified mute")
            table.insert(clicks, "cite_record")
            if opts.citeNativeError then
                self.AXDescription = "Retry transcription"
                return self
            end
            self.AXDescription = "Stop voice input"
        end
        return self
    end
    local citeCancel = makeButton({ title = "Cancel" })
    citeCancel.performAction = function() error("FORBIDDEN: Cancel pressed") end
    local citeSave = makeButton({ title = "Save" })
    citeSave.performAction = function() error("FORBIDDEN: Save pressed") end
    local citeSend = makeButton({ title = "Send" })
    citeSend.performAction = function() error("FORBIDDEN: Send pressed") end

    local citeChildren = { citeTextarea, citeVoice, citeCancel, citeSave, citeSend }
    if opts.citeErrorText then
        table.insert(citeChildren, { AXRole = "AXStaticText", AXValue = opts.citeErrorText })
    end
    local citeRoot = makeContainer("AXGroup", citeChildren)
    attachSearch(citeRoot)

    local compTextarea = {
        AXRole = "AXTextArea",
        AXDescription = "Message Vibe Key · Offline T3 controls",
    }
    local compVoice = makeButton({ desc = opts.compVoiceDesc or "Record audio" })
    compVoice.performAction = function(self, action)
        assert(action == "AXPress")
        if self.AXDescription == "Stop voice input" then
            table.insert(clicks, "comp_stop")
            self.AXDescription = "Record audio"
        else
            assert(guardCheck(), "composer voice started without verified mute")
            table.insert(clicks, "comp_record")
            self.AXDescription = "Stop voice input"
        end
        return self
    end
    local compRoot = makeContainer("AXGroup", { compTextarea, compVoice })
    attachSearch(compRoot)

    local web = makeWeb({}, { citeRoot, compRoot }, opts.title)
    return {
        window = web, clicks = clicks,
        citeRoot = citeRoot, citeTextarea = citeTextarea, citeVoice = citeVoice,
        citeCancel = citeCancel, citeSave = citeSave, citeSend = citeSend,
        compRoot = compRoot, compTextarea = compTextarea, compVoice = compVoice,
    }
end

-- ============================================================================
-- SUITE 1: Original 14 Teams-guard checks
-- ============================================================================
local function runLegacy(opts)
    local h = makeHarness(opts)
    local k = h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, opts.repeated)
    assert(h.keyTap(k))
    assert(h.keyTap(k))
    h.drainTimers()
    if opts.unmute then h.mic.AXTitle = "Mute mic"; h.watch() end
    h.guard.stop()
    return table.concat(h.clicks, ","), table.concat(h.alerts, ",")
end

local legacyTests = {
    { {}, "mute,record", "Teams muted" },
    { { label = "Unmute mic" }, "record", "Teams muted" },
    { { label = "Unknown" }, "", "couldn't verify" },
    { { timeout = true }, "mute", "couldn't verify" },
    { { fail = true }, "mute", "couldn't verify" },
    { { lost = true }, "mute", "couldn't verify" },
    { { multi = true }, "", "couldn't verify" },
    { { noCall = true, busy = true }, "", "couldn't verify" },
    { { noCall = true }, "record", "speak now" },
    { { closed = true }, "record", "speak now" },
    { { voice = "Stop voice input" }, "stop", "" },
    { { voice = "Start voice input" }, "mute,record", "Teams muted" },
    { { unmute = true }, "mute,record,stop", "Stop speaking" },
    { { repeated = true }, "", "" },
}
for i, case in ipairs(legacyTests) do
    local actions, alerts = runLegacy(case[1])
    assert(actions == case[2] and alerts:find(case[3], 1, true),
        "legacy " .. i .. " got actions=" .. actions .. " alerts=" .. alerts)
    pass("legacy_" .. i)
end

-- ============================================================================
-- SUITE 2: Cite / Composer scoping, native errors, stray d, alert coalescing, mouse guard
-- ============================================================================
do
    -- Cite open & focused: start & stop in Cite only (short tap < 0.45s).
    local fx = makeCiteAndComposerWindow()
    local h = makeHarness({ window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks, label = "Unmute mic" })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.advance(0.08)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyUp, 2, {}, false)))
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "cite_record")
    assert(fx.compVoice.AXDescription == "Record audio")
    -- Mouse click on main composer while Cite is recording must NOT start dual recording!
    h.advance(0.30)
    h.setHitElement(fx.compVoice)
    assert(h.mouseTap(h.mouseEvent(h.eventTypes.leftMouseDown)) == true)
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "cite_record", "dual recording must be blocked")
    assert(h.alerts[#h.alerts]:find("Stop the active recording", 1, true))
    -- Second short Cmd+Shift+D tap stops Cite in same context.
    h.advance(0.4)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.advance(0.08)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyUp, 2, {}, false)))
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "cite_record,cite_stop")
    h.guard.stop()
    pass("cite_start_stop_and_dual_block")
end

do
    -- Cite open + composer focused -> composer only.
    local fx = makeCiteAndComposerWindow()
    local h = makeHarness({ window = fx.window, focused = fx.compTextarea, clicks = fx.clicks, closed = true })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "comp_record")
    assert(fx.citeVoice.AXDescription == "Start voice input")
    h.guard.stop()
    pass("cite_open_composer_focused")
end

do
    -- Cite open + ambiguous focus -> fail closed.
    local fx = makeCiteAndComposerWindow()
    local h = makeHarness({ window = fx.window, focused = { AXRole = "AXGroup", AXParent = fx.window }, clicks = fx.clicks, closed = true })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(#fx.clicks == 0 and h.alerts[#h.alerts]:find("Focus Cite comment", 1, true))
    h.guard.stop()
    pass("cite_ambiguous_focus")
end

do
    -- Cite native transcription error distinguished (native_only mode, zero fallback).
    local fx = makeCiteAndComposerWindow({ citeNativeError = true })
    local h = makeHarness({
        window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks, closed = true,
        settings = { ["vibekey.citeVoiceMode"] = "native_only" },
    })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "cite_record")
    assert(h.alerts[#h.alerts]:find("Cite voice failed in T3", 1, true), "got: " .. tostring(h.alerts[#h.alerts]))
    assert(h.guard.lastEvent.outcome == "t3_native_error")
    h.guard.stop()
    pass("cite_native_error")
end

-- ============================================================================
-- SUITE 8: Acceptance Regressions (Cite AU05 Fallback, Own-Input Check,
-- Nav/VT Residual keyUp & Workflow Questions, AppSwitcher Origin/Receiver/Timing)
-- ============================================================================
do
    -- 8A: Cite auto fallback triggers on native Cite error, verifies Teams, inserts ONLY into focused Cite AXTextArea.
    local fx = makeCiteAndComposerWindow({ citeNativeError = true })
    fx.citeTextarea.AXValue = "Existing note."
    fx.citeTextarea.AXSelectedText = ""
    fx.citeTextarea.isAttributeSettable = function(_, attr) return attr == "AXSelectedText" or attr == "AXValue" end
    fx.citeTextarea.setAttributeValue = function(self, attr, val)
        if attr == "AXSelectedText" then
            self.AXValue = (self.AXValue or "") .. val
            return true
        end
        if attr == "AXValue" then
            self.AXValue = val
            return true
        end
        return false
    end
    local listenCalls = 0
    local capturedOpts = nil
    local pendingCb = nil
    local speechOps = {
        check = function(cb)
            cb({
                available = true, onDevice = true, locale = "en-IN",
                au05InputPresent = true, au05InputAmbiguous = false,
                au05InputUid = "AppleUSBAudioEngine:AU05:AU05:202606031150:1",
                reason = "ready",
            })
        end,
        listen = function(opts, cb)
            listenCalls = listenCalls + 1
            capturedOpts = opts
            pendingCb = cb
            return {
                finalize = function()
                    if pendingCb then local f = pendingCb; pendingCb = nil; f({ ok = true, transcript = "looks good to test" }) end
                    return true
                end,
                cancel = function() pendingCb = nil end,
            }
        end,
    }
    local h = makeHarness({
        window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks,
        label = "Mute mic", vkSpeechOps = speechOps,
        settings = { ["vibekey.citeVoiceMode"] = "auto" },
    })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "mute,cite_record", "must mute Teams before native Cite then fallback")
    assert(listenCalls == 1 and capturedOpts.expectedUid == "AppleUSBAudioEngine:AU05:AU05:202606031150:1")
    assert(pendingCb ~= nil)
    -- Complete speech callback -> inserts strictly into Cite textarea (never composer, never Save/Send).
    pendingCb({ ok = true, transcript = "looks good to test" })
    assert(fx.citeTextarea.AXValue == "Existing note. looks good to test", "got: " .. tostring(fx.citeTextarea.AXValue))
    assert(fx.compVoice.AXDescription == "Record audio", "main composer must stay untouched")
    assert(h.guard.lastEvent.outcome == "inserted")
    -- Explicit on_device mode for Cite goes straight to AU05 without clicking native Cite mic,
    -- and focus loss before result discards transcript!
    fx.clicks = {}
    h.guard._test.setConfig("citeVoiceMode", "on_device")
    h.advance(0.5)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(listenCalls == 2 and #fx.clicks == 0, "on_device mode skips native Cite button")
    h.app.AXFocusedUIElement = fx.compTextarea -- focus left Cite!
    h.watch()
    if pendingCb then pendingCb({ ok = true, transcript = "SHOULD_DISCARD" }) end
    assert(not fx.citeTextarea.AXValue:find("SHOULD_DISCARD", 1, true), "focus loss must discard transcript")
    -- Test finalize() returning false cancels cleanly instead of wedging session.
    h.app.AXFocusedUIElement = fx.citeTextarea
    local badSpeechOps = {
        check = speechOps.check,
        listen = function(_, cb)
            pendingCb = cb
            return { finalize = function() return false end, cancel = function() pendingCb = nil end }
        end,
    }
    local hBad = makeHarness({
        window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks,
        closed = true, vkSpeechOps = badSpeechOps,
        settings = { ["vibekey.citeVoiceMode"] = "on_device" },
    })
    assert(hBad.keyTap(hBad.keyEvent(hBad.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hBad.drainTimers()
    hBad.advance(0.6)
    assert(hBad.keyTap(hBad.keyEvent(hBad.eventTypes.keyUp, 2, {}, false)))
    assert(hBad.guard.lastEvent and hBad.guard.lastEvent.outcome == "cancelled", "finalize()=false must fall through to cancel")
    assert(hBad.guard._test.isHoldVerified() == false, "failed finalize must not mark holdVerified")
    hBad.guard.stop()
    -- Test Teams unmuting during async speechCheck blocks BEFORE speechListen runs!
    local postCheckListen = 0
    local hRace = makeHarness({
        window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks,
        label = "Unmute mic",
        vkSpeechOps = {
            check = function(cb)
                -- Simulate Teams unmuting during the async check subprocess!
                -- Use helper below via upvalue hook.
                cb({ available = true, onDevice = true, locale = "en-IN", au05InputPresent = true, au05InputAmbiguous = false, au05InputUid = "U1", reason = "ready" })
            end,
            listen = function() postCheckListen = postCheckListen + 1; return { finalize = function() return true end, cancel = function() end } end,
        },
        settings = { ["vibekey.citeVoiceMode"] = "on_device" },
    })
    -- Mutate mic right inside check callback by replacing via local closure:
    hRace.guard.stop()
    local hRace2
    hRace2 = makeHarness({
        window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks,
        label = "Unmute mic",
        vkSpeechOps = {
            check = function(cb)
                hRace2.mic.AXTitle = "Mute mic"
                cb({ available = true, onDevice = true, locale = "en-IN", au05InputPresent = true, au05InputAmbiguous = false, au05InputUid = "U1", reason = "ready" })
            end,
            listen = function() postCheckListen = postCheckListen + 1; return { finalize = function() return true end, cancel = function() end } end,
        },
        settings = { ["vibekey.citeVoiceMode"] = "on_device" },
    })
    assert(hRace2.keyTap(hRace2.keyEvent(hRace2.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hRace2.drainTimers()
    assert(postCheckListen == 0, "Teams unmute during async speechCheck MUST block listen!")
    assert(hRace2.guard.lastEvent and hRace2.guard.lastEvent.outcome == "teams_blocked")
    hRace2.guard.stop()
    h.guard.stop()
    pass("cite_on_device_fallback_and_focus_discard")

    -- 8B: teamsState ignores ONLY own verified AU05 USB input during active monitor, never any other mic!
    local ownAu05 = {
        uid = function() return "AU05-UID-1" end,
        transportType = function() return "USB" end,
        name = function() return "AU05" end,
        inUse = function() return true end,
    }
    local builtInBusy = {
        uid = function() return "BuiltInMicrophoneDevice" end,
        transportType = function() return "Built-in" end,
        name = function() return "MacBook Pro Microphone" end,
        inUse = function() return true end,
    }
    local hAu = makeHarness({ noCall = true, inputDevices = { ownAu05 } })
    assert(hAu.guard._test.teamsState() == "unknown", "pre-capture must NOT ignore AU05 inUse")
    assert(hAu.guard._test.teamsState({ ignoreOwnInputUid = "AU05-UID-1" }) == "idle", "active monitor ignores own verified AU05")
    hAu.guard.stop()

    local hBoth = makeHarness({ noCall = true, inputDevices = { ownAu05, builtInBusy } })
    assert(hBoth.guard._test.teamsState({ ignoreOwnInputUid = "AU05-UID-1" }) == "unknown", "other active mic MUST block!")
    hBoth.guard.stop()
    pass("teams_state_own_au05_vs_other_mic")

    -- The repeated Teams check skips the window search only while nothing has changed.
    do
        local function countSearches(h)
            local n, search = 0, h.meeting.parameterizedAttributeValue
            h.meeting.parameterizedAttributeValue = function(...) n = n + 1; return search(...) end
            return function() return n end
        end
        local h = makeHarness({ label = "Unmute mic" })
        local searches = countSearches(h)
        local watch = h.guard._test.newTeamsWatch()
        for _ = 1, 4 do local st, m = watch(); assert(st == "muted" and m == h.mic) end
        assert(searches() == 1, "a muted call is searched once, then only its button is read")
        h.mic.AXTitle = "Mute mic"
        assert(watch() == "live", "unmuting must be seen on the very next check")
        h.mic.AXTitle = "Unmute mic"
        assert(watch() == "muted")
        h.mic.AXTitle = "Something new"
        assert(watch() == "unknown", "an unreadable button is never safe")
        h.mic.AXTitle = "Unmute mic"
        watch()
        local before = searches()
        watch(); assert(searches() == before)
        h.advance(2.1); watch()
        assert(searches() == before + 1, "it searches again every 2 seconds")
        h.guard.stop()

        local device = { inUse = function() return false end }
        h = makeHarness({ noCall = true, inputDevices = { device } })
        watch = h.guard._test.newTeamsWatch()
        assert(watch() == "idle" and watch() == "idle")
        device.inUse = function() return true end
        assert(watch() == "unknown", "another app using a mic must be seen on the next check")
        device.inUse = function() return false end
        assert(watch() == "idle" and watch() == "idle")
        h.teams.AXWindows = { h.meeting } -- an unmuted call opens
        assert(watch() == "live", "a new Teams window must be searched at once")
        h.guard.stop()

        h = makeHarness({ closed = true })
        assert(h.guard._test.newTeamsWatch()() == "closed")
        h.guard.stop()
        pass("teams_watch_catches_changes")
    end

    -- 8C: voice_target removes [D] dictation, re-verifies Teams on retry & post-authorize, suppresses residual keyUp.
    local vtGuards = 0
    local vtMonitorOpts = nil
    local vtMonitorStops = 0
    local vtListenDone = nil
    local vtFakeTap = nil
    local vtTimers = {}
    local vtClock = 200.0
    local vtFake = {
        application = { frontmostApplication = function() return { bundleID = function() return "com.t3tools.t3code" end } end },
        keycodes = { map = { escape = 53, ["return"] = 36, padenter = 76, up = 126, down = 125, d = 2, r = 15, a = 0, backspace = 51 } },
        eventtap = {
            event = { types = { keyDown = 10, keyUp = 11, scrollWheel = 22 }, properties = { scrollWheelEventDeltaAxis1 = 11, scrollWheelEventIsContinuous = 88, keyboardEventAutorepeat = 8 } },
            new = function(_, fn)
                local st = makeStub()
                vtFakeTap = { fn = fn, stub = st }
                return st
            end,
        },
        timer = {
            secondsSinceEpoch = function() return vtClock end,
            doAfter = function(sec, fn)
                local e = { at = vtClock + (sec or 0), fn = fn, cancelled = false }
                table.insert(vtTimers, e)
                return { stop = function() e.cancelled = true end }
            end,
        },
    }
    local T3Sub = loadSub("t3")
    local VTSub = loadSub("voice_target")
    local authFlag = false
    local vtInst = VTSub.new(vtFake, {
        t3Mod = T3Sub,
        t3 = { getCached = function() return { classified = { all = {} }, fetchedAt = vtClock } end, fetchAllThreads = function(cb) cb({ all = {}, attention = {}, allActive = {} }, nil) end },
        guardBeforeSpeech = function(onAllowed) vtGuards = vtGuards + 1; onAllowed(nil) end,
        startTeamsMonitor = function(_, opts) vtMonitorOpts = opts end,
        stopTeamsMonitor = function() vtMonitorStops = vtMonitorStops + 1 end,
        speechCheck = function(cb)
            if not authFlag then
                cb({ available = false, onDevice = true, locale = "en-IN", au05InputPresent = true, au05InputAmbiguous = false, audioAuth = "authorized", speechAuth = "notDetermined", reason = "speech_permission_required" })
            else
                cb({ available = true, onDevice = true, locale = "en-IN", au05InputPresent = true, au05InputAmbiguous = false, au05InputUid = "AU05-UID-9", audioAuth = "authorized", speechAuth = "authorized", reason = "ready" })
            end
        end,
        speechAuthorize = function(cb) authFlag = true; cb({ available = true, onDevice = true, locale = "en-IN", au05InputPresent = true, au05InputAmbiguous = false, au05InputUid = "AU05-UID-9", reason = "ready" }) end,
        speechListen = function(opts, cb)
            assert(opts.expectedUid == "AU05-UID-9")
            vtListenDone = cb
            return { terminate = function() end }
        end,
    })
    vtInst.open()
    assert(vtGuards == 1 and vtInst.getState().mode == "speech_unavailable")
    -- Press 'd' in speech_unavailable -> types into isolated manualQuery, does NOT start dictation!
    vtInst.handleKey({ getType = function() return 10 end, getKeyCode = function() return 2 end, getFlags = function() return {} end, getCharacters = function() return "d" end, getProperty = function() return 0 end })
    assert(vtInst.getState().manualQuery == "d" and vtInst.getState().mode == "manual_input")
    -- Re-open in speech_unavailable (empty query), then user-triggered [A] authorize MUST re-run guardBeforeSpeech before listening!
    vtInst.cancel()
    vtInst.open()
    assert(vtGuards == 2 and vtInst.getState().mode == "speech_unavailable")
    vtInst.handleKey({ getType = function() return 10 end, getKeyCode = function() return 0 end, getFlags = function() return {} end, getProperty = function() return 0 end })
    assert(vtGuards == 3, "post-authorize must re-verify Teams!")
    assert(vtMonitorOpts and vtMonitorOpts.ownInputUid == "AU05-UID-9")
    -- Finish listen -> monitor stops immediately!
    local stopsBefore = vtMonitorStops
    vtListenDone({ ok = false, code = "no_speech" })
    assert(vtMonitorStops > stopsBefore, "teams monitor must stop after listen")
    -- Retry MUST re-run guardBeforeSpeech!
    vtInst.retry()
    assert(vtGuards == 4, "retry must re-verify Teams!")
    -- Esc exit suppresses residual keyUp for 0.18s!
    vtInst.handleKey({ getType = function() return 10 end, getKeyCode = function() return 53 end, getFlags = function() return {} end, getProperty = function() return 0 end })
    assert(vtInst.isOpen() == false)
    assert(vtFakeTap.fn({ getType = function() return 11 end, getKeyCode = function() return 53 end, getFlags = function() return {} end, getProperty = function() return 0 end }) == true, "residual Esc keyUp swallowed")
    -- verifyTeamsSafe failing right before speechListen MUST block listen and show guard_blocked!
    local vtRaceListen = 0
    local vtRace = VTSub.new(vtFake, {
        t3Mod = T3Sub,
        t3 = { getCached = function() return { classified = { all = {} }, fetchedAt = vtClock } end, fetchAllThreads = function(cb) cb({ all = {}, attention = {}, allActive = {} }, nil) end },
        guardBeforeSpeech = function(onAllowed) onAllowed(nil) end,
        verifyTeamsSafe = function() return false, "unmuted" end,
        speechCheck = function(cb)
            cb({ available = true, onDevice = true, locale = "en-IN", au05InputPresent = true, au05InputAmbiguous = false, au05InputUid = "AU05-UID-9", reason = "ready" })
        end,
        speechListen = function() vtRaceListen = vtRaceListen + 1; return { terminate = function() end } end,
    })
    vtRace.open()
    assert(vtRaceListen == 0 and vtRace.getState().mode == "guard_blocked", "verifyTeamsSafe failure must block listen")
    vtRace.cancel()
    pass("voice_target_acceptance_hardening")

    -- 8D: AppSwitcher strict receiver==true gate, origin-checked Cmd+N replay, unified 0.26s timing.
    local AS = loadSub("appswitcher")
    local asClock = 700.0
    local asTimers = {}
    local asReplays = 0
    local frontPid = 10
    local frontBid = "com.t3tools.t3code"
    local receiverState = nil -- unknown!
    local asApp = function(pid, bid, name)
        return { pid = function() return pid end, bundleID = function() return bid end, name = function() return name end, kind = function() return 1 end, isRunning = function() return true end, activate = function() return true end }
    end
    local a1, a2 = asApp(10, "com.t3tools.t3code", "T3"), asApp(20, "com.apple.Notes", "Notes")
    local sw2 = AS.new({
        window = { orderedWindows = function() return { { application = function() return a1 end }, { application = function() return a2 end } } end },
        application = {
            frontmostApplication = function() return frontPid == 10 and a1 or a2 end,
            runningApplications = function() return { a1, a2 } end,
            watcher = { activated = 5, launched = 1, terminated = 2, new = function() return makeStub() end },
        },
        keycodes = { map = { n = 45, ["return"] = 36, padenter = 76, escape = 53 } },
        eventtap = { event = { types = { keyDown = 10, keyUp = 11, flagsChanged = 12, scrollWheel = 22 }, properties = { keyboardEventAutorepeat = 8, eventSourceUserData = 42, scrollWheelEventDeltaAxis1 = 11, scrollWheelEventIsContinuous = 88 } }, new = function() return makeStub() end },
        timer = {
            secondsSinceEpoch = function() return asClock end,
            doAfter = function(sec, fn) local e = { at = asClock + (sec or 0), fn = fn, c = false }; table.insert(asTimers, e); return { stop = function() e.c = true end } end,
        },
    }, {
        mode = "momentary_chord",
        momentaryWindowSeconds = 0.26,
        doubleTapWindowSeconds = 0.35, -- must clamp to 0.26!
        isReceiverPresent = function() return receiverState end,
        postReplayCmdN = function() asReplays = asReplays + 1 end,
    })
    sw2.start()
    assert(sw2.getStatus().doubleTapWindowSeconds == 0.26, "doubleTap must clamp to momentaryWindowSeconds")
    assert(sw2.handleEvent({ getType = function() return 10 end, getKeyCode = function() return 45 end, getFlags = function() return { cmd = true } end, getProperty = function() return 0 end }) == false, "unknown receiver must NOT intercept Cmd+N")
    receiverState = true
    assert(sw2.handleEvent({ getType = function() return 10 end, getKeyCode = function() return 45 end, getFlags = function() return { cmd = true } end, getProperty = function() return 0 end }) == true)
    assert(sw2.handleEvent({ getType = function() return 11 end, getKeyCode = function() return 45 end, getFlags = function() return { cmd = true } end, getProperty = function() return 0 end }) == true)
    -- Focus changes to Notes before 0.26s replay fires -> replay MUST be dropped!
    frontPid = 20; frontBid = "com.apple.Notes"
    for _, e in ipairs(asTimers) do if not e.c then asClock = e.at; e.fn() end end
    assert(asReplays == 0, "pending Cmd+N MUST NOT replay into different app!")
    assert(sw2.getStatus().replaysDropped >= 1)
    sw2.stop()
    pass("appswitcher_origin_and_receiver_hardening")
end

do
    -- Stray d suppression + rapid repeat alert coalescing.
    local fx = makeCiteAndComposerWindow({ citeVoiceEnabled = false })
    local h = makeHarness({ window = fx.window, focused = fx.citeTextarea, clicks = fx.clicks, closed = true })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, {}, true)))
    h.advance(0.03)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, {}, false)))
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyUp, 2, {}, false)))
    h.advance(0.20)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, {}, false)) == false)
    h.drainTimers()
    for _ = 1, 10 do
        h.advance(0.30)
        assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
        h.drainTimers()
        h.keyTap(h.keyEvent(h.eventTypes.keyUp, 2, {}, false))
    end
    assert(h.activeAlertCount() <= 1 and #h.alerts <= 4)
    h.guard.stop()
    pass("stray_d_and_alert_coalescing")
end

do
    -- Strict Save/Send/Cancel/Approve refusal & mouse-click guard.
    local fx = makeCiteAndComposerWindow()
    local h = makeHarness({ window = fx.window, focused = fx.compTextarea, clicks = fx.clicks, label = "Mute mic" })
    assert(h.guard._test.pressVoiceButton(fx.citeSave, "start") == false)
    assert(h.guard._test.pressVoiceButton(fx.citeSend, "start") == false)
    assert(h.guard._test.pressVoiceButton(fx.citeCancel, "start") == false)
    assert(h.guard._test.pressVoiceButton(makeButton({ title = "Approve" }), "start") == false)
    h.setHitElement(fx.citeSave)
    assert(h.mouseTap(h.mouseEvent(h.eventTypes.leftMouseDown)) == false)
    h.setHitElement(fx.citeSend)
    assert(h.mouseTap(h.mouseEvent(h.eventTypes.leftMouseDown)) == false)
    h.setHitElement(fx.citeCancel)
    assert(h.mouseTap(h.mouseEvent(h.eventTypes.leftMouseDown)) == false)
    h.setHitElement(fx.citeVoice)
    assert(h.mouseTap(h.mouseEvent(h.eventTypes.leftMouseDown)) == true)
    assert(h.mouseTap(h.mouseEvent(h.eventTypes.leftMouseUp)) == true)
    h.drainTimers()
    assert(table.concat(fx.clicks, ",") == "mute,cite_record")
    assert(h.guard.lastEvent.source == "click" and h.guard.lastEvent.context == "cite")
    h.guard.stop()
    local function makeHarnessAudio(inputs)
        local h = makeHarness({ noCall = true })
        -- override allInputDevices cleanly via re-loading isn't needed if we pass custom inputs in opts
        return h
    end
    local _ = makeHarnessAudio
    pass("forbidden_refusal_and_mouse_guard")
end

-- ============================================================================
-- SUITE 3: Hold-to-Talk, Tap-to-Toggle, Context Routing & Destination Lock
-- ============================================================================
do
    -- Hold >= 0.45s WITH OS autorepeat keyDowns still stops recording on release & marks holdVerified.
    local h = makeHarness({ closed = true })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(table.concat(h.clicks, ",") == "record")
    h.advance(0.40)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, true)))
    h.advance(0.10)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, true)))
    h.advance(0.05)
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyUp, 2, {}, false)))
    assert(table.concat(h.clicks, ",") == "record,stop", "hold release after autorepeats must stop recording")
    assert(h.guard._test.isHoldVerified() == true)
    h.guard.stop()
    pass("hold_to_talk_release_stops")

    -- Tap < 0.45s keeps recording active (tap-to-toggle).
    local h2 = makeHarness({ closed = true })
    assert(h2.keyTap(h2.keyEvent(h2.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h2.advance(0.12)
    assert(h2.keyTap(h2.keyEvent(h2.eventTypes.keyUp, 2, {}, false)))
    h2.drainTimers()
    assert(table.concat(h2.clicks, ",") == "record", "short tap must keep recording")
    assert(h2.guard._test.isHoldVerified() == false)
    h2.guard.stop()
    pass("tap_to_toggle_short_release")

    -- Tap-only fallback ignores long hold release.
    local h3 = makeHarness({ closed = true, settings = { ["vibekey.holdMode"] = "tap_only" } })
    assert(h3.keyTap(h3.keyEvent(h3.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h3.drainTimers()
    h3.advance(0.80)
    assert(h3.keyTap(h3.keyEvent(h3.eventTypes.keyUp, 2, {}, false)))
    assert(table.concat(h3.clicks, ",") == "record", "tap_only must NOT stop on release")
    h3.guard.stop()
    pass("tap_only_fallback")

    -- Hold release during pending start transition (right after AXPress start) stops cleanly!
    local h4 = makeHarness({ closed = true })
    assert(h4.keyTap(h4.keyEvent(h4.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    -- Advance slightly past initial 0s dispatch so start is pressed, before monitor finishes.
    h4.advance(0.01)
    h4.drainTimers(1) -- fires initial doAfter(0) -> calls pressVoiceButton("start"), schedules started()
    assert(table.concat(h4.clicks, ",") == "record", "expected start pressed")
    h4.advance(0.55)
    assert(h4.keyTap(h4.keyEvent(h4.eventTypes.keyUp, 2, {}, false)))
    h4.drainTimers()
    assert(table.concat(h4.clicks, ",") == "record,stop", "hold release during pending start must stop cleanly")
    h4.guard.stop()
    pass("hold_release_during_pending_start")
end

do
    -- T3 terminal default passthrough replays tagged Cmd+Shift+D once (no loop).
    local term = { AXRole = "AXTextArea", AXDescription = "Terminal", AXDOMClassList = { "xterm" } }
    local h = makeHarness({ focused = term, closed = true })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(#h.clicks == 0, "terminal passthrough must not start composer voice")
    assert(#h.replayedEvents == 2, "must replay Cmd+Shift+D down+up once")
    assert(h.replayedEvents[1].props[42] == 0x564B4449)
    -- Tagged replay must pass straight through tap without re-triggering.
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false, 0x564B4449)) == false)
    h.guard.stop()
    pass("t3_terminal_passthrough_tagged_replay")

    -- Non-T3 app default passthrough + opt-in Teams-guarded macOS Dictation.
    local dictPressed = false
    local menuBar = {
        AXRole = "AXMenuBar",
        AXChildren = {
            {
                AXRole = "AXMenuBarItem", AXTitle = "Edit",
                AXChildren = {
                    {
                        AXRole = "AXMenu",
                        AXChildren = {
                            {
                                AXRole = "AXMenuItem", AXTitle = "Start Dictation…", AXEnabled = true,
                                performAction = function(_, act) assert(act == "AXPress"); dictPressed = true; return true end,
                            },
                        },
                    },
                },
            },
        },
    }
    local h2 = makeHarness({ frontBundle = "com.apple.TextEdit", menuBar = menuBar, label = "Mute mic" })
    assert(h2.keyTap(h2.keyEvent(h2.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)) == false)
    assert(dictPressed == false)
    h2.guard.stop()

    local h3 = makeHarness({
        frontBundle = "com.apple.TextEdit", menuBar = menuBar, label = "Mute mic",
        settings = { ["vibekey.nonT3Mode"] = "dictation" },
    })
    assert(h3.keyTap(h3.keyEvent(h3.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)) == true)
    h3.drainTimers()
    assert(table.concat(h3.clicks, ",") == "mute", "non-T3 dictation must mute Teams first")
    assert(dictPressed == true)
    h3.guard.stop()
    pass("non_t3_passthrough_and_guarded_dictation")
end

do
    -- Destination Lock warning when thread title changes mid-recording (no send).
    local h = makeHarness({ closed = true, windowTitle = "Vibe Key / Thread Alpha" })
    assert(h.keyTap(h.keyEvent(h.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h.drainTimers()
    assert(table.concat(h.clicks, ",") == "record")
    h.window.AXTitle = "Vibe Key / Thread Beta"
    h.watch()
    assert(h.alerts[#h.alerts]:find("Thread changed while recording", 1, true),
        "expected destination lock alert, got " .. tostring(h.alerts[#h.alerts]))
    assert(h.alerts[#h.alerts]:find("unsent", 1, true))
    h.guard.stop()
    pass("destination_lock_warning")
end

-- ============================================================================
-- SUITE 4: Device Status (read-only state machine, stale age, zero polling)
-- ============================================================================
do
    local Device = loadSub("device")
    local clock = 1000
    local tasksStarted = 0
    local periodicTimers = 0
    local devFake = {
        usb = {
            attachedDevices = function() return { { vendorID = 0xfff1, productID = 0x00dd } } end,
            watcher = { new = function() return makeStub() end },
        },
        timer = { doEvery = function() periodicTimers = periodicTimers + 1; return makeStub() end },
        json = { decode = function(s) return s end },
        task = {
            new = function(_, cb)
                tasksStarted = tasksStarted + 1
                return { start = function() end, terminate = function() end, _cb = cb }
            end,
        },
    }
    local dev = Device.new(devFake, {
        binPath = "/fake/vk-status",
        fileExists = function() return true end,
        now = function() return clock end,
        staleAfterSeconds = 300,
        activityCooldownSeconds = 300,
    })
    dev.start()
    assert(periodicTimers == 0, "device module must have ZERO periodic polling timers")
    assert(dev.isReceiverPresent() == true)
    assert(dev.getSummary(clock).state == "unknown")

    dev.applyQueryResult({ receiverPresent = true, keypadResponding = true, state = "awake", batteryPercent = 84, voltageMv = 4020, charging = false, firmware = "4.4.2" }, clock)
    assert(dev.getSummary(clock).state == "awake" and dev.getSummary(clock).batteryPercent == 84)

    -- After 301s with no new response, honestly reports stale!
    local stale = dev.getSummary(clock + 301)
    assert(stale.state == "stale" and stale.stale == true)
    assert(stale.headline:find("84%", 1, true) and stale.headline:find("may be asleep", 1, true))

    -- Activity cooldown prevents spamming queries.
    dev.noteKeypadActivity()
    assert(tasksStarted == 0, "within cooldown must not query")
    clock = clock + 301
    dev.noteKeypadActivity()
    assert(tasksStarted == 1)
    dev.noteKeypadActivity()
    assert(tasksStarted == 1, "in-flight query must serialize")
    dev.stop()

    -- Unplugged receiver.
    local sumUnplugged = Device.computeSummary({ receiverPresent = false, keypadState = "unplugged" }, clock)
    assert(sumUnplugged.state == "unplugged" and sumUnplugged.batteryPercent == nil)
    pass("device_state_machine_and_no_polling")
end

-- ============================================================================
-- SUITE 5: Menubar badges, callbacks & Destination Lock Pill
-- ============================================================================
do
    local Menubar = loadSub("menubar")
    local called = {}
    local canvases = {}
    local mbFake = {
        canvas = {
            windowLevels = { overlay = 10 },
            windowBehaviors = { canJoinAllSpaces = 1, stationary = 2, ignoresCycle = 4 },
            new = function()
                local c = { deleted = false, elems = {} }
                c.appendElements = function(self, es) for _, e in ipairs(es) do table.insert(self.elems, e) end end
                c.behavior = function() return c end
                c.level = function() return c end
                c.clickActivating = function() return c end
                c.show = function() return c end
                c.delete = function(self) self.deleted = true end
                c.imageFromCanvas = function() return { template = function() end } end
                table.insert(canvases, c)
                return c
            end,
        },
        screen = { mainScreen = function() return { frame = function() return { x = 0, y = 0, w = 1440, h = 900 } end } end },
        menubar = {
            new = function()
                local m = {}
                m.setIcon = function(self, i) self.icon = i end
                m.setTitle = function(self, t) self.title = t end
                m.setTooltip = function(self, t) self.tip = t end
                m.setMenu = function(self, fn) self.menuFn = fn end
                m.delete = function(self) self.deleted = true end
                return m
            end,
        },
    }
    local mb = Menubar.new(mbFake, {
        getStatus = function()
            return {
                guardEnabled = true, teamsState = "muted", voicePhase = "recording", voiceContext = "cite",
                activeThreadTitle = "Thread A", destinationChanged = false,
                holdMode = "auto", holdVerified = false, guardMouseClicks = true,
                t3TerminalMode = "passthrough", nonT3Mode = "passthrough", appSwitcherMode = "off",
                doubleEscNav = false, deviceSummary = { receiverLabel = "Connected", headline = "84% · awake" },
            }
        end,
        checkBatteryNow = function() called.battery = true end,
        openAppSwitcher = function() called.appSwitcher = true end,
        setAppSwitcherMode = function(m) called.appMode = m end,
    })
    mb.start()
    local items = mb.buildMenuItems()
    local function findAndRun(list, needle)
        for _, it in ipairs(list) do
            if it.title and it.title:find(needle, 1, true) and it.fn then it.fn(); return true end
            if it.menu and findAndRun(it.menu, needle) then return true end
        end
        return false
    end
    assert(findAndRun(items, "Check Battery and Dial") and called.battery)
    assert(findAndRun(items, "Switch App") and called.appSwitcher)
    assert(findAndRun(items, "Switch Apps from the Dial") and called.appMode == "momentary_chord")
    mb.showDestinationPill("Thread A", false)
    assert(mb.getDestinationPillState().title == "Thread A")
    mb.showDestinationPill("Thread A", true)
    assert(mb.getDestinationPillState().changed == true)
    mb.hideDestinationPill()
    mb.stop()
    pass("menubar_and_destination_pill")
end

-- ============================================================================
-- SUITE 6: T3 Client, Agent Navigator (stale/resolved re-check) & Voice Target
-- ============================================================================
do
    local T3 = loadSub("t3")
    local Nav = loadSub("nav")
    local VoiceTarget = loadSub("voice_target")

    assert(T3.toDeepLink("https://app.t3.codes/threads/env1/mcp%3Aabc") == "t3code://threads/env1/mcp%3Aabc")
    assert(T3.toDeepLink("http://evil.example/threads/a/b") == nil)

    local t1 = { threadId = "t1", projectId = "p1", projectName = "VibeKey", title = "Fix Cite dictation", status = "waiting", waitingForInput = true, updatedAt = "2026-12-21T10:00:00Z", link = "https://app.t3.codes/threads/e1/t1" }
    local t2 = { threadId = "t2", projectId = "p1", projectName = "VibeKey", title = "Ship login fix", status = "running", waitingForInput = false, updatedAt = "2026-12-21T09:00:00Z", link = "https://app.t3.codes/threads/e1/t2" }
    local classified = T3.classifyThreads({ t2, t1 }, {})
    assert(classified.attention[1].threadId == "t1", "needs_input must sort first")

    local mSingle = T3.matchThreadsByQuery("open the fix cite dictation thread", classified.all)
    assert(mSingle.kind == "single" and mSingle.top.thread.threadId == "t1")
    local t1b = { threadId = "t3", projectId = "p2", projectName = "Other", title = "Fix Cite layout", status = "waiting", waitingForInput = false, link = "https://app.t3.codes/threads/e1/t3" }
    local mAmbig = T3.matchThreadsByQuery("fix cite", { t1, t1b })
    assert(mAmbig.kind == "ambiguous", "close matches must NOT guess")
    assert(T3.matchThreadsByQuery("", classified.all).kind == "empty")
    assert(T3.matchThreadsByQuery("nonexistent zebra", classified.all).kind == "none")
    -- compareThreadState MUST reject threadId mismatch and detect archived flips.
    local mismatchCmp = T3.compareThreadState({ threadId = "t1", status = "waiting" }, { threadId = "t2", status = "waiting" })
    assert(mismatchCmp == "vanished", "threadId mismatch must not return ok")
    local archCmp = T3.compareThreadState({ threadId = "t1", status = "waiting", archived = false }, { threadId = "t1", status = "waiting", archived = true })
    assert(archCmp == "changed", "archived flip must return changed")
    local unread = T3.classifyThreads({
        { threadId = "r", title = "R", status = "running" },
        { threadId = "f", title = "F", status = "completed", unread = true },
        { threadId = "o", title = "O", status = "completed" },
        { threadId = "s", title = "S", status = "completed", unread = true, settled = true },
        { threadId = "q", title = "Q", status = "running", waitingForInput = true },
    }, {})
    assert(#unread.attention == 2 and unread.attention[1].threadId == "q" and unread.attention[2].threadId == "f")
    assert(#unread.allActive == 4 and unread.allActive[1].threadId == "q", "waiting threads sort first; settled ones stay out")
    pass("t3_deeplink_classify_and_matcher")

    -- Settled and snoozed threads are never read for the list; one thread is found in any state.
    do
        local t, stamp, queries = 1000, 900, {}
        local fake = {
            fs = { attributes = function() return { modification = stamp, size = 1 } end },
            json = { decode = function() return { { threadId = "a", projectId = "p", title = "A", status = "running", settled = 0, snoozed = 0, pinned = 0, unread = 0, waiting = 0 } } end },
            task = { new = function(_, cb, args)
                queries[#queries + 1] = args[#args]
                return { start = function() cb(0, "[]", ""); return true end, terminate = function() end }
            end },
        }
        local dir = os.tmpname(); os.remove(dir)
        assert(os.execute("mkdir -p '" .. dir .. "/userdata' && printf env1 > '" .. dir .. "/userdata/environment-id'"))
        local client = T3.new(fake, { baseDir = dir, dbPath = dir .. "/db", now = function() return t end, timeoutSeconds = 0 })
        local got
        local function read(fn) got = nil; client[fn](function(c) got = c end) end

        read("fetchIfChanged")
        assert(#queries == 1 and got.allActive[1].threadId == "a")
        assert(queries[1]:find("AND NOT settled AND NOT snoozed", 1, true) and not queries[1]:find("%%s\n"))
        t = 1020; read("fetchIfChanged")
        assert(#queries == 1 and got and client.getCached().fetchedAt == 1020, "unchanged data is not read again")
        stamp = 1030; t = 1040; read("fetchIfChanged")
        assert(#queries == 2, "changed data is read")
        stamp = 1059; t = 1060; read("fetchIfChanged")
        t = 1080; read("fetchIfChanged")
        assert(#queries == 4, "data written a moment before a read is read again")
        t = 1400; read("fetchIfChanged")
        assert(#queries == 5, "a snooze can end without a write, so it still reads every few minutes")
        t = 1401; read("fetchAllThreads")
        assert(#queries == 6, "opening the list always reads")
        client.refreshThread({ threadId = "it's" }, function() end)
        assert(queries[7]:find("AND t.thread_id='it''s'", 1, true) and not queries[7]:find("NOT settled", 1, true))
        os.execute("rm -r '" .. dir .. "'")
        pass("t3_reads_only_open_threads_when_changed")
    end

    -- Navigator: pending question resolves while selected -> blocks 1st Enter, opens on 2nd explicit Enter.
    local opened = {}
    local freshT1 = { threadId = "t1", projectId = "p1", projectName = "VibeKey", title = "Fix Cite dictation", status = "waiting", waitingForInput = false, deepLink = "t3code://threads/e1/t1" }
    local navFake = {
        application = { frontmostApplication = function() return { bundleID = function() return "com.t3tools.t3code" end } end },
        keycodes = { map = { escape = 53, ["return"] = 36, up = 126, down = 125, tab = 48, v = 9, d = 2 } },
        eventtap = { event = { types = { keyDown = 10, keyUp = 11, scrollWheel = 22 }, properties = { scrollWheelEventDeltaAxis1 = 11, scrollWheelEventIsContinuous = 88, keyboardEventAutorepeat = 8 } }, new = function() return makeStub() end },
        timer = { secondsSinceEpoch = function() return 100 end },
    }
    local nav = Nav.new(navFake, {
        t3Mod = T3,
        t3 = {
            fetchAllThreads = function(cb) cb(classified, nil) end,
            getCached = function() return classified end,
            refreshThread = function(_, cb) cb(freshT1, nil) end,
            openThread = function(th) table.insert(opened, th.threadId); return true end,
        },
        isBusyOrOtherModal = function() return false end,
    })
    assert(nav.isOpen() == false)
    nav.open()
    assert(nav.isOpen() == true)
    local function kev(code, fl)
        return { getType = function() return 10 end, getKeyCode = function() return code end,
            getFlags = function() return fl end, getProperty = function() return 0 end }
    end
    assert(nav.handleKey(kev(45, { cmd = true })) == true, "dial press must not reach T3 as New Chat")
    assert(#opened == 0, "changed/resolved thread MUST block first Enter!")
    assert(nav.getState().warning and nav.getState().warning.text:find("changed", 1, true))
    nav.confirmSelected()
    assert(#opened == 1 and opened[1] == "t1", "second explicit Enter opens thread")
    assert(nav.isOpen() == false)
    pass("navigator_stale_reconfirm")

    -- Voice Target: Teams guard blocks BEFORE speech check/listen!
    local speechCalled = false
    local vtOpened = {}
    local vt = VoiceTarget.new(navFake, {
        t3Mod = T3,
        t3 = {
            getCached = function() return classified end,
            fetchAllThreads = function(cb) cb(classified, nil) end,
            refreshThread = function(_, cb) cb(t1, nil) end,
            openThread = function(th) table.insert(vtOpened, th.threadId); return true end,
        },
        guardBeforeSpeech = function(_, onBlocked) onBlocked("unverified") end,
        speechCheck = function() speechCalled = true end,
        speechListen = function() speechCalled = true end,
    })
    vt.open()
    assert(speechCalled == false, "speech MUST NOT run when Teams guard blocks!")
    assert(vt.getState().mode == "guard_blocked")
    vt.cancel()

    -- Voice Target: single match requires explicit preview + confirm (never auto-opens!).
    local vt2 = VoiceTarget.new(navFake, {
        t3Mod = T3,
        t3 = {
            getCached = function() return classified end,
            fetchAllThreads = function(cb) cb(classified, nil) end,
            refreshThread = function(_, cb) cb(t1, nil) end,
            openThread = function(th) table.insert(vtOpened, th.threadId); return true end,
        },
        guardBeforeSpeech = function(onAllowed) onAllowed(nil) end,
        speechCheck = function(cb) cb({ available = true, onDevice = true, locale = "en-IN", audioAuth = "authorized", speechAuth = "authorized", reason = "ready" }) end,
        speechListen = function(_, cb) cb({ ok = true, transcript = "Fix Cite dictation", locale = "en-IN", onDevice = true }) end,
    })
    vt2.open()
    assert(vt2.getState().mode == "confirm_single", "expected confirm_single, got " .. tostring(vt2.getState().mode))
    assert(#vtOpened == 0, "MUST NOT auto-open without explicit confirmation!")
    vt2.confirm()
    assert(#vtOpened == 1 and vtOpened[1] == "t1")
    pass("voice_target_guard_and_explicit_confirm")

    -- Voice Target: honest unauthorized state never calls authorize automatically.
    local authCalls = 0
    local vt3 = VoiceTarget.new(navFake, {
        t3Mod = T3,
        t3 = { getCached = function() return classified end, fetchAllThreads = function(cb) cb(classified, nil) end },
        guardBeforeSpeech = function(onAllowed) onAllowed(nil) end,
        speechCheck = function(cb) cb({ available = false, onDevice = true, locale = "en-IN", audioAuth = "authorized", speechAuth = "notDetermined", reason = "speech_permission_required" }) end,
        speechAuthorize = function(cb) authCalls = authCalls + 1; cb({ available = false, reason = "denied" }) end,
    })
    vt3.open()
    assert(vt3.getState().mode == "speech_unavailable")
    assert(authCalls == 0, "must NEVER silently request speech permission")
    vt3.cancel()
    pass("voice_target_no_silent_permission")

    -- Voice Target: ambiguous spoken name enters disambiguate (never guesses), stale target blocks 1st Enter, focus loss cancels.
    local t1Alt = { threadId = "t3", projectId = "p2", projectName = "Other", title = "Fix Cite layout", status = "waiting", waitingForInput = false, deepLink = "t3code://threads/e1/t3", link = "https://app.t3.codes/threads/e1/t3" }
    local ambigClassified = T3.classifyThreads({ t1, t1Alt }, {})
    local vtAmbigOpened = {}
    local vt4 = VoiceTarget.new(navFake, {
        t3Mod = T3,
        t3 = {
            getCached = function() return ambigClassified end,
            fetchAllThreads = function(cb) cb(ambigClassified, nil) end,
            refreshThread = function(_, cb) cb(freshT1, nil) end,
            openThread = function(th) table.insert(vtAmbigOpened, th.threadId); return true end,
        },
        guardBeforeSpeech = function(onAllowed) onAllowed(nil) end,
        speechCheck = function(cb) cb({ available = true, onDevice = true, locale = "en-IN", audioAuth = "authorized", speechAuth = "authorized", reason = "ready" }) end,
        speechListen = function(_, cb) cb({ ok = true, transcript = "fix cite", locale = "en-IN", onDevice = true }) end,
    })
    vt4.open()
    assert(vt4.getState().mode == "disambiguate", "ambiguous speech must disambiguate, got " .. tostring(vt4.getState().mode))
    assert(#vtAmbigOpened == 0)
    -- Select t1 (waitingForInput=true) whose fresh state resolved (waitingForInput=false) -> block 1st Enter!
    local idxT1 = 1
    for i, m in ipairs(vt4.getState().matches) do
        local th = m.thread or m
        if th.threadId == "t1" then idxT1 = i; break end
    end
    vt4.selectIndex(idxT1)
    vt4.confirm()
    assert(#vtAmbigOpened == 0, "stale/resolved voice target must block first confirm")
    assert(vt4.getState().warning and vt4.getState().warning.text:find("changed", 1, true))
    vt4.confirm()
    assert(#vtAmbigOpened == 1 and vtAmbigOpened[1] == "t1")
    pass("voice_target_disambiguate_and_stale_reconfirm")

    -- Toggle live mouse guard off/on cleanly.
    local fxM = makeCiteAndComposerWindow()
    local hm = makeHarness({ window = fxM.window, focused = fxM.compTextarea, clicks = fxM.clicks, label = "Mute mic" })
    hm.setHitElement(fxM.citeVoice)
    assert(hm.mouseTap(hm.mouseEvent(hm.eventTypes.leftMouseDown)) == true)
    hm.guard._test.setConfig("guardMouseClicks", false)
    assert(hm.mouseTap(hm.mouseEvent(hm.eventTypes.leftMouseDown)) == false)
    hm.guard._test.setConfig("guardMouseClicks", true)
    hm.guard.stop()
    pass("live_mouse_guard_toggle")
end

-- ============================================================================
-- SUITE 7: Mac Running-App Switcher (Zero Hijack, Chords, Replay, Voice Block)
-- ============================================================================
do
    local AppSwitcher = loadSub("appswitcher")
    local clock = 500.0
    local timers = {}
    local activated = {}
    local replayed = 0
    local receiver = true
    local voiceBusy = false
    local otherModal = false

    local function fakeApp(pid, bid, name, running)
        local r = running == nil and true or running
        return {
            pid = function() return pid end,
            bundleID = function() return bid end,
            name = function() return name end,
            kind = function() return 1 end,
            isRunning = function() return r end,
            setRunning = function(v) r = v end,
            activate = function(_, allWin)
                assert(bid ~= "com.google.Chrome", "Chrome MUST NOT be activated in tests!")
                table.insert(activated, { bid = bid, allWin = allWin })
                return true
            end,
        }
    end
    local appT3 = fakeApp(1, "com.t3tools.t3code", "T3 Code (Nightly)")
    local appTerm = fakeApp(2, "com.apple.Terminal", "Terminal")
    local appNotes = fakeApp(3, "com.apple.Notes", "Notes")
    local allApps = { appT3, appTerm, appNotes }

    local asFake = {
        window = { orderedWindows = function() return { { application = function() return appT3 end }, { application = function() return appTerm end } } end },
        application = { runningApplications = function() return allApps end, watcher = { activated = 5, launched = 1, terminated = 2, new = function() return makeStub() end } },
        keycodes = { map = { n = 45, ["return"] = 36, padenter = 76, escape = 53, up = 126, down = 125, left = 123, right = 124 } },
        eventtap = {
            event = {
                types = { keyDown = 10, keyUp = 11, flagsChanged = 12, scrollWheel = 22 },
                properties = { keyboardEventAutorepeat = 8, eventSourceUserData = 42, scrollWheelEventDeltaAxis1 = 11, scrollWheelEventIsContinuous = 88 },
            },
            new = function() return makeStub() end,
        },
        timer = {
            secondsSinceEpoch = function() return clock end,
            doAfter = function(sec, fn)
                local e = { at = clock + (sec or 0), fn = fn, cancelled = false }
                table.insert(timers, e)
                return { stop = function() e.cancelled = true end }
            end,
        },
    }

    local function evKey(et, code, flags, ud)
        return {
            getType = function() return et end,
            getKeyCode = function() return code end,
            getFlags = function() return flags or {} end,
            getProperty = function(_, prop)
                if prop == 8 then return 0 end
                if prop == 42 then return ud or 0 end
                return 0
            end,
        }
    end
    local function evScroll(dy)
        return {
            getType = function() return 22 end,
            getProperty = function(_, prop)
                if prop == 11 then return dy end
                if prop == 88 then return 0 end
                return 0
            end,
        }
    end
    local function fireTimersUpTo(t)
        for i = #timers, 1, -1 do
            local e = timers[i]
            if not e.cancelled and e.at <= t then
                table.remove(timers, i)
                clock = e.at
                e.fn()
            end
        end
    end

    -- Model Dock's process switcher, including a selection disappearing
    -- between browsing and the key that confirms it.
    local visible, index, releases = false, 2, 0
    local dock = {
        visible = function() return visible end,
        show = function() visible = true;index = 2 end,
        selection = function()
            if visible and allApps[index].isRunning() then return index,allApps[index] end
        end,
        step = function(delta) index = (index-1+delta) % #allApps + 1 end,
        finish = function(confirm)
            releases=releases+1
            if confirm and visible then allApps[index].activate() end
            visible=false
        end,
    }
    local sw = AppSwitcher.new(asFake, {
        dock = dock,
        mode = "off",
        now = function() return clock end,
        isVoiceBusy = function() return voiceBusy end,
        isOtherModalOpen = function() return otherModal end,
        isReceiverPresent = function() return receiver end,
        postReplayCmdN = function() replayed = replayed + 1 end,
    })
    sw.start()
    -- Default "off": zero hijack of Cmd+N / Esc / Return / scroll.
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == false)
    assert(sw.handleEvent(evKey(10, 53, {})) == false)
    assert(sw.handleEvent(evKey(10, 36, {})) == false)
    assert(sw.handleEvent(evScroll(2)) == false)

    -- Opt-in hold_chord: Hold Cmd+N + rotate opens picker (zero Cmd+N/scroll leak), browse highlights only, confirm activates!
    sw.setMode("hold_chord")
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == true, "Cmd+N deferred")
    assert(sw.handleEvent(evScroll(-2)) == true, "scroll consumed while chord held")
    assert(sw.isOpen() == true and #activated == 0, "browse MUST NOT activate")
    -- Releasing entry Cmd+N keyUp must be swallowed without confirming!
    assert(sw.handleEvent(evKey(11, 45, { cmd = true })) == true)
    assert(sw.isOpen() == true and #activated == 0)
    -- Confirm with Return switches to selected running app (NOT Chrome, NOT T3 if index moved to Terminal).
    assert(sw.getState().selectedIndex == 2)
    assert(sw.handleEvent(evKey(10, 36, {})) == true)
    assert(#activated == 1 and activated[1].bid == "com.apple.Terminal")
    assert(sw.handleEvent(evKey(11, 36, {})) == true, "residual Return keyUp swallowed")
    pass("appswitcher_hold_chord_and_confirm")

    -- Opt-in momentary_chord: single tap replays Cmd+N once; quick Cmd+N + rotate opens HUD without replay!
    sw.setMode("momentary_chord")
    clock = 510.0; replayed = 0
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == true)
    assert(sw.handleEvent(evKey(11, 45, { cmd = true })) == true)
    fireTimersUpTo(510.45)
    assert(replayed == 1, "single momentary Cmd+N must replay once")
    -- Tagged replay passes straight through.
    assert(sw.handleEvent(evKey(10, 45, { cmd = true }, AppSwitcher.REPLAY_TAG)) == false)
    clock = 511.0
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })))
    assert(sw.handleEvent(evKey(11, 45, {})))
    fireTimersUpTo(511.36)
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })))
    assert(sw.handleEvent(evKey(11, 45, {})))
    assert(sw.isOpen() and replayed == 1)
    local prior = sw.getState().selectedIndex
    assert(sw.handleEvent(evScroll(-1)) and sw.getState().selectedIndex ~= prior)
    sw.cancel("test")
    pass("double_press_360ms_and_one_detent")
    -- Quick Cmd+N + rotate opens HUD with zero replay.
    replayed = 0; clock = 512.0
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == true)
    assert(sw.handleEvent(evKey(11, 45, { cmd = true })) == true)
    assert(sw.handleEvent(evScroll(2)) == true)
    assert(sw.isOpen() == true and replayed == 0)
    sw.cancel("test")
    assert(sw.handleEvent(evKey(11, 45, {})) ~= nil)
    clock = 700
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) and sw.handleEvent(evKey(11, 45, { cmd = true })))
    assert(sw.handleEvent(evScroll(2)) and sw.isOpen())
    -- 6s idle timeout cancels cleanly with zero activation!
    fireTimersUpTo(707.0)
    assert(sw.isOpen() == false and #activated == 1)
    pass("appswitcher_momentary_replay_and_timeout")

    -- Voice-busy & receiver-unplugged & other-modal & terminated-app refusal.
    voiceBusy = true
    sw.open()
    assert(sw.isOpen() == false, "must not open while recording/mute-checking")
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == false, "must not hijack when voice busy")
    voiceBusy = false; otherModal = true
    sw.open()
    assert(sw.isOpen() == false, "must not open when another modal is open")
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == false, "must not hijack when another modal is open")
    otherModal = false; receiver = false
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == false, "must not hijack when receiver unplugged")
    receiver = true
    -- Double-tap Cmd+N in momentary_chord opens HUD with zero Cmd+N leak, Esc cancels with zero activation + swallows keyUp!
    sw.setMode("momentary_chord")
    replayed = 0; clock = 730.0
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == true)
    assert(sw.handleEvent(evKey(11, 45, { cmd = true })) == true)
    clock = 730.12
    assert(sw.handleEvent(evKey(10, 45, { cmd = true })) == true)
    assert(sw.isOpen() == true and replayed == 0)
    assert(sw.handleEvent(evKey(11, 45, { cmd = true })) == true)
    assert(sw.handleEvent(evKey(10, 53, {})) == true)
    assert(sw.isOpen() == false and #activated == 1)
    assert(sw.handleEvent(evKey(11, 53, {})) == true, "residual Esc keyUp swallowed")
    sw.open()
    assert(sw.isOpen() == true)
    local selected = allApps[sw.getState().selectedIndex]
    assert(selected, "must select a running app")
    selected.setRunning(false)
    sw.confirm()
    assert(#activated == 1, "terminated app MUST NOT be activated or launched")
    sw.cancel("esc")
    selected.setRunning(true)
    assert(sw.open() and visible)
    assert(sw.handleEvent(evKey(10,64,{})) and not visible and #activated==1)
    assert(sw.open() and visible)
    voiceBusy=true
    sw.confirm()
    assert(not visible and #activated==1)
    voiceBusy=false
    assert(sw.open() and visible)
    local before=releases
    sw.stop()
    assert(not visible and #activated==1 and releases==before+1)
    pass("native_switcher_cancel_cross_voice_and_shutdown")
    pass("appswitcher_safety_gates")
end

-- ============================================================================
-- SUITE 9: Menu Bar Visibility Failover (macOS 27), VK Chip, Pointer Shortcut,
-- Honest Labels, Zero Passive AX Polling, & AU05 Wheel Readback States
-- ============================================================================
do
    local Menubar = loadSub("menubar")

    -- 9A: Honest badges & Teams labels (no false "REC·M" label!).
    local icon = Menubar._resolveIconState
    local function rec(ctx) return icon({ guardEnabled = true, voicePhase = "recording", voiceContext = ctx }) end
    assert(rec("non_t3") == "dictation" and rec("macos_dictation") == "dictation", "Dictation must not look like a T3 recording")
    assert(rec("cite") == "recording" and rec("composer") == "recording")
    assert(icon({ voicePhase = "recording", destinationChanged = true }) == "attention")
    assert(icon({ voicePhase = "checking" }) == "checking")
    assert(icon({ guardEnabled = false, voicePhase = "idle" }) == "paused")
    assert(icon({ deviceSummary = { receiverPresent = false } }) == "unplugged")
    assert(icon({ deviceSummary = { wheelMismatch = true } }) == "attention")
    assert(icon({ receiverKeys = "conflict" }) == "attention")
    for pct, want in pairs({ [0] = "red", [9] = "red", [10] = "orange", [29] = "orange", [30] = "green", [100] = "green" }) do
        assert(Menubar._batteryLevel({ batteryPercent = pct }) == want, "battery color at " .. pct)
    end
    assert(Menubar._batteryLevel({ batteryPercent = 80, receiverPresent = false }) == nil)
    assert(icon({ receiverKeys = "mapped", deviceSummary = { batteryPercent = 70 } }) == "idle")
    assert(Menubar._formatStatusLine({ guardEnabled = false }):find("mic key is off", 1, true))
    assert(Menubar._formatStatusLine({ teamsState = "unknown" }):find("Mic blocked", 1, true))
    assert(Menubar._formatTeamsState("closed") == "Teams not running")
    assert(Menubar._formatTeamsState("idle") == "Teams running (no active call)")
    assert(Menubar._formatTeamsState("muted") == "Teams in call (muted)")
    assert(Menubar._formatTeamsState("live"):find("LIVE mic", 1, true))
    assert(Menubar._formatTeamsState("unknown"):find("fails closed", 1, true))
    pass("menubar_honest_badges_and_teams_labels")

    -- 9B: Minimal native macOS menu (~5 top-level rows), zero floating VK chip,
    -- macOS 27 read-only visibility diagnostics (never relies on isInMenuBar/frame alone),
    -- and Ctrl+Opt+K pointer menu popup.
    local fakeClock = 1000
    local fakeFrame = { x = 0, y = 982, w = 34, h = 0 }
    local fakeInBar = true
    local fakeAXExtras = nil
    local axProbeCalls = 0
    local popupCalls = {}
    local floatingCanvasesCreated = 0
    local statusLiveFlags = {}
    local curStatus = {
        guardEnabled = true,
        teamsState = "idle",
        voicePhase = "idle",
        speechReady = false,
        deviceSummary = {
            receiverPresent = true,
            receiverLabel = "Receiver plugged in",
            state = "awake",
            batteryPercent = 80,
            headline = "Awake · 80%",
            wheelStatus = "mismatched",
            wheelMismatch = true,
            wheelLabel = "MISMATCH: factory scroll (slot4=Scroll6, slot5=Scroll5)",
            wheelDetail = "Expected slot4=Scroll5, slot5=Scroll6 (read-only check)",
        },
    }

    local mb2Fake = {
        host = { interfaceStyle = function() return "Dark" end },
        mouse = { absolutePosition = function() return { x = 640, y = 420 } end },
        timer = {
            secondsSinceEpoch = function() return fakeClock end,
            doAfter = function(_, fn) return { stop = function() end, _fn = fn } end,
        },
        application = {
            applicationsForBundleID = function(bid)
                if bid == "org.hammerspoon.Hammerspoon" then return { { id = "hs" } } end
                return {}
            end,
        },
        axuielement = {
            applicationElement = function()
                axProbeCalls = axProbeCalls + 1
                return {
                    attributeValue = function(_, attr)
                        if attr == "AXExtrasMenuBar" then return fakeAXExtras end
                        return nil
                    end,
                }
            end,
        },
        screen = {
            primaryScreen = function()
                return {
                    fullFrame = function() return { x = 0, y = 0, w = 1512, h = 982 } end,
                    frame = function() return { x = 0, y = 33, w = 1512, h = 949 } end,
                }
            end,
        },
        canvas = {
            windowLevels = { floating = 3, status = 25, overlay = 102 },
            windowBehaviors = { canJoinAllSpaces = 1, stationary = 2, ignoresCycle = 4 },
            new = function(f)
                -- Only 18x18 icon canvas should ever be created (NEVER a floating VK chip canvas!).
                if f.w ~= 18 or f.h ~= 18 then floatingCanvasesCreated = floatingCanvasesCreated + 1 end
                local c = { _frame = f, deleted = false, elems = {} }
                c.appendElements = function(self, es) for _, e in ipairs(es) do table.insert(self.elems, e) end end
                c.level = function() return c end
                c.behaviorAsLabels = function() return c end
                c.behavior = function() return c end
                c.clickActivating = function() return c end
                c.show = function() return c end
                c.delete = function(self) self.deleted = true end
                c.imageFromCanvas = function() return { template = function() end } end
                return c
            end,
        },
        menubar = {
            new = function(_, autosave)
                assert(autosave == "VibeKey", "must preserve VibeKey autosaveName")
                local m = {}
                m.isInMenuBar = function() return fakeInBar end
                m.returnToMenuBar = function() return m end
                m.frame = function() return fakeFrame end
                m.setIcon = function(self, i) self.icon = i end
                m.setTitle = function(self, t) self.title = t end
                m.setTooltip = function(self, t) self.tip = t end
                m.setMenu = function(self, fn) self.menuFn = fn end
                m.popupMenu = function(self, pt)
                    table.insert(popupCalls, { pt = pt, items = self.menuFn and self.menuFn() or {} })
                end
                m.delete = function(self) self.deleted = true end
                return m
            end,
        },
    }

    local mb2 = Menubar.new(mb2Fake, {
        getStatus = function(opts)
            table.insert(statusLiveFlags, opts and opts.live)
            return curStatus
        end,
    })
    mb2.start()

    -- Case 1: macOS 27 (0, 982, 34, 0) frame -> nativeVisible=false with ZERO AX calls and ZERO floating chip canvas!
    local v1 = mb2.getVisibilityState()
    assert(v1.nativeVisible == false and v1.reason == "frame_invalid", "expected frame_invalid, got: " .. tostring(v1.reason))
    assert(axProbeCalls == 0, "zero-height/offbar frame must not waste AX calls")
    assert(floatingCanvasesCreated == 0, "MUST NEVER create a floating VK chip canvas")
    assert(mb2.getFallbackChipState == nil, "floating chip API must be removed")

    -- Verify passive update passed live=false!
    assert(statusLiveFlags[#statusLiveFlags] == false, "passive menubar.update must pass live=false")

    -- Pointer shortcut pops up the compact native menu (~5 non-separator top-level rows)!
    assert(mb2.popupMenuAtPointer() == true)
    assert(#popupCalls == 1 and popupCalls[1].pt.x == 640 and popupCalls[1].pt.y == 420)
    assert(statusLiveFlags[#statusLiveFlags] == true, "opening menu must pass live=true")

    local topItems = popupCalls[1].items
    local titles, settingsSub = {}, nil
    for _, it in ipairs(topItems) do
        if it.title ~= "-" then titles[#titles + 1] = it.title end
        if it.title == "Settings" then settingsSub = it.menu end
    end
    assert(table.concat(titles, "|") == "Vibe Key  80%|Ready|⚠ Dial direction was reset|Switch App  ⌃⌥A|Go to Thread  ⌃⌥N|Keypad Guide|Settings|Pause Vibe Key",
        "unexpected menu: " .. table.concat(titles, "|"))
    local settingTitles = {}
    for _, it in ipairs(settingsSub) do
        assert(it.menu == nil, "Settings must stay one level deep")
        if it.title ~= "-" then settingTitles[#settingTitles + 1] = it.title end
    end
    assert(#settingTitles == 6 and table.concat(settingTitles, "|"):find("Set Up Voice Search", 1, true))
    assert(mb2.diagnosticsText():find("factory scroll", 1, true), "diagnostics must include the dial mismatch")

    -- Case 2: Plausible frame (1100,4,24,24) BUT AXExtrasMenuBar is nil -> STILL nativeVisible=false!
    fakeFrame = { x = 1100, y = 4, w = 24, h = 24 }
    fakeAXExtras = nil
    mb2.refreshVisibility()
    local v2 = mb2.getVisibilityState()
    assert(axProbeCalls == 1, "plausible frame must cross-check AXExtrasMenuBar")
    assert(v2.nativeVisible == false and v2.reason == "ax_extras_menubar_absent", "expected ax_extras_menubar_absent, got: " .. tostring(v2.reason))
    assert(floatingCanvasesCreated == 0)

    -- Case 3: Frame inside center notch band (750,4,24,24) -> notch_occluded!
    fakeFrame = { x = 750, y = 4, w = 24, h = 24 }
    mb2.refreshVisibility()
    local v3 = mb2.getVisibilityState()
    assert(v3.nativeVisible == false and v3.reason == "notch_occluded")

    -- Case 4: Valid frame + matching AXExtrasMenuBar child -> native_visible!
    fakeFrame = { x = 1100, y = 4, w = 24, h = 24 }
    fakeAXExtras = {
        attributeValue = function(_, attr)
            if attr == "AXChildren" then
                return {
                    { attributeValue = function(_, a) return a == "AXFrame" and { x = 1100, y = 4, w = 24, h = 24 } or nil end },
                }
            end
            return nil
        end,
    }
    mb2.refreshVisibility()
    local v4 = mb2.getVisibilityState()
    assert(v4.nativeVisible == true and v4.reason == "native_visible")
    assert(floatingCanvasesCreated == 0, "still zero floating canvases")
    mb2.stop()
    pass("minimal_native_menu_and_visibility_diagnostics")

    -- 9C: Passive app switch in vibekey.lua triggers ZERO live Teams AX queries!
    local teamsAXReads = 0
    local passiveMenubarCalls = 0
    local hPassive = makeHarness({
        label = "Mute mic",
        vkModules = {
            menubar = {
                new = function(_, cbs)
                    return {
                        start = function() end,
                        stop = function() end,
                        update = function()
                            passiveMenubarCalls = passiveMenubarCalls + 1
                            local snap = cbs.getStatus({ live = false })
                            assert(snap.teamsState == "unchecked" or snap.teamsState == "closed")
                        end,
                    }
                end,
            },
        },
    })
    -- Replace Teams window AXChildren lookup counter after start:
    local origTeamsApps = hPassive.guard._test.teamsState
    assert(type(origTeamsApps) == "function")
    local beforeCalls = passiveMenubarCalls
    hPassive.setFrontBundle("com.apple.Notes")
    hPassive.setFrontBundle("com.t3tools.t3code")
    assert(passiveMenubarCalls >= beforeCalls + 2)
    hPassive.guard.stop()
    pass("passive_menubar_update_skips_live_teams_ax")

    -- 9D: AU05 wheel readback state machine (expected, factory_swapped, cleared, unexpected, read_failed, asleep, stale, unplugged)
    local Device = loadSub("device")
    local wOk = Device.classifyWheel({ slot4 = { "Scroll5" }, slot5 = { "Scroll6" } })
    assert(wOk.status == "ok" and wOk.mismatch == false and wOk.reason == "expected")

    local wSwap = Device.classifyWheel({ slot4 = { "Scroll6" }, slot5 = { "Scroll5" } })
    assert(wSwap.status == "mismatched" and wSwap.mismatch == true and wSwap.reason == "factory_swapped")
    assert(wSwap.label:find("factory scroll", 1, true))

    local wEmpty = Device.classifyWheel({ slot4 = {}, slot5 = {} })
    assert(wEmpty.status == "mismatched" and wEmpty.mismatch == true and wEmpty.reason == "cleared_or_default")

    local wOther = Device.classifyWheel({ slot4 = { "Up" }, slot5 = { "Down" } })
    assert(wOther.status == "mismatched" and wOther.mismatch == true and wOther.reason == "unexpected_binding")

    local wFail = Device.classifyWheel({ status = "read_failed", slot4 = { "Scroll5" }, slot5 = nil })
    assert(wFail.status == "read_failed" and wFail.mismatch == false)

    local devClock = 2000
    local devPeriodic = 0
    local devInst = Device.new({
        usb = {
            attachedDevices = function() return { { vendorID = 0xfff1, productID = 0x00dd } } end,
            watcher = { new = function() return makeStub() end },
        },
        timer = { doEvery = function() devPeriodic = devPeriodic + 1; return makeStub() end },
    }, { binPath = "/fake/vk-status", fileExists = function() return true end, now = function() return devClock end, staleAfterSeconds = 300 })
    devInst.start()
    assert(devPeriodic == 0, "device module must keep ZERO background hardware polling")

    devInst.applyQueryResult({
        receiverPresent = true, keypadResponding = true, state = "awake",
        batteryPercent = 80, voltageMv = 3960, charging = false, firmware = "4.4.2",
        wheel = { status = "mismatched", mismatch = true, reason = "factory_swapped", slot4 = { "Scroll6" }, slot5 = { "Scroll5" } },
    }, devClock)
    local sAwake = devInst.getSummary(devClock)
    assert(sAwake.wheelStatus == "mismatched" and sAwake.wheelMismatch == true)

    -- Stale after >300s preserves mismatch honesty with "Last:" prefix!
    local sStale = devInst.getSummary(devClock + 400)
    assert(sStale.state == "stale" and sStale.wheelMismatch == true and sStale.wheelLabel:find("Last:", 1, true))

    -- Asleep preserves last known mismatch honestly!
    devInst.applyQueryResult({
        receiverPresent = true, keypadResponding = false, state = "asleep", dongleFirmware = "1.0.0",
        wheel = { status = "asleep", mismatch = false },
    }, devClock + 410)
    local sAsleep = devInst.getSummary(devClock + 410)
    assert(sAsleep.state == "asleep" and sAsleep.wheelMismatch == true and sAsleep.wheelLabel:find("Asleep", 1, true))

    -- Unplugged clears cached wheel state cleanly!
    devInst.applyQueryResult({ receiverPresent = false, keypadResponding = false, state = "receiver_unplugged" }, devClock + 420)
    local sUnp = devInst.getSummary(devClock + 420)
    assert(sUnp.state == "unplugged" and sUnp.wheelMismatch == false and sUnp.wheelStatus == "unplugged")
    devInst.stop()
    pass("au05_wheel_readback_states")

    -- Unplugging and reconnecting the receiver keeps the last battery reading.
    do
        local store, usbCb = {}, nil
        local inst = Device.new({
            usb = {
                attachedDevices = function() return { { vendorID = 0xfff1, productID = 0x00dd } } end,
                watcher = { new = function(cb) usbCb = cb; return makeStub() end },
            },
            settings = { get = function(k) return store[k] end, set = function(k, v) store[k] = v end },
        }, { binPath = "/fake/vk-status", fileExists = function() return true end, now = function() return devClock end })
        inst.start()
        inst.applyQueryResult({ receiverPresent = true, state = "awake", batteryPercent = 70, charging = false }, devClock)
        usbCb({ vendorID = 0xfff1, productID = 0x00dd, eventType = "removed" })
        assert(inst.getSummary(devClock).batteryPercent == nil, "unplugged receiver shows no battery")
        usbCb({ vendorID = 0xfff1, productID = 0x00dd, eventType = "added" })
        local s = inst.getSummary(devClock)
        assert(s.state == "stale" and s.batteryPercent == 70, "reconnecting must restore the last reading")
        inst.stop()
        pass("battery_survives_receiver_reconnect")
    end

    -- 9E: Static read-only safety check on vk-status.swift (zero write frames, zero heartbeat).
    local fSwift = assert(io.open(path .. "/vk-status.swift", "r"))
    local swiftSrc = fSwift:read("*a")
    fSwift:close()
    local swiftCodeLines = {}
    for line in swiftSrc:gmatch("[^\r\n]+") do
        local stripped = line:gsub("//.*$", "")
        table.insert(swiftCodeLines, stripped)
    end
    local swiftCode = table.concat(swiftCodeLines, "\n")
    assert(not swiftCode:find("buf%[3%]%s*=%s*0x04"), "vk-status.swift MUST NOT construct dir=0x04 write frames")
    assert(not swiftCode:find("buf%[3%]%s*=%s*0x02"), "vk-status.swift MUST NOT construct dir=0x02 write frames")
    assert(not swiftCode:find("0x06,%s*0x01,%s*0x23"), "vk-status.swift MUST NOT send heartbeat (0x06, 0x01, 0x23)")
    assert(not swiftCode:find("sendHeartbeat"), "vk-status.swift MUST NOT define or call sendHeartbeat")
    assert(swiftCode:find("0x06,%s*0x50"), "vk-status.swift must include read-only GET 06 50 wheel check")
    pass("vk_status_swift_readonly_invariants")

    -- 9F: Verify Ctrl+Opt+K hotkey binds and opens menu at pointer EVEN WHEN guard is paused!
    local boundHotkeys = {}
    local pointerPopupCount = 0
    local hShortcut = makeHarness({
        settings = { ["vibekey.guardEnabled"] = false },
        vkModules = {
            menubar = {
                new = function()
                    return {
                        start = function() end,
                        stop = function() end,
                        update = function() end,
                        popupMenuAtPointer = function() pointerPopupCount = pointerPopupCount + 1; return true end,
                    }
                end,
            },
        },
    })
    -- Verify hotkey binding directly via fresh harness with hs.hotkey stub:
    hShortcut.guard.stop()
    local envHK = {
        hs = {
            application = {
                frontmostApplication = function() return nil end,
                applicationsForBundleID = function() return {} end,
                watcher = { activated = 5, launched = 1, terminated = 2, new = function() return makeStub() end },
            },
            axuielement = { applicationElement = function() return nil end },
            audiodevice = { allInputDevices = function() return {} end },
            settings = { get = function(k) if k == "vibekey.guardEnabled" then return false end return nil end, set = function() end },
            timer = { secondsSinceEpoch = function() return 100 end, doAfter = function() return makeStub() end, doEvery = function() return makeStub() end },
            alert = { show = function() return "a1" end, closeSpecific = function() end },
            keycodes = { map = { d = 2, escape = 53 } },
            eventtap = { event = { types = { keyDown = 10, keyUp = 11, flagsChanged = 12 }, properties = { keyboardEventAutorepeat = 8, eventSourceUserData = 42 } }, new = function() return makeStub() end },
            hotkey = {
                bind = function(mods, key, fn)
                    boundHotkeys[table.concat(mods, "+") .. "+" .. key] = fn
                    return makeStub()
                end,
            },
        },
        vkDisableRequire = true,
        vkModules = {
            menubar = {
                new = function()
                    return {
                        start = function() end,
                        stop = function() end,
                        update = function() end,
                        popupMenuAtPointer = function() pointerPopupCount = pointerPopupCount + 1; return true end,
                    }
                end,
            },
        },
    }
    setmetatable(envHK, { __index = _G })
    local guardHK = assert(loadfile(path .. "/vibekey.lua", "t", envHK))()
    guardHK.start()
    assert(type(boundHotkeys["ctrl+alt+k"]) == "function", "Ctrl+Opt+K must be bound")
    boundHotkeys["ctrl+alt+k"]()
    assert(pointerPopupCount == 1, "Ctrl+Opt+K must open menu at pointer even when guard is paused")
    guardHK.stop()
    pass("ctrl_opt_k_works_even_when_paused")
end

-- ============================================================================
-- SUITE 10: Multi-Composer Pane Scoping (Main + Subagent + Cite) &
-- Native T3 "Starting…" (preparing) / Re-Render / Global Stop / Hold Release
-- ============================================================================
do
    local function makeMultiPaneWindow(opts)
        opts = opts or {}
        local clicks = {}

        local function makePane(name, label, x, y, extra)
            extra = extra or {}
            local ta = {
                AXRole = "AXTextArea",
                AXDescription = "Message " .. label,
                AXFrame = { x = x + 12, y = y + 14, w = 420, h = 56 },
            }
            local voiceBtn = makeButton({ desc = extra.voiceDesc or "Record audio" })
            voiceBtn.AXFrame = { x = x + 390, y = y + 76, w = 30, h = 30 }
            voiceBtn.performAction = function(self, action)
                assert(action == "AXPress")
                if self.AXDescription == "Stop voice input" then
                    table.insert(clicks, name .. "_stop")
                    self.AXDescription = extra.voiceDesc or "Record audio"
                else
                    table.insert(clicks, name .. "_record")
                    if extra.onStart then
                        extra.onStart(self)
                    else
                        self.AXDescription = "Stop voice input"
                    end
                end
                return self
            end
            local sendBtn = makeButton({ title = "Send" })
            sendBtn.performAction = function() error("FORBIDDEN: Send pressed in " .. name) end
            local saveBtn = makeButton({ title = "Save" })
            saveBtn.performAction = function() error("FORBIDDEN: Save pressed in " .. name) end
            local footer = makeContainer("AXGroup", { voiceBtn, sendBtn, saveBtn })
            footer.AXFrame = { x = x + 10, y = y + 72, w = 420, h = 36 }
            local taWrap = makeContainer("AXGroup", { ta })
            taWrap.AXFrame = { x = x + 10, y = y + 10, w = 420, h = 62 }
            local composerBox = makeContainer("AXGroup", { taWrap, footer })
            composerBox.AXFrame = { x = x, y = y, w = 440, h = 116 }
            attachSearch(composerBox)
            return { ta = ta, voice = voiceBtn, footer = footer, box = composerBox }
        end

        local mainPane = makePane("main", "Main Thread", 200, 800, opts.main)
        local subPane = makePane("sub", "Subagent Pane", 820, 800, opts.sub)
        local extraChildren = { mainPane.box, subPane.box }
        if opts.withCite then
            local citeTa = { AXRole = "AXTextArea", AXDescription = "Comment on selected text", AXPlaceholderValue = "Add an optional comment..." }
            local citeBtn = makeButton({ desc = "Start voice input" })
            citeBtn.performAction = function(self, act)
                assert(act == "AXPress")
                if self.AXDescription == "Stop voice input" then
                    table.insert(clicks, "cite_stop")
                    self.AXDescription = "Start voice input"
                else
                    table.insert(clicks, "cite_record")
                    self.AXDescription = "Stop voice input"
                end
                return self
            end
            local citeBox = makeContainer("AXGroup", { citeTa, citeBtn, makeButton({ title = "Save" }), makeButton({ title = "Cancel" }) })
            attachSearch(citeBox)
            table.insert(extraChildren, citeBox)
            opts._cite = { ta = citeTa, voice = citeBtn, box = citeBox }
        end
        local web = makeWeb({}, extraChildren, "Vibe Key / Main Thread")
        return { web = web, clicks = clicks, main = mainPane, sub = subPane, cite = opts._cite }
    end

    do
        local pane = makeMultiPaneWindow()
        local h = makeHarness({ window=pane.web, focused=pane.main.ta, clicks=pane.clicks,
            onShortcut=function(button)
                assert(button==pane.main.voice and pane.clicks[1]=="mute")
                button.AXDescription=button.AXDescription=="Stop voice input" and "Record audio" or "Stop voice input"
            end })
        pane.main.voice.performAction=function() error("AXPress must not be used for a focused composer") end
        assert(h.keyTap(h.keyEvent(10,2,{cmd=true,shift=true})))
        h.drainTimers()
        assert(#h.replayedEvents==2 and h.replayedEvents[1].down and not h.replayedEvents[2].down)
        assert(h.guard.lastEvent.outcome=="recording")
        h.advance(0.08)
        assert(h.keyTap(h.keyEvent(11,2,{})))
        h.advance(0.5)
        assert(h.keyTap(h.keyEvent(10,2,{cmd=true,shift=true})))
        h.drainTimers()
        assert(#h.replayedEvents==4 and pane.main.voice.AXDescription=="Record audio")
        assert(h.guard.lastEvent.outcome=="stopped")
        h.guard.stop()
        pass("focused_composer_uses_verified_native_chord")

        local blocked = makeHarness({window=pane.web, focused=pane.main.ta, timeout=true})
        assert(blocked.keyTap(blocked.keyEvent(10,2,{cmd=true,shift=true})))
        blocked.drainTimers()
        assert(#blocked.replayedEvents==0)
        blocked.guard.stop()
        pass("failed_teams_mute_prevents_native_chord")

        local swapped = makeHarness({window=pane.web, focused=pane.main.ta})
        assert(swapped.keyTap(swapped.keyEvent(10,2,{cmd=true,shift=true})))
        swapped.drainTimers(1)
        swapped.app.AXFocusedUIElement=pane.sub.ta
        swapped.drainTimers()
        assert(#swapped.replayedEvents==0 and pane.sub.voice.AXDescription=="Record audio")
        swapped.guard.stop()
        pass("pane_switch_during_mute_prevents_native_chord")
    end

    -- 10A: Main focused + subagent open -> hotkey starts ONLY main composer, never "ambiguous controls"!
    local mp1 = makeMultiPaneWindow()
    local h1 = makeHarness({ window = mp1.web, focused = mp1.main.ta, clicks = mp1.clicks, label = "Unmute mic" })
    assert(h1.keyTap(h1.keyEvent(h1.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h1.advance(0.08)
    assert(h1.keyTap(h1.keyEvent(h1.eventTypes.keyUp, 2, {}, false)))
    h1.drainTimers()
    assert(table.concat(mp1.clicks, ",") == "main_record", "got: " .. table.concat(mp1.clicks, ","))
    assert(mp1.sub.voice.AXDescription == "Record audio", "subagent must stay untouched")

    -- Swap focus to subagent while main is recording, then press hotkey -> stops MAIN (locked scope), never starts subagent!
    h1.app.AXFocusedUIElement = mp1.sub.ta
    h1.advance(0.4)
    assert(h1.keyTap(h1.keyEvent(h1.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h1.advance(0.08)
    assert(h1.keyTap(h1.keyEvent(h1.eventTypes.keyUp, 2, {}, false)))
    h1.drainTimers()
    assert(table.concat(mp1.clicks, ",") == "main_record,main_stop", "swapped focus stop must stop active main session, got: " .. table.concat(mp1.clicks, ","))

    -- Now focus is in subagent -> pressing hotkey starts ONLY subagent!
    h1.advance(0.4)
    assert(h1.keyTap(h1.keyEvent(h1.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h1.advance(0.08)
    assert(h1.keyTap(h1.keyEvent(h1.eventTypes.keyUp, 2, {}, false)))
    h1.drainTimers()
    assert(table.concat(mp1.clicks, ",") == "main_record,main_stop,sub_record", "got: " .. table.concat(mp1.clicks, ","))
    -- Clicking main mic while subagent is recording is blocked (no dual recording)!
    h1.advance(0.4)
    h1.setHitElement(mp1.main.voice)
    assert(h1.mouseTap(h1.mouseEvent(h1.eventTypes.leftMouseDown)) == true)
    h1.drainTimers()
    assert(table.concat(mp1.clicks, ",") == "main_record,main_stop,sub_record", "must block dual recording")
    h1.guard.stop()
    pass("multi_composer_focus_scoping_and_swap")

    -- 10B: Keyboard focus in MAIN, mouse click on SUBAGENT mic -> scopes strictly to clicked SUBAGENT pane!
    local mp2 = makeMultiPaneWindow()
    local h2 = makeHarness({ window = mp2.web, focused = mp2.main.ta, clicks = mp2.clicks, label = "Mute mic" })
    h2.setHitElement(mp2.sub.voice)
    assert(h2.mouseTap(h2.mouseEvent(h2.eventTypes.leftMouseDown)) == true)
    assert(h2.mouseTap(h2.mouseEvent(h2.eventTypes.leftMouseUp)) == true)
    h2.drainTimers()
    assert(table.concat(mp2.clicks, ",") == "mute,sub_record", "clicked subagent mic must start subagent, got: " .. table.concat(mp2.clicks, ","))
    assert(mp2.main.voice.AXDescription == "Record audio", "main composer must stay untouched")
    h2.guard.stop()
    pass("multi_composer_click_overrides_focus_pane")

    -- 10C: 2 composers open, focus in NEITHER -> refuses to guess!
    local mp3 = makeMultiPaneWindow()
    local outside = { AXRole = "AXGroup", AXParent = mp3.web }
    local h3 = makeHarness({ window = mp3.web, focused = outside, clicks = mp3.clicks, closed = true })
    assert(h3.keyTap(h3.keyEvent(h3.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h3.drainTimers()
    assert(#mp3.clicks == 0, "must refuse to guess when 2 composers open and neither focused")
    assert(h3.guard.lastEvent and h3.guard.lastEvent.outcome == "ambiguous_composer_focus")
    h3.guard.stop()
    pass("multi_composer_refuses_guess_when_unfocused")

    -- 10D: 2 composers + Cite popover open -> Cite focus targets Cite only; subagent focus targets subagent only!
    local mp4 = makeMultiPaneWindow({ withCite = true })
    local h4 = makeHarness({ window = mp4.web, focused = mp4.cite.ta, clicks = mp4.clicks, closed = true })
    assert(h4.keyTap(h4.keyEvent(h4.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h4.drainTimers()
    assert(table.concat(mp4.clicks, ",") == "cite_record")
    h4.advance(0.4)
    assert(h4.keyTap(h4.keyEvent(h4.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h4.drainTimers()
    assert(table.concat(mp4.clicks, ",") == "cite_record,cite_stop")
    h4.app.AXFocusedUIElement = mp4.sub.ta
    h4.advance(0.4)
    assert(h4.keyTap(h4.keyEvent(h4.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    h4.drainTimers()
    assert(table.concat(mp4.clicks, ",") == "cite_record,cite_stop,sub_record")
    h4.guard.stop()
    pass("multi_composer_plus_cite_scoping")

    -- 10E: Issue 2: Realistic T3 Nightly "Starting…" (preparing) for 2.2s (exceeds old 1.2s timeout!)
    -- succeeds cleanly with a single AXPress and verifies Teams mute throughout!
    local prepChecks = 0
    local mpPrep
    mpPrep = makeMultiPaneWindow({
        main = {
            onStart = function(btn)
                btn.AXDescription = "Starting…"
                btn.AXEnabled = false
            end,
        },
    })
    -- Use a single-composer window by removing subPane so it mirrors a real single-composer report:
    local singleWeb = makeWeb({}, { mpPrep.main.box }, "Vibe Key / Draft with Screenshot")
    local hPrep = makeHarness({ window = singleWeb, focused = mpPrep.main.ta, clicks = mpPrep.clicks, label = "Mute mic" })
    assert(hPrep.keyTap(hPrep.keyEvent(hPrep.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hPrep.advance(0.08)
    assert(hPrep.keyTap(hPrep.keyEvent(hPrep.eventTypes.keyUp, 2, {}, false)))
    -- Run 22 timer steps (~2.2s) while button is in "Starting…", then transition to "Stop voice input"!
    hPrep.drainTimers(22)
    assert(table.concat(mpPrep.clicks, ",") == "mute,main_record", "must press start EXACTLY ONCE while Starting…")
    assert(hPrep.guard.lastEvent == nil, "must NOT falsely timeout at 1.2s while T3 is Starting…")
    mpPrep.main.voice.AXDescription = "Stop voice input"
    mpPrep.main.voice.AXEnabled = true
    hPrep.drainTimers()
    assert(hPrep.guard.lastEvent and hPrep.guard.lastEvent.outcome == "recording",
        "must verify recording once Starting… finishes, got: " .. tostring(hPrep.guard.lastEvent and hPrep.guard.lastEvent.outcome))
    -- Transition to "Saving…" after user stops manually -> monitor finishes cleanly (zero false mute_lost alert!).
    mpPrep.main.voice.AXDescription = "Saving…"
    mpPrep.main.voice.AXEnabled = false
    hPrep.watch()
    assert(hPrep.guard.lastEvent.outcome == "recording", "Saving… transition must finish cleanly without false mute_lost")
    hPrep.guard.stop()
    pass("t3_preparing_starting_delay_and_saving_transition")

    -- 10F: Hold-to-talk released while T3 is STILL in "Starting…" -> immediately stops when "Stop voice input" appears!
    local mpHold
    mpHold = makeMultiPaneWindow({
        main = {
            onStart = function(btn)
                btn.AXDescription = "Starting…"
                btn.AXEnabled = false
            end,
        },
    })
    local holdWeb = makeWeb({}, { mpHold.main.box }, "Vibe Key / Hold While Preparing")
    local hHold = makeHarness({ window = holdWeb, focused = mpHold.main.ta, clicks = mpHold.clicks, closed = true })
    assert(hHold.keyTap(hHold.keyEvent(hHold.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hHold.drainTimers(5) -- presses Record audio -> enters "Starting…"
    assert(table.concat(mpHold.clicks, ",") == "main_record")
    -- Release hold at 0.6s while STILL "Starting…"!
    hHold.advance(0.6)
    assert(hHold.keyTap(hHold.keyEvent(hHold.eventTypes.keyUp, 2, {}, false)))
    -- 0.5s later, T3 finishes getUserMedia and shows "Stop voice input" -> VibeKey stops it immediately!
    hHold.drainTimers(4)
    mpHold.main.voice.AXDescription = "Stop voice input"
    mpHold.main.voice.AXEnabled = true
    hHold.drainTimers()
    assert(table.concat(mpHold.clicks, ",") == "main_record,main_stop", "late transition after hold release must stop immediately")
    assert(hHold.guard._test.isHoldVerified() == true)
    hHold.guard.stop()
    pass("hold_release_during_preparing_stops_on_late_transition")

    -- 10G: If AXPress never moves button out of "Record audio" -> honest ax_press_no_effect (never double-presses!).
    local mpNoop = makeMultiPaneWindow({
        main = {
            onStart = function() end, -- leaves button at "Record audio"
        },
    })
    local noopWeb = makeWeb({}, { mpNoop.main.box }, "Vibe Key / Noop")
    local hNoop = makeHarness({ window = noopWeb, focused = mpNoop.main.ta, clicks = mpNoop.clicks, closed = true })
    assert(hNoop.keyTap(hNoop.keyEvent(hNoop.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hNoop.drainTimers()
    assert(table.concat(mpNoop.clicks, ",") == "main_record", "must never double-press AXPress")
    assert(hNoop.guard.lastEvent and hNoop.guard.lastEvent.outcome == "ax_press_no_effect")
    hNoop.guard.stop()
    pass("ax_press_no_effect_honest_outcome_single_press")

    -- 10H: GlobalVoiceInputIndicator fallback when user switches threads mid-recording AND
    -- Thread Two mounts a new idle composer at the EXACT SAME coordinates as Thread One!
    local mpGlob = makeMultiPaneWindow()
    local globWeb = makeWeb({}, { mpGlob.main.box }, "Vibe Key / Thread One")
    local hGlob = makeHarness({ window = globWeb, focused = mpGlob.main.ta, clicks = mpGlob.clicks, label = "Unmute mic" })
    assert(hGlob.keyTap(hGlob.keyEvent(hGlob.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hGlob.advance(0.08)
    assert(hGlob.keyTap(hGlob.keyEvent(hGlob.eventTypes.keyUp, 2, {}, false)))
    hGlob.drainTimers()
    assert(table.concat(mpGlob.clicks, ",") == "main_record")
    -- User switches to Thread Two: Thread One's composer detaches, Thread Two mounts an IDLE composer
    -- at the EXACT SAME AXFrame (200, 800, 440, 116), and GlobalVoiceInputIndicator shows "Stop voice input"!
    local globalStopClicked = false
    local globalStopBtn = makeButton({ desc = "Stop voice input" })
    globalStopBtn.performAction = function(_, act)
        assert(act == "AXPress")
        globalStopClicked = true
        return true
    end
    local thread2Ta = { AXRole = "AXTextArea", AXDescription = "Message Thread Two", AXFrame = { x = 212, y = 814, w = 420, h = 56 } }
    local thread2Voice = makeButton({ desc = "Record audio" })
    thread2Voice.AXFrame = { x = 590, y = 876, w = 30, h = 30 }
    thread2Voice.performAction = function() error("MUST NOT press Thread Two idle Record audio") end
    local thread2Box = makeContainer("AXGroup", { makeContainer("AXGroup", { thread2Ta }), makeContainer("AXGroup", { thread2Voice }) })
    thread2Box.AXFrame = { x = 200, y = 800, w = 440, h = 116 }
    attachSearch(thread2Box)

    mpGlob.main.box.AXParent = nil
    mpGlob.main.ta.AXParent = nil
    globWeb.AXTitle = "Vibe Key / Thread Two"
    globWeb.AXChildren = { thread2Box, globalStopBtn }
    thread2Box.AXParent = globWeb
    globalStopBtn.AXParent = globWeb
    hGlob.app.AXFocusedUIElement = thread2Ta
    hGlob.watch()
    assert(hGlob.alerts[#hGlob.alerts]:find("Thread changed while recording", 1, true),
        "destination lock MUST fire even when Thread Two composer mounts at identical coordinates!")
    -- Pressing AU05 stops recording cleanly via GlobalVoiceInputIndicator (never touches Thread Two's composer)!
    hGlob.advance(0.4)
    assert(hGlob.keyTap(hGlob.keyEvent(hGlob.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hGlob.drainTimers()
    assert(globalStopClicked == true, "must stop via GlobalVoiceInputIndicator when Thread Two mounted at same frame")
    hGlob.guard.stop()
    pass("global_voice_input_indicator_stop_fallback")

    -- 10I: React re-renders composer button during Teams mute -> re-resolves FRESH button inside locked scope (never presses stale handle)!
    local mpRe = makeMultiPaneWindow()
    local freshClicks = 0
    local freshBtn = makeButton({ desc = "Record audio" })
    freshBtn.AXFrame = { x = 590, y = 876, w = 30, h = 30 }
    freshBtn.performAction = function(self, act)
        assert(act == "AXPress")
        freshClicks = freshClicks + 1
        self.AXDescription = "Stop voice input"
        return self
    end
    local hRe = makeHarness({ window = mpRe.web, focused = mpRe.main.ta, clicks = mpRe.clicks, label = "Mute mic" })
    -- Wrap Teams mic performAction to simulate T3 re-rendering the main composer button while Teams is muting!
    local origMicPress = hRe.mic.performAction
    hRe.mic.performAction = function(self, act)
        local res = origMicPress(self, act)
        mpRe.main.voice.AXParent = nil
        mpRe.main.voice.AXEnabled = false
        mpRe.main.footer.AXChildren[1] = freshBtn
        freshBtn.AXParent = mpRe.main.footer
        return res
    end
    assert(hRe.keyTap(hRe.keyEvent(hRe.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hRe.drainTimers()
    assert(freshClicks == 1, "must press re-rendered fresh button inside locked main scope, got: " .. tostring(freshClicks))
    assert(mpRe.sub.voice.AXDescription == "Record audio", "subagent pane must stay untouched")
    assert(hRe.guard.lastEvent and hRe.guard.lastEvent.outcome == "recording")
    hRe.guard.stop()
    pass("rerendered_button_re_resolved_in_locked_scope")

    -- 10J: Teams unmutes during "Starting…" -> blocks cleanly and stops if recording appears!
    local mpUnmute = makeMultiPaneWindow({
        main = {
            onStart = function(btn)
                btn.AXDescription = "Starting…"
                btn.AXEnabled = false
            end,
        },
    })
    local unmuteWeb = makeWeb({}, { mpUnmute.main.box }, "Vibe Key / Unmute During Preparing")
    local hUn = makeHarness({ window = unmuteWeb, focused = mpUnmute.main.ta, clicks = mpUnmute.clicks, label = "Unmute mic" })
    assert(hUn.keyTap(hUn.keyEvent(hUn.eventTypes.keyDown, 2, { cmd = true, shift = true }, false)))
    hUn.drainTimers(5)
    assert(table.concat(mpUnmute.clicks, ",") == "main_record")
    -- Teams unmutes while T3 is still preparing -> must block immediately!
    hUn.mic.AXTitle = "Mute mic"
    hUn.drainTimers()
    assert(hUn.guard.lastEvent and hUn.guard.lastEvent.outcome == "teams_blocked",
        "Teams unmute during Starting… must block, got: " .. tostring(hUn.guard.lastEvent and hUn.guard.lastEvent.outcome))
    hUn.guard.stop()
    pass("teams_unmute_during_preparing_blocks")
end

-- Receiver-only mapping and the distinction between deleting and interrupting.
do
    local receiver = loadSub("receiver")
    assert(receiver.classify("id UserKeyMapping (null)")=="empty")
    assert(receiver.classify("id UserKeyMapping ( )")=="empty")
    assert(receiver.classify("id UserKeyMapping ({ HIDKeyboardModifierMappingSrc = 12; })")=="conflict")
    assert(receiver.classify("")=="absent")
    assert(receiver.classify("id UserKeyMapping ({HIDKeyboardModifierMappingSrc = 30064771079; HIDKeyboardModifierMappingDst = 30064771179;}{HIDKeyboardModifierMappingDst = 30064771180; HIDKeyboardModifierMappingSrc = 30064771113;}{HIDKeyboardModifierMappingDst = 30064771181; HIDKeyboardModifierMappingSrc = 30064771112;})")=="mapped")
    pass("AU05_keymap_ownership")
    local clock, sent, field, text, running, cancel = 10, {}, 1, "",true,false
    local tick, startRepeat
    local keys=loadSub("cross").new({timer={
        doAfter=function(_,fn) startRepeat=fn;return makeStub() end,
        doEvery=function(_,fn) tick=fn;return makeStub() end,
    }},{
        now=function() return clock end,
        target=function() return {field=field,window=1,label="thread",running=running,
            editing=text~="",empty=text=="",cancel=cancel} end,
        send=function(k) table.insert(sent,k);if k=="delete" then text=text:sub(1,-2) end end,
    })
    local function tap(dt)
        clock=clock+dt
        keys.key(true,false)
        keys.key(false,false)
    end
    tap(1);assert(#sent==0)
    tap(0.18);assert(table.concat(sent)=="escape")
    tap(0.15);assert(#sent==1)
    pass("only_two_empty_taps_interrupt")
    sent={};text="abc";tap(1);tap(0.1);tap(0.1);tap(0.1);tap(0.1)
    assert(text=="" and table.concat(sent,",")=="delete,delete,delete")
    pass("deleting_last_letter_does_not_arm_stop")
    sent={};text="xyz";clock=clock+1
    keys.key(true,false);clock=clock+0.4;startRepeat();tick();tick();keys.key(false,false)
    assert(text=="" and #sent==3)
    sent={};clock=clock+1;keys.key(true,false);keys.key(true,true);keys.key(true,true);keys.key(false,false)
    assert(#sent==0)
    pass("hold_repeats_backspace_never_stop")
    tap(1);field=2;tap(0.1);assert(#sent==0)
    running=false;tap(0.1);tap(0.1);assert(#sent==0)
    cancel=true;tap(0.1);assert(table.concat(sent)=="escape")
    pass("cross_focus_and_cancel")
    local fx=makeCiteAndComposerWindow()
    fx.compTextarea.AXValue="\n"
    local stop=makeButton({desc="Stop generation"})
    table.insert(fx.compRoot.AXChildren,stop)
    local h=makeHarness({window=fx.window,focused=fx.compTextarea})
    local target=h.guard._test.crossTarget()
    assert(target.empty and target.running and not target.editing)
    fx.compTextarea.AXValue="d\n";assert(h.guard._test.crossTarget().editing)
    fx.compTextarea.AXValue="\n";table.insert(fx.compRoot.AXChildren,makeButton({desc="Remove attachment"}))
    assert(not h.guard._test.crossTarget().empty)
    h.guard.stop()
    pass("cross_running_composer_attachment_guard")
end

do
    local modules={cross=loadSub("cross"),receiver={new=function()
        return {state="mapped",start=function() end,stop=function() end}
    end}}
    local fx=makeCiteAndComposerWindow()
    fx.compTextarea.AXValue="x\n"
    table.insert(fx.compRoot.AXChildren,makeButton({desc="Stop generation"}))
    local h=makeHarness({window=fx.window,focused=fx.compTextarea,vkModules=modules,clicks=fx.clicks,closed=true})
    local function tap(k,flags)
        assert(h.keyTap(h.keyEvent(10,k,flags)))
        assert(h.keyTap(h.keyEvent(11,k,{})))
        h.advance(.15)
    end
    tap(64)
    assert(table.concat(fx.clicks)=="delete")
    fx.compTextarea.AXValue="\n"
    tap(64);tap(64)
    assert(#fx.clicks==1)
    h.advance(1)
    tap(64)
    assert(#fx.clicks==1)
    tap(64)
    assert(table.concat(fx.clicks,",")=="delete,escape")
    assert(not h.keyTap(h.keyEvent(10,53,{})), "real keyboard Esc passes")
    assert(not h.keyTap(h.keyEvent(10,2,{})), "typing d passes")
    pass("cross_integration_real_keyboard_unchanged")
    tap(106,{cmd=true,shift=true,fn=true})
    h.drainTimers()
    assert(h.guard.lastEvent and h.guard.lastEvent.outcome=="recording")
    assert(fx.clicks[3]=="comp_record")
    for _,ev in ipairs(h.replayedEvents) do
        assert(ev.key~="d" or table.concat(ev.mods,"+")=="ctrl+cmd+shift")
    end
    h.guard.stop()
    pass("nonprinting_mic_integration_native_only")
end

-- Keypad keys away from the composer.
do
    local function mods(state)
        return {cross=loadSub("cross"),appswitcher=loadSub("appswitcher"),receiver={new=function()
            return {state=state,start=function() end,stop=function() end}
        end}}
    end
    local function run(focused, extra)
        local fx=makeCiteAndComposerWindow()
        for _,b in ipairs(extra or {}) do table.insert(fx.compRoot.AXChildren,b) end
        local h=makeHarness({window=fx.window,focused=focused,vkModules=mods("mapped"),clicks=fx.clicks,closed=true})
        return h,fx
    end
    local h=run({AXRole="AXTextField",AXDescription="Search commands",AXValue="abc"})
    assert(h.guard._test.crossTarget().cancel,"× must close a search field")
    h.guard.stop()
    h=run({AXRole="AXButton",AXParent={AXRole="AXGroup",AXSubrole="AXApplicationDialog"}})
    assert(h.guard._test.crossTarget().cancel,"× must close a dialog")
    h.guard.stop()
    pass("cross_closes_fields_and_dialogs")
    h=run({AXRole="AXWebArea"},{makeButton({desc="Stop generation"})})
    local target=h.guard._test.crossTarget()
    assert(not target.cancel and target.running,"page focus must keep the two-tap rule")
    h.guard.stop()
    h=run({AXRole="AXWebArea"},{makeButton({desc="Stop generation"}),makeButton({desc="Stop generation"})})
    assert(not h.guard._test.crossTarget().running,"two running threads must not arm a stop")
    h.guard.stop()
    pass("cross_page_focus_never_single_tap_stop")
    h=run({AXRole="AXWebArea"})
    h.setFrontBundle("com.apple.mail")
    assert(h.keyTap(h.keyEvent(10,106,{cmd=true,shift=true})))
    assert(#h.replayedEvents==0,"mic must not send ⇧⌘D outside T3")
    h.guard.stop()
    pass("keypad_mic_never_forwards_outside_t3")

    -- ✓ is Return; a quick second press in T3 opens threads.
    local opens=0
    local function checkRun(bundle)
        local fx=makeCiteAndComposerWindow()
        local m=mods("mapped")
        m.nav={new=function() return {isOpen=function() return false end,open=function() opens=opens+1 end,cancel=function() end} end}
        local g=makeHarness({window=fx.window,focused=fx.compTextarea,vkModules=m,clicks=fx.clicks,closed=true})
        if bundle then g.setFrontBundle(bundle) end
        return g,function(dt)
            g.advance(dt)
            assert(g.keyTap(g.keyEvent(10,79,{})) and g.keyTap(g.keyEvent(11,79,{})))
        end
    end
    local function returns(g) local n=0 for _,e in ipairs(g.replayedEvents) do if e.key=="return" and e.down then n=n+1 end end return n end
    local g,tap=checkRun()
    tap(1);assert(returns(g)==1 and opens==0,"one ✓ is one Return")
    tap(0.3);assert(returns(g)==1 and opens==1,"second ✓ opens threads, not a second Return")
    tap(1);tap(1);assert(returns(g)==3 and opens==1,"slow presses stay Return")
    g.guard.stop()
    g,tap=checkRun("com.microsoft.teams2")
    tap(1);tap(0.3);assert(returns(g)==2 and opens==1,"outside T3 ✓ is always Return")
    g.guard.stop()
    pass("double_check_opens_threads")

    -- A keep-awake tool pressing F18 (or F16/F17) in software must never act as a keypad key.
    g=checkRun()
    for _,code in ipairs({79,106,64}) do for _,kind in ipairs({10,11}) do
        local ev=g.keyEvent(kind,code,{})
        local base=ev.getProperty
        ev.getProperty=function(self,prop) if prop==41 then return 4321 end return base(self,prop) end
        assert(g.keyTap(ev)==false,"software F-key must pass through")
    end end
    g.drainTimers()
    assert(#g.replayedEvents==0,"software F18 must never press Return")
    g.guard.stop()
    pass("software_function_keys_are_not_the_keypad")

    -- Cite starts through T3's shortcut with the Cite box focused, never AXPress alone.
    local fx=makeCiteAndComposerWindow()
    local c=makeHarness({window=fx.window,focused=fx.citeTextarea,vkModules=mods("mapped"),clicks=fx.clicks,closed=true})
    c.keyTap(c.keyEvent(10,106,{cmd=true,shift=true}));c.drainTimers()
    assert(table.concat(fx.clicks,",")=="cite_record")
    assert(#c.replayedEvents>0 and c.replayedEvents[1].key=="d" and table.concat(c.replayedEvents[1].mods,"+")=="ctrl+cmd+shift")
    c.guard.stop()
    pass("cite_uses_native_shortcut")

    -- Problems reach the error log with their lead-up; normal messages don't.
    local logged,notes={},{}
    local function withLog(extra)
        local m=mods("mapped")
        m.incidents={new=function() return {note=function(e) notes[#notes+1]=e end,record=function(p,d) logged[#logged+1]={p,d} end} end}
        for k,v in pairs(extra or {}) do m[k]=v end
        return m
    end
    fx=makeCiteAndComposerWindow({citeNativeError=true})
    local e=makeHarness({window=fx.window,focused=fx.citeTextarea,vkModules=withLog(),clicks=fx.clicks,closed=true})
    e.keyTap(e.keyEvent(10,106,{cmd=true,shift=true}));e.drainTimers()
    assert(#logged>=1 and #notes>=1,"a failed Cite recording must be logged")
    e.guard.stop();logged={}
    fx=makeCiteAndComposerWindow()
    e=makeHarness({window=fx.window,focused=fx.compTextarea,vkModules=withLog(),clicks=fx.clicks,closed=true})
    e.keyTap(e.keyEvent(10,106,{cmd=true,shift=true}));e.drainTimers()
    assert(table.concat(fx.clicks,",")=="comp_record" and #logged==0,"a good recording logs nothing")
    e.guard.stop()
    e=makeHarness({window=fx.window,focused=fx.compTextarea,vkModules=withLog(),clicks=fx.clicks,closed=true})
    assert(e.keyTap({getType=function() error("boom") end,getKeyCode=function() return 79 end})==false)
    assert(#logged==1 and logged[1][2]:find("boom"),"a code error is logged, not swallowed")
    e.guard.stop()
    pass("problems_are_logged")

    -- The log itself: screenshot once per problem, none over a password field, bounded.
    local dir=os.tmpname();os.remove(dir)
    local clock,secure,shots,frontApp=1766000000,false,{},"t3"
    local real=hs
    local fake=setmetatable({
        eventtap={isSecureInputEnabled=function() return secure end},
        application={frontmostApplication=function() return {bundleID=function() return frontApp end} end},
        window={focusedWindow=function() return {id=function() return 7 end} end},
        task={new=function(_,_,args) shots[#shots+1]=args;return {start=function() local f=io.open(args[#args],"w") f:write("x") f:close() return true end} end},
    },{__index=real})
    local log=loadSub("incidents").new(fake,{app="t3",dir=dir,now=function() return clock end,getState=function() return {frontApp="t3"} end})
    log.note({source="hotkey",context="cite",outcome="t3_native_error",at=clock-2})
    local r1=log.record("Cite mic didn't start")
    assert(r1.screenshot:match("cite%-mic%-didn%-t%-start%.jpg$") and r1.leadUp[1]:find("2.0s before: hotkey / cite") and r1.state.frontApp=="t3")
    assert(shots[1][6]=="7","captures only the front window")
    clock=clock+5;assert(log.record("Cite mic didn't start").repeated and #shots==1)
    secure=true;assert(log.record("Other").screenshot:find("password") and #shots==1);secure=false
    frontApp="chrome";assert(log.record("Elsewhere").screenshot:find("T3 not in front") and #shots==1);frontApp="t3"
    local keep=io.open(dir.."/mine.jpg","w");keep:write("x");keep:close()
    for i=1,40 do clock=clock+61;log.record("Problem "..i) end
    local n,mine=0,false
    for name in real.fs.dir(dir) do if name=="mine.jpg" then mine=true elseif name:match("%.jpg$") then n=n+1 end end
    assert(n==30 and mine,"keeps 30 screenshots and never touches other files")
    for name in real.fs.dir(dir) do if name:sub(1,1)~="." then os.remove(dir.."/"..name) end end
    real.fs.rmdir(dir)
    pass("error_log_files")
end

print(totalPassed .. " comprehensive Vibe Key checks passed (all offline fixtures)")
