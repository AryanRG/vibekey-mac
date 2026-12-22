-- Minimal T3 metadata client & pure classification/matching helpers for Vibe Key.
-- Zero private message body reads. Never opens Chrome or sends/approves messages.
local M = {}

local DEFAULT_T3_BIN = "~/.t3/bin/t3"
local DEFAULT_BASE_DIR = "~/.t3"
local DEFAULT_DB_PATH = "~/.t3/userdata/statev2.sqlite"
local DEFAULT_SQLITE_BIN = "/usr/bin/sqlite3"
local DEFAULT_BUNDLE_ID = "com.t3tools.t3code"
local DEFAULT_MAX_CONCURRENCY = 6
local DEFAULT_TIMEOUT_SECONDS = 5

local CONVERSATIONAL_PREFIXES = {
    "switch to",
    "go to",
    "jump to",
    "take me to",
    "open",
    "show",
    "focus",
    "find",
    "the",
    "thread",
    "agent",
}

local TRAILING_NOISE_WORDS = {
    thread = true,
    agent = true,
}

local CLOSE_SCORE_MARGIN = 60
local MIN_MATCH_SCORE = 250

local function defaultExpandPath(path)
    if type(path) ~= "string" then return path end
    if path:sub(1, 2) == "~/" then
        local home = os.getenv("HOME") or ""
        return home .. path:sub(2)
    end
    if path == "~" then
        return os.getenv("HOME") or path
    end
    return path
end

local function trim(s)
    if type(s) ~= "string" then return "" end
    return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function lower(s)
    if type(s) ~= "string" then return "" end
    return s:lower()
end

local function normalizeText(s)
    if type(s) ~= "string" then return "" end
    local out = s:lower()
    out = out:gsub("[^%w]+", " ")
    out = out:gsub("%s+", " ")
    return trim(out)
end

local function splitTokens(s)
    local norm = normalizeText(s)
    local tokens = {}
    if norm == "" then return tokens end
    for tok in norm:gmatch("%S+") do
        tokens[#tokens + 1] = tok
    end
    return tokens
end

local function stripConversationalPrefixes(norm)
    local cur = norm
    local changed = true
    while changed and cur ~= "" do
        changed = false
        for _, prefix in ipairs(CONVERSATIONAL_PREFIXES) do
            if cur == prefix then
                cur = ""
                changed = true
                break
            end
            local pat = "^" .. prefix .. " "
            if cur:find(pat) then
                cur = trim(cur:sub(#prefix + 2))
                changed = true
                break
            end
        end
    end

    -- Strip trailing noise words only if at least one content token remains.
    local toks = splitTokens(cur)
    while #toks > 1 and TRAILING_NOISE_WORDS[toks[#toks]] do
        toks[#toks] = nil
    end
    return table.concat(toks, " ")
end

local function parseUpdatedAt(val)
    if type(val) == "number" then return val end
    if type(val) ~= "string" or val == "" then return 0 end
    local y, mo, d, h, mi, s = val:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[T ](%d%d):(%d%d):(%d%d)")
    if y then
        local ok, ts = pcall(os.time, {
            year = tonumber(y),
            month = tonumber(mo),
            day = tonumber(d),
            hour = tonumber(h),
            min = tonumber(mi),
            sec = tonumber(s),
            isdst = false,
        })
        if ok and ts then return ts end
    end
    local n = tonumber(val)
    return n or 0
end

local function titleCaseWord(s)
    if type(s) ~= "string" or s == "" then return "Idle" end
    local clean = s:gsub("_", " "):gsub("%-", " ")
    return (clean:gsub("(%a)([%w']*)", function(a, b)
        return a:upper() .. b:lower()
    end))
end

local function extractQuestionThreadSet(workflowQuestions)
    local set = {}
    if type(workflowQuestions) ~= "table" then return set end

    local list = workflowQuestions
    if type(workflowQuestions.questions) == "table" then
        list = workflowQuestions.questions
    elseif type(workflowQuestions.items) == "table" then
        list = workflowQuestions.items
    elseif type(workflowQuestions.data) == "table" then
        list = workflowQuestions.data
    end

    for _, item in ipairs(list) do
        if type(item) == "table" then
            local tid = item.threadId or item.thread_id
            if type(tid) == "string" and tid ~= "" then
                set[tid] = true
            end
        elseif type(item) == "string" and item ~= "" then
            set[item] = true
        end
    end
    return set
end

--- Convert `https://app.t3.codes/threads/<envId>/<encodedThreadId>` (or existing
--- `t3code://threads/<envId>/<encodedThreadId>`) into a `t3code://` deep link.
--- Returns `nil` for invalid or unsupported schemes/hosts.
function M.toDeepLink(url)
    if type(url) ~= "string" then return nil end
    local trimmed = trim(url)
    if trimmed == "" then return nil end

    local envId, encodedThreadId = trimmed:match("^t3code://threads/([^/%s?#]+)/([^/%s?#]+)/?$")
    if envId and encodedThreadId then
        return "t3code://threads/" .. envId .. "/" .. encodedThreadId
    end

    envId, encodedThreadId = trimmed:match("^https://app%.t3%.codes/threads/([^/%s?#]+)/([^/%s?#]+)/?$")
    if envId and encodedThreadId then
        return "t3code://threads/" .. envId .. "/" .. encodedThreadId
    end

    return nil
end

local function classifyOne(raw, questionSet)
    local tid = raw.threadId or raw.thread_id or ""
    local status = type(raw.status) == "string" and raw.status or ""
    local statusLower = lower(trim(status))
    local hasQuestion = (tid ~= "" and questionSet[tid] == true)
    local waitingForInput = (raw.waitingForInput == true) or hasQuestion
    local blockedOnThreadWait = (raw.blockedOnThreadWait == true)
    local settled = (raw.settled == true)
    local snoozed = (raw.snoozed == true)
    local archived = (raw.archived == true) or (statusLower == "archived")
    local pinned = (raw.pinned == true)

    local category = "other"
    local rank = 5
    local statusLabel = "Idle"

    if waitingForInput or statusLower == "needs_input" or statusLower == "waiting_for_input" then
        category = "needs_input"
        rank = 1
        statusLabel = "Needs Input"
    elseif blockedOnThreadWait or statusLower == "blocked" or statusLower == "error" or statusLower == "failed" then
        category = "blocked"
        rank = 2
        if statusLower == "failed" then
            statusLabel = "Failed"
        elseif statusLower == "error" then
            statusLabel = "Error"
        else
            statusLabel = "Blocked"
        end
    elseif statusLower == "waiting" or statusLower == "awaiting_input" or statusLower == "pending" or statusLower == "pending_review" or statusLower == "paused" then
        category = "waiting"
        rank = 3
        statusLabel = statusLower == "paused" and "Paused" or "Waiting"
    elseif statusLower == "running" or statusLower == "active" or statusLower == "working" or statusLower == "in_progress" or statusLower == "streaming" or statusLower == "thinking" then
        category = "running"
        rank = 4
        statusLabel = "Running"
    else
        category = "other"
        rank = 5
        if settled then
            statusLabel = "Settled"
        elseif snoozed then
            statusLabel = "Snoozed"
        elseif archived then
            statusLabel = "Archived"
        elseif statusLower == "" then
            statusLabel = "Idle"
        else
            statusLabel = titleCaseWord(status)
        end
    end

    -- Finished since you last opened it: the reply is waiting on you.
    if raw.unread == true and category == "other" and not settled and not snoozed and not archived then
        category = "finished"
        rank = 3
        statusLabel = (statusLower == "failed" and "Failed") or "New reply"
    end

    local needsAttention = (category == "needs_input" or category == "blocked" or category == "waiting" or category == "finished")
    local hasUrgentFlag = hasQuestion or (raw.waitingForInput == true) or blockedOnThreadWait

    local projectId = raw.projectId or raw.project_id or ""
    local projectName = raw.projectName
    if type(projectName) ~= "string" or projectName == "" then
        projectName = projectId ~= "" and projectId or "Unknown Project"
    end

    local title = raw.title
    if type(title) ~= "string" or trim(title) == "" then
        title = tid ~= "" and tid or "Untitled Thread"
    end

    local deepLink = M.toDeepLink(raw.deepLink or raw.link)

    local item = {
        threadId = tid,
        projectId = projectId,
        projectName = projectName,
        title = title,
        status = status,
        waitingForInput = (raw.waitingForInput == true),
        blockedOnThreadWait = blockedOnThreadWait,
        hasWorkflowQuestion = hasQuestion,
        unread = (raw.unread == true),
        settled = settled,
        snoozed = snoozed,
        archived = archived,
        pinned = pinned,
        updatedAt = raw.updatedAt,
        deepLink = deepLink,
        category = category,
        rank = rank,
        statusLabel = statusLabel,
        needsAttention = needsAttention,
    }

    local includeInAttention = hasUrgentFlag or (needsAttention and not settled and not snoozed and not archived)
    local includeInActive = hasUrgentFlag or (not settled and not snoozed and not archived)

    return item, includeInAttention, includeInActive
end

local function compareSorted(a, b)
    if a.rank ~= b.rank then
        return a.rank < b.rank
    end
    local ta = parseUpdatedAt(a.updatedAt)
    local tb = parseUpdatedAt(b.updatedAt)
    if ta ~= tb then
        return ta > tb
    end
    if a.pinned ~= b.pinned then
        return a.pinned == true
    end
    local at = lower(a.title)
    local bt = lower(b.title)
    if at ~= bt then
        return at < bt
    end
    return tostring(a.threadId) < tostring(b.threadId)
end

--- Enrich and sort threads into `{ all, attention, allActive }`.
--- Only copies minimal metadata fields (never message bodies).
function M.classifyThreads(threads, workflowQuestions)
    local questionSet = extractQuestionThreadSet(workflowQuestions)
    local all = {}
    local attention = {}
    local allActive = {}

    if type(threads) == "table" then
        for _, raw in ipairs(threads) do
            if type(raw) == "table" then
                local item, inAttention, inActive = classifyOne(raw, questionSet)
                all[#all + 1] = item
                if inAttention then
                    attention[#attention + 1] = item
                end
                if inActive then
                    allActive[#allActive + 1] = item
                end
            end
        end
    end

    table.sort(all, compareSorted)
    table.sort(attention, compareSorted)
    table.sort(allActive, compareSorted)

    return {
        all = all,
        attention = attention,
        allActive = allActive,
    }
end

local function buildTokenSet(tokens)
    local set = {}
    for _, tok in ipairs(tokens) do
        set[tok] = true
    end
    return set
end

local function scoreThreadForQuery(normQuery, qTokens, thread)
    local normTitle = normalizeText(thread.title or "")
    local normProject = normalizeText(thread.projectName or "")
    local normCombined = trim(normProject .. " " .. normTitle)
    local normCombinedRev = trim(normTitle .. " " .. normProject)

    if normTitle == "" and normProject == "" then
        return 0, "empty_thread"
    end

    if normTitle ~= "" and normTitle == normQuery then
        return 1000, "exact_title"
    end
    if normCombined ~= "" and (normCombined == normQuery or normCombinedRev == normQuery) then
        return 980, "exact_project_title"
    end

    if normTitle ~= "" and normTitle:sub(1, #normQuery) == normQuery then
        local ratio = #normQuery / math.max(#normTitle, 1)
        return math.floor(850 + ratio * 60), "title_prefix"
    end
    if normCombined ~= "" and normCombined:sub(1, #normQuery) == normQuery then
        local ratio = #normQuery / math.max(#normCombined, 1)
        return math.floor(800 + ratio * 50), "project_title_prefix"
    end

    local titleTokens = splitTokens(normTitle)
    local projectTokens = splitTokens(normProject)
    local titleSet = buildTokenSet(titleTokens)
    local projectSet = buildTokenSet(projectTokens)

    local exactTitleHits = 0
    local exactProjectHits = 0
    local exactCombinedHits = 0
    local prefixHits = 0

    for _, qt in ipairs(qTokens) do
        local inTitle = titleSet[qt] == true
        local inProject = projectSet[qt] == true
        if inTitle then
            exactTitleHits = exactTitleHits + 1
            exactCombinedHits = exactCombinedHits + 1
        elseif inProject then
            exactProjectHits = exactProjectHits + 1
            exactCombinedHits = exactCombinedHits + 1
        else
            local matchedPrefix = false
            if #qt >= 3 then
                for _, tt in ipairs(titleTokens) do
                    if tt:sub(1, #qt) == qt then
                        matchedPrefix = true
                        break
                    end
                end
                if not matchedPrefix then
                    for _, pt in ipairs(projectTokens) do
                        if pt:sub(1, #qt) == qt then
                            matchedPrefix = true
                            break
                        end
                    end
                end
            end
            if matchedPrefix then
                prefixHits = prefixHits + 1
            end
        end
    end

    local qCount = #qTokens
    local titleTokenRatio = exactTitleHits / math.max(#titleTokens, 1)
    if exactTitleHits == qCount and qCount > 0 then
        return math.floor(760 + titleTokenRatio * 60), "all_tokens_in_title"
    end
    if exactCombinedHits == qCount and qCount > 0 then
        local combinedRatio = exactCombinedHits / math.max(#titleTokens + #projectTokens, 1)
        return math.floor(700 + combinedRatio * 55), "all_tokens_combined"
    end

    if normTitle ~= "" and normTitle:find(normQuery, 1, true) then
        local ratio = #normQuery / math.max(#normTitle, 1)
        return math.floor(650 + ratio * 60), "title_substring"
    end

    local weightedHits = exactTitleHits * 1.0 + exactProjectHits * 0.75 + prefixHits * 0.65
    if weightedHits <= 0 then
        return 0, "no_match"
    end

    local queryCoverage = weightedHits / math.max(qCount, 1)
    if exactTitleHits == 0 and exactProjectHits == 0 and prefixHits == 1 and qCount == 1 and #qTokens[1] < 4 then
        return 0, "weak_prefix"
    end

    local score = math.floor(220 + queryCoverage * 400 + math.min(exactTitleHits, 3) * 20)
    return score, "token_overlap"
end

--- Match threads by spoken or typed query.
--- Returns `{ kind = "empty"|"none"|"single"|"ambiguous", query, normalized, matches, top }`.
--- Never guesses when >=2 candidates tie or come within `CLOSE_SCORE_MARGIN`.
function M.matchThreadsByQuery(query, threads)
    local rawQuery = type(query) == "string" and query or ""
    local normRaw = normalizeText(rawQuery)
    local normalized = stripConversationalPrefixes(normRaw)
    if normalized == "" then
        return {
            kind = "empty",
            query = rawQuery,
            normalized = "",
            matches = {},
            top = nil,
        }
    end

    local qTokens = splitTokens(normalized)
    local matches = {}

    if type(threads) == "table" then
        for _, thread in ipairs(threads) do
            if type(thread) == "table" then
                local score, reason = scoreThreadForQuery(normalized, qTokens, thread)
                if score >= MIN_MATCH_SCORE then
                    matches[#matches + 1] = {
                        thread = thread,
                        score = score,
                        reason = reason,
                    }
                end
            end
        end
    end

    table.sort(matches, function(a, b)
        if a.score ~= b.score then
            return a.score > b.score
        end
        local ra = a.thread.rank or 5
        local rb = b.thread.rank or 5
        if ra ~= rb then
            return ra < rb
        end
        local at = lower(a.thread.title or "")
        local bt = lower(b.thread.title or "")
        if at ~= bt then
            return at < bt
        end
        return tostring(a.thread.threadId or "") < tostring(b.thread.threadId or "")
    end)

    if #matches == 0 then
        return {
            kind = "none",
            query = rawQuery,
            normalized = normalized,
            matches = {},
            top = nil,
        }
    end

    if #matches == 1 then
        return {
            kind = "single",
            query = rawQuery,
            normalized = normalized,
            matches = matches,
            top = matches[1],
        }
    end

    local diff = matches[1].score - matches[2].score
    if diff < CLOSE_SCORE_MARGIN then
        return {
            kind = "ambiguous",
            query = rawQuery,
            normalized = normalized,
            matches = matches,
            top = matches[1],
        }
    end

    return {
        kind = "single",
        query = rawQuery,
        normalized = normalized,
        matches = matches,
        top = matches[1],
    }
end

local function labelAndCategoryForCompare(thread)
    if type(thread) ~= "table" then return "Unknown", "other" end
    local item = classifyOne(thread, {})
    local label = type(thread.statusLabel) == "string" and thread.statusLabel ~= "" and thread.statusLabel or item.statusLabel
    local cat = type(thread.category) == "string" and thread.category ~= "" and thread.category or item.category
    return label, cat
end

--- Compare an earlier thread snapshot against a freshly fetched thread.
--- Returns `"ok" | "vanished" | "changed", { oldLabel, newLabel, resolved }`.
function M.compareThreadState(oldThread, freshThread)
    local oldLabel, oldCat = labelAndCategoryForCompare(oldThread)
    if freshThread == nil then
        return "vanished", {
            oldLabel = oldLabel,
            newLabel = "Removed",
            resolved = false,
        }
    end
    if oldThread and oldThread.threadId and freshThread.threadId
        and oldThread.threadId ~= freshThread.threadId then
        return "vanished", {
            oldLabel = oldLabel,
            newLabel = "Thread ID mismatch",
            resolved = false,
        }
    end

    local newLabel, newCat = labelAndCategoryForCompare(freshThread)
    local oldUrgent = (oldThread.waitingForInput == true) or (oldThread.blockedOnThreadWait == true)
        or (oldCat == "needs_input") or (oldCat == "blocked")
    local newUrgent = (freshThread.waitingForInput == true) or (freshThread.blockedOnThreadWait == true)
        or (newCat == "needs_input") or (newCat == "blocked")
    local resolved = (oldUrgent and not newUrgent) or ((oldThread.settled ~= true) and (freshThread.settled == true))

    local changed = resolved
        or ((oldThread.waitingForInput == true) ~= (freshThread.waitingForInput == true))
        or ((oldThread.blockedOnThreadWait == true) ~= (freshThread.blockedOnThreadWait == true))
        or (lower(trim(oldThread.status or "")) ~= lower(trim(freshThread.status or "")))
        or ((oldThread.settled == true) ~= (freshThread.settled == true))
        or ((oldThread.snoozed == true) ~= (freshThread.snoozed == true))
        or ((oldThread.archived == true) ~= (freshThread.archived == true))
        or (oldLabel ~= newLabel)

    if changed then
        return "changed", {
            oldLabel = oldLabel,
            newLabel = newLabel,
            resolved = resolved,
        }
    end

    return "ok", {
        oldLabel = oldLabel,
        newLabel = newLabel,
        resolved = false,
    }
end

local function extractListFromDecoded(decoded, keys)
    if type(decoded) ~= "table" then return nil, "unexpected_json_shape" end
    if #decoded > 0 or next(decoded) == nil then
        return decoded, nil
    end
    for _, k in ipairs(keys) do
        if type(decoded[k]) == "table" then
            return decoded[k], nil
        end
    end
    return nil, "unexpected_json_shape"
end

local function pickMinimalThread(raw, fallbackProjectId, fallbackProjectName)
    return {
        threadId = raw.threadId or raw.thread_id,
        projectId = raw.projectId or raw.project_id or fallbackProjectId,
        projectName = fallbackProjectName or raw.projectName or raw.projectId or fallbackProjectId,
        title = raw.title,
        link = raw.link,
        deepLink = raw.deepLink,
        status = raw.status,
        waitingForInput = raw.waitingForInput,
        blockedOnThreadWait = raw.blockedOnThreadWait,
        settled = raw.settled,
        snoozed = raw.snoozed,
        archived = raw.archived,
        pinned = raw.pinned,
        updatedAt = raw.updatedAt,
    }
end

function M.new(hs, opts)
    opts = opts or {}
    local expandPath = opts.expandPath or defaultExpandPath
    local t3Bin = expandPath(opts.t3Bin or DEFAULT_T3_BIN)
    local baseDir = expandPath(opts.baseDir or DEFAULT_BASE_DIR)
    local dbPath = expandPath(opts.dbPath or DEFAULT_DB_PATH)
    local sqliteBin = expandPath(opts.sqliteBin or DEFAULT_SQLITE_BIN)
    local bundleID = opts.bundleID or DEFAULT_BUNDLE_ID
    local maxConcurrency = math.max(1, tonumber(opts.maxConcurrency) or DEFAULT_MAX_CONCURRENCY)
    local timeoutSeconds = tonumber(opts.timeoutSeconds) or DEFAULT_TIMEOUT_SECONDS
    local nowFn = opts.now or function()
        if hs and hs.timer and hs.timer.secondsSinceEpoch then
            return hs.timer.secondsSinceEpoch()
        end
        return os.time()
    end

    local activeTasks = {}
    local activeTimers = {}
    local taskGen = 0
    local cache = {
        classified = nil,
        projects = nil,
        fetchedAt = nil,
        lastError = nil,
    }

    local function cancelAll()
        taskGen = taskGen + 1
        for timer in pairs(activeTimers) do
            pcall(function() timer:stop() end)
            activeTimers[timer] = nil
        end
        for task in pairs(activeTasks) do
            pcall(function() task:terminate() end)
            activeTasks[task] = nil
        end
    end

    local function runTask(exe, args, cb)
        local gen = taskGen
        local done = false
        local task = nil
        local timer = nil

        local function finish(exitCode, stdout, stderr, err)
            if done then return end
            done = true
            if timer then
                pcall(function() timer:stop() end)
                activeTimers[timer] = nil
                timer = nil
            end
            if task then
                activeTasks[task] = nil
            end
            if gen ~= taskGen then
                return
            end
            cb(exitCode, stdout or "", stderr or "", err)
        end

        if not (hs and hs.task and hs.task.new) then
            finish(-1, "", "", "hs_task_unavailable")
            return
        end

        local ok, created = pcall(hs.task.new, exe, function(exitCode, stdout, stderr)
            finish(exitCode, stdout, stderr, nil)
        end, args)

        if not ok or not created then
            finish(-1, "", "", "task_create_failed")
            return
        end

        task = created
        activeTasks[task] = true

        if hs.timer and hs.timer.doAfter and timeoutSeconds > 0 then
            timer = hs.timer.doAfter(timeoutSeconds, function()
                if done then return end
                pcall(function() task:terminate() end)
                finish(-1, "", "", "timeout")
            end)
            activeTimers[timer] = true
        end

        local startedOk, started = pcall(function() return task:start() end)
        if not startedOk or started == false then
            finish(-1, "", "", "task_start_failed")
        end
    end

    local function decodeJSON(raw)
        local trimmed = trim(raw)
        if trimmed == "" then return {}, nil end
        if not (hs and hs.json and hs.json.decode) then
            return nil, "hs_json_unavailable"
        end
        local ok, decoded = pcall(hs.json.decode, trimmed)
        if not ok or type(decoded) ~= "table" then
            return nil, "json_decode_failed"
        end
        return decoded, nil
    end

    local function fetchProjects(cb)
        local dbUri = "file:" .. dbPath .. "?mode=ro"
        local query = "SELECT project_id, title, workspace_root FROM projection_projects WHERE deleted_at IS NULL AND archived_at IS NULL ORDER BY updated_at DESC;"
        runTask(sqliteBin, { "-json", dbUri, query }, function(exitCode, stdout, stderr, err)
            if err then
                cb(nil, err)
                return
            end
            if exitCode ~= 0 then
                local detail = trim(stderr)
                cb(nil, detail ~= "" and detail or ("sqlite_exit_" .. tostring(exitCode)))
                return
            end
            local decoded, decErr = decodeJSON(stdout)
            if decErr then
                cb(nil, decErr)
                return
            end
            local projects = {}
            if type(decoded) == "table" then
                for _, row in ipairs(decoded) do
                    if type(row) == "table" and type(row.project_id) == "string" and row.project_id ~= "" then
                        projects[#projects + 1] = {
                            project_id = row.project_id,
                            title = row.title or row.project_id,
                            workspace_root = row.workspace_root,
                        }
                    end
                end
            end
            cb(projects, nil)
        end)
    end

    local function fetchProjectThreads(projectId, projectTitle, cb)
        -- Verified flag order: `--base-dir` MUST come after `thread list`.
        local args = { "thread", "list", "--base-dir", baseDir, "--project", projectId, "--json" }
        runTask(t3Bin, args, function(exitCode, stdout, stderr, err)
            if err then
                cb(nil, err)
                return
            end
            if exitCode ~= 0 then
                local detail = trim(stderr)
                cb(nil, detail ~= "" and detail or ("t3_exit_" .. tostring(exitCode)))
                return
            end
            local decoded, decErr = decodeJSON(stdout)
            if decErr then
                cb(nil, decErr)
                return
            end
            local list, shapeErr = extractListFromDecoded(decoded, { "threads", "items", "data" })
            if shapeErr then
                cb(nil, shapeErr)
                return
            end
            local threads = {}
            for _, raw in ipairs(list) do
                if type(raw) == "table" then
                    threads[#threads + 1] = pickMinimalThread(raw, projectId, projectTitle)
                end
            end
            cb(threads, nil)
        end)
    end

    local function fetchWorkflowQuestions(cb)
        local args = { "workflow", "questions", "--base-dir", baseDir, "--json" }
        runTask(t3Bin, args, function(exitCode, stdout, _, err)
            if err or exitCode ~= 0 then
                cb({}, err or ("questions_exit_" .. tostring(exitCode)))
                return
            end
            local decoded, decErr = decodeJSON(stdout)
            if decErr then
                cb({}, decErr)
                return
            end
            cb(extractListFromDecoded(decoded, { "questions", "items", "data" }), nil)
        end)
    end

    -- One read-only query instead of one CLI process per project: about 0.05s
    -- against 7s, and no project is dropped when its CLI call times out.
    -- Capped because hs.task can stall once a child fills its 64 KB pipe.
    -- The CASE spelling matches T3's index on open threads, so settled and snoozed
    -- threads are skipped without reading them (0.02s instead of up to 4s).
    local THREAD_SQL = [[
SELECT t.thread_id AS threadId, t.project_id AS projectId, p.title AS projectName,
 substr(t.title,1,160) AS title, t.updated_at AS updatedAt,
 COALESCE(CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json,'$.settledOverride') END,'')='settled' AS settled,
 COALESCE(CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json,'$.snoozedUntil') END,'')>strftime('%Y-%m-%dT%H:%M:%fZ','now') AS snoozed,
 json_extract(t.payload_json,'$.pinnedAt') IS NOT NULL AS pinned,
 COALESCE(r.status,'idle') AS status,
 (r.completed_at IS NOT NULL AND r.completed_at>COALESCE(json_extract(t.payload_json,'$.lastVisitedAt'),'')) AS unread,
 EXISTS(SELECT 1 FROM orchestration_v2_projection_runtime_requests q
   WHERE q.thread_id=t.thread_id AND q.status='pending') AS waiting
FROM orchestration_v2_projection_threads t
JOIN projection_projects p ON p.project_id=t.project_id AND p.deleted_at IS NULL AND p.archived_at IS NULL
LEFT JOIN orchestration_v2_projection_runs r ON r.thread_id=t.thread_id
 AND r.ordinal=(SELECT MAX(x.ordinal) FROM orchestration_v2_projection_runs x WHERE x.thread_id=t.thread_id)
WHERE t.deleted_at IS NULL AND t.archived_at IS NULL
 AND CASE WHEN json_valid(t.payload_json) THEN json_extract(t.payload_json,'$.lineage.parentThreadId') END IS NULL
 %s
ORDER BY t.updated_at DESC LIMIT 120;]]

    local function encodeId(id)
        return (id:gsub("[^%w%-_%.!~%*'%(%)]", function(c) return string.format("%%%02X", c:byte()) end))
    end

    local function environmentId()
        local f = io.open(baseDir .. "/userdata/environment-id", "r")
        if not f then return nil end
        local id = trim(f:read("a") or "")
        f:close()
        return id:match("^[%w%-_]+$")
    end

    local function queryThreads(threadId, cb)
        local env = environmentId()
        if not env then return cb(nil, "environment_id_missing") end
        -- One thread is looked up whatever its state, so opening it can report a change.
        local where = threadId and ("AND t.thread_id='" .. threadId:gsub("'", "''") .. "'")
            or "AND NOT settled AND NOT snoozed"
        local sql = THREAD_SQL:gsub("\n %%s\n", function() return "\n " .. where .. "\n" end, 1)
        runTask(sqliteBin, { "-json", "file:" .. dbPath .. "?mode=ro", sql }, function(exitCode, stdout, stderr, err)
            if err or exitCode ~= 0 then
                return cb(nil, err or trim(stderr))
            end
            local rows, decErr = decodeJSON(stdout)
            if decErr then return cb(nil, decErr) end
            for _, r in ipairs(rows) do
                for _, k in ipairs({ "settled", "snoozed", "pinned", "unread" }) do r[k] = (r[k] == 1) end
                r.waitingForInput = (r.waiting == 1)
                r.deepLink = "t3code://threads/" .. env .. "/" .. encodeId(r.threadId)
            end
            cb(rows, nil)
        end)
    end

    local fetchAllThreadsCLI, refreshThreadCLI

    -- T3's database files as last read, or nil if one may still have been changing.
    local readStamp = nil
    local function databaseStamp()
        if not (hs and hs.fs and hs.fs.attributes) then return nil end
        local parts, newest = {}, 0
        for _, suffix in ipairs({ "", "-wal" }) do
            local ok, a = pcall(hs.fs.attributes, dbPath .. suffix)
            if ok and type(a) == "table" then
                parts[#parts + 1] = tostring(a.modification) .. ":" .. tostring(a.size)
                newest = math.max(newest, tonumber(a.modification) or 0)
            end
        end
        if #parts == 0 then return nil end
        return table.concat(parts, "|"), newest
    end

    local function fetchAllThreads(cb)
        local stamp, newest = databaseStamp()
        -- File times are whole seconds, so a write just now could be followed by another.
        if stamp and nowFn() - newest < 2 then stamp = nil end
        queryThreads(nil, function(rows, err)
            if err then
                readStamp = nil
                return fetchAllThreadsCLI(cb)
            end
            readStamp = stamp
            local classified = M.classifyThreads(rows, {})
            cache.classified = classified
            cache.fetchedAt = nowFn()
            cache.lastError = nil
            cb(classified, nil)
        end)
    end

    -- For the background refresh: does nothing while T3's data is unchanged. A snooze can
    -- run out without a write, so it still reads every few minutes.
    local lastReadAt = 0
    local function fetchIfChanged(cb)
        local t = nowFn()
        if cache.classified and readStamp and databaseStamp() == readStamp and t - lastReadAt < 300 then
            cache.fetchedAt = t
            return cb(cache.classified, nil)
        end
        lastReadAt = t
        fetchAllThreads(cb)
    end

    local function refreshThread(thread, cb)
        if type(thread) ~= "table" or type(thread.threadId) ~= "string" or thread.threadId == "" then
            return cb(nil, "invalid_thread")
        end
        queryThreads(thread.threadId, function(rows, err)
            if err then return refreshThreadCLI(thread, cb) end
            cb(M.classifyThreads(rows, {}).all[1], nil)
        end)
    end

    -- Fallback if a T3 update changes the database layout.
    fetchAllThreadsCLI = function(cb)
        local gen = taskGen
        fetchProjects(function(projects, projErr)
            if gen ~= taskGen then return end
            if projErr then
                cache.lastError = projErr
                cb(nil, projErr)
                return
            end

            local allRaw = {}
            local seenIds = {}
            local questions = {}
            local projFailed = 0
            local projSucceeded = 0
            local lastErr = nil

            local jobs = {}
            jobs[#jobs + 1] = { kind = "questions" }
            for _, proj in ipairs(projects or {}) do
                jobs[#jobs + 1] = {
                    kind = "project",
                    projectId = proj.project_id,
                    projectTitle = proj.title or proj.project_id,
                }
            end

            local totalJobs = #jobs
            local completed = 0
            local nextIndex = 1
            local inFlight = 0

            local function finalize()
                if gen ~= taskGen then return end
                if #projects > 0 and projSucceeded == 0 and projFailed > 0 then
                    local errMsg = lastErr or "all_project_fetches_failed"
                    cache.lastError = errMsg
                    cb(nil, errMsg)
                    return
                end
                local classified = M.classifyThreads(allRaw, questions)
                cache.classified = classified
                cache.projects = projects
                cache.fetchedAt = nowFn()
                cache.lastError = nil
                cb(classified, nil)
            end

            local pump
            pump = function()
                while inFlight < maxConcurrency and nextIndex <= totalJobs do
                    if gen ~= taskGen then return end
                    local job = jobs[nextIndex]
                    nextIndex = nextIndex + 1
                    inFlight = inFlight + 1

                    if job.kind == "questions" then
                        fetchWorkflowQuestions(function(qList)
                            inFlight = inFlight - 1
                            completed = completed + 1
                            if type(qList) == "table" then
                                questions = qList
                            end
                            if completed >= totalJobs then
                                finalize()
                            else
                                pump()
                            end
                        end)
                    else
                        fetchProjectThreads(job.projectId, job.projectTitle, function(tList, tErr)
                            inFlight = inFlight - 1
                            completed = completed + 1
                            if tErr then
                                projFailed = projFailed + 1
                                lastErr = tErr
                            else
                                projSucceeded = projSucceeded + 1
                                for _, t in ipairs(tList or {}) do
                                    local key = t.threadId
                                    if t.settled == true or t.snoozed == true then
                                        -- left out, as in the query above
                                    elseif type(key) ~= "string" or key == "" then
                                        allRaw[#allRaw + 1] = t
                                    elseif not seenIds[key] then
                                        seenIds[key] = true
                                        allRaw[#allRaw + 1] = t
                                    end
                                end
                            end
                            if completed >= totalJobs then
                                finalize()
                            else
                                pump()
                            end
                        end)
                    end
                end
            end

            if totalJobs == 0 then
                finalize()
            else
                pump()
            end
        end)
    end

    refreshThreadCLI = function(thread, cb)
        if type(thread) ~= "table" or type(thread.projectId) ~= "string" or thread.projectId == ""
            or type(thread.threadId) ~= "string" or thread.threadId == "" then
            cb(nil, "invalid_thread")
            return
        end
        local gen = taskGen
        local pending = 2
        local threadsResult = nil
        local threadsErr = nil
        local questionsResult = {}

        local function finishOne()
            if gen ~= taskGen then return end
            pending = pending - 1
            if pending > 0 then return end
            if threadsErr then
                cb(nil, threadsErr)
                return
            end
            local found = nil
            for _, t in ipairs(threadsResult or {}) do
                if t.threadId == thread.threadId then
                    found = t
                    break
                end
            end
            if not found then
                cb(nil, nil)
                return
            end
            local classified = M.classifyThreads({ found }, questionsResult)
            cb(classified.all[1], nil)
        end

        fetchProjectThreads(thread.projectId, thread.projectName, function(tList, err)
            threadsResult = tList
            threadsErr = err
            finishOne()
        end)

        fetchWorkflowQuestions(function(qList)
            if type(qList) == "table" then
                questionsResult = qList
            end
            finishOne()
        end)
    end

    local function openThread(thread)
        if type(thread) ~= "table" then
            return false, "invalid_thread"
        end
        local deepLink = M.toDeepLink(thread.deepLink or thread.link)
        if not deepLink then
            return false, "invalid_deep_link"
        end
        if not (hs and hs.urlevent and hs.urlevent.openURLWithBundle) then
            return false, "hs_urlevent_unavailable"
        end
        local ok, result = pcall(hs.urlevent.openURLWithBundle, deepLink, bundleID)
        if not ok or result == false then
            return false, "open_failed"
        end
        return true, nil
    end

    local function getCached()
        return cache
    end

    return {
        fetchProjects = fetchProjects,
        fetchAllThreads = fetchAllThreads,
        fetchIfChanged = fetchIfChanged,
        refreshThread = refreshThread,
        openThread = openThread,
        getCached = getCached,
        cancelAll = cancelAll,
        -- Expose pure helpers on instances too for convenient dependency injection.
        toDeepLink = M.toDeepLink,
        classifyThreads = M.classifyThreads,
        matchThreadsByQuery = M.matchThreadsByQuery,
        compareThreadState = M.compareThreadState,
    }
end

return M
