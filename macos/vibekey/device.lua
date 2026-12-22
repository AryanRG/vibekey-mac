-- device.lua: Strictly read-only AU05 (Vibe Key) receiver & keypad state module.
--
-- Safety invariants:
-- - ZERO periodic battery-polling timers (never keeps the AU05 keypad awake).
-- - Only invokes read-only `vk-status query` on explicit user request or cooldown-gated
--   post-activity checks.
-- - Accepts injected `hs` (`M.new(hs, opts)`) for deterministic offline unit tests.

local M = {}

M.VENDOR_ID = 0xfff1
M.PRODUCT_ID = 0x00dd

--- Formats an elapsed duration in seconds into a concise human-readable age.
function M.formatAge(seconds)
  if type(seconds) ~= "number" then
    return "never"
  end
  local s = math.floor(seconds)
  if s < 0 then
    s = 0
  end
  if s < 5 then
    return "just now"
  elseif s < 60 then
    return string.format("%ds ago", s)
  elseif s < 3600 then
    return string.format("%dm ago", math.floor(s / 60))
  elseif s < 86400 then
    return string.format("%dh ago", math.floor(s / 3600))
  else
    return string.format("%dd ago", math.floor(s / 86400))
  end
end

local function formatSlotTokens(tokens)
  if type(tokens) ~= "table" then
    return nil
  end
  if #tokens == 0 then
    return "empty"
  end
  local parts = {}
  for i = 1, #tokens do
    parts[i] = tostring(tokens[i])
  end
  return table.concat(parts, "+")
end

local function isSingleToken(tokens, expected)
  return type(tokens) == "table" and #tokens == 1 and tokens[1] == expected
end

--- Pure helper: classifies read-only AU05 wheel slot 4/5 readback (expected: Scroll5 / Scroll6).
function M.classifyWheel(wheelTbl)
  if type(wheelTbl) ~= "table" then
    return {
      status = "unknown",
      mismatch = false,
      reason = "unchecked",
      slot4 = nil,
      slot5 = nil,
      label = "Not checked yet",
      detail = "",
    }
  end

  local s4 = type(wheelTbl.slot4) == "table" and wheelTbl.slot4 or nil
  local s5 = type(wheelTbl.slot5) == "table" and wheelTbl.slot5 or nil

  if s4 ~= nil and s5 ~= nil then
    if isSingleToken(s4, "Scroll5") and isSingleToken(s5, "Scroll6") then
      return {
        status = "ok",
        mismatch = false,
        reason = "expected",
        slot4 = s4,
        slot5 = s5,
        label = "Expected (slot4=Scroll5, slot5=Scroll6)",
        detail = "",
      }
    elseif isSingleToken(s4, "Scroll6") and isSingleToken(s5, "Scroll5") then
      return {
        status = "mismatched",
        mismatch = true,
        reason = "factory_swapped",
        slot4 = s4,
        slot5 = s5,
        label = "MISMATCH: factory scroll (slot4=Scroll6, slot5=Scroll5)",
        detail = "Expected slot4=Scroll5, slot5=Scroll6 (read-only check)",
      }
    elseif #s4 == 0 and #s5 == 0 then
      return {
        status = "mismatched",
        mismatch = true,
        reason = "cleared_or_default",
        slot4 = s4,
        slot5 = s5,
        label = "MISMATCH: cleared/default (slot4=empty, slot5=empty)",
        detail = "Expected slot4=Scroll5, slot5=Scroll6 (read-only check)",
      }
    else
      return {
        status = "mismatched",
        mismatch = true,
        reason = "unexpected_binding",
        slot4 = s4,
        slot5 = s5,
        label = string.format("MISMATCH: slot4=%s, slot5=%s", formatSlotTokens(s4), formatSlotTokens(s5)),
        detail = "Expected slot4=Scroll5, slot5=Scroll6 (read-only check)",
      }
    end
  end

  local rawStatus = tostring(wheelTbl.status or "unknown")
  if rawStatus == "read_failed" or (s4 ~= nil or s5 ~= nil) then
    return {
      status = "read_failed",
      mismatch = false,
      reason = "read_failed",
      slot4 = s4,
      slot5 = s5,
      label = "Could not read slots 4/5",
      detail = "Wake keypad and check again (read-only)",
    }
  elseif rawStatus == "asleep" then
    return {
      status = "asleep",
      mismatch = false,
      reason = "keypad_asleep",
      slot4 = nil,
      slot5 = nil,
      label = "Asleep (wake keypad to check)",
      detail = "",
    }
  elseif rawStatus == "unplugged" then
    return {
      status = "unplugged",
      mismatch = false,
      reason = "receiver_unplugged",
      slot4 = nil,
      slot5 = nil,
      label = "Receiver unplugged",
      detail = "",
    }
  elseif rawStatus == "error" then
    return {
      status = "error",
      mismatch = false,
      reason = tostring(wheelTbl.reason or "query_failed"),
      slot4 = nil,
      slot5 = nil,
      label = "Wheel check failed",
      detail = "",
    }
  end

  return {
    status = "unknown",
    mismatch = false,
    reason = tostring(wheelTbl.reason or "unchecked"),
    slot4 = nil,
    slot5 = nil,
    label = "Not checked yet",
    detail = "",
  }
end

--- Pure helper: computes an honest display summary from device state and current time.
function M.computeSummary(state, now)
  local st = state or {}
  local ts = now or os.time()
  local staleAfter = st.staleAfterSeconds or 300

  local receiverPresent = st.receiverPresent
  local receiverLabel
  if receiverPresent == true then
    receiverLabel = "Receiver plugged in"
  elseif receiverPresent == false then
    receiverLabel = "Receiver unplugged"
  else
    receiverLabel = "Receiver unknown"
  end

  local ageSeconds = nil
  if type(st.lastCheckedAt) == "number" then
    ageSeconds = math.max(0, math.floor(ts - st.lastCheckedAt))
  end

  local rawState = st.keypadState
  if rawState == nil then
    rawState = (receiverPresent == false) and "unplugged" or "unknown"
  end

  local effectiveState = rawState
  local stale = false

  if receiverPresent == false then
    effectiveState = "unplugged"
    stale = false
  elseif rawState == "awake" then
    local awakeRef = st.lastAwakeAt or st.lastCheckedAt
    if type(awakeRef) == "number" and (ts - awakeRef) > staleAfter then
      effectiveState = "stale"
      stale = true
    end
  elseif rawState == "stale" then
    effectiveState = "stale"
    stale = true
  end

  local headline
  local detail = ""

  if effectiveState == "unplugged" then
    headline = "Receiver unplugged"
    detail = "Plug in the AU05 2.4G receiver to check keypad status"
  elseif effectiveState == "awake" then
    local parts = { "Awake" }
    if type(st.batteryPercent) == "number" then
      parts[#parts + 1] = string.format("%d%%", st.batteryPercent)
    end
    if st.charging == true then
      parts[#parts + 1] = "Charging"
    end
    local base = table.concat(parts, " · ")
    if ageSeconds ~= nil then
      headline = base .. " (" .. M.formatAge(ageSeconds) .. ")"
    else
      headline = base
    end

    local dparts = {}
    if type(st.voltageMv) == "number" then
      dparts[#dparts + 1] = string.format("%d mV", st.voltageMv)
    end
    if type(st.firmware) == "string" and st.firmware ~= "" then
      dparts[#dparts + 1] = "FW " .. st.firmware
    end
    detail = table.concat(dparts, " · ")
  elseif effectiveState == "stale" then
    local refAge = ageSeconds
    if type(st.lastAwakeAt) == "number" then
      refAge = math.max(0, math.floor(ts - st.lastAwakeAt))
    end
    local ageSuffix = refAge and (" (" .. M.formatAge(refAge) .. ")") or ""
    if type(st.batteryPercent) == "number" then
      local chg = (st.charging == true) and ", charging" or ""
      headline = string.format("Idle / may be asleep · last %d%%%s%s", st.batteryPercent, chg, ageSuffix)
    else
      headline = "Idle / may be asleep" .. ageSuffix
    end
    local dparts = {}
    if type(st.firmware) == "string" and st.firmware ~= "" then
      dparts[#dparts + 1] = "FW " .. st.firmware
    end
    dparts[#dparts + 1] = "Click Check Battery Now to refresh"
    detail = table.concat(dparts, " · ")
  elseif effectiveState == "asleep" then
    local ageSuffix = ageSeconds and (" (" .. M.formatAge(ageSeconds) .. ")") or ""
    if type(st.batteryPercent) == "number" then
      headline = string.format("Asleep / standby · last %d%%%s", st.batteryPercent, ageSuffix)
    else
      headline = "Asleep / standby" .. ageSuffix
    end
    local dparts = {}
    if type(st.dongleFirmware) == "string" and st.dongleFirmware ~= "" then
      dparts[#dparts + 1] = "Dongle FW " .. st.dongleFirmware
    end
    dparts[#dparts + 1] = "Wake keypad to read battery"
    detail = table.concat(dparts, " · ")
  elseif effectiveState == "error" then
    if st.lastError == "helper_missing" then
      headline = "Status helper not installed"
      detail = "Compile vk-status via install.sh to enable battery checks"
    else
      headline = "Check failed: " .. tostring(st.lastError or "unknown error")
      detail = "AU05 receiver may be busy or unavailable"
    end
  else
    -- "unknown": never fabricate battery or awake state.
    effectiveState = "unknown"
    if receiverPresent == true then
      headline = "Receiver present · not checked yet"
    else
      headline = "Not checked yet"
    end
    detail = "No background polling · check on demand or after keypad use"
  end

  local outBattery = st.batteryPercent
  local outVoltage = st.voltageMv
  local outCharging = st.charging
  if effectiveState == "unknown" or effectiveState == "unplugged" then
    outBattery = nil
    outVoltage = nil
    outCharging = nil
  end

  local wheelInfo
  if effectiveState == "unplugged" then
    wheelInfo = M.classifyWheel({ status = "unplugged" })
  elseif effectiveState == "awake" then
    wheelInfo = M.classifyWheel(st.wheel or st.lastWheel)
  elseif effectiveState == "stale" then
    local lastW = st.lastWheel or st.wheel
    if type(lastW) == "table" and (lastW.status == "ok" or lastW.status == "mismatched") then
      local refAge = ageSeconds
      if type(st.lastAwakeAt) == "number" then
        refAge = math.max(0, math.floor(ts - st.lastAwakeAt))
      end
      local ageSuffix = refAge and (" (" .. M.formatAge(refAge) .. ")") or ""
      wheelInfo = {
        status = lastW.status,
        mismatch = lastW.mismatch == true,
        reason = lastW.reason,
        slot4 = lastW.slot4,
        slot5 = lastW.slot5,
        label = "Last: " .. tostring(lastW.label or lastW.status) .. ageSuffix,
        detail = lastW.detail or "",
      }
    else
      wheelInfo = M.classifyWheel({ status = "unknown", reason = "stale" })
    end
  elseif effectiveState == "asleep" then
    local lastW = st.lastWheel
    if type(lastW) == "table" and (lastW.status == "ok" or lastW.status == "mismatched") then
      wheelInfo = {
        status = lastW.status,
        mismatch = lastW.mismatch == true,
        reason = lastW.reason,
        slot4 = lastW.slot4,
        slot5 = lastW.slot5,
        label = "Asleep · last " .. tostring(lastW.label or lastW.status),
        detail = lastW.detail or "",
      }
    else
      wheelInfo = M.classifyWheel({ status = "asleep" })
    end
  elseif effectiveState == "error" then
    wheelInfo = M.classifyWheel({ status = "error", reason = st.lastError })
  else
    wheelInfo = M.classifyWheel({ status = "unknown" })
  end

  return {
    receiverPresent = receiverPresent,
    receiverLabel = receiverLabel,
    state = effectiveState,
    batteryPercent = outBattery,
    voltageMv = outVoltage,
    charging = outCharging,
    firmware = st.firmware,
    dongleFirmware = st.dongleFirmware,
    lastCheckedAt = st.lastCheckedAt,
    lastAwakeAt = st.lastAwakeAt,
    ageSeconds = ageSeconds,
    stale = stale,
    headline = headline,
    detail = detail,
    queryInFlight = not not st.queryInFlight,
    lastError = st.lastError,
    wheelStatus = wheelInfo.status,
    wheelMismatch = wheelInfo.mismatch == true,
    wheelReason = wheelInfo.reason,
    wheelSlot4 = wheelInfo.slot4,
    wheelSlot5 = wheelInfo.slot5,
    wheelLabel = wheelInfo.label,
    wheelDetail = wheelInfo.detail,
  }
end

function M.new(hs, opts)
  local H = hs or _G.hs
  local cfg = opts or {}

  local binPath = cfg.binPath
  local staleAfterSeconds = cfg.staleAfterSeconds or 300
  local activityCooldownSeconds = cfg.activityCooldownSeconds or 300
  local queryTimeoutMs = cfg.queryTimeoutMs or 450
  local queryOnStart = (cfg.queryOnStart == true)
  local onChange = cfg.onChange
  local nowFn = cfg.now or os.time

  local state = {
    receiverPresent = nil,
    keypadState = "unknown",
    batteryPercent = nil,
    voltageMv = nil,
    charging = nil,
    firmware = nil,
    dongleFirmware = nil,
    lastCheckedAt = nil,
    lastAwakeAt = nil,
    lastError = nil,
    wheel = nil,
    lastWheel = nil,
    queryInFlight = false,
    staleAfterSeconds = staleAfterSeconds,
  }

  -- Keep the last reading across reloads so the icon is never blank.
  local SAVED_KEY = "vibekey.lastBattery"
  local function readSaved()
    if not (H and H.settings and type(H.settings.get) == "function") then return end
    local ok, v = pcall(H.settings.get, SAVED_KEY)
    if not ok or type(v) ~= "table" or type(v.percent) ~= "number" or type(v.at) ~= "number" then return end
    state.batteryPercent, state.charging = v.percent, false
    state.lastAwakeAt = v.at
    state.keypadState = "stale"
  end
  local function saveBattery()
    if H and H.settings and type(H.settings.set) == "function" and type(state.batteryPercent) == "number" then
      pcall(H.settings.set, SAVED_KEY, { percent = state.batteryPercent, at = state.lastAwakeAt })
    end
  end
  readSaved()

  local usbWatcher = nil
  local activeTask = nil
  local pendingCallbacks = {}
  local started = false

  local inst = {}

  local function notifyChange()
    if type(onChange) == "function" then
      pcall(onChange, inst.getSummary())
    end
  end

  local function flushCallbacks(summary)
    local cbs = pendingCallbacks
    pendingCallbacks = {}
    for _, fn in ipairs(cbs) do
      if type(fn) == "function" then
        pcall(fn, summary)
      end
    end
  end

  local function checkFileExists(path)
    if type(path) ~= "string" or path == "" then
      return false
    end
    if type(cfg.fileExists) == "function" then
      return cfg.fileExists(path) == true
    end
    if H and H.fs and type(H.fs.attributes) == "function" then
      local ok, attrs = pcall(H.fs.attributes, path)
      if ok and attrs ~= nil then
        return true
      end
      return false
    end
    local f = io.open(path, "r")
    if f then
      f:close()
      return true
    end
    return false
  end

  local function scanUsbPresence()
    if not (H and H.usb and type(H.usb.attachedDevices) == "function") then
      return nil
    end
    local ok, devices = pcall(H.usb.attachedDevices)
    if not ok or type(devices) ~= "table" then
      return nil
    end
    for _, dev in ipairs(devices) do
      if type(dev) == "table" and dev.vendorID == M.VENDOR_ID and dev.productID == M.PRODUCT_ID then
        return true
      end
    end
    return false
  end

  local function cancelInFlight()
    if activeTask then
      local t = activeTask
      activeTask = nil
      pcall(function()
        if t.terminate then
          t:terminate()
        end
      end)
    end
    state.queryInFlight = false
    pendingCallbacks = {}
  end

  function inst.getSummary(atTime)
    return M.computeSummary(state, atTime or nowFn())
  end

  function inst.isReceiverPresent()
    return state.receiverPresent
  end

  function inst.applyQueryResult(tbl, checkedAt)
    local ts = checkedAt or nowFn()
    state.lastCheckedAt = ts

    if type(tbl) ~= "table" then
      state.keypadState = "error"
      state.lastError = "invalid_response"
      notifyChange()
      return inst.getSummary(ts)
    end

    if tbl.receiverPresent ~= nil then
      state.receiverPresent = (tbl.receiverPresent == true)
    end

    local resultState = tbl.state
    if resultState == "receiver_unplugged" or resultState == "unplugged" or tbl.receiverPresent == false then
      state.receiverPresent = false
      state.keypadState = "unplugged"
      state.wheel = nil
      state.lastWheel = nil
      state.lastError = nil
    elseif resultState == "awake" then
      state.receiverPresent = true
      state.keypadState = "awake"
      state.lastAwakeAt = ts
      state.batteryPercent = tbl.batteryPercent
      state.voltageMv = tbl.voltageMv
      state.charging = tbl.charging
      saveBattery()
      if type(tbl.firmware) == "string" and tbl.firmware ~= "" then
        state.firmware = tbl.firmware
      end
      if type(tbl.wheel) == "table" then
        local classified = M.classifyWheel(tbl.wheel)
        state.wheel = classified
        if classified.status == "ok" or classified.status == "mismatched" then
          state.lastWheel = classified
        end
      end
      state.lastError = nil
    elseif resultState == "asleep" then
      state.receiverPresent = true
      state.keypadState = "asleep"
      if type(tbl.dongleFirmware) == "string" and tbl.dongleFirmware ~= "" then
        state.dongleFirmware = tbl.dongleFirmware
      end
      state.wheel = M.classifyWheel(type(tbl.wheel) == "table" and tbl.wheel or { status = "asleep" })
      state.lastError = nil
    elseif resultState == "error" then
      state.keypadState = "error"
      state.lastError = tostring(tbl.error or "query_failed")
    else
      state.keypadState = "error"
      state.lastError = "unknown_state:" .. tostring(resultState)
    end

    notifyChange()
    return inst.getSummary(ts)
  end

  function inst.queryNow(cb, _reason)
    if state.receiverPresent == nil then
      local present = scanUsbPresence()
      if present ~= nil then
        state.receiverPresent = present
      end
    end

    if state.receiverPresent == false then
      state.keypadState = "unplugged"
      state.lastCheckedAt = nowFn()
      state.lastError = nil
      notifyChange()
      local summary = inst.getSummary()
      if type(cb) == "function" then
        pcall(cb, summary)
      end
      return true
    end

    if state.queryInFlight then
      if type(cb) == "function" then
        pendingCallbacks[#pendingCallbacks + 1] = cb
      end
      return true
    end

    if not checkFileExists(binPath) then
      state.keypadState = "error"
      state.lastCheckedAt = nowFn()
      state.lastError = "helper_missing"
      notifyChange()
      local summary = inst.getSummary()
      if type(cb) == "function" then
        pcall(cb, summary)
      end
      return false
    end

    if not (H and H.task and type(H.task.new) == "function") then
      state.keypadState = "error"
      state.lastCheckedAt = nowFn()
      state.lastError = "task_unavailable"
      notifyChange()
      local summary = inst.getSummary()
      if type(cb) == "function" then
        pcall(cb, summary)
      end
      return false
    end

    if type(cb) == "function" then
      pendingCallbacks[#pendingCallbacks + 1] = cb
    end

    state.queryInFlight = true
    notifyChange()

    local taskRef
    taskRef = H.task.new(binPath, function(exitCode, stdOut, stdErr)
      if taskRef ~= activeTask then
        return
      end
      activeTask = nil
      state.queryInFlight = false

      local decoded = nil
      if type(stdOut) == "string" and stdOut ~= "" and H and H.json and type(H.json.decode) == "function" then
        local ok, parsed = pcall(H.json.decode, stdOut)
        if ok and type(parsed) == "table" then
          decoded = parsed
        end
      end

      local summary
      if decoded then
        summary = inst.applyQueryResult(decoded, nowFn())
      else
        state.lastCheckedAt = nowFn()
        state.keypadState = "error"
        local errMsg = (type(stdErr) == "string" and stdErr:gsub("^%s+", ""):gsub("%s+$", "")) or ""
        if errMsg == "" then
          errMsg = "exit_" .. tostring(exitCode)
        end
        state.lastError = errMsg
        notifyChange()
        summary = inst.getSummary()
      end

      flushCallbacks(summary)
    end, { "query", "--timeout-ms", tostring(queryTimeoutMs) })

    if not taskRef then
      state.queryInFlight = false
      state.lastCheckedAt = nowFn()
      state.keypadState = "error"
      state.lastError = "launch_failed"
      notifyChange()
      flushCallbacks(inst.getSummary())
      return false
    end

    activeTask = taskRef
    local ok, startedTask = pcall(function()
      return taskRef:start()
    end)
    if not ok or startedTask == false then
      if activeTask == taskRef then
        activeTask = nil
        state.queryInFlight = false
        state.lastCheckedAt = nowFn()
        state.keypadState = "error"
        state.lastError = "launch_failed"
        notifyChange()
        flushCallbacks(inst.getSummary())
      end
      return false
    end

    return true
  end

  function inst.noteKeypadActivity()
    if state.receiverPresent ~= true then
      return false
    end
    if state.queryInFlight then
      return false
    end
    local ts = nowFn()
    if state.lastCheckedAt ~= nil and (ts - state.lastCheckedAt) < activityCooldownSeconds then
      return false
    end
    return inst.queryNow(nil, "activity")
  end

  function inst.start()
    if started then
      return inst
    end
    started = true

    local present = scanUsbPresence()
    state.receiverPresent = present
    if present == false then
      state.keypadState = "unplugged"
      state.lastError = nil
    elseif present == true and state.keypadState == "unplugged" then
      state.keypadState = "unknown"
      readSaved()
    end

    if H and H.usb and H.usb.watcher and type(H.usb.watcher.new) == "function" then
      usbWatcher = H.usb.watcher.new(function(evt)
        if type(evt) ~= "table" then
          return
        end
        if evt.vendorID ~= M.VENDOR_ID or evt.productID ~= M.PRODUCT_ID then
          return
        end
        if evt.eventType == "added" then
          state.receiverPresent = true
          if state.keypadState == "unplugged" or state.keypadState == "error" then
            state.keypadState = "unknown"
            readSaved() -- show the last battery reading until the next check
          end
          state.lastCheckedAt = nil
          state.lastError = nil
          notifyChange()
        elseif evt.eventType == "removed" then
          cancelInFlight()
          state.receiverPresent = false
          state.keypadState = "unplugged"
          state.wheel = nil
          state.lastWheel = nil
          state.lastError = nil
          notifyChange()
        end
      end)
      if usbWatcher and usbWatcher.start then
        pcall(function()
          usbWatcher:start()
        end)
      end
    end

    notifyChange()

    if queryOnStart and state.receiverPresent ~= false then
      inst.queryNow(nil, "startup")
    end

    return inst
  end

  function inst.stop()
    started = false
    if usbWatcher then
      local w = usbWatcher
      usbWatcher = nil
      pcall(function()
        if w.stop then
          w:stop()
        end
      end)
    end
    cancelInFlight()
    return inst
  end

  return inst
end

return M
