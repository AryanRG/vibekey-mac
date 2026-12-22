-- Vibe Key controller & Teams guard for T3 Nightly and macOS.
-- Never forward an unguarded dictation keystroke, restore a previous unmuted state,
-- launch closed apps, send messages, or press Save/Send/Submit/Cancel/Discard/Approve.
local M = {}

local T3 = "com.t3tools.t3code"
local TEAMS = "com.microsoft.teams2"
local REPLAY_TAG_DICT = 0x564B4449 -- "VKDI"
local HOLD_THRESHOLD_SECONDS = 0.45

local FORBIDDEN_ACTIONS = {
    "save", "send", "submit", "cancel", "discard", "approve",
    "open voice settings", "delete", "leave", "hang up", "queue message",
    "dismiss voice input error", "skip",
}

local ERROR_PATTERNS = {
    "voice input failed",
    "transcription failed",
    "could not start",
    "couldn't start",
    "couldn’t start",
    "could not finish",
    "couldn't finish",
    "couldn’t finish",
    "could not transcribe",
    "unavailable",
    "no speech heard",
    "microphone",
    "mic blocked",
    "no mic found",
    "draft unavailable",
    "already recording",
    "still transcribing",
    "language unsupported",
    "recording interrupted",
    "draft changed",
    "mic failed",
    "mic disconnected",
}

local PREPARING_PATTERNS = {
    "starting",
    "preparing",
    "downloading model",
}

local BUSY_PATTERNS = {
    "voice input is busy",
    "transcribing",
    "cleaning up",
    "saving",
}

local SETTINGS_KEYS = {
    guardEnabled = "vibekey.guardEnabled",
    holdMode = "vibekey.holdMode",
    guardMouseClicks = "vibekey.guardMouseClicks",
    t3TerminalMode = "vibekey.t3TerminalMode",
    nonT3Mode = "vibekey.nonT3Mode",
    appSwitcherMode = "vibekey.appSwitcherMode",
    citeVoiceMode = "vibekey.citeVoiceMode",
}

local config = {
    guardEnabled = true,
    holdMode = "auto", -- "auto" | "tap_only"
    guardMouseClicks = true,
    t3TerminalMode = "passthrough", -- "passthrough" | "voice"
    nonT3Mode = "passthrough", -- "passthrough" | "dictation"
    appSwitcherMode = "off", -- "off" | "hold_chord" | "momentary_chord"
    citeVoiceMode = "auto", -- "auto" | "on_device" | "native_only"
    alertCoalesceSeconds = 1.2,
    triggerDebounceSeconds = 0.25,
    skewWindowSeconds = 0.08,
    suppressTailSeconds = 0.08,
    hotkeyAutoExpireSeconds = 15.0,
}

-- Runtime state (reset cleanly on stop())
local frontBundleID = nil
local teamsRunning = false
local appWatcher = nil
local tapWatchdog = nil
local threadTimer = nil
local hotkeys = {}

local pending = false
local opGen = 0
local pressSeq = 0
local timer = nil
local watch = nil
local activeSession = nil -- { window, context, mic, startedAt, startedByPressGen, threadTitle, destinationChanged }
local pendingStartContext = nil -- { window, context, pressGen }
local holdStopTimer = nil
local citeCaptureSession = nil -- { window, citeTextarea, expectedUid, task, monitor, cancelled, finalizing, startedByPressGen, gen }
local lastSpeechStatus = nil

local hotkeyDown = false
local hotkeyDownAt = 0
local hotkeyDownPressGen = nil
local suppressDUntil = 0
local lastTriggerAt = -10
local lastCompletedAt = -10
local holdVerifiedOnHardware = false

local swallowNextMouseUp = false
local swallowMouseUpUntil = 0
local swallowNextEscUp = false
local swallowEscUpUntil = 0

local lastAlertId = nil
local lastAlertText = nil
local lastAlertAt = -10

-- Submodule instances
local deviceMod = nil
local menubarMod = nil
local t3Mod = nil
local navMod = nil
local voiceTargetMod = nil
local appSwitcherMod = nil
local receiverMod, crossMod
local incidentsMod = nil
local t3Lib = nil

M.lastEvent = nil

local function now()
    if hs and hs.timer and hs.timer.secondsSinceEpoch then
        return hs.timer.secondsSinceEpoch()
    end
    return os.time()
end

local function expandPath(p)
    if type(p) ~= "string" then return p end
    if p:sub(1, 2) == "~/" then
        local home = os.getenv("HOME") or ""
        return home .. p:sub(2)
    end
    return p
end

local function readSetting(key, default)
    if hs and hs.settings and type(hs.settings.get) == "function" then
        local ok, val = pcall(hs.settings.get, key)
        if ok and val ~= nil then return val end
    end
    return default
end

local function writeSetting(key, val)
    if hs and hs.settings and type(hs.settings.set) == "function" then
        pcall(hs.settings.set, key, val)
    end
end

local function loadPersistedConfig()
    config.guardEnabled = readSetting(SETTINGS_KEYS.guardEnabled, true) ~= false
    local hm = readSetting(SETTINGS_KEYS.holdMode, "auto")
    config.holdMode = (hm == "tap_only" or hm == "tap") and "tap_only" or "auto"
    config.guardMouseClicks = readSetting(SETTINGS_KEYS.guardMouseClicks, true) ~= false
    local tm = readSetting(SETTINGS_KEYS.t3TerminalMode, "passthrough")
    config.t3TerminalMode = (tm == "voice" or tm == "guarded_voice") and "voice" or "passthrough"
    local nm = readSetting(SETTINGS_KEYS.nonT3Mode, "passthrough")
    config.nonT3Mode = (nm == "dictation" or nm == "guarded_dictation") and "dictation" or "passthrough"
    local am = readSetting(SETTINGS_KEYS.appSwitcherMode, "off")
    if am == "hold_chord" or am == "momentary_chord" then
        config.appSwitcherMode = am
    else
        config.appSwitcherMode = "off"
    end
    local cm = readSetting(SETTINGS_KEYS.citeVoiceMode, "auto")
    if cm == "on_device" or cm == "native_only" then
        config.citeVoiceMode = cm
    else
        config.citeVoiceMode = "auto"
    end
end

local function loadSubmodule(name)
    if type(vkModules) == "table" and vkModules[name] ~= nil then
        return vkModules[name]
    end
    if vkDisableRequire == true then return nil end
    local ok, mod = pcall(require, "vibekey." .. name)
    if ok and type(mod) == "table" then return mod end
    return nil
end

local function safeAttr(el, attr)
    if not el then return nil end
    local ok, val = pcall(function() return el[attr] end)
    if ok then return val end
    return nil
end

local function safeSetTimeout(el, seconds)
    if not el then return end
    pcall(function()
        if el.setTimeout then el:setTimeout(seconds) end
    end)
end

local function sameElement(a, b)
    if not a or not b then return false end
    local ok, eq = pcall(function() return a == b end)
    return ok and eq == true
end

local function lower(s)
    if type(s) ~= "string" then return "" end
    return s:lower()
end

local function matchesAny(text, patterns)
    local s = lower(text)
    if s == "" then return false end
    for _, pat in ipairs(patterns) do
        if s:find(pat, 1, true) then return true end
    end
    return false
end

local function isForbiddenLabel(text)
    local s = lower(text)
    if s == "" then return false end
    for _, word in ipairs(FORBIDDEN_ACTIONS) do
        if s == word or s:find(word, 1, true) then return true end
    end
    return false
end

local function isDescendantOf(node, ancestor, maxDepth)
    if not node or not ancestor then return false end
    local limit = maxDepth or 16
    local cur = node
    for _ = 0, limit do
        if sameElement(cur, ancestor) then return true end
        cur = safeAttr(cur, "AXParent")
        if not cur then break end
    end
    return false
end

local function frontWindowAndApp()
    local app = hs.application.frontmostApplication()
    if not app or app:bundleID() ~= T3 then return nil, nil end
    local axApp = hs.axuielement.applicationElement(app)
    if not axApp then return nil, nil end
    return safeAttr(axApp, "AXFocusedWindow"), axApp
end

local function front()
    local win = frontWindowAndApp()
    return win
end

local function readActiveThreadTitle(window)
    if not window then return nil end
    local raw = safeAttr(window, "AXTitle")
    if type(raw) ~= "string" or raw == "" then return nil end
    local _, after = raw:match("^(.-)%s*/%s*(.+)$")
    local trimmed = (after and after ~= "" and after or raw):gsub("^%s+", ""):gsub("%s+$", "")
    if trimmed == "" then return nil end
    return trimmed
end

local function webArea(node, depth)
    if not node or depth > 10 then return nil end
    if safeAttr(node, "AXRole") == "AXWebArea" then return node end
    local children = safeAttr(node, "AXChildren")
    if not children then return nil end
    for _, child in ipairs(children) do
        local web = webArea(child, depth + 1)
        if web then return web end
    end
    return nil
end

local function collectChildrenByRole(root, roles, maxNodes, maxDepth)
    local out = {}
    if not root then return out end
    local visited = 0
    local limit = maxNodes or 120
    local depthLimit = maxDepth or 10
    local function walk(node, depth)
        if not node or depth > depthLimit or visited >= limit then return end
        visited = visited + 1
        local role = safeAttr(node, "AXRole")
        if role and roles[role] then
            table.insert(out, node)
        end
        local children = safeAttr(node, "AXChildren")
        if not children then return end
        for _, child in ipairs(children) do
            if visited >= limit then break end
            walk(child, depth + 1)
        end
    end
    walk(root, 0)
    return out
end

local function searchElements(root, searchKey, text, limit)
    if not root then return nil end
    local maxResults = limit or 64
    safeSetTimeout(root, 0.25)
    local query = {
        AXSearchKey = searchKey,
        AXDirection = "AXDirectionNext",
        AXResultsLimit = maxResults,
    }
    if text ~= nil then query.AXSearchText = text end
    local ok, list = pcall(function()
        if not root.parameterizedAttributeValue then return nil end
        return root:parameterizedAttributeValue("AXUIElementsForSearchPredicate", query)
    end)
    if ok and type(list) == "table" and #list < maxResults then
        return list
    end
    return nil
end

local function buttonsIn(container, text, limit)
    local maxResults = limit or 128
    local list = searchElements(container, "AXButtonSearchKey", text, maxResults)
    if list then return list end
    local all = collectChildrenByRole(container, { AXButton = true }, 120, 10)
    if not text or text == "" then return all end
    local needle = lower(text)
    local filtered = {}
    for _, btn in ipairs(all) do
        local desc = lower(safeAttr(btn, "AXDescription"))
        local title = lower(safeAttr(btn, "AXTitle"))
        if desc:find(needle, 1, true) or title:find(needle, 1, true) then
            table.insert(filtered, btn)
        end
    end
    return filtered
end

local function buttons(window, text)
    local web = webArea(window, 0)
    if not web then return nil end
    local list = searchElements(web, "AXButtonSearchKey", text, 512)
    if list then return list end
    return buttonsIn(web, text, 512)
end

local function staticTextsIn(container)
    local list = searchElements(container, "AXStaticTextSearchKey", nil, 32)
    if list then return list end
    return collectChildrenByRole(container, { AXStaticText = true }, 80, 8)
end

local function textFieldsIn(container, limit)
    local list = searchElements(container, "AXTextFieldSearchKey", nil, limit or 32)
    if list then return list end
    return collectChildrenByRole(container, { AXTextArea = true, AXTextField = true }, 80, 8)
end

local function voiceButtonKind(button)
    if not button or safeAttr(button, "AXRole") ~= "AXButton" then return nil end
    local desc = safeAttr(button, "AXDescription") or ""
    local title = safeAttr(button, "AXTitle") or ""
    if desc == "Dismiss voice input error" or title == "Dismiss voice input error" then return "error_dismiss" end
    if desc == "Open voice settings" or title == "Open voice settings" then return "settings" end
    if isForbiddenLabel(title) then return nil end
    if desc == "Stop voice input" then return "stop" end
    if desc == "Record audio" or desc == "Start voice input" then return "start" end
    if desc == "Retry transcription" or desc == "Record again" then return "retry" end
    if matchesAny(desc, PREPARING_PATTERNS) then return "preparing" end
    if matchesAny(desc, BUSY_PATTERNS) then return "busy" end
    return nil
end

local function voiceState(button)
    if not button or safeAttr(button, "AXRole") ~= "AXButton" or safeAttr(button, "AXEnabled") ~= true then
        return nil
    end
    local desc = safeAttr(button, "AXDescription") or ""
    local title = safeAttr(button, "AXTitle") or ""
    if isForbiddenLabel(title) then return nil end
    if desc == "Record audio" or desc == "Start voice input" then return "start" end
    if desc == "Stop voice input" then return "stop" end
    return nil
end

local function isCiteTextarea(el)
    if not el then return false end
    local role = safeAttr(el, "AXRole")
    if role ~= "AXTextArea" and role ~= "AXTextField" then return false end
    local desc = safeAttr(el, "AXDescription") or ""
    local ph = safeAttr(el, "AXPlaceholderValue") or ""
    if desc == "Comment on selected text" then return true end
    if ph:find("Add an optional comment", 1, true) then return true end
    return false
end

local function isComposerTextarea(el)
    if not el then return false end
    local role = safeAttr(el, "AXRole")
    if role ~= "AXTextArea" and role ~= "AXTextField" then return false end
    local desc = safeAttr(el, "AXDescription") or ""
    return desc:sub(1, 8) == "Message "
end

local function isT3TerminalElement(el)
    local cur = el
    for _ = 0, 8 do
        if not cur then break end
        local desc = lower(safeAttr(cur, "AXDescription"))
        local title = lower(safeAttr(cur, "AXTitle"))
        local domId = lower(safeAttr(cur, "AXDOMIdentifier"))
        local classes = safeAttr(cur, "AXDOMClassList")
        if desc:find("terminal", 1, true) or title:find("terminal", 1, true) or domId:find("terminal", 1, true) then
            return true
        end
        if type(classes) == "table" then
            for _, c in ipairs(classes) do
                local lc = lower(c)
                if lc:find("xterm", 1, true) or lc:find("terminal", 1, true) then return true end
            end
        end
        cur = safeAttr(cur, "AXParent")
    end
    return false
end

local function containerHasMainComposer(container)
    local btns = buttonsIn(container, "Record audio", 64)
    for _, b in ipairs(btns) do
        if safeAttr(b, "AXDescription") == "Record audio" then return true end
    end
    local fields = textFieldsIn(container, 16)
    for _, f in ipairs(fields) do
        if isComposerTextarea(f) then return true end
    end
    return false
end

local function safeFrame(el)
    local f = safeAttr(el, "AXFrame")
    if type(f) == "table" and type(f.x) == "number" and type(f.y) == "number"
        and type(f.w) == "number" and type(f.h) == "number" then
        return { x = f.x, y = f.y, w = f.w, h = f.h }
    end
    return nil
end

local function frameCenterDistance(a, b)
    if not a or not b then return nil end
    local ax, ay = a.x + (a.w / 2), a.y + (a.h / 2)
    local bx, by = b.x + (b.w / 2), b.y + (b.h / 2)
    local dx, dy = ax - bx, ay - by
    return math.sqrt(dx * dx + dy * dy)
end

local function inspectContainerVoice(container, allowComposerRecord, excludeRoot)
    local startBtn, stopBtn, preparingBtn, disabledStart, retryBtn, settingsBtn, errorDismissBtn, busyBtn =
        nil, nil, nil, nil, nil, nil, nil, nil
    local seen = {}
    local function consider(btn)
        if not btn then return true end
        if excludeRoot and isDescendantOf(btn, excludeRoot) then return true end
        for _, s in ipairs(seen) do
            if sameElement(s, btn) then return true end
        end
        table.insert(seen, btn)
        local desc = safeAttr(btn, "AXDescription") or ""
        if not allowComposerRecord and desc == "Record audio" then return true end
        local kind = voiceButtonKind(btn)
        if not kind then return true end
        local enabled = safeAttr(btn, "AXEnabled") == true
        if kind == "stop" and enabled then
            if stopBtn and not sameElement(stopBtn, btn) then return false, "ambiguous_stop" end
            stopBtn = btn
        elseif kind == "start" then
            if enabled then
                if startBtn and not sameElement(startBtn, btn) then return false, "ambiguous_start" end
                startBtn = btn
            else
                disabledStart = btn
            end
        elseif kind == "preparing" then
            preparingBtn = btn
        elseif kind == "retry" then
            retryBtn = btn
        elseif kind == "settings" then
            settingsBtn = btn
        elseif kind == "error_dismiss" then
            errorDismissBtn = btn
        elseif kind == "busy" then
            busyBtn = btn
        end
        return true
    end

    local queries = allowComposerRecord
        and {
            "voice input", "Record audio", "Starting", "Preparing", "Downloading model",
            "Saving", "Transcribing", "Cleaning up",
            "Retry transcription", "Record again", "Open voice settings", "Dismiss voice input error",
        }
        or {
            "voice input", "Starting", "Preparing", "Downloading model",
            "Saving", "Transcribing", "Cleaning up",
            "Retry transcription", "Record again", "Open voice settings", "Dismiss voice input error",
        }
    for _, q in ipairs(queries) do
        local list = buttonsIn(container, q, 64)
        for _, b in ipairs(list) do
            local ok, err = consider(b)
            if not ok then return { error = err } end
        end
    end

    local errorText = nil
    local texts = staticTextsIn(container)
    for _, st in ipairs(texts) do
        if not (excludeRoot and isDescendantOf(st, excludeRoot)) then
            local val = safeAttr(st, "AXValue") or safeAttr(st, "AXTitle") or safeAttr(st, "AXDescription") or ""
            if matchesAny(val, ERROR_PATTERNS) then
                errorText = tostring(val)
                break
            end
        end
    end

    return {
        startBtn = startBtn,
        stopBtn = stopBtn,
        preparingBtn = preparingBtn,
        disabledStart = disabledStart,
        retryBtn = retryBtn,
        settingsBtn = settingsBtn,
        errorDismissBtn = errorDismissBtn,
        busyBtn = busyBtn,
        errorText = errorText,
    }
end

local function infoHasAnyVoiceControl(info)
    if not info then return false end
    return info.stopBtn ~= nil or info.startBtn ~= nil or info.preparingBtn ~= nil
        or info.disabledStart ~= nil or info.retryBtn ~= nil or info.settingsBtn ~= nil
        or info.errorDismissBtn ~= nil or info.busyBtn ~= nil
end

local function countComposerTextareas(container, citeRoot)
    local fields = textFieldsIn(container, 16)
    local count = 0
    local first = nil
    local seen = {}
    for _, f in ipairs(fields) do
        if isComposerTextarea(f) and not (citeRoot and isDescendantOf(f, citeRoot)) then
            local dup = false
            for _, s in ipairs(seen) do
                if sameElement(s, f) then dup = true; break end
            end
            if not dup then
                table.insert(seen, f)
                count = count + 1
                if not first then first = f end
            end
        end
    end
    return count, first
end

local function makeScope(kind, container, textarea, info)
    local primaryBtn = info and (info.stopBtn or info.startBtn or info.preparingBtn
        or info.disabledStart or info.retryBtn or info.settingsBtn or info.busyBtn) or nil
    return {
        kind = kind,
        container = container,
        textarea = textarea,
        textareaDesc = textarea and safeAttr(textarea, "AXDescription") or nil,
        containerFrame = container and safeFrame(container) or nil,
        buttonFrame = primaryBtn and safeFrame(primaryBtn) or nil,
    }
end

-- Walk up from a focused composer element or clicked composer button to find the nearest
-- unique composer container (containing exactly 1 composer textarea and this pane's voice control).
local function findComposerContainerFromElement(el, web, citeRoot)
    if not el then return nil, nil end
    local cur = el
    for _ = 0, 12 do
        if not cur then break end
        if sameElement(cur, web) or safeAttr(cur, "AXRole") == "AXWebArea" then break end
        if citeRoot and sameElement(cur, citeRoot) then break end
        local taCount, ta = countComposerTextareas(cur, citeRoot)
        if taCount > 1 then
            -- Crossed above the pane boundary into an ancestor holding multiple composers.
            break
        end
        if taCount == 1 then
            local info = inspectContainerVoice(cur, true, citeRoot)
            if not info.error and infoHasAnyVoiceControl(info) then
                return makeScope("composer", cur, ta, info), info
            end
        end
        cur = safeAttr(cur, "AXParent")
    end
    return nil, nil
end

local function findAllComposerContainers(web, citeRoot)
    local out = {}
    if not web then return out end
    local fields = textFieldsIn(web, 32)
    for _, f in ipairs(fields) do
        if isComposerTextarea(f) and not (citeRoot and isDescendantOf(f, citeRoot)) then
            local scope, info = findComposerContainerFromElement(f, web, citeRoot)
            if scope and scope.container then
                local dup = false
                for _, existing in ipairs(out) do
                    if sameElement(existing.scope.container, scope.container) then
                        dup = true
                        break
                    end
                end
                if not dup then
                    table.insert(out, { scope = scope, info = info })
                end
            end
        end
    end
    return out
end

local function findGlobalStopButtons(web, citeRoot)
    local out = {}
    if not web then return out end
    local list = buttonsIn(web, "Stop voice input", 64)
    for _, b in ipairs(list) do
        if not (citeRoot and isDescendantOf(b, citeRoot))
            and voiceButtonKind(b) == "stop" and safeAttr(b, "AXEnabled") == true then
            local dup = false
            for _, s in ipairs(out) do
                if sameElement(s, b) then dup = true; break end
            end
            if not dup then table.insert(out, b) end
        end
    end
    return out
end

local function resolveComposerScope(web, scope, citeRoot)
    if not web or not scope then return nil, nil end
    -- 1. Live container still attached under web with <= 1 composer textarea.
    if scope.container and isDescendantOf(scope.container, web, 20) then
        local taCount = countComposerTextareas(scope.container, citeRoot)
        if taCount <= 1 then
            local info = inspectContainerVoice(scope.container, true, citeRoot)
            if not info.error and infoHasAnyVoiceControl(info) then
                return scope.container, info
            end
        end
    end
    -- 2. Re-walk from the same textarea if container re-rendered.
    if scope.textarea and isDescendantOf(scope.textarea, web, 20) then
        local freshScope, info = findComposerContainerFromElement(scope.textarea, web, citeRoot)
        if freshScope and info then
            scope.container = freshScope.container
            scope.containerFrame = freshScope.containerFrame or scope.containerFrame
            scope.buttonFrame = freshScope.buttonFrame or scope.buttonFrame
            return freshScope.container, info
        end
    end
    -- 3. Re-match among current composer containers by unique textareaDesc or unambiguous AXFrame proximity.
    local all = findAllComposerContainers(web, citeRoot)
    if #all == 0 then return nil, nil end
    if type(scope.textareaDesc) == "string" and scope.textareaDesc ~= "" then
        local descMatches = {}
        for _, entry in ipairs(all) do
            if entry.scope.textareaDesc == scope.textareaDesc then
                table.insert(descMatches, entry)
            end
        end
        if #descMatches == 1 then
            local m = descMatches[1]
            scope.container = m.scope.container
            scope.textarea = m.scope.textarea
            scope.containerFrame = m.scope.containerFrame or scope.containerFrame
            scope.buttonFrame = m.scope.buttonFrame or scope.buttonFrame
            return m.scope.container, m.info
        end
    end
    local refFrame = scope.containerFrame or scope.buttonFrame
    if refFrame then
        local best, bestDist, secondDist = nil, math.huge, math.huge
        for _, entry in ipairs(all) do
            -- Never re-bind by geometry to a DIFFERENT thread's composer when textareaDesc disagrees
            -- (e.g. user switched threads while recording; GlobalVoiceInputIndicator owns Stop).
            local descConflict = type(scope.textareaDesc) == "string" and scope.textareaDesc ~= ""
                and type(entry.scope.textareaDesc) == "string" and entry.scope.textareaDesc ~= ""
                and entry.scope.textareaDesc ~= scope.textareaDesc
            if not descConflict then
                local candFrame = scope.containerFrame and entry.scope.containerFrame or entry.scope.buttonFrame
                local d = frameCenterDistance(refFrame, candFrame)
                if d then
                    if d < bestDist then
                        secondDist = bestDist
                        bestDist = d
                        best = entry
                    elseif d < secondDist then
                        secondDist = d
                    end
                end
            end
        end
        if best and bestDist <= 120 and (secondDist == math.huge or (secondDist - bestDist) >= 40) then
            scope.container = best.scope.container
            scope.textarea = best.scope.textarea
            scope.containerFrame = best.scope.containerFrame or scope.containerFrame
            scope.buttonFrame = best.scope.buttonFrame or scope.buttonFrame
            return best.scope.container, best.info
        end
    end
    return nil, nil
end

local function findCiteRootFromTextarea(textarea)
    if not textarea then return nil end
    local fallbackRoot = nil
    local cur = safeAttr(textarea, "AXParent")
    for _ = 1, 8 do
        if not cur then break end
        if safeAttr(cur, "AXRole") == "AXWebArea" then break end
        if containerHasMainComposer(cur) then break end
        local info = inspectContainerVoice(cur, false, nil)
        if infoHasAnyVoiceControl(info) then
            return cur
        end
        if not fallbackRoot then
            local hasCancel, hasSave = false, false
            for _, b in ipairs(buttonsIn(cur, nil, 32)) do
                local t = lower(safeAttr(b, "AXTitle"))
                if t == "cancel" then hasCancel = true end
                if t == "save" then hasSave = true end
            end
            if hasCancel and hasSave then fallbackRoot = cur end
        end
        cur = safeAttr(cur, "AXParent")
    end
    return fallbackRoot
end

local function findCiteContext(web, focused)
    if not web then return nil, nil end
    if focused and isCiteTextarea(focused) then
        return findCiteRootFromTextarea(focused), focused
    end
    local fields = textFieldsIn(web, 32)
    for _, f in ipairs(fields) do
        if isCiteTextarea(f) then
            local root = findCiteRootFromTextarea(f)
            if root then return root, f end
        end
    end
    if focused then
        local cur = focused
        for _ = 1, 8 do
            if not cur or safeAttr(cur, "AXRole") == "AXWebArea" then break end
            local info = inspectContainerVoice(cur, false, nil)
            if (info.startBtn or info.stopBtn or info.preparingBtn or info.retryBtn or info.settingsBtn)
                and not containerHasMainComposer(cur) then
                local innerFields = textFieldsIn(cur, 12)
                for _, f in ipairs(innerFields) do
                    if isCiteTextarea(f) then return cur, f end
                end
            end
            cur = safeAttr(cur, "AXParent")
        end
    end
    return nil, nil
end

local function inspectComposerVoice(web, citeRoot)
    return inspectContainerVoice(web, true, citeRoot)
end

local function detectFocusArea(focused, citeRoot, web)
    if not focused then return "unknown" end
    if citeRoot and isDescendantOf(focused, citeRoot) then
        return "cite"
    end
    if isComposerTextarea(focused) and (not citeRoot or not isDescendantOf(focused, citeRoot)) then
        return "composer"
    end
    if isT3TerminalElement(focused) then
        return "terminal"
    end
    local cur = safeAttr(focused, "AXParent")
    for _ = 1, 5 do
        if not cur or sameElement(cur, web) or safeAttr(cur, "AXRole") == "AXWebArea" then break end
        if citeRoot and sameElement(cur, citeRoot) then return "cite" end
        local taCount = countComposerTextareas(cur, citeRoot)
        if taCount == 1 then return "composer" end
        if taCount > 1 then break end
        cur = safeAttr(cur, "AXParent")
    end
    return "unknown"
end

local function resolveTargetFromInfo(info, context)
    if not info then
        return nil, nil, context, context == "cite" and "cite_native_unavailable" or "unavailable"
    end
    if info.error then return nil, nil, context, info.error end
    if info.stopBtn then
        return info.stopBtn, "stop", context, nil
    end
    if info.preparingBtn then
        return nil, nil, context, context == "cite" and "cite_busy" or "composer_busy"
    end
    if info.startBtn then
        return info.startBtn, "start", context, nil
    end
    if info.retryBtn or info.errorDismissBtn then
        return nil, nil, context, context == "cite" and "cite_error" or "composer_error"
    end
    if info.settingsBtn then
        return nil, nil, context, context == "cite" and "cite_native_unavailable" or "composer_native_unavailable"
    end
    if info.busyBtn then
        return nil, nil, context, context == "cite" and "cite_busy" or "composer_busy"
    end
    if info.disabledStart then
        return nil, nil, context, context == "cite" and "cite_native_unavailable" or "composer_native_unavailable"
    end
    if info.errorText then
        return nil, nil, context, context == "cite" and "cite_error" or "composer_error"
    end
    return nil, nil, context, context == "cite" and "cite_native_unavailable" or "unavailable"
end

local function resolveButtonInContext(window, context, wantAction, scope)
    local web = webArea(window, 0)
    if not web then return nil, nil, nil end
    local citeRoot = findCiteContext(web, nil)
    local info = nil

    if context == "cite" then
        local targetCite = nil
        if scope and scope.container and isDescendantOf(scope.container, web, 20) then
            targetCite = scope.container
        else
            targetCite = citeRoot
        end
        if targetCite then
            info = inspectContainerVoice(targetCite, false, nil)
        end
    else
        if scope then
            local _, scopedInfo = resolveComposerScope(web, scope, citeRoot)
            info = scopedInfo
        else
            local all = findAllComposerContainers(web, citeRoot)
            if #all == 1 then
                info = all[1].info
            elseif #all == 0 then
                info = inspectComposerVoice(web, citeRoot)
            else
                -- Multiple composers and no scope: only safe if checking for a single global stop button.
                info = { error = "ambiguous_composer_focus" }
            end
        end
    end

    if wantAction == "stop" then
        if info and info.stopBtn then
            return info.stopBtn, "stop", info
        end
        -- Fallback: GlobalVoiceInputIndicator renders a single top-level "Stop voice input"
        -- button when the user navigates away from the recording thread's composer.
        if context ~= "cite" then
            local globals = findGlobalStopButtons(web, citeRoot)
            if #globals == 1 then
                return globals[1], "stop", info or { stopBtn = globals[1] }
            end
        end
        return nil, nil, info
    end

    if wantAction == "start" then
        if info and info.startBtn then
            return info.startBtn, "start", info
        end
        return nil, nil, info
    end

    if info and info.stopBtn then return info.stopBtn, "stop", info end
    -- GlobalVoiceInputIndicator fallback during active monitoring/start verification:
    if context ~= "cite" and (not info or not info.startBtn) then
        local globals = findGlobalStopButtons(web, citeRoot)
        if #globals == 1 then
            local merged = info or {}
            merged.stopBtn = globals[1]
            return globals[1], "stop", merged
        end
    end
    if info and info.preparingBtn then return info.preparingBtn, "preparing", info end
    if info and info.busyBtn then return info.busyBtn, "busy", info end
    if info and info.startBtn then return info.startBtn, "start", info end
    return nil, nil, info
end

local function resolveVoiceContext(window, axApp, opts)
    opts = opts or {}
    local web = webArea(window, 0)
    if not web then return nil, nil, nil, "unavailable", nil end
    local focused = axApp and safeAttr(axApp, "AXFocusedUIElement") or nil
    local citeRoot, citeTextarea = findCiteContext(web, focused)
    local citeInfo = citeRoot and inspectContainerVoice(citeRoot, false, nil) or nil
    local citeScope = citeRoot and makeScope("cite", citeRoot, citeTextarea, citeInfo) or nil
    local focusArea = detectFocusArea(focused, citeRoot, web)

    local preferred = opts.preferredContext
    local scopedComposer = nil
    local scopedCompInfo = nil

    if opts.clickedButton then
        if citeRoot and isDescendantOf(opts.clickedButton, citeRoot) then
            preferred = preferred or "cite"
        else
            local sc, sinfo = findComposerContainerFromElement(opts.clickedButton, web, citeRoot)
            if sc and sinfo then
                preferred = preferred or "composer"
                scopedComposer = sc
                scopedCompInfo = sinfo
            elseif not preferred then
                if safeAttr(opts.clickedButton, "AXDescription") == "Record audio" then
                    preferred = "composer"
                elseif safeAttr(opts.clickedButton, "AXDescription") == "Start voice input" and citeRoot then
                    preferred = "cite"
                end
            end
        end
    elseif focusArea == "composer" and focused then
        local sc, sinfo = findComposerContainerFromElement(focused, web, citeRoot)
        if sc and sinfo then
            scopedComposer = sc
            scopedCompInfo = sinfo
        end
    end

    local meta = {
        citeRoot = citeRoot,
        citeTextarea = citeTextarea,
        citeInfo = citeInfo,
        compInfo = scopedCompInfo,
        scope = nil,
        focusArea = focusArea,
        web = web,
    }

    -- 1. Never allow clicking a mic button to start a second recording while active.
    if opts.clickedButton and activeSession then
        return nil, nil, preferred or activeSession.context or "composer", "already_recording", meta
    end

    -- 2. If we have an active session, prefer stopping its exact locked scope (even if focus moved!).
    if activeSession and activeSession.window == window then
        local sBtn, sPhase = resolveButtonInContext(window, activeSession.context, "stop", activeSession.scope)
        if sPhase == "stop" and sBtn then
            meta.scope = activeSession.scope
            return sBtn, "stop", activeSession.context, nil, meta
        end
    end

    -- 3. Check for any live "Stop voice input" across Cite, composer panes, and GlobalVoiceInputIndicator.
    local stopTargets = {}
    local function addStopTarget(btn, ctx, sc)
        if not btn then return end
        for _, t in ipairs(stopTargets) do
            if sameElement(t.btn, btn) then return end
        end
        table.insert(stopTargets, { btn = btn, context = ctx, scope = sc })
    end
    if citeInfo and citeInfo.stopBtn then
        addStopTarget(citeInfo.stopBtn, "cite", citeScope)
    end
    local allComposers = findAllComposerContainers(web, citeRoot)
    for _, entry in ipairs(allComposers) do
        if entry.info and entry.info.stopBtn then
            addStopTarget(entry.info.stopBtn, "composer", entry.scope)
        end
    end
    for _, gb in ipairs(findGlobalStopButtons(web, citeRoot)) do
        addStopTarget(gb, "composer", nil)
    end

    if #stopTargets > 0 then
        if opts.clickedButton then
            return nil, nil, preferred or (activeSession and activeSession.context) or stopTargets[1].context, "already_recording", meta
        end
        if #stopTargets == 1 then
            meta.scope = stopTargets[1].scope
            return stopTargets[1].btn, "stop", stopTargets[1].context, nil, meta
        end
        -- Multiple stop controls (e.g. composer + transient global indicator): prefer focused scope if unambiguous.
        if scopedComposer then
            for _, t in ipairs(stopTargets) do
                if t.scope and sameElement(t.scope.container, scopedComposer.container) then
                    meta.scope = t.scope
                    return t.btn, "stop", t.context, nil, meta
                end
            end
        end
        if focusArea == "cite" and citeInfo and citeInfo.stopBtn then
            meta.scope = citeScope
            return citeInfo.stopBtn, "stop", "cite", nil, meta
        end
        return nil, nil, nil, "ambiguous_stop", meta
    end

    -- Helper to resolve composer target strictly without guessing between multiple panes.
    local function resolveComposerTarget()
        if scopedComposer and scopedCompInfo then
            meta.scope = scopedComposer
            meta.compInfo = scopedCompInfo
            return resolveTargetFromInfo(scopedCompInfo, "composer")
        end
        if #allComposers == 1 then
            meta.scope = allComposers[1].scope
            meta.compInfo = allComposers[1].info
            return resolveTargetFromInfo(allComposers[1].info, "composer")
        end
        if #allComposers > 1 then
            return nil, nil, "composer", "ambiguous_composer_focus"
        end
        -- Minimal / legacy single-composer DOM without a "Message ..." textarea:
        local fallbackInfo = inspectComposerVoice(web, citeRoot)
        meta.compInfo = fallbackInfo
        return resolveTargetFromInfo(fallbackInfo, "composer")
    end

    if citeRoot then
        if preferred == "cite" or (not preferred and focusArea == "cite") then
            meta.scope = citeScope
            local btn, act, ctx, reason = resolveTargetFromInfo(citeInfo, "cite")
            return btn, act, ctx, reason, meta
        end
        if preferred == "composer" or (not preferred and focusArea == "composer") then
            local btn, act, ctx, reason = resolveComposerTarget()
            return btn, act, ctx, reason, meta
        end
        return nil, nil, "cite", "ambiguous_cite_focus", meta
    end

    if not preferred and focusArea == "terminal" then
        if config.t3TerminalMode == "voice" then
            local btn, act, ctx, reason = resolveComposerTarget()
            return btn, act, ctx, reason, meta
        end
        return nil, nil, "terminal", "terminal_focus", meta
    end

    local btn, act, ctx, reason = resolveComposerTarget()
    return btn, act, ctx, reason, meta
end

local function isVoiceStartButton(btn)
    return voiceState(btn) == "start"
end

-- Strict allowlist before performing AXPress on any T3 control.
local function pressVoiceButton(button, expectedAction)
    if not button then return false end
    if safeAttr(button, "AXRole") ~= "AXButton" or safeAttr(button, "AXEnabled") ~= true then
        return false
    end
    local desc = safeAttr(button, "AXDescription") or ""
    local title = safeAttr(button, "AXTitle") or ""
    if isForbiddenLabel(title) then return false end
    if expectedAction == "start" then
        if desc ~= "Record audio" and desc ~= "Start voice input" then return false end
    elseif expectedAction == "stop" then
        if desc ~= "Stop voice input" then return false end
    else
        return false
    end
    local ok, res = pcall(function() return button:performAction("AXPress") end)
    return ok and res ~= nil
end

local function micState(button)
    if not button or safeAttr(button, "AXRole") ~= "AXButton"
        or safeAttr(button, "AXDOMIdentifier") ~= "microphone-button" then
        return nil
    end
    local label = safeAttr(button, "AXTitle")
    if label == "Unmute mic" then return "muted" end
    if label == "Mute mic" and safeAttr(button, "AXEnabled") == true then return "live" end
    return nil
end

-- A missing toolbar is not evidence of an idle meeting.
-- `opts.ignoreOwnInputUid` may ONLY be passed by an active own-AU05 capture monitor,
-- never by pre-capture guards. Teams call windows are ALWAYS checked first.
local function isOwnAu05Input(input, ignoreUid)
    if type(ignoreUid) ~= "string" or ignoreUid == "" then return false end
    local okUid, uid = pcall(function() return input.uid and input:uid() or nil end)
    if not okUid or uid ~= ignoreUid then return false end
    local okTr, tr = pcall(function() return input.transportType and input:transportType() or nil end)
    local okNm, nm = pcall(function() return input.name and input:name() or nil end)
    if okTr and tr == "USB" then return true end
    if okNm and nm == "AU05" then return true end
    return false
end

local function inputsIdle(ignoreUid)
    local inputs = hs.audiodevice.allInputDevices()
    if not inputs or #inputs == 0 then return false end
    for _, input in ipairs(inputs) do
        if input:inUse() ~= false and not isOwnAu05Input(input, ignoreUid) then return false end
    end
    return true
end

local function teamsState(opts)
    local apps = hs.application.applicationsForBundleID(TEAMS)
    if not apps then return "unknown" end
    if #apps == 0 then return "closed" end
    local mic
    for _, app in ipairs(apps) do
        local axApp = hs.axuielement.applicationElement(app)
        local windows = axApp and safeAttr(axApp, "AXWindows") or nil
        if not windows then return "unknown" end
        for _, window in ipairs(windows) do
            local call, candidate = false, nil
            local list = buttons(window)
            if not list then return "unknown" end
            for _, button in ipairs(list) do
                local id = safeAttr(button, "AXDOMIdentifier")
                if id == "hangup-button" then call = true end
                if id == "microphone-button" then
                    if candidate then return "unknown" end
                    candidate = button
                end
            end
            if call or candidate then
                if not call or not candidate or mic then return "unknown" end
                mic = candidate
            end
        end
    end
    if mic then return micState(mic) or "unknown", mic end
    return inputsIdle(opts and opts.ignoreOwnInputUid or nil) and "idle" or "unknown"
end

-- Teams' windows and their titles. A call opens a window or renames one.
local function teamsWindowKey()
    local apps = hs.application.applicationsForBundleID(TEAMS)
    if not apps then return nil end
    local parts = {}
    for _, app in ipairs(apps) do
        local axApp = hs.axuielement.applicationElement(app)
        local windows = axApp and safeAttr(axApp, "AXWindows") or nil
        if not windows then return nil end
        for _, window in ipairs(windows) do parts[#parts + 1] = tostring(safeAttr(window, "AXTitle")) end
        parts[#parts + 1] = "|"
    end
    return table.concat(parts, "\n")
end

-- teamsState for the repeated check while recording. The first look searches the Teams
-- windows for a call. After that it only rereads the mute button, or without a call that
-- no other app started using a mic. It searches again when a window opens, closes or is
-- renamed, when anything looks different, and every 2 seconds regardless.
local function newTeamsWatch(opts)
    local lastState, lastMic, lastKey, lastFullAt = nil, nil, nil, 0
    return function()
        local key = teamsWindowKey()
        if key and key == lastKey and now() - lastFullAt < 2 then
            if lastState == "closed" then return "closed" end
            if lastState == "muted" and micState(lastMic) == "muted" then return "muted", lastMic end
            if lastState == "idle" and inputsIdle(opts and opts.ignoreOwnInputUid or nil) then return "idle" end
        end
        lastState, lastMic = teamsState(opts)
        lastKey, lastFullAt = key, now()
        return lastState, lastMic
    end
end

local function pressTeamsMic(button)
    if not button or micState(button) ~= "live" then return false end
    local ok, res = pcall(function() return button:performAction("AXPress") end)
    return ok and res ~= nil
end

-- Issue only one press, then wait for the acknowledgement. Never retry a toggle.
function M.authorize(state, button, click, laterFn, done)
    if state == "closed" or state == "idle" then return done(state) end
    if state == "muted" and micState(button) == "muted" then return done(state, button) end
    if state ~= "live" or micState(button) ~= "live" or not click(button) then return done(nil) end
    local retries = 15
    local function check()
        if micState(button) == "muted" then return done("muted", button) end
        retries = retries - 1
        if retries == 0 then return done(nil) end
        laterFn(0.08, check)
    end
    laterFn(0.05, check)
end

-- Red messages are problems, so each one is logged with a screenshot.
local function logProblem(text, detail)
    if incidentsMod then pcall(incidentsMod.record, text, detail) end
end

local function message(text, safe)
    local t = now()
    if not safe then logProblem(text) end
    if not safe and lastAlertText == text and (t - lastAlertAt) < config.alertCoalesceSeconds then
        return
    end
    if lastAlertId and hs.alert.closeSpecific then
        pcall(function() hs.alert.closeSpecific(lastAlertId, 0) end)
        lastAlertId = nil
    end
    lastAlertText = text
    lastAlertAt = t
    local style = {
        textSize = 23,
        fillColor = safe and { hex = "#12523E" } or { hex = "#8B2528" },
    }
    local ok, id = pcall(function()
        return hs.alert.show(text, style, nil, safe and 1.4 or 2.8)
    end)
    if ok and id then lastAlertId = id end
end

local function updateMenubar()
    if menubarMod and menubarMod.update then
        pcall(function() menubarMod.update() end)
    end
end

local function recordEvent(source, context, outcome, detail)
    M.lastEvent = {
        source = source or "hotkey",
        context = context or "unknown",
        outcome = outcome or "unknown",
        detail = detail,
        at = now(),
    }
    if incidentsMod then
        incidentsMod.note(M.lastEvent)
        if outcome == "stop_failed" then logProblem("Mic key could not stop the recording") end
    end
    updateMenubar()
end

local function cancel()
    opGen = opGen + 1
    if timer then timer:stop(); timer = nil end
    pending = false
    pendingStartContext = nil
    lastCompletedAt = now()
    updateMenubar()
end

local function blocked(source, context, detail)
    cancel()
    recordEvent(source, context, "teams_blocked", detail)
    message("Don't speak · couldn't verify Teams mute")
end

local function guarded(fn, source, context)
    local ok, err = pcall(fn)
    if not ok then blocked(source, context, incidentsMod and ("exception: " .. tostring(err)) or "exception") end
end

local function later(seconds, fn, gen, source, context)
    if timer then timer:stop(); timer = nil end
    local expected = gen or opGen
    timer = hs.timer.doAfter(seconds, function()
        if expected ~= opGen then return end
        guarded(fn, source, context)
    end)
end

-- T3 can still fail while turning the recording into text, after the mic stops.
-- T3 shows that error itself, so this only logs it.
local transcribeCheck = nil
local function checkTranscription(session)
    if transcribeCheck then transcribeCheck:stop(); transcribeCheck = nil end
    if not session or not incidentsMod then return end
    local ticks = 0
    transcribeCheck = hs.timer.doEvery(1, function()
        ticks = ticks + 1
        local ok, _, phase, info = pcall(resolveButtonInContext, session.window, session.context, nil, session.scope)
        local failed = ok and info and (info.retryBtn or info.errorText)
        if failed then
            logProblem("T3 failed to turn the recording into text", info.errorText or "Retry button shown")
        end
        if failed or not ok or activeSession or phase == "start" or ticks >= 30 then
            if transcribeCheck then transcribeCheck:stop(); transcribeCheck = nil end
        end
    end)
end

local function stopWatching()
    if watch then watch:stop(); watch = nil end
    checkTranscription(activeSession)
    activeSession = nil
    if menubarMod and menubarMod.hideDestinationPill then
        pcall(function() menubarMod.hideDestinationPill() end)
    end
    updateMenubar()
end

local function isOtherModalOpen()
    if navMod and navMod.isOpen and navMod.isOpen() then return true end
    if voiceTargetMod and voiceTargetMod.isOpen and voiceTargetMod.isOpen() then return true end
    if appSwitcherMod and appSwitcherMod.isOpen and appSwitcherMod.isOpen() then return true end
    return false
end

local function isVoiceBusy()
    return pending == true or activeSession ~= nil or citeCaptureSession ~= nil
        or (voiceTargetMod and voiceTargetMod.isOpen and voiceTargetMod.isOpen() == true)
end

local function speechBinaryPath()
    return expandPath("~/.hammerspoon/vibekey/bin/VibeKeySpeech.app/Contents/MacOS/vk-speech")
end

local function formatSpeechSummary(st)
    if type(st) ~= "table" then return "Not checked yet" end
    if st.available == true and st.onDevice == true then
        return "AU05 ready (" .. tostring(st.locale or "on-device") .. ")"
    end
    local r = st.reason
    if r == "speech_permission_required" then return "Needs Speech permission" end
    if r == "audio_permission_required" then return "Needs Mic permission" end
    if r == "permission_denied" then return "Permission denied (System Settings)" end
    if r == "au05_mic_absent" then return "AU05 mic absent" end
    if r == "au05_mic_ambiguous" then return "Multiple AU05 mics found (blocked)" end
    if r == "on_device_unavailable" then return "On-device speech unavailable" end
    if r == "missing_usage_descriptions" then return "Speech bundle missing Info.plist keys" end
    if r == "helper_missing" then return "VibeKeySpeech.app not installed" end
    return tostring(r or "unavailable")
end

local function runSpeechSubcmd(args, cb)
    local bin = speechBinaryPath()
    if not (hs and hs.fs and hs.fs.attributes and hs.fs.attributes(bin) ~= nil) then
        cb({ available = false, ok = false, onDevice = false, reason = "helper_missing", code = "helper_missing" })
        return nil
    end
    if not (hs and hs.task and hs.task.new) then
        cb({ available = false, ok = false, onDevice = false, reason = "hs_task_unavailable", code = "hs_task_unavailable" })
        return nil
    end
    local done = false
    local task = nil
    local function finish(code, stdout)
        if done then return end
        done = true
        local parsed = nil
        if type(stdout) == "string" and stdout ~= "" and hs.json and hs.json.decode then
            local ok, decoded = pcall(hs.json.decode, stdout)
            if ok and type(decoded) == "table" then parsed = decoded end
        end
        if not parsed then
            parsed = { available = false, ok = false, onDevice = false, reason = "speech_exit_" .. tostring(code), code = "speech_exit_" .. tostring(code) }
        end
        cb(parsed)
    end
    local ok, created = pcall(hs.task.new, bin, function(exitCode, stdout)
        finish(exitCode, stdout)
    end, args)
    if not ok or not created then
        finish(-1, "")
        return nil
    end
    task = created
    local startOk = pcall(function() return task:start() end)
    if not startOk then
        finish(-1, "")
        return nil
    end
    return task
end

local function speechCheck(cb)
    if type(vkSpeechOps) == "table" and type(vkSpeechOps.check) == "function" then
        vkSpeechOps.check(function(st)
            lastSpeechStatus = st
            updateMenubar()
            cb(st)
        end)
        return
    end
    runSpeechSubcmd({ "check" }, function(st)
        lastSpeechStatus = st
        updateMenubar()
        cb(st)
    end)
end

local function speechAuthorize(cb)
    if type(vkSpeechOps) == "table" and type(vkSpeechOps.authorize) == "function" then
        vkSpeechOps.authorize(function(st)
            lastSpeechStatus = st
            updateMenubar()
            cb(st)
        end)
        return
    end
    runSpeechSubcmd({ "authorize" }, function(st)
        lastSpeechStatus = st
        updateMenubar()
        cb(st)
    end)
end

local function speechListen(listenOpts, cb)
    listenOpts = listenOpts or {}
    if type(vkSpeechOps) == "table" and type(vkSpeechOps.listen) == "function" then
        return vkSpeechOps.listen(listenOpts, cb)
    end
    local args = {
        "listen",
        "--timeout", tostring(listenOpts.timeout or 15),
        "--silence", tostring(listenOpts.silence or 1.6),
        "--locale", tostring(listenOpts.locale or "auto"),
    }
    if type(listenOpts.expectedUid) == "string" and listenOpts.expectedUid ~= "" then
        table.insert(args, "--expected-uid")
        table.insert(args, listenOpts.expectedUid)
    end
    local task = runSpeechSubcmd(args, cb)
    return {
        finalize = function()
            if not task then return false end
            local okPid, pid = pcall(function() return task:pid() end)
            local intPid = okPid and type(pid) == "number" and math.tointeger(pid) or nil
            if intPid and intPid > 0 and hs and hs.execute then
                pcall(hs.execute, "kill -USR1 " .. tostring(intPid))
                return true
            end
            return false
        end,
        cancel = function()
            if not task then return end
            pcall(function() task:terminate() end)
        end,
    }
end

-- Strictly scoped AX insertion into the SAME focused Cite textarea only.
-- Never uses clipboard, keyStrokes, or clicks Save/Send/Cancel/Enter.
local function insertTextIntoCiteTextarea(window, citeTextarea, text)
    if type(text) ~= "string" then return false, "empty_text" end
    local clean = text:gsub("^%s+", ""):gsub("%s+$", "")
    if clean == "" then return false, "empty_text" end
    local curWin, axApp = frontWindowAndApp()
    if not curWin or curWin ~= window or not axApp then return false, "window_changed" end
    local focused = safeAttr(axApp, "AXFocusedUIElement")
    if not focused or not sameElement(focused, citeTextarea) or not isCiteTextarea(citeTextarea) then
        return false, "focus_left_cite"
    end

    local beforeVal = safeAttr(citeTextarea, "AXValue")
    if type(beforeVal) ~= "string" then beforeVal = "" end

    local okSelSet, selSettable = pcall(function()
        return citeTextarea.isAttributeSettable and citeTextarea:isAttributeSettable("AXSelectedText") == true
    end)
    if okSelSet and selSettable and citeTextarea.setAttributeValue then
        local curSel = safeAttr(citeTextarea, "AXSelectedText")
        if type(curSel) ~= "string" then curSel = "" end
        local range = safeAttr(citeTextarea, "AXSelectedTextRange")
        local loc = (type(range) == "table" and type(range.location) == "number") and range.location or #beforeVal
        local sep = ""
        if curSel == "" and #beforeVal > 0 and loc > 0 then
            local prevChar = beforeVal:sub(loc, loc)
            if prevChar ~= "" and not prevChar:match("%s") then
                sep = " "
            end
        end
        local payload = sep .. clean
        local okWrite = pcall(function()
            return citeTextarea:setAttributeValue("AXSelectedText", payload)
        end)
        if okWrite then
            local afterVal = safeAttr(citeTextarea, "AXValue")
            if type(afterVal) == "string" and (afterVal:find(clean, 1, true) or afterVal ~= beforeVal) then
                return true, "ax_selected_text"
            end
        end
    end

    local okValSet, valSettable = pcall(function()
        return citeTextarea.isAttributeSettable and citeTextarea:isAttributeSettable("AXValue") == true
    end)
    if okValSet and valSettable and citeTextarea.setAttributeValue then
        local sep = (#beforeVal > 0 and not beforeVal:sub(-1):match("%s")) and " " or ""
        local nextVal = beforeVal .. sep .. clean
        local okWrite = pcall(function()
            return citeTextarea:setAttributeValue("AXValue", nextVal)
        end)
        if okWrite then
            local afterVal = safeAttr(citeTextarea, "AXValue")
            if type(afterVal) == "string" and afterVal:find(clean, 1, true) then
                return true, "ax_value"
            end
        end
    end

    return false, "cite_ax_readonly"
end

local function clearCiteCaptureSession(session)
    if not session then return end
    if session.monitor then
        pcall(function() session.monitor:stop() end)
        session.monitor = nil
    end
    if citeCaptureSession == session then
        citeCaptureSession = nil
        if menubarMod and menubarMod.hideDestinationPill then
            pcall(function() menubarMod.hideDestinationPill() end)
        end
        updateMenubar()
    end
end

local function cancelCiteCapture(reason, alertText, source)
    local session = citeCaptureSession
    if not session then return false end
    session.cancelled = true
    local task = session.task
    clearCiteCaptureSession(session)
    if task and task.cancel then pcall(task.cancel) end
    if source or reason then
        recordEvent(source or "cancel", "cite_on_device", reason or "cancelled")
    end
    if alertText then message(alertText) end
    return true
end

local function finalizeCiteCapture(source)
    local session = citeCaptureSession
    if not session or session.finalizing then return false end
    session.finalizing = true
    if session.monitor then
        pcall(function() session.monitor:stop() end)
        session.monitor = nil
    end
    recordEvent(source or "hotkey", "cite_on_device", "finalizing")
    if session.task and session.task.finalize then
        local ok, sent = pcall(session.task.finalize)
        if ok and sent ~= false then return true end
    end
    cancelCiteCapture("cancelled", nil, source)
    return false
end

local function startCiteOnDeviceFallback(window, citeTextarea, source, pressGen)
    if config.citeVoiceMode == "auto" and lastSpeechStatus and lastSpeechStatus.available ~= true then
        cancel()
        recordEvent(source, "cite", "t3_native_error", "no_fallback")
        return message("Cite mic didn't start · try again")
    end
    if not citeTextarea or not isCiteTextarea(citeTextarea) then
        cancel()
        recordEvent(source, "cite_on_device", "cite_field_missing")
        return message("Focus the Cite comment field first")
    end
    local curWin, axApp = frontWindowAndApp()
    local focused = axApp and safeAttr(axApp, "AXFocusedUIElement") or nil
    if curWin ~= window or not sameElement(focused, citeTextarea) then
        cancel()
        recordEvent(source, "cite_on_device", "ambiguous_focus")
        return message("Focus the Cite comment field first")
    end
    if citeCaptureSession then
        return finalizeCiteCapture(source)
    end

    pending = true
    local gen = opGen
    local okState, state, mic = pcall(teamsState) -- NO ignoreOwnInputUid before capture!
    if not okState then
        return blocked(source, "cite_on_device", "teams_state_error")
    end
    local function genLater(secs, fn)
        later(secs, fn, gen, source, "cite_on_device")
    end
    M.authorize(state, mic, pressTeamsMic, genLater, function(result, confirmed)
        if gen ~= opGen then return end
        if not result then return blocked(source, "cite_on_device", "teams_unverified") end
        local okFinal, final, current = pcall(teamsState) -- NO ignoreOwnInputUid!
        local fw, fAx = frontWindowAndApp()
        local fEl = fAx and safeAttr(fAx, "AXFocusedUIElement") or nil
        if not okFinal or final ~= result or current ~= confirmed or fw ~= window or not sameElement(fEl, citeTextarea) then
            return blocked(source, "cite_on_device", "pre_speech_verify_failed")
        end

        speechCheck(function(status)
            if gen ~= opGen then return end
            if not status or status.available ~= true or status.onDevice ~= true
                or status.au05InputPresent ~= true or status.au05InputAmbiguous == true then
                cancel()
                local reason = (status and status.reason) or "speech_unavailable"
                recordEvent(source, "cite_on_device", "cite_on_device_unavailable", reason)
                return message("Cite AU05 voice unavailable: " .. formatSpeechSummary(status))
            end

            local fw2, fAx2 = frontWindowAndApp()
            local fEl2 = fAx2 and safeAttr(fAx2, "AXFocusedUIElement") or nil
            if fw2 ~= window or not sameElement(fEl2, citeTextarea) then
                cancel()
                recordEvent(source, "cite_on_device", "focus_lost")
                return message("Cite voice cancelled (focus left comment)")
            end
            local okT2, final2, current2 = pcall(teamsState) -- NO ignoreOwnInputUid right before capture!
            if not okT2 or final2 ~= result or current2 ~= confirmed then
                return blocked(source, "cite_on_device", "post_check_teams_changed")
            end

            cancel()
            local session = {
                window = window,
                citeTextarea = citeTextarea,
                expectedUid = status.au05InputUid,
                startedByPressGen = pressGen,
                gen = opGen,
                cancelled = false,
                finalizing = false,
                task = nil,
                monitor = nil,
            }
            citeCaptureSession = session
            if menubarMod and menubarMod.showDestinationPill then
                pcall(function()
                    menubarMod.showDestinationPill("Cite (AU05 on-device) · speak now", false)
                end)
            end
            recordEvent(source, "cite_on_device", "recording")
            message(confirmed and "Teams muted · speak Cite comment (AU05)" or "Cite AU05 recording · speak now", true)

            if hs.timer and hs.timer.doEvery then
                local watchTeams = newTeamsWatch({ ignoreOwnInputUid = status.au05InputUid })
                session.monitor = hs.timer.doEvery(0.35, function()
                    if citeCaptureSession ~= session or session.cancelled then return end
                    local mw, mAx = frontWindowAndApp()
                    local mEl = mAx and safeAttr(mAx, "AXFocusedUIElement") or nil
                    if mw ~= window or not sameElement(mEl, citeTextarea) then
                        cancelCiteCapture("focus_lost", "Cite voice cancelled (focus left comment)", "monitor")
                        return
                    end
                    local okT, ts, tMic = pcall(watchTeams)
                    if not okT or (ts ~= "muted" and ts ~= "idle" and ts ~= "closed") or (tMic and micState(tMic) ~= "muted") then
                        cancelCiteCapture("mute_lost", "Stop speaking · check Teams mute", "monitor")
                    end
                end)
            end

            session.task = speechListen({
                timeout = 15,
                silence = 1.6,
                locale = status.locale or "auto",
                expectedUid = status.au05InputUid,
            }, function(res)
                local wasCancelled = session.cancelled
                clearCiteCaptureSession(session)
                if wasCancelled then return end
                if not res or res.ok ~= true then
                    local code = (res and res.code) or "listen_failed"
                    recordEvent(source, "cite_on_device", code)
                    if code == "no_speech" then
                        return message("No speech heard for Cite comment")
                    end
                    return message("Cite AU05 voice failed (" .. tostring(code) .. ")")
                end
                local okIns, insReason = insertTextIntoCiteTextarea(window, citeTextarea, res.transcript)
                if not okIns then
                    recordEvent(source, "cite_on_device", insReason)
                    return message("Cite field not writable via AX · nothing pasted")
                end
                recordEvent(source, "cite_on_device", "inserted", insReason)
                message("Cite comment inserted (unsent · review & Save/Send)", true)
            end)
        end)
    end)
end

-- The AU05 sends Cmd+Shift+D. T3 listens on a separate chord so the hardware
-- cannot start an unguarded recording when this module is stopped.
local function postKey(modifiers, key, app)
    if not (hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.newKeyEvent) then
        return false
    end
    local ok = pcall(function()
        local ud = hs.eventtap.event.properties and hs.eventtap.event.properties.eventSourceUserData
        local down = hs.eventtap.event.newKeyEvent(modifiers, key, true)
        local up = hs.eventtap.event.newKeyEvent(modifiers, key, false)
        if ud and down.setProperty then down:setProperty(ud, REPLAY_TAG_DICT) end
        if ud and up.setProperty then up:setProperty(ud, REPLAY_TAG_DICT) end
        if app then
            down:post(app)
            up:post(app)
        else
            down:post()
            up:post()
        end
    end)
    return ok
end

-- AXPress can report success on Electron without starting audio. For a focused
-- composer dispatch one native toggle, never a second attempt on a timeout.
local function dispatchVoice(window, scope, button, action, source)
    -- The Cite box registers for the same shortcut while it has focus.
    if not scope or (scope.kind ~= "composer" and scope.kind ~= "cite") or not scope.textarea then
        return pressVoiceButton(button, action)
    end
    local win, ax = frontWindowAndApp()
    if voiceState(button) ~= action then return false end
    if win ~= window then
        return action == "stop" and pressVoiceButton(button, action)
    end
    local focused = safeAttr(ax, "AXFocusedUIElement")
    if not sameElement(focused, scope.textarea) or not isDescendantOf(button, scope.container) then
        -- A click can target another pane. A stop can belong to a detached
        -- composer. In both cases a shortcut would toggle the wrong target.
        if action == "stop" or source == "click" then return pressVoiceButton(button, action) end
        return false
    end
    local app = hs.application.frontmostApplication()
    if not app or app:bundleID() ~= T3 then return false end
    return postKey({ "ctrl", "cmd", "shift" }, "d", app)
end

-- Watch active T3 recording for BOTH Teams unmute AND destination thread change.
local function monitor(window, mic, context, startedByPressGen, scope)
    if watch then watch:stop(); watch = nil end
    local threadTitle = readActiveThreadTitle(window)
    local scopeLabel = (scope and type(scope.textareaDesc) == "string" and scope.textareaDesc:sub(1, 8) == "Message ")
        and scope.textareaDesc:sub(9) or nil
    activeSession = {
        window = window,
        context = context,
        scope = scope,
        mic = mic,
        startedAt = now(),
        startedByPressGen = startedByPressGen,
        threadTitle = threadTitle,
        destinationChanged = false,
    }
    if menubarMod and menubarMod.showDestinationPill then
        local pillLabel = context == "cite"
            and ("Cite · " .. (threadTitle or "T3"))
            or (scopeLabel or threadTitle or "T3 composer")
        pcall(function() menubarMod.showDestinationPill(pillLabel, false) end)
    end
    updateMenubar()

    watch = hs.timer.doEvery(0.35, function()
        local ok, status = pcall(function()
            if not activeSession then return "finished" end
            local btn, state = resolveButtonInContext(window, context, nil, activeSession.scope)
            if not state then return "unknown" end
            if state ~= "stop" then return "finished" end

            -- Destination Lock check (warns only; never sends/saves!).
            local curWin = front()
            local curTitle = readActiveThreadTitle(curWin)
            if activeSession.threadTitle and curTitle and curTitle ~= activeSession.threadTitle
                and not activeSession.destinationChanged then
                activeSession.destinationChanged = true
                if menubarMod and menubarMod.showDestinationPill then
                    pcall(function()
                        menubarMod.showDestinationPill(activeSession.threadTitle, true)
                    end)
                end
                message("Thread changed while recording · draft stays unsent")
                updateMenubar()
            end

            if mic then
                if micState(mic) == "muted" then return "safe" end
                if voiceState(btn) == "stop" then dispatchVoice(window, scope, btn, "stop", "mute_lost") end
                return "unsafe"
            end
            return "safe"
        end)
        if ok and status == "safe" then return end
        stopWatching()
        if not ok or status ~= "finished" then
            recordEvent("monitor", context, "mute_lost")
            message("Stop speaking · check Teams mute")
        end
    end)
end

local function messageForResolveError(reason, context)
    if reason == "cite_error" then
        return "Cite voice failed in T3", "t3_native_error"
    end
    if reason == "cite_native_unavailable" then
        return "Cite voice unavailable in T3", "t3_native_unavailable"
    end
    if reason == "cite_busy" then
        return "Cite voice is busy · wait for T3", "busy"
    end
    if reason == "ambiguous_cite_focus" then
        return "Focus Cite comment or main composer first", "ambiguous_focus"
    end
    if reason == "ambiguous_composer_focus" then
        return "Multiple composers open · focus the one to dictate into", "ambiguous_composer_focus"
    end
    if reason == "already_recording" then
        return "Stop the active recording first", "already_recording"
    end
    if reason == "ambiguous_stop" then
        return "Multiple active recordings · focus the one to stop", "ambiguous_stop"
    end
    if reason == "ambiguous_start" then
        return "Voice unavailable · ambiguous controls in T3", "ambiguous_start"
    end
    if reason == "terminal_focus" then
        return "Terminal focused · focus composer or Cite for voice", "terminal_focus"
    end
    if reason == "composer_error" then
        return "Voice failed in T3 · check T3 Voice settings", "t3_native_error"
    end
    if reason == "composer_busy" then
        return "Voice input is busy · wait for T3", "busy"
    end
    if context == "cite" then
        return "Cite voice unavailable · check T3", "unavailable"
    end
    return "Voice unavailable · check T3", "unavailable"
end

local function stopActiveSession(contextHint, source)
    if not activeSession then return false end
    local win = activeSession.window
    local ctx = contextHint or activeSession.context
    local stopBtn, phase = resolveButtonInContext(win, ctx, "stop", activeSession.scope)
    if phase == "stop" and stopBtn and front() == win and dispatchVoice(win, activeSession.scope, stopBtn, "stop", source) then
        stopWatching()
        recordEvent(source or "hold_release", ctx, "stopped")
        return true
    end
    return false
end

local function handle(window, opts)
    opts = opts or {}
    local source = opts.source or "hotkey"
    local gen = opGen
    local thisPressGen = opts.pressGen
    if citeCaptureSession then
        if not opts.clickedButton then
            finalizeCiteCapture(source)
        else
            message("Stop the active Cite recording first")
        end
        return cancel()
    end

    local _, axApp = frontWindowAndApp()
    local button, action, context, reason, meta = resolveVoiceContext(window, axApp, opts)

    -- In T3 terminal with passthrough mode, replay Cmd+Shift+D once tagged so splitVertical works.
    if not action and reason == "terminal_focus" and source == "hotkey" and config.t3TerminalMode == "passthrough" then
        cancel()
        recordEvent(source, "terminal", "passthrough_split")
        postKey({ "cmd", "shift" }, "d")
        return
    end

    -- Explicit On-Device AU05 mode for Cite popover (preserves main composer raw audio).
    if context == "cite" and action ~= "stop" and config.citeVoiceMode == "on_device"
        and meta and meta.citeTextarea and meta.focusArea == "cite" then
        return startCiteOnDeviceFallback(window, meta.citeTextarea, source, thisPressGen)
    end

    if not action then
        -- Auto Cite fallback when native T3 Cite voice is unavailable/errored.
        if context == "cite" and config.citeVoiceMode == "auto"
            and (reason == "cite_native_unavailable" or reason == "cite_error")
            and meta and meta.citeTextarea and meta.focusArea == "cite" then
            return startCiteOnDeviceFallback(window, meta.citeTextarea, source, thisPressGen)
        end
        local text, outcome = messageForResolveError(reason, context)
        cancel()
        recordEvent(source, context, outcome, reason)
        return message(text)
    end
    if action == "stop" then
        if front() == window and voiceState(button) == "stop" and dispatchVoice(window, meta and meta.scope, button, "stop", source) then
            stopWatching()
            recordEvent(source, context, "stopped")
        else
            recordEvent(source, context, "stop_failed")
        end
        return cancel()
    end

    local targetButton = button
    local targetContext = context
    local targetScope = meta and meta.scope or nil
    local okState, state, mic = pcall(teamsState)
    if not okState then return blocked(source, "non_t3", "teams_state_error") end
    local function genLater(secs, fn)
        later(secs, fn, gen, source, targetContext)
    end
    M.authorize(state, mic, pressTeamsMic, genLater, function(result, confirmed)
        if gen ~= opGen then return end
        if not result or front() ~= window then
            return blocked(source, targetContext, "pre_press_verify_failed")
        end
        -- Re-resolve fresh start button inside the locked scope right before pressing so
        -- React re-renders during Teams mute cannot leave us pressing a stale AX handle.
        local freshBtn = nil
        if targetScope then
            local b, ph = resolveButtonInContext(window, targetContext, "start", targetScope)
            if ph == "start" and b then freshBtn = b end
        elseif voiceState(targetButton) == "start" then
            freshBtn = targetButton
        end
        if not freshBtn or voiceState(freshBtn) ~= "start" then
            return blocked(source, targetContext, "pre_press_verify_failed")
        end
        local final, current = teamsState()
        if final ~= result or current ~= confirmed or front() ~= window
            or voiceState(freshBtn) ~= "start" or not dispatchVoice(window, targetScope, freshBtn, "start", source) then
            return blocked(source, targetContext, "final_verify_failed")
        end
        pendingStartContext = {
            window = window,
            context = targetContext,
            scope = targetScope,
            pressGen = thisPressGen,
            holdStopRequested = false,
        }
        local sawPreparing = false
        local prepTicks = 0
        local idleTicks = 0
        local MAX_PREP_TICKS = 60  -- Up to ~6.0s while T3 explicitly shows "Starting…" / preparing (getUserMedia/AudioWorklet cold open)
        local MAX_IDLE_TICKS = 15  -- ~1.5s grace if AX tree has not left idle yet
        local function started()
            if gen ~= opGen then return end
            if confirmed and micState(confirmed) ~= "muted" then
                local curBtn, curPhase = resolveButtonInContext(window, targetContext, nil, targetScope)
                if curPhase == "stop" and curBtn then
                    dispatchVoice(window, targetScope, curBtn, "stop", "mute_lost")
                elseif curPhase == "preparing" and hs.timer and hs.timer.doAfter then
                    -- If T3 finishes preparing after Teams unmuted, press Stop immediately
                    -- (26 * 0.25s = 6.5s covers the full 6.0s preparing window).
                    if holdStopTimer then holdStopTimer:stop(); holdStopTimer = nil end
                    local sweepLeft = 26
                    local function sweepLateStop()
                        holdStopTimer = nil
                        if activeSession or pending then return end
                        local sb, ph = resolveButtonInContext(window, targetContext, nil, targetScope)
                        if ph == "stop" and sb then
                            if micState(confirmed) ~= "muted" then dispatchVoice(window, targetScope, sb, "stop", "mute_lost") end
                            return
                        end
                        if ph == "preparing" and sweepLeft > 0 then
                            sweepLeft = sweepLeft - 1
                            holdStopTimer = hs.timer.doAfter(0.25, sweepLateStop)
                        end
                    end
                    holdStopTimer = hs.timer.doAfter(0.25, sweepLateStop)
                end
                return blocked(source, targetContext, "unmuted_during_start")
            end
            local btn, phase, info = resolveButtonInContext(window, targetContext, nil, targetScope)
            if phase == "stop" and front() == window then
                local ps = pendingStartContext
                if ps and ps.holdStopRequested == true then
                    if btn and dispatchVoice(window, targetScope, btn, "stop", "hold_release") then
                        cancel()
                        stopWatching()
                        holdVerifiedOnHardware = true
                        recordEvent("hold_release", targetContext, "stopped")
                        return
                    end
                end
                cancel()
                monitor(window, confirmed, targetContext, thisPressGen, targetScope)
                recordEvent(source, targetContext, "recording")
                local label = targetContext == "cite" and "Cite" or "T3"
                local cue = confirmed and ("Teams muted · speak in " .. label)
                    or (label .. " recording · speak now")
                return message(cue, true)
            end
            if info and (info.retryBtn or info.settingsBtn or info.errorDismissBtn or info.errorText) then
                cancel()
                recordEvent(source, targetContext, "t3_native_error", info.errorText or "retry_or_settings")
                if targetContext == "cite" then
                    if config.citeVoiceMode == "auto" and meta and meta.citeTextarea and meta.focusArea == "cite" then
                        return startCiteOnDeviceFallback(window, meta.citeTextarea, source, thisPressGen)
                    end
                    return message("Cite voice failed in T3")
                end
                return message("Voice failed in T3 · check T3 Voice settings")
            end
            if phase == "preparing" then
                sawPreparing = true
                prepTicks = prepTicks + 1
                if prepTicks >= MAX_PREP_TICKS then
                    cancel()
                    recordEvent(source, targetContext, "prepare_timeout", "stuck_in_preparing")
                    return message("Don't speak · T3 mic still starting")
                end
                genLater(0.10, started)
                return
            end
            idleTicks = idleTicks + 1
            local idleLimit = sawPreparing and 20 or MAX_IDLE_TICKS
            if idleTicks >= idleLimit then
                cancel()
                if targetContext == "cite" then
                    recordEvent(source, targetContext, "t3_native_error", "cite_start_timeout")
                    if config.citeVoiceMode == "auto" and meta and meta.citeTextarea and meta.focusArea == "cite" then
                        return startCiteOnDeviceFallback(window, meta.citeTextarea, source, thisPressGen)
                    end
                    return message("Cite voice failed in T3")
                end
                if sawPreparing then
                    recordEvent(source, targetContext, "start_timeout", "left_preparing_without_recording")
                    return message("Don't speak · check T3 recording")
                end
                recordEvent(source, targetContext, "ax_press_no_effect", "button_stayed_idle")
                return message("Don't speak · T3 mic didn't start")
            end
            genLater(0.10, started)
        end
        genLater(0.08, started)
    end)
end

-- Find Edit -> Start Dictation safely in any non-T3 macOS app (never clicks unrelated items).
local function triggerSystemDictation(axApp)
    local targetApp = axApp
    if not targetApp then
        local app = hs.application.frontmostApplication()
        if not app then return false, "no_front_app" end
        targetApp = hs.axuielement.applicationElement(app)
    end
    local menuBar = targetApp and safeAttr(targetApp, "AXMenuBar") or nil
    if not menuBar then return false, "no_menubar" end
    local menus = safeAttr(menuBar, "AXChildren") or {}
    for _, menu in ipairs(menus) do
        if lower(safeAttr(menu, "AXTitle")) == "edit" then
            local sub = (safeAttr(menu, "AXChildren") or {})[1]
            local items = sub and (safeAttr(sub, "AXChildren") or {}) or {}
            for _, item in ipairs(items) do
                local t = lower(safeAttr(item, "AXTitle"))
                if t == "start dictation" or t == "start dictation…" or t == "start dictation..." then
                    if safeAttr(item, "AXEnabled") == true then
                        local ok, res = pcall(function() return item:performAction("AXPress") end)
                        return ok and res ~= nil, ok and "ok" or "press_failed"
                    end
                    return false, "dictation_disabled"
                end
            end
        end
    end
    return false, "dictation_menu_missing"
end

local function startGuardedDictation(source)
    if pending then return true end
    pending = true
    local gen = opGen
    local app = hs.application.frontmostApplication()
    local bid = app and app:bundleID() or "unknown"
    local axApp = app and hs.axuielement.applicationElement(app) or nil
    local okState, state, mic = pcall(teamsState)
    if not okState then return blocked(source, "non_t3", "teams_state_error") end
    local function genLater(secs, fn)
        later(secs, fn, gen, source, "non_t3")
    end
    M.authorize(state, mic, pressTeamsMic, genLater, function(result, confirmed)
        if gen ~= opGen then return end
        if not result then return blocked(source, "non_t3", "dictation_guard_failed") end
        local final, current = teamsState()
        if final ~= result or current ~= confirmed then
            return blocked(source, "non_t3", "dictation_final_verify_failed")
        end
        local ok, reason = triggerSystemDictation(axApp)
        cancel()
        if not ok then
            recordEvent(source, "non_t3", "dictation_unavailable", reason)
            return message("macOS Dictation unavailable in this app")
        end
        recordEvent(source, "non_t3", "dictation_started", bid)
        message(confirmed and "Teams muted · macOS Dictation started" or "macOS Dictation started", true)
    end)
    return true
end

local function refreshAppFlags()
    local frontApp = hs.application.frontmostApplication()
    frontBundleID = frontApp and frontApp:bundleID() or nil
    local teamsApps = hs.application.applicationsForBundleID(TEAMS)
    teamsRunning = type(teamsApps) == "table" and #teamsApps > 0
end

local function isT3FrontCached()
    if frontBundleID ~= nil then return frontBundleID == T3 end
    local app = hs.application.frontmostApplication()
    return app ~= nil and app:bundleID() == T3
end

local function isTeamsRunningCached()
    if appWatcher then return teamsRunning end
    local teamsApps = hs.application.applicationsForBundleID(TEAMS)
    return type(teamsApps) == "table" and #teamsApps > 0
end

local function findVoiceStartAncestor(el)
    local cur = el
    for _ = 0, 3 do
        if not cur then break end
        if isVoiceStartButton(cur) then return cur end
        cur = safeAttr(cur, "AXParent")
    end
    return nil
end

local function triggerVoice(source, clickedButton)
    local window = front()
    if not window then return false, nil end
    local t = now()
    if pending then return true, nil end
    if (t - lastTriggerAt) < config.triggerDebounceSeconds then return true, nil end
    if holdStopTimer then holdStopTimer:stop(); holdStopTimer = nil end
    pending = true
    lastTriggerAt = t
    pressSeq = pressSeq + 1
    local thisPressGen = pressSeq
    local gen = opGen
    if source == "hotkey" and deviceMod and deviceMod.noteKeypadActivity then
        pcall(function() deviceMod.noteKeypadActivity() end)
    end
    later(0, function()
        if front() ~= window then return cancel() end
        handle(window, { source = source, clickedButton = clickedButton, pressGen = thisPressGen })
    end, gen, source, "unknown")
    return true, thisPressGen
end

local function waitingThreadCount()
    local cached = t3Mod and t3Mod.getCached and t3Mod.getCached()
    local list = cached and cached.classified and cached.classified.attention
    return type(list) == "table" and #list or 0
end

local function refreshThreadCount()
    if not (t3Mod and t3Mod.fetchIfChanged) or not config.guardEnabled then return end
    local apps = hs.application.applicationsForBundleID(T3)
    if type(apps) == "table" and #apps == 0 then return end
    local before = waitingThreadCount()
    t3Mod.fetchIfChanged(function()
        if waitingThreadCount() ~= before then updateMenubar() end
    end)
end

local function getStatusSnapshot(opts)
    local live = not (type(opts) == "table" and opts.live == false)
    local tState = "unknown"
    if live then
        pcall(function() tState = teamsState() end)
    else
        tState = isTeamsRunningCached() and "unchecked" or "closed"
    end
    local voicePhase = "idle"
    local voiceContext = nil
    local activeTitle = nil
    local destChanged = false
    if citeCaptureSession then
        voicePhase = "recording"
        voiceContext = "cite_on_device"
        activeTitle = "Cite comment (AU05)"
        destChanged = false
    elseif activeSession then
        voicePhase = "recording"
        voiceContext = activeSession.context
        activeTitle = activeSession.threadTitle
        destChanged = activeSession.destinationChanged == true
    elseif pending then
        voicePhase = "checking"
    elseif live then
        local win = front()
        if win then activeTitle = readActiveThreadTitle(win) end
    end
    return {
        guardEnabled = config.guardEnabled,
        receiverKeys = receiverMod and receiverMod.state or nil,
        waitingThreads = waitingThreadCount(),
        teamsState = tState,
        voicePhase = voicePhase,
        voiceContext = voiceContext,
        activeThreadTitle = activeTitle,
        destinationChanged = destChanged,
        holdMode = config.holdMode,
        holdVerified = holdVerifiedOnHardware,
        guardMouseClicks = config.guardMouseClicks,
        t3TerminalMode = config.t3TerminalMode,
        nonT3Mode = config.nonT3Mode,
        appSwitcherMode = config.appSwitcherMode,
        citeVoiceMode = config.citeVoiceMode,
        speechReady = lastSpeechStatus ~= nil and lastSpeechStatus.available == true and lastSpeechStatus.onDevice == true,
        speechSummary = formatSpeechSummary(lastSpeechStatus),
        deviceSummary = deviceMod and deviceMod.getSummary and deviceMod.getSummary() or nil,
        lastEvent = M.lastEvent,
        navOpen = navMod and navMod.isOpen and navMod.isOpen() or false,
        appSwitcherOpen = appSwitcherMod and appSwitcherMod.isOpen and appSwitcherMod.isOpen() or false,
        voiceTargetOpen = voiceTargetMod and voiceTargetMod.isOpen and voiceTargetMod.isOpen() or false,
    }
end

local function isEditableElement(el)
    local role = safeAttr(el, "AXRole")
    return role == "AXTextField" or role == "AXTextArea" or role == "AXComboBox" or role == "AXSearchField"
end

-- Dialogs and menus. T3 keeps Escape from reaching thread.stop while one is open.
local function isOverlayElement(el)
    local cur = el
    for _ = 0, 14 do
        if not cur then return false end
        local role, subrole = safeAttr(cur, "AXRole"), safeAttr(cur, "AXSubrole")
        if role == "AXMenu" or role == "AXMenuItem" or role == "AXSheet"
            or subrole == "AXApplicationDialog" or subrole == "AXApplicationAlertDialog" then
            return true
        end
        cur = safeAttr(cur, "AXParent")
    end
    return false
end

-- T3 exposes a blank contenteditable as a single line break. Anything
-- uncertain (including a pending voice transition) must not arm thread.stop.
local function crossTarget()
    local win, ax = frontWindowAndApp()
    if not win or not ax or isOtherModalOpen() then return end
    local field = safeAttr(ax, "AXFocusedUIElement")
    if pending or activeSession then
        local session = activeSession or pendingStartContext
        if session and session.window == win then
            local _, phase = resolveButtonInContext(win, session.context, nil, session.scope)
            if phase == "stop" or phase == "preparing" then return {cancel=true} end
        end
        return
    end
    if not isComposerTextarea(field) then
        if not field then return end
        if isT3TerminalElement(field) or isCiteTextarea(field)
            or isEditableElement(field) or isOverlayElement(field) then return {cancel=true} end
        -- Plain page focus: Escape is thread.stop here, so it needs two taps and
        -- exactly one running thread on screen.
        local stops = 0
        for _,button in ipairs(buttonsIn(webArea(win,0),"Stop generation",8) or {}) do
            if lower(safeAttr(button,"AXDescription"))=="stop generation"
                and safeAttr(button,"AXEnabled")==true then stops=stops+1 end
        end
        return {window=win, field=field, label="page", empty=true, running=stops==1}
    end
    local text = safeAttr(field,"AXValue")
    if type(text) ~= "string" then return end
    local target = {window=win, field=field, label=safeAttr(field,"AXDescription")}
    target.editing = text~="" and text~="\n"
    if target.editing then return target end
    local scope,info = findComposerContainerFromElement(field,webArea(win,0))
    if not scope or not info or info.error then return end
    if info.stopBtn or info.preparingBtn then return {cancel=true} end
    target.empty=true
    for _,button in ipairs(buttonsIn(scope.container,nil,64)) do
        local label=lower(safeAttr(button,"AXDescription"))
        if label=="stop generation" and safeAttr(button,"AXEnabled")==true then target.running=true end
        if label:find("remove",1,true) or label:find("preview",1,true) then target.empty=false end
    end
    if not sameElement(safeAttr(ax,"AXFocusedUIElement"),field) then return end
    return target
end

-- What was going on, without any message text.
local function problemState()
    local front = hs.application.frontmostApplication()
    local t3Info = hs.application.infoForBundleID and hs.application.infoForBundleID(T3) or {}
    local dev = deviceMod and deviceMod.getSummary() or {}
    local st = {
        frontApp = front and front:bundleID() or "none",
        t3Version = t3Info and t3Info.CFBundleShortVersionString,
        teamsOpen = teamsRunning, guardOn = config.guardEnabled,
        keypadKeys = receiverMod and receiverMod.state, keypad = dev.state, battery = dev.batteryPercent,
        holdMode = config.holdMode, citeVoice = config.citeVoiceMode,
    }
    if st.frontApp == T3 then
        local window, axApp = frontWindowAndApp()
        local _, action, context, reason, meta = resolveVoiceContext(window, axApp, {})
        st.voiceTarget, st.voiceAction, st.voiceProblem = context, action, reason
        st.focus = meta and meta.focusArea
        st.citeBoxOpen = meta ~= nil and meta.citeRoot ~= nil
    end
    return st
end

-- Problems nobody presses a key for: checked every 5 s, logged once per change.
local lastBackgroundProblem = nil
local function checkBackgroundProblems()
    if not incidentsMod then return end
    local dev = deviceMod and deviceMod.getSummary() or {}
    local problem, detail = nil, nil
    if receiverMod and (receiverMod.state == "error" or receiverMod.state == "conflict") then
        problem, detail = "Keypad keys are not recognized", receiverMod.state
    elseif dev.state == "error" then
        problem, detail = "Could not read the keypad", dev.lastError
    end
    if problem and problem ~= lastBackgroundProblem then logProblem(problem, detail) end
    lastBackgroundProblem = problem
end

-- An error inside a key handler would otherwise only reach the Hammerspoon console.
local function logged(name, fn)
    if not incidentsMod then return fn end
    return function(ev)
        local ok, res = xpcall(fn, debug.traceback, ev)
        if ok then return res end
        print("Vibe Key: " .. tostring(res))
        logProblem("Vibe Key code error in " .. name, res)
        return false
    end
end

local function initSubmodules()
    local Incidents = loadSubmodule("incidents")
    if Incidents and Incidents.new then
        local ok, inst = pcall(Incidents.new, hs, { now = now, getState = problemState, app = T3 })
        incidentsMod = ok and inst or nil
    end
    local receiver = loadSubmodule("receiver")
    local cross = loadSubmodule("cross")
    if receiver and cross then
        receiverMod = receiver.new(hs)
        crossMod = cross.new(hs,{
            target = crossTarget, now = now,
            send = function(key)
                local app=hs.application.frontmostApplication()
                if app and app:bundleID()==T3 then postKey({},key,app) end
            end,
        })
    end
    local homeBin = expandPath("~/.hammerspoon/vibekey/bin")

    local Device = loadSubmodule("device")
    if Device and Device.new then
        deviceMod = Device.new(hs, {
            binPath = homeBin .. "/vk-status",
            staleAfterSeconds = 300,
            activityCooldownSeconds = 300,
            queryOnStart = false,
            onChange = function() updateMenubar() end,
        })
    end

    local T3Mod = loadSubmodule("t3")
    if T3Mod then
        t3Lib = T3Mod
        if T3Mod.new then
            t3Mod = T3Mod.new(hs, {
                t3Bin = expandPath("~/.t3/bin/t3"),
                baseDir = expandPath("~/.t3"),
                dbPath = expandPath("~/.t3/userdata/statev2.sqlite"),
                bundleID = T3,
                maxConcurrency = 6,
                timeoutSeconds = 5,
                expandPath = expandPath,
            })
        end
    end

    local VoiceTarget = loadSubmodule("voice_target")
    if VoiceTarget and VoiceTarget.new then
        local extMonitorTimer = nil
        voiceTargetMod = VoiceTarget.new(hs, {
            t3 = t3Mod,
            t3Mod = t3Lib,
            speechBin = speechBinaryPath(),
            expandPath = expandPath,
            isBusyOrOtherModal = function()
                return pending or activeSession ~= nil or citeCaptureSession ~= nil
                    or (navMod and navMod.isOpen and navMod.isOpen())
                    or (appSwitcherMod and appSwitcherMod.isOpen and appSwitcherMod.isOpen())
            end,
            guardBeforeSpeech = function(onAllowed, onBlocked)
                local okState, state, mic = pcall(teamsState) -- NO ignoreOwnInputUid before capture!
                if not okState then return onBlocked("teams_state_error") end
                M.authorize(state, mic, pressTeamsMic, function(secs, fn)
                    hs.timer.doAfter(secs, function()
                        if not (voiceTargetMod and voiceTargetMod.isOpen and voiceTargetMod.isOpen()) then return end
                        local ok = pcall(fn)
                        if not ok then onBlocked("exception") end
                    end)
                end, function(result, confirmed)
                    if not (voiceTargetMod and voiceTargetMod.isOpen and voiceTargetMod.isOpen()) then return end
                    if not result then return onBlocked("teams_unverified") end
                    local okFinal, final, current = pcall(teamsState) -- NO ignoreOwnInputUid!
                    if not okFinal or final ~= result or current ~= confirmed then
                        return onBlocked("teams_changed")
                    end
                    onAllowed(confirmed)
                end)
            end,
            startTeamsMonitor = function(onUnsafe, monOpts)
                if extMonitorTimer then extMonitorTimer:stop(); extMonitorTimer = nil end
                local ownUid = monOpts and monOpts.ownInputUid or nil
                local watchTeams = newTeamsWatch(ownUid and { ignoreOwnInputUid = ownUid } or nil)
                extMonitorTimer = hs.timer.doEvery(0.35, function()
                    local okState, state, mic = pcall(watchTeams)
                    if not okState or (state ~= "muted" and state ~= "idle" and state ~= "closed") then
                        if extMonitorTimer then extMonitorTimer:stop(); extMonitorTimer = nil end
                        if onUnsafe then onUnsafe(okState and state or "teams_state_error") end
                    elseif mic and micState(mic) ~= "muted" then
                        if extMonitorTimer then extMonitorTimer:stop(); extMonitorTimer = nil end
                        if onUnsafe then onUnsafe("unmuted") end
                    end
                end)
            end,
            stopTeamsMonitor = function()
                if extMonitorTimer then extMonitorTimer:stop(); extMonitorTimer = nil end
            end,
            verifyTeamsSafe = function()
                local okT, ts, tMic = pcall(teamsState) -- NO ignoreOwnInputUid!
                if not okT then return false, "teams_state_error" end
                if ts ~= "muted" and ts ~= "idle" and ts ~= "closed" then return false, ts end
                if tMic and micState(tMic) ~= "muted" then return false, "unmuted" end
                return true, ts
            end,
            onStateChange = function() updateMenubar() end,
            notify = function(msg) message(msg) end,
        })
    end

    local Nav = loadSubmodule("nav")
    if Nav and Nav.new then
        navMod = Nav.new(hs, {
            t3 = t3Mod,
            t3Mod = t3Lib,
            isBusyOrOtherModal = function()
                return isVoiceBusy()
                    or (appSwitcherMod and appSwitcherMod.isOpen and appSwitcherMod.isOpen())
            end,
            openVoiceTarget = function()
                if voiceTargetMod and voiceTargetMod.open then voiceTargetMod.open() end
            end,
            onStateChange = function(mode)
                if mode == "error" then logProblem("Thread list could not load", navMod and navMod.getState().error) end
                updateMenubar()
            end,
            notify = function(msg) message(msg) end,
        })
    end

    local AppSwitcher = loadSubmodule("appswitcher")
    if AppSwitcher and AppSwitcher.new then
        appSwitcherMod = AppSwitcher.new(hs, {
            mode = config.appSwitcherMode,
            isVoiceBusy = isVoiceBusy,
            isOtherModalOpen = function()
                return (navMod and navMod.isOpen and navMod.isOpen())
                    or (voiceTargetMod and voiceTargetMod.isOpen and voiceTargetMod.isOpen())
            end,
            isReceiverPresent = function()
                if deviceMod and deviceMod.isReceiverPresent then
                    return deviceMod.isReceiverPresent()
                end
                return nil
            end,
            onStateChange = function() updateMenubar() end,
            notify = function(msg) message(msg) end,
        })
    end

    local Menubar = loadSubmodule("menubar")
    if Menubar and Menubar.new then
        menubarMod = Menubar.new(hs, {
            getStatus = getStatusSnapshot,
            toggleGuard = function()
                config.guardEnabled = not config.guardEnabled
                writeSetting(SETTINGS_KEYS.guardEnabled, config.guardEnabled)
                if not config.guardEnabled then
                    hotkeyDown = false
                    suppressDUntil = 0
                    cancel()
                end
                updateMenubar()
            end,
            checkBatteryNow = function()
                if deviceMod and deviceMod.queryNow then
                    deviceMod.queryNow(function() updateMenubar() end, "manual")
                end
            end,
            setHoldMode = function(mode)
                config.holdMode = (mode == "tap_only" or mode == "tap") and "tap_only" or "auto"
                writeSetting(SETTINGS_KEYS.holdMode, config.holdMode)
                updateMenubar()
            end,
            toggleMouseGuard = function()
                config.guardMouseClicks = not config.guardMouseClicks
                writeSetting(SETTINGS_KEYS.guardMouseClicks, config.guardMouseClicks)
                updateMenubar()
            end,
            setT3TerminalMode = function(mode)
                config.t3TerminalMode = (mode == "voice" or mode == "guarded_voice") and "voice" or "passthrough"
                writeSetting(SETTINGS_KEYS.t3TerminalMode, config.t3TerminalMode)
                updateMenubar()
            end,
            setNonT3Mode = function(mode)
                config.nonT3Mode = (mode == "dictation" or mode == "guarded_dictation") and "dictation" or "passthrough"
                writeSetting(SETTINGS_KEYS.nonT3Mode, config.nonT3Mode)
                updateMenubar()
            end,
            setAppSwitcherMode = function(mode)
                if mode == "hold_chord" or mode == "momentary_chord" or mode == "off" then
                    config.appSwitcherMode = mode
                    writeSetting(SETTINGS_KEYS.appSwitcherMode, mode)
                    if appSwitcherMod and appSwitcherMod.setMode then
                        appSwitcherMod.setMode(mode)
                    end
                    updateMenubar()
                end
            end,
            setCiteVoiceMode = function(mode)
                if mode == "auto" or mode == "on_device" or mode == "native_only" then
                    config.citeVoiceMode = mode
                    writeSetting(SETTINGS_KEYS.citeVoiceMode, mode)
                    updateMenubar()
                end
            end,
            authorizeSpeech = function()
                speechAuthorize(function(st)
                    message("VibeKey Speech (AU05): " .. formatSpeechSummary(st), st and st.available == true)
                end)
            end,
            openNavigator = function(filter)
                if navMod and navMod.open then navMod.open({ filter = filter }) end
            end,
            openVoiceTarget = function()
                if voiceTargetMod and voiceTargetMod.open then voiceTargetMod.open() end
            end,
            openAppSwitcher = function()
                if appSwitcherMod and appSwitcherMod.open then appSwitcherMod.open() end
            end,
            refreshThreads = function()
                if t3Mod and t3Mod.fetchAllThreads then
                    t3Mod.fetchAllThreads(function(res, err)
                        if err then
                            message("T3 refresh failed: " .. tostring(err))
                        else
                            local n = res and res.attention and #res.attention or 0
                            message("T3 refreshed · " .. n .. " needing attention", true)
                        end
                    end)
                end
            end,
            openErrorLog = function(status)
                if incidentsMod then incidentsMod.open(status) end
            end,
            runSelfCheck = function()
                local sc = M.selfCheck()
                message(string.format("Self-check · teams=%s · tap=%s · device=%s",
                    tostring(sc.teamsState), tostring(sc.tapEnabled),
                    tostring(sc.deviceSummary and sc.deviceSummary.state or "n/a")), true)
            end,
        })
    end
end

function M.probe()
    if not config.guardEnabled then
        return teamsState(), "paused", nil
    end
    local window, axApp = frontWindowAndApp()
    if not window then
        return teamsState(), "unavailable"
    end
    local _, action, context, reason = resolveVoiceContext(window, axApp, {})
    local state = teamsState()
    return state, action or reason or "unavailable", context
end

function M.selfCheck()
    if menubarMod and menubarMod.refreshVisibility then
        pcall(function() menubarMod.refreshVisibility() end)
    end
    local snap = getStatusSnapshot({ live = true })
    snap.ok = (M.tap ~= nil and (not M.tap.isEnabled or M.tap:isEnabled()))
    snap.tapEnabled = M.tap ~= nil and (not M.tap.isEnabled or M.tap:isEnabled()) or false
    snap.mouseTapEnabled = M.mouseTap ~= nil and (not M.mouseTap.isEnabled or M.mouseTap:isEnabled()) or false
    snap.frontBundleID = frontBundleID
    snap.holdVerifiedOnHardware = holdVerifiedOnHardware
    snap.receiverKeys = receiverMod and receiverMod.state or "unavailable"
    snap.menuShortcut = "⌃⌥K"
    snap.menubarVisibility = menubarMod and menubarMod.getVisibilityState and menubarMod.getVisibilityState() or nil
    snap.modules = {
        device = deviceMod ~= nil,
        menubar = menubarMod ~= nil,
        t3 = t3Mod ~= nil,
        nav = navMod ~= nil,
        voiceTarget = voiceTargetMod ~= nil,
        appSwitcher = appSwitcherMod ~= nil,
    }
    return snap
end

function M.start()
    if M.tap then return end
    loadPersistedConfig()
    refreshAppFlags()
    initSubmodules()

    if deviceMod and deviceMod.start then pcall(function() deviceMod.start() end) end
    if appSwitcherMod and appSwitcherMod.start then pcall(function() appSwitcherMod.start() end) end
    if menubarMod and menubarMod.start then pcall(function() menubarMod.start() end) end
    -- Strictly read-only initial speech status check (zero prompts).
    pcall(function() speechCheck(function() end) end)

    if hs.application.watcher and hs.application.watcher.new then
        appWatcher = hs.application.watcher.new(function(_, eventType, app)
            local bid = app and app:bundleID() or nil
            local W = hs.application.watcher
            if eventType == W.activated then
                if frontBundleID ~= bid then
                    if crossMod then crossMod.reset() end
                    hotkeyDown = false
                    hotkeyDownPressGen = nil
                    suppressDUntil = 0
                    swallowNextMouseUp = false
                    swallowNextEscUp = false
                end
                frontBundleID = bid
                if bid == TEAMS then teamsRunning = true end
                updateMenubar()
            elseif eventType == W.launched then
                if bid == TEAMS then teamsRunning = true end
            elseif eventType == W.terminated then
                if bid == TEAMS then
                    local remaining = hs.application.applicationsForBundleID(TEAMS)
                    teamsRunning = type(remaining) == "table" and #remaining > 0
                end
                if bid == frontBundleID then frontBundleID = nil end
            end
        end):start()
    end

    local event = hs.eventtap.event
    local keyCodeD = hs.keycodes.map.d
    local keyCodeMic, keyCodeCross = hs.keycodes.map.f16, hs.keycodes.map.f17
    local keyCodeCheck = hs.keycodes.map.f18
    local lastCheckAt = 0
    local keyCodeEsc = hs.keycodes.map.escape
    local userDataProp = event.properties and event.properties.eventSourceUserData or nil
    local listenTypes = { event.types.keyDown }
    if event.types.keyUp then table.insert(listenTypes, event.types.keyUp) end
    if event.types.flagsChanged then table.insert(listenTypes, event.types.flagsChanged) end

    M.tap = hs.eventtap.new(listenTypes, logged("key handling", function(ev)
        -- F16 to F18 only count as keypad keys when hardware sent them. Other programs
        -- press these spare keys too, for example F18 every minute to keep the Mac awake.
        local spare = ev:getKeyCode()
        if (spare == keyCodeMic or spare == keyCodeCross or spare == keyCodeCheck)
            and (ev:getType() == event.types.keyDown or ev:getType() == event.types.keyUp) then
            local pidProp = event.properties.eventSourceUnixProcessID
            if pidProp and (ev:getProperty(pidProp) or 0) ~= 0 then return false end
        end
        -- ✓ arrives as F18 from the keypad only. It is Return everywhere; in T3 a
        -- quick second press opens the thread list instead of a second Return.
        if keyCodeCheck and receiverMod and receiverMod.state == "mapped" and ev:getKeyCode() == keyCodeCheck
            and (ev:getType() == event.types.keyDown or ev:getType() == event.types.keyUp) then
            if ev:getType() ~= event.types.keyDown
                or ev:getProperty(event.properties.keyboardEventAutorepeat) ~= 0 then return true end
            if crossMod then crossMod.reset() end
            if deviceMod and deviceMod.noteKeypadActivity then pcall(deviceMod.noteKeypadActivity) end
            local t = now()
            local second = t - lastCheckAt <= 0.45
            lastCheckAt = 0
            if isOtherModalOpen() then
                postKey({}, "return")
            elseif second and config.guardEnabled and isT3FrontCached() and not isVoiceBusy()
                and navMod and navMod.open then
                navMod.open()
            else
                lastCheckAt = t
                postKey({}, "return")
            end
            return true
        end
        if not config.guardEnabled then
            if receiverMod and receiverMod.state=="mapped" and ev:getKeyCode()==keyCodeMic then
                if ev:getType()==event.types.keyDown and ev:getProperty(event.properties.keyboardEventAutorepeat)==0 then
                    message("Vibe Key is paused · mic key is off", true)
                end
                return true
            end
            if not (receiverMod and receiverMod.state=="mapped" and ev:getKeyCode()==keyCodeCross) then return false end
        end
        local et = ev:getType()

        -- Pass through our own tagged synthetic replays once (never loop!).
        if userDataProp and ev.getProperty then
            local ok, tag = pcall(function() return ev:getProperty(userDataProp) end)
            if ok and tag == REPLAY_TAG_DICT then return false end
        end

        if event.types.flagsChanged and et == event.types.flagsChanged then
            if hotkeyDown then
                local f = ev:getFlags() or {}
                if not (f.cmd and f.shift) then
                    local t = now()
                    if suppressDUntil < t + config.suppressTailSeconds then
                        suppressDUntil = t + config.suppressTailSeconds
                    end
                end
            end
            return false
        end

        local code = ev:getKeyCode()

        -- Swallow matching Escape keyUp after cancelling Cite capture.
        if swallowNextEscUp and keyCodeEsc and code == keyCodeEsc and event.types.keyUp and et == event.types.keyUp then
            local okEsc = now() <= swallowEscUpUntil
            swallowNextEscUp = false
            return okEsc
        end

        -- Escape cancels an active on-device Cite capture cleanly (discards transcript).
        if citeCaptureSession and keyCodeEsc and code == keyCodeEsc and et == event.types.keyDown then
            local isRepeat = ev:getProperty(event.properties.keyboardEventAutorepeat) ~= 0
            if not isRepeat then
                swallowNextEscUp = true
                swallowEscUpUntil = now() + 0.25
                cancelCiteCapture("cancelled", "Cite voice cancelled", "escape")
            end
            return true
        end

        local receiverKey = receiverMod and receiverMod.state == "mapped"
        if receiverKey and code == keyCodeCross then
            local down = et == event.types.keyDown
            local repeated = ev:getProperty(event.properties.keyboardEventAutorepeat) ~= 0
            if not down then crossMod.key(false,false);return true end
            if not repeated and deviceMod and deviceMod.noteKeypadActivity then
                pcall(deviceMod.noteKeypadActivity)
            end
            -- Modal controls always take priority over editing or stopping a turn.
            for _,modal in pairs({appSwitcherMod, navMod, voiceTargetMod}) do
                if modal and modal.isOpen() then
                    crossMod.reset()
                    if not repeated then modal.cancel("cross") end
                    return true
                end
            end
            if citeCaptureSession then
                crossMod.reset()
                if not repeated then cancelCiteCapture("cancelled", "Cite voice cancelled", "cross") end
                return true
            end
            -- × right after a dial press cancels that press instead of deleting text.
            if appSwitcherMod and appSwitcherMod.cancelPending and appSwitcherMod.cancelPending() then
                crossMod.reset()
                return true
            end
            if not isT3FrontCached() then
                crossMod.reset()
                if not repeated then hs.eventtap.keyStroke({}, "escape", 0) end
                return true
            end
            crossMod.key(true,repeated)
            return true
        end
        if crossMod and et==event.types.keyDown then crossMod.reset() end

        local keypadMic = receiverKey and code == keyCodeMic
        if code ~= keyCodeD and not keypadMic then return false end
        local t = now()

        if event.types.keyUp and et == event.types.keyUp then
            if hotkeyDown then
                local held = t - hotkeyDownAt
                local startedGen = hotkeyDownPressGen
                hotkeyDown = false
                hotkeyDownPressGen = nil
                suppressDUntil = t + config.suppressTailSeconds

                if config.holdMode == "auto" and held >= HOLD_THRESHOLD_SECONDS then
                    if citeCaptureSession and startedGen and citeCaptureSession.startedByPressGen == startedGen then
                        if finalizeCiteCapture("hold_release") then
                            holdVerifiedOnHardware = true
                        end
                    elseif pending then
                        local ps = pendingStartContext
                        if ps and ps.pressGen == startedGen then
                            local stopBtn, phase = resolveButtonInContext(ps.window, ps.context, "stop", ps.scope)
                            if phase == "stop" and stopBtn and front() == ps.window and dispatchVoice(ps.window, ps.scope, stopBtn, "stop", "hold_release") then
                                cancel()
                                stopWatching()
                                holdVerifiedOnHardware = true
                                recordEvent("hold_release", ps.context, "stopped")
                            else
                                -- T3 is still preparing ("Starting…"): keep started() watching so Teams
                                -- guard stays active and stop fires immediately on transition to recording.
                                ps.holdStopRequested = true
                            end
                        else
                            cancel()
                            if stopActiveSession(nil, "hold_release") then
                                holdVerifiedOnHardware = true
                            end
                        end
                    elseif activeSession and startedGen and activeSession.startedByPressGen == startedGen then
                        if stopActiveSession(activeSession.context, "hold_release") then
                            holdVerifiedOnHardware = true
                        end
                    end
                end
                return true
            end
            if t < suppressDUntil then
                return true
            end
            return false
        end

        -- keyDown
        if isOtherModalOpen() then
            return false
        end

        local inT3 = isT3FrontCached()
        local f = ev:getFlags() or {}
        -- Only our tagged events may pass through to T3's internal shortcut.
        local exactChord = keypadMic or (f.cmd and f.shift and not f.alt and not f.fn and (not f.ctrl or inT3))
        local isRepeat = ev:getProperty(event.properties.keyboardEventAutorepeat) ~= 0

        if not inT3 then
            hotkeyDown = false
            hotkeyDownPressGen = nil
            if keypadMic and config.nonT3Mode == "passthrough" then
                -- Never forward ⇧⌘D: it sends the draft in Mail and declines a call in Teams.
                if not isRepeat then message("The mic key only records in T3", true) end
                return true
            end
            if config.nonT3Mode == "dictation" and exactChord then
                if not isRepeat then
                    startGuardedDictation("hotkey")
                end
                return true
            end
            return false
        end

        if exactChord then
            if not isRepeat and not hotkeyDown then
                hotkeyDownAt = t
            end
            hotkeyDown = true
            suppressDUntil = t + 0.20
            if not isRepeat then
                local _, pg = triggerVoice("hotkey", nil)
                hotkeyDownPressGen = pg
            end
            return true
        end

        if hotkeyDown and (t - hotkeyDownAt) > config.hotkeyAutoExpireSeconds then
            hotkeyDown = false
            hotkeyDownPressGen = nil
        end
        if (hotkeyDown or t < suppressDUntil) and isRepeat then
            return true
        end
        if hotkeyDown and (t - hotkeyDownAt) <= config.skewWindowSeconds
            and not f.ctrl and not f.alt and not f.fn then
            return true
        end
        return false
    end)):start()

    if receiverMod then receiverMod.start() end

    -- On quit or reload, release the receiver mapping so the keypad falls back to
    -- its stored keys. hs.shutdownCallback is one shared slot, so chain it.
    local holder = rawget(hs, "__vibeKeyShutdown") or {}
    rawset(hs, "__vibeKeyShutdown", holder)
    holder.stop = M.stop
    local current = rawget(hs, "shutdownCallback")
    if not holder.fn or current ~= holder.fn then
        holder.fn = function()
            if current then pcall(current) end
            if holder.stop then pcall(holder.stop) end
        end
        rawset(hs, "shutdownCallback", holder.fn)
    end

    if event.types.leftMouseDown and event.types.leftMouseUp
        and hs.axuielement and hs.axuielement.systemElementAtPosition then
        M.mouseTap = hs.eventtap.new({ event.types.leftMouseDown, event.types.leftMouseUp }, function(ev)
            if crossMod then crossMod.reset() end
            if not config.guardEnabled or not config.guardMouseClicks then return false end
            local et = ev:getType()
            if et == event.types.leftMouseUp then
                if swallowNextMouseUp then
                    local ok = now() <= swallowMouseUpUntil
                    swallowNextMouseUp = false
                    return ok
                end
                return false
            end
            if not isT3FrontCached() or not isTeamsRunningCached() or isOtherModalOpen() then
                return false
            end
            local ok, hit = pcall(function()
                local pos = ev:location()
                if not pos then return nil end
                return hs.axuielement.systemElementAtPosition(pos.x, pos.y)
            end)
            if not ok or not hit then return false end
            local btn = findVoiceStartAncestor(hit)
            if not btn then return false end
            swallowNextMouseUp = true
            swallowMouseUpUntil = now() + 0.6
            triggerVoice("click", btn)
            return true
        end):start()
    end

    if hs.hotkey and type(hs.hotkey.bind) == "function" then
        local function bind(mods, key, fn)
            local ok, hk = pcall(hs.hotkey.bind, mods, key, fn)
            if ok and hk then table.insert(hotkeys, hk) end
        end
        bind({ "ctrl", "alt" }, "n", function()
            if config.guardEnabled and navMod and navMod.open then navMod.open() end
        end)
        bind({ "ctrl", "alt" }, "v", function()
            if config.guardEnabled and voiceTargetMod and voiceTargetMod.open then voiceTargetMod.open() end
        end)
        bind({ "ctrl", "alt" }, "a", function()
            if config.guardEnabled and appSwitcherMod and appSwitcherMod.open then appSwitcherMod.open() end
        end)
        bind({ "ctrl", "alt" }, "d", function()
            if not config.guardEnabled then return end
            if isT3FrontCached() then
                triggerVoice("hotkey", nil)
            else
                startGuardedDictation("ctrl_opt_d")
            end
        end)
        -- Always-available settings/status menu popup at pointer (even when guard is paused).
        bind({ "ctrl", "alt" }, "k", function()
            if menubarMod and menubarMod.popupMenuAtPointer then
                menubarMod.popupMenuAtPointer()
            end
        end)
    end

    if hs.timer and hs.timer.doEvery then
        -- Keeps the waiting count and the thread list ready for an instant open.
        threadTimer = hs.timer.doEvery(20, refreshThreadCount)
        refreshThreadCount()
        tapWatchdog = hs.timer.doEvery(5, function()
            if M.tap and M.tap.isEnabled and not M.tap:isEnabled() then
                pcall(function() M.tap:start() end)
            end
            if M.mouseTap and M.mouseTap.isEnabled and not M.mouseTap:isEnabled() then
                pcall(function() M.mouseTap:start() end)
            end
            checkBackgroundProblems()
        end)
    end
end

function M.stop()
    local holder = rawget(hs, "__vibeKeyShutdown")
    if holder then holder.stop = nil end
    incidentsMod = nil
    if transcribeCheck then transcribeCheck:stop(); transcribeCheck = nil end
    if crossMod then crossMod.reset() end
    if receiverMod then receiverMod.stop() end
    receiverMod, crossMod = nil,nil
    if M.tap then M.tap:stop(); M.tap = nil end
    if M.mouseTap then M.mouseTap:stop(); M.mouseTap = nil end
    if appWatcher then appWatcher:stop(); appWatcher = nil end
    if tapWatchdog then tapWatchdog:stop(); tapWatchdog = nil end
    if threadTimer then threadTimer:stop(); threadTimer = nil end
    if holdStopTimer then holdStopTimer:stop(); holdStopTimer = nil end
    if citeCaptureSession then cancelCiteCapture("stopped", nil, "stop") end
    for _, hk in ipairs(hotkeys) do
        pcall(function() hk:delete() end)
    end
    hotkeys = {}
    if navMod and navMod.cancel then pcall(function() navMod.cancel() end) end
    if voiceTargetMod and voiceTargetMod.cancel then pcall(function() voiceTargetMod.cancel() end) end
    if appSwitcherMod and appSwitcherMod.stop then pcall(function() appSwitcherMod.stop() end) end
    if t3Mod and t3Mod.cancelAll then pcall(function() t3Mod.cancelAll() end) end
    if deviceMod and deviceMod.stop then pcall(function() deviceMod.stop() end) end
    if menubarMod and menubarMod.stop then pcall(function() menubarMod.stop() end) end
    deviceMod, menubarMod, t3Mod, navMod, voiceTargetMod, appSwitcherMod, t3Lib = nil, nil, nil, nil, nil, nil, nil
    if lastAlertId and hs.alert and hs.alert.closeSpecific then
        pcall(function() hs.alert.closeSpecific(lastAlertId, 0) end)
        lastAlertId = nil
    end
    hotkeyDown = false
    hotkeyDownPressGen = nil
    suppressDUntil = 0
    swallowNextMouseUp = false
    swallowNextEscUp = false
    frontBundleID = nil
    teamsRunning = false
    cancel()
    stopWatching()
end

M._test = {
    crossTarget = crossTarget,
    resolveVoiceContext = resolveVoiceContext,
    pressVoiceButton = pressVoiceButton,
    isForbiddenLabel = isForbiddenLabel,
    triggerSystemDictation = triggerSystemDictation,
    teamsState = teamsState,
    newTeamsWatch = newTeamsWatch,
    insertTextIntoCiteTextarea = insertTextIntoCiteTextarea,
    getConfig = function() return config end,
    setConfig = function(k, v) config[k] = v end,
    isHoldVerified = function() return holdVerifiedOnHardware end,
    getModules = function()
        return {
            device = deviceMod, menubar = menubarMod, t3 = t3Mod,
            incidents = incidentsMod, nav = navMod, voiceTarget = voiceTargetMod, appSwitcher = appSwitcherMod,
        }
    end,
}

return M
