-- Error log: one line per Vibe Key problem, plus a screenshot of T3 if it is in front.
-- Everything stays in ~/Library/Logs/VibeKey on this Mac.
local M = {}

local MAX_RECENT = 15          -- events kept as the lead-up to a problem
local MAX_SHOTS = 30
local MAX_AGE_SECONDS = 14 * 24 * 3600
local MAX_LOG_LINES = 300
local REPEAT_SECONDS = 60      -- same problem again: log it, skip the screenshot
local SHOT_PATTERN = "^%d%d%d%d%-%d%d%-%d%d_%d%d%-%d%d%-%d%d_.*%.jpg$"

local function slug(text)
    local s = tostring(text):lower():gsub("[^%w]+", "-"):gsub("^%-+", ""):gsub("%-+$", "")
    return s ~= "" and s:sub(1, 48) or "problem"
end

function M.new(hs, deps)
    deps = deps or {}
    local dir = deps.dir or (os.getenv("HOME") .. "/Library/Logs/VibeKey")
    local logPath = dir .. "/errors.jsonl"
    local nowFn = deps.now or hs.timer.secondsSinceEpoch
    local recent, lastSeen, tasks = {}, {}, {}
    local self = { dir = dir }

    local function stamp(t, fmt) return os.date(fmt or "%Y-%m-%d %H:%M:%S", math.floor(t)) end

    local function append(entry)
        local ok, line = pcall(hs.json.encode, entry)
        local f = ok and io.open(logPath, "a")
        if not f then return false end
        f:write(line, "\n")
        f:close()
        return true
    end

    -- Only ever deletes screenshots this module named, and trims its own log.
    function self.prune()
        local shots = {}
        pcall(function()
            for name in hs.fs.dir(dir) do
                if name:match(SHOT_PATTERN) then shots[#shots + 1] = name end
            end
        end)
        table.sort(shots, function(a, b) return a > b end)
        local oldest = stamp(nowFn() - MAX_AGE_SECONDS, "%Y-%m-%d_%H-%M-%S")
        for i, name in ipairs(shots) do
            if i > MAX_SHOTS or name < oldest then os.remove(dir .. "/" .. name) end
        end
        local f = io.open(logPath, "r")
        if not f then return end
        local lines = {}
        for line in f:lines() do lines[#lines + 1] = line end
        f:close()
        if #lines > MAX_LOG_LINES then
            f = io.open(logPath, "w")
            if f then
                f:write(table.concat(lines, "\n", #lines - MAX_LOG_LINES + 1), "\n")
                f:close()
            end
        end
    end

    -- Returns a file name, or nil and the reason there is no screenshot.
    local function screenshot(text, t)
        if hs.eventtap.isSecureInputEnabled and hs.eventtap.isSecureInputEnabled() then
            return nil, "skipped: password field active"
        end
        -- Never capture other apps: their windows are private and rarely explain the problem.
        local okApp, front = pcall(function() return hs.application.frontmostApplication():bundleID() end)
        if not okApp or front ~= deps.app then return nil, "skipped: T3 not in front" end
        local ok, id = pcall(function() return hs.window.focusedWindow():id() end)
        if not ok or not id then return nil, "no front window" end
        local name = stamp(t, "%Y-%m-%d_%H-%M-%S") .. "_" .. slug(text) .. ".jpg"
        -- A separate process, so key handling never waits for it.
        local task
        task = hs.task.new("/usr/sbin/screencapture", function(code, _, err)
            tasks[task] = nil
            if code ~= 0 then
                append({ time = stamp(nowFn()), screenshotFailed = name, reason = tostring(err):gsub("%s+$", "") .. "" })
            end
        end, { "-x", "-o", "-t", "jpg", "-l", tostring(id), dir .. "/" .. name })
        if not task then return nil, "could not start screencapture" end
        tasks[task] = true
        if not task:start() then tasks[task] = nil; return nil, "could not start screencapture" end
        return name
    end

    function self.note(event)
        recent[#recent + 1] = event
        if #recent > MAX_RECENT then table.remove(recent, 1) end
    end

    function self.record(text, detail)
        local t = nowFn()
        local key = tostring(text)
        local repeated = lastSeen[key] ~= nil and t - lastSeen[key] < REPEAT_SECONDS
        if not repeated then lastSeen[key] = t end
        local entry = { time = stamp(t), problem = key, detail = detail and tostring(detail) or nil }
        if repeated then
            entry.repeated = true
        else
            local name, why = screenshot(key, t)
            entry.screenshot = name or why
            entry.leadUp = {}
            for _, e in ipairs(recent) do
                entry.leadUp[#entry.leadUp + 1] = string.format("%.1fs before: %s / %s / %s%s",
                    t - (e.at or t), tostring(e.source), tostring(e.context), tostring(e.outcome),
                    e.detail and (" (" .. tostring(e.detail) .. ")") or "")
            end
            if #entry.leadUp == 0 then entry.leadUp = nil end
            local ok, state = pcall(deps.getState or function() end)
            entry.state = ok and state or { error = tostring(state) }
        end
        append(entry)
        if not repeated then self.prune() end
        return entry
    end

    -- Also saves the current status beside the log.
    function self.open(status)
        local f = status and io.open(dir .. "/status.txt", "w")
        if f then f:write(stamp(nowFn()), "\n", status, "\n"); f:close() end
        hs.execute("/usr/bin/open '" .. dir:gsub("'", "'\\''") .. "'")
    end

    hs.fs.mkdir(dir)
    self.prune()
    return self
end

return M
