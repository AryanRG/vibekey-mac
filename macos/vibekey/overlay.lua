-- Shared by the thread list (nav) and voice search (voice_target): reading events,
-- turning the dial into steps, and owning the key tap while a panel is open.
local M = {}

local CONTINUOUS_SCROLL_THRESHOLD = 18.0
local RESIDUAL_SUPPRESS_SECONDS = 0.18

M.BADGE_COLORS = {
    needs_input = { hex = "#F59E0B", alpha = 1.0 },
    blocked = { hex = "#EF4444", alpha = 1.0 },
    waiting = { hex = "#14B8A6", alpha = 1.0 },
    finished = { hex = "#22C55E", alpha = 1.0 },
    running = { hex = "#3B82F6", alpha = 1.0 },
    other = { hex = "#94A3B8", alpha = 1.0 },
}

function M.truncate(s, maxLen)
    s = tostring(s or "")
    if #s <= maxLen then return s end
    return s:sub(1, math.max(1, maxLen - 1)) .. "…"
end

-- Used only when the t3 module is not available.
function M.compareThreadState(oldThread, freshThread)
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
    return changed and "changed" or "ok", { oldLabel = oldLabel, newLabel = newLabel, resolved = false }
end

function M.eventType(ev)
    if not ev then return nil end
    local ok, val = pcall(function() return ev:getType() end)
    return ok and val or nil
end

function M.keyCode(ev)
    if not ev then return nil end
    local ok, val = pcall(function() return ev:getKeyCode() end)
    return ok and val or nil
end

function M.flags(ev)
    if not ev then return {} end
    local ok, val = pcall(function() return ev:getFlags() end)
    if ok and type(val) == "table" then return val end
    return {}
end

function M.isRepeat(hs, ev)
    if not (ev and ev.getProperty and hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.properties) then
        return false
    end
    local prop = hs.eventtap.event.properties.keyboardEventAutorepeat
    if prop == nil then return false end
    local ok, val = pcall(function() return ev:getProperty(prop) end)
    return ok and val ~= nil and val ~= 0
end

local function scrollInfo(hs, ev)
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

--- Adds up scroll events. `step(ev)` returns 1 (next row), -1 (previous row) or 0.
function M.newScroller(hs, opts)
    local discrete, continuous = 0, 0
    local self = {}

    function self.reset()
        discrete, continuous = 0, 0
    end

    function self.step(ev)
        local isContinuous, delta = scrollInfo(hs, ev)
        if opts.invert then delta = -delta end
        if delta == 0 then return 0 end
        local limit = isContinuous and CONTINUOUS_SCROLL_THRESHOLD or opts.notch
        local total = (isContinuous and continuous or discrete) + delta
        -- Positive totals scroll up (previous row), negative ones down (next row).
        local dir = (total <= -limit and 1) or (total >= limit and -1) or 0
        if dir ~= 0 then total = 0 end
        if isContinuous then continuous = total else discrete = total end
        return dir
    end

    return self
end

--- The key tap and app watcher of one open panel.
--- opts: now(), isOpen(), onKey(ev), onScroll(ev), onFocusLost()
function M.newPanel(hs, opts)
    local eventTypes = (hs and hs.eventtap and hs.eventtap.event and hs.eventtap.event.types) or {
        keyDown = 10,
        keyUp = 11,
        scrollWheel = 22,
    }
    local watcherEvents = (hs and hs.application and hs.application.watcher) or {
        activated = 5,
        deactivated = 6,
    }
    local tap, appWatcher, ownerBundleID, residualTimer = nil, nil, nil, nil
    local residualUntil = {}
    local self = { eventTypes = eventTypes }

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

    local function stopAppWatcher()
        if appWatcher then
            pcall(function() appWatcher:stop() end)
            appWatcher = nil
        end
    end

    -- Swallows the release of a key whose press closed the panel.
    function self.consumeResidualKeyUp(ev)
        if M.eventType(ev) ~= eventTypes.keyUp then return false end
        local code = M.keyCode(ev)
        local expiry = code ~= nil and residualUntil[code] or nil
        if expiry == nil then return false end
        residualUntil[code] = nil
        return opts.now() <= expiry
    end

    function self.start()
        stopResidualTimer()
        stopTap()
        stopAppWatcher()
        residualUntil = {}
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
                if not opts.isOpen() then return self.consumeResidualKeyUp(ev) end
                if M.eventType(ev) == eventTypes.scrollWheel then return opts.onScroll(ev) end
                return opts.onKey(ev)
            end)
            if ok and newTap then
                tap = newTap
                pcall(function() tap:start() end)
            end
        end

        if hs and hs.application and hs.application.watcher and hs.application.watcher.new then
            local ok, watcher = pcall(hs.application.watcher.new, function(_, eventType, appObj)
                if not opts.isOpen() then return end
                local bid = nil
                if appObj and appObj.bundleID then
                    local bOk, bVal = pcall(function() return appObj:bundleID() end)
                    if bOk then bid = bVal end
                end
                if eventType == watcherEvents.activated and ownerBundleID and bid and bid ~= ownerBundleID then
                    opts.onFocusLost()
                elseif eventType == watcherEvents.deactivated and (not ownerBundleID or bid == ownerBundleID) then
                    opts.onFocusLost()
                end
            end)
            if ok and watcher then
                appWatcher = watcher
                pcall(function() appWatcher:start() end)
            end
        end
    end

    -- Stops listening. With `codes`, the tap stays a moment to swallow their releases.
    function self.stop(codes)
        stopAppWatcher()
        ownerBundleID = nil
        stopResidualTimer()
        residualUntil = {}
        if type(codes) ~= "table" or #codes == 0 or not tap or not (hs and hs.timer and hs.timer.doAfter) then
            stopTap()
            return
        end
        local expiry = opts.now() + RESIDUAL_SUPPRESS_SECONDS
        for _, code in ipairs(codes) do residualUntil[code] = expiry end
        residualTimer = hs.timer.doAfter(RESIDUAL_SUPPRESS_SECONDS, function()
            residualTimer = nil
            -- Reopening calls start(), which stops this timer first.
            residualUntil = {}
            stopTap()
        end)
    end

    return self
end

return M
