-- menubar.lua: Compact native macOS menu bar UI & floating Destination Lock Pill for Vibe Key.
--
-- Safety invariants:
-- - Accepts injected `hs` (`M.new(hs, callbacks)`) for offline unit tests.
-- - Uses ONLY native `hs.menubar` (`autosaveName = "VibeKey"`) plus `⌃⌥K` pointer popup.
-- - ZERO floating VK chip replacement (never creates a permanent floating button).
-- - Never alters other apps, unrelated menu items, or macOS systemwide settings.
-- - Read-only visibility diagnostics (`probeNativeVisibility`) never rely on `isInMenuBar()`
--   or `frame()` alone; cross-checks Hammerspoon's own `AXExtrasMenuBar` only when frame
--   looks plausible (zero polling timers).
-- - Floating Destination Lock Pill is strictly non-activating and click-through,
--   shown only during T3 recording and destroyed cleanly on hide/stop.

local M = {}

local function truncate(text, maxLen)
  if type(text) ~= "string" then
    return ""
  end
  if #text <= maxLen then
    return text
  end
  return text:sub(1, math.max(1, maxLen - 3)) .. "..."
end

local function formatVoicePhase(phase, context)
  if phase == "recording" then
    if context == "cite_on_device" then
      return "Recording (Cite · AU05)"
    elseif context == "t3_cite" or context == "cite" then
      return "Recording (Cite)"
    elseif context == "t3_composer" or context == "composer" then
      return "Recording (Composer)"
    elseif context == "t3_terminal" then
      return "Recording (T3 Terminal)"
    elseif context == "non_t3" or context == "external_terminal" or context == "dictation" or context == "macos_dictation" then
      return "Recording (macOS Dictation)"
    end
    return "Recording"
  elseif phase == "checking" then
    return "Checking Teams mute..."
  elseif phase == "stopping" then
    return "Stopping..."
  elseif phase == "transcribing" then
    return "Transcribing..."
  elseif phase == "targeting" then
    return "Voice Targeting"
  elseif phase == "error" or phase == "failed" then
    return "Voice Error"
  end
  return nil
end

local function formatTeamsState(teamsState)
  if type(teamsState) == "table" then
    if teamsState.label then
      return tostring(teamsState.label)
    end
    if teamsState.inCall then
      return teamsState.muted and "Teams in call (muted)" or "Teams in call (LIVE mic -> blocks)"
    end
    return teamsState.running and "Teams running (no active call)" or "Teams not running"
  elseif type(teamsState) == "string" and teamsState ~= "" then
    if teamsState == "closed" then
      return "Teams not running"
    elseif teamsState == "idle" then
      return "Teams running (no active call)"
    elseif teamsState == "muted" then
      return "Teams in call (muted)"
    elseif teamsState == "live" then
      return "Teams in call (LIVE mic -> blocks)"
    elseif teamsState == "unknown" then
      return "Teams state unverified (fails closed)"
    elseif teamsState == "unchecked" then
      return "Teams running (verified live on trigger)"
    end
    return teamsState
  end
  return "Unknown"
end

local function formatLastEvent(evt)
  if type(evt) ~= "table" then
    return "Last: No triggers yet"
  end
  local parts = {}
  if evt.source and evt.source ~= "" then
    parts[#parts + 1] = tostring(evt.source)
  end
  if evt.context and evt.context ~= "" then
    parts[#parts + 1] = tostring(evt.context)
  end
  if evt.outcome and evt.outcome ~= "" then
    parts[#parts + 1] = tostring(evt.outcome)
  end
  if evt.detail and evt.detail ~= "" then
    parts[#parts + 1] = truncate(tostring(evt.detail), 42)
  end
  if #parts == 0 then
    return "Last: No triggers yet"
  end
  return "Last: " .. table.concat(parts, " · ")
end

local BATTERY_COLORS = {
  red = { red = 1.0, green = 0.27, blue = 0.23, alpha = 1.0 },
  orange = { red = 1.0, green = 0.62, blue = 0.04, alpha = 1.0 },
  green = { red = 0.20, green = 0.78, blue = 0.35, alpha = 1.0 },
}

-- Red below 10%, orange below 30%, green otherwise.
local function batteryLevel(dev)
  local pct = dev.batteryPercent
  if type(pct) ~= "number" or dev.receiverPresent == false or dev.state == "unplugged" then return nil end
  return pct < 10 and "red" or pct < 30 and "orange" or "green"
end

local function isLowBattery(dev)
  return batteryLevel(dev) == "red" and dev.charging ~= true
end

local function keypadKeysLost(st)
  return st.receiverKeys == "conflict" or st.receiverKeys == "error"
end

local function formatBattery(dev)
  if type(dev.batteryPercent) ~= "number" or dev.receiverPresent == false or dev.state == "unplugged" then
    return nil
  end
  return string.format("%d%%%s", dev.batteryPercent, dev.charging == true and " ⚡" or "")
end

-- One plain sentence: what the keypad will do if you press the mic now.
local function formatStatusLine(st)
  local dev = type(st.deviceSummary) == "table" and st.deviceSummary or {}
  if st.voicePhase == "recording" then
    if st.destinationChanged == true then
      return "Thread changed while recording · not sent"
    end
    if type(st.activeThreadTitle) == "string" and st.activeThreadTitle ~= "" then
      return "Recording into " .. truncate(st.activeThreadTitle, 34)
    end
    return formatVoicePhase(st.voicePhase, st.voiceContext)
  end
  local phase = formatVoicePhase(st.voicePhase, st.voiceContext)
  if phase then return phase end
  if st.guardEnabled == false then return "Paused · mic key is off" end
  if dev.receiverPresent == false or dev.state == "unplugged" then return "Receiver unplugged" end
  if st.teamsState == "unknown" then return "Mic blocked · can't confirm Teams is muted" end
  if st.teamsState == "live" then return "Ready · mutes Teams before recording" end
  if st.teamsState == "muted" then return "Ready · Teams is muted" end
  if dev.state == "stale" or dev.state == "asleep" then return "Ready · keypad may be asleep" end
  return "Ready"
end

-- recording | dictation | checking | attention | paused | unplugged | idle
local function resolveIconState(status)
  local st = status or {}
  local dev = type(st.deviceSummary) == "table" and st.deviceSummary or {}
  if st.destinationChanged == true or st.voicePhase == "error" or st.voicePhase == "failed" then
    return "attention"
  end
  if st.voicePhase == "recording" then
    local ctx = st.voiceContext
    if ctx == "non_t3" or ctx == "external_terminal" or ctx == "dictation" or ctx == "macos_dictation" then
      -- macOS Dictation must never look like a T3 recording.
      return "dictation"
    end
    return "recording"
  end
  if st.voicePhase == "checking" then return "checking" end
  if st.guardEnabled == false then return "paused" end
  if dev.receiverPresent == false or dev.state == "unplugged" then return "unplugged" end
  if dev.wheelMismatch == true or keypadKeysLost(st) then return "attention" end
  return "idle"
end

local function copyRect(r)
  if type(r) ~= "table" then
    return nil
  end
  if type(r.x) ~= "number" or type(r.y) ~= "number" or type(r.w) ~= "number" or type(r.h) ~= "number" then
    return nil
  end
  return { x = r.x, y = r.y, w = r.w, h = r.h }
end

M._resolveIconState = resolveIconState
M._formatTeamsState = formatTeamsState
M._formatVoicePhase = formatVoicePhase
M._formatStatusLine = formatStatusLine
M._batteryLevel = batteryLevel

function M.new(hs, callbacks)
  local H = hs or _G.hs
  local cbs = callbacks or {}

  local menuItem = nil
  local pillCanvas = nil
  local pillState = nil
  local iconCache = {}
  local lastStatus = {}
  local lastAXCheckAt = -1000
  local lastCheckedFrameKey = nil
  local visibilityState = {
    nativeVisible = false,
    reason = "not_started",
    isInMenuBar = false,
    frame = nil,
    axChecked = false,
    axExtrasCount = nil,
    shortcut = "⌃⌥K",
  }

  local inst = {}

  local function nowSeconds()
    if H and H.timer and type(H.timer.secondsSinceEpoch) == "function" then
      local ok, t = pcall(H.timer.secondsSinceEpoch)
      if ok and type(t) == "number" then
        return t
      end
    end
    return os.time()
  end

  local function invoke(name, ...)
    local fn = cbs[name]
    if type(fn) == "function" then
      return fn(...)
    end
    return nil
  end

  local function readStatus(override, opts)
    if type(override) == "table" then
      lastStatus = override
      return override
    end
    local ok, st = pcall(function()
      return invoke("getStatus", opts)
    end)
    if ok and type(st) == "table" then
      lastStatus = st
      return st
    end
    return lastStatus or {}
  end

  local function getPrimaryScreenGeometry()
    local ff = { x = 0, y = 0, w = 1440, h = 900 }
    local sf = { x = 0, y = 25, w = 1440, h = 875 }
    local scr = nil
    if H and H.screen then
      if type(H.screen.primaryScreen) == "function" then
        local ok, s = pcall(H.screen.primaryScreen)
        if ok and s then
          scr = s
        end
      end
      if not scr and type(H.screen.mainScreen) == "function" then
        local ok, s = pcall(H.screen.mainScreen)
        if ok and s then
          scr = s
        end
      end
    end
    if scr then
      if type(scr.fullFrame) == "function" then
        local ok, r = pcall(function() return scr:fullFrame() end)
        local c = ok and copyRect(r) or nil
        if c and c.w > 0 and c.h > 0 then
          ff = c
        end
      end
      if type(scr.frame) == "function" then
        local ok, r = pcall(function() return scr:frame() end)
        local c = ok and copyRect(r) or nil
        if c and c.w > 0 and c.h > 0 then
          sf = c
          if not (scr.fullFrame) then
            ff = { x = c.x, y = 0, w = c.w, h = c.h + (c.y or 0) }
          end
        end
      end
    end
    local barH = math.max(22, (sf.y or 0) - (ff.y or 0))
    return ff, sf, barH
  end

  local function isRectInMenuBar(r, ff, barH)
    if not r then
      return false, "frame_invalid"
    end
    if r.w < 8 or r.h < 12 then
      return false, "frame_invalid"
    end
    local barTop = ff.y
    local barBottom = ff.y + barH
    if r.y < (barTop - 2) or (r.y + r.h) > (barBottom + 4) then
      return false, "frame_offbar"
    end
    if r.x < (ff.x - 1) or (r.x + r.w) > (ff.x + ff.w + 1) then
      return false, "frame_offbar"
    end
    return true, nil
  end

  local function isNotchOccluded(r, ff, barH)
    if not r or barH < 30 or ff.w < 1200 then
      return false
    end
    local midX = ff.x + (ff.w / 2)
    local itemMidX = r.x + (r.w / 2)
    return math.abs(itemMidX - midX) <= 96
  end

  -- Inspects ONLY Hammerspoon's own AXExtrasMenuBar (never other apps!).
  local function probeOwnAXMenuBar(itemFrame, ff, barH)
    if type(cbs.probeNativeAX) == "function" then
      local ok, res = pcall(cbs.probeNativeAX, itemFrame, { fullFrame = ff, barHeight = barH })
      if ok and type(res) == "table" then
        return res
      end
    end

    if not (H and H.axuielement and type(H.axuielement.applicationElement) == "function"
        and H.application and type(H.application.applicationsForBundleID) == "function") then
      return { checked = false }
    end

    local okApps, apps = pcall(H.application.applicationsForBundleID, "org.hammerspoon.Hammerspoon")
    if not okApps or type(apps) ~= "table" or not apps[1] then
      return { checked = false }
    end

    local okAx, axApp = pcall(H.axuielement.applicationElement, apps[1])
    if not okAx or not axApp then
      return { checked = false }
    end

    local okEb, eb = pcall(function()
      if type(axApp.attributeValue) == "function" then
        return axApp:attributeValue("AXExtrasMenuBar")
      end
      return axApp.AXExtrasMenuBar
    end)
    if not okEb then
      return { checked = false }
    end
    if not eb then
      return { checked = true, visible = false, reason = "ax_extras_menubar_absent", count = 0 }
    end

    local okCh, children = pcall(function()
      if type(eb.attributeValue) == "function" then
        return eb:attributeValue("AXChildren")
      end
      return eb.AXChildren
    end)
    if not okCh or type(children) ~= "table" then
      return { checked = true, visible = false, reason = "ax_item_missing", count = 0 }
    end

    local count = #children
    for _, ch in ipairs(children) do
      local okF, rawF = pcall(function()
        if type(ch.attributeValue) == "function" then
          return ch:attributeValue("AXFrame")
        end
        return ch.AXFrame
      end)
      local cf = okF and copyRect(rawF) or nil
      if cf then
        local onBar = isRectInMenuBar(cf, ff, barH)
        if onBar and not isNotchOccluded(cf, ff, barH) then
          if not itemFrame or math.abs(cf.x - itemFrame.x) <= 8 then
            return { checked = true, visible = true, reason = "native_visible", count = count, axFrame = cf }
          end
        end
      end
    end

    return { checked = true, visible = false, reason = "ax_item_missing", count = count }
  end

  function inst.probeNativeVisibility(opts)
    opts = opts or {}
    local ff, sf, barH = getPrimaryScreenGeometry()

    local verdict = {
      nativeVisible = false,
      reason = "no_menu_item",
      isInMenuBar = false,
      frame = nil,
      screenFullFrame = ff,
      screenVisibleFrame = sf,
      barHeight = barH,
      axChecked = false,
      axExtrasCount = nil,
      shortcut = "⌃⌥K",
    }

    if not menuItem then
      visibilityState = verdict
      return verdict
    end

    local inBar = true
    if type(menuItem.isInMenuBar) == "function" then
      local ok, v = pcall(function() return menuItem:isInMenuBar() end)
      if ok then inBar = (v == true) end
    elseif type(menuItem.isInMenubar) == "function" then
      local ok, v = pcall(function() return menuItem:isInMenubar() end)
      if ok then inBar = (v == true) end
    end
    verdict.isInMenuBar = inBar
    if not inBar then
      verdict.reason = "not_in_menubar"
      visibilityState = verdict
      return verdict
    end

    local itemFrame = nil
    if type(menuItem.frame) == "function" then
      local ok, r = pcall(function() return menuItem:frame() end)
      if ok then itemFrame = copyRect(r) end
    end
    verdict.frame = itemFrame

    local frameOk, frameReason = isRectInMenuBar(itemFrame, ff, barH)
    if not frameOk then
      verdict.reason = frameReason
      visibilityState = verdict
      return verdict
    end

    if isNotchOccluded(itemFrame, ff, barH) then
      verdict.reason = "notch_occluded"
      visibilityState = verdict
      return verdict
    end

    local frameKey = string.format("%.0f,%.0f,%.0f,%.0f", itemFrame.x, itemFrame.y, itemFrame.w, itemFrame.h)
    local ts = nowSeconds()
    local allowAX = (opts.allowAX ~= false)
    local shouldRunAX = allowAX and (
      opts.forceAX == true
      or lastCheckedFrameKey ~= frameKey
      or (ts - lastAXCheckAt) >= 15
    )

    if shouldRunAX then
      local axRes = probeOwnAXMenuBar(itemFrame, ff, barH)
      lastAXCheckAt = ts
      lastCheckedFrameKey = frameKey
      verdict.axChecked = axRes.checked == true
      verdict.axExtrasCount = axRes.count
      if axRes.checked then
        verdict.nativeVisible = (axRes.visible == true)
        verdict.reason = axRes.reason or (verdict.nativeVisible and "native_visible" or "ax_item_missing")
      else
        verdict.nativeVisible = true
        verdict.reason = "native_visible"
      end
    else
      verdict.axChecked = visibilityState.axChecked
      verdict.axExtrasCount = visibilityState.axExtrasCount
      verdict.nativeVisible = visibilityState.nativeVisible == true
      verdict.reason = visibilityState.reason or "native_visible"
    end

    visibilityState = verdict
    return verdict
  end

  -- The state is the icon itself: no text beside it, so the width never changes
  -- and the notch cannot push it out. Filled states carry their own background,
  -- so they stay readable on any wallpaper.
  local FILL = {
    recording = { red = 0.90, green = 0.20, blue = 0.20, alpha = 1.0 },
    dictation = { red = 0.55, green = 0.35, blue = 0.90, alpha = 1.0 },
    checking = { red = 0.16, green = 0.50, blue = 0.94, alpha = 1.0 },
    attention = { red = 0.88, green = 0.48, blue = 0.04, alpha = 1.0 },
  }

  local function isDarkMode()
    if H and H.host and type(H.host.interfaceStyle) == "function" then
      local ok, style = pcall(H.host.interfaceStyle)
      return ok and style == "Dark"
    end
    return false
  end

  -- Points along the squircle, clockwise from the top center, covering `share` of it.
  local function outline(share)
    local lo, hi, r = 1.75, 16.25, 4.2
    local pts = { { x = 9, y = lo } }
    local function corner(cx, cy, from)
      for k = 0, 8 do
        local a = math.rad(from + k * 11.25)
        pts[#pts + 1] = { x = cx + r * math.cos(a), y = cy + r * math.sin(a) }
      end
    end
    corner(hi - r, lo + r, -90); corner(hi - r, hi - r, 0)
    corner(lo + r, hi - r, 90); corner(lo + r, lo + r, 180)
    pts[#pts + 1] = { x = 9, y = lo }
    local total = 0
    for k = 2, #pts do total = total + math.sqrt((pts[k].x-pts[k-1].x)^2 + (pts[k].y-pts[k-1].y)^2) end
    local left, out = total * share, { pts[1] }
    for k = 2, #pts do
      local a, b = pts[k-1], pts[k]
      local len = math.sqrt((b.x-a.x)^2 + (b.y-a.y)^2)
      if len >= left then
        out[#out + 1] = { x = a.x + (b.x-a.x) * left / len, y = a.y + (b.y-a.y) * left / len }
        break
      end
      out[#out + 1] = b
      left = left - len
    end
    return out
  end

  -- When ready, the outline is the battery: its colored part is the charge left.
  local function renderIcon(iconState, dev)
    local level = iconState == "idle" and dev and batteryLevel(dev) or nil
    local dark = isDarkMode()
    -- Steps of 5%, and never less than a visible stub.
    local share = level and math.max(0.08, math.min(1, math.ceil(dev.batteryPercent / 5) / 20)) or nil
    local cacheKey = level and string.format("%s:%s:%.2f:%s", iconState, level, share, tostring(dark)) or iconState
    if not (H and H.canvas and type(H.canvas.new) == "function") then
      return nil
    end
    if iconCache[cacheKey] ~= nil then
      return iconCache[cacheKey], level ~= nil
    end

    local fill = FILL[iconState]
    local ok, img = pcall(function()
      local c = H.canvas.new({ x = 0, y = 0, w = 18, h = 18 })
      if not c or type(c.imageFromCanvas) ~= "function" then
        if c and c.delete then c:delete() end
        return nil
      end

      local dim = (iconState == "paused" or iconState == "unplugged")
      local ink = fill and { white = 1.0, alpha = 1.0 } or { white = 0.0, alpha = dim and 0.45 or 1.0 }
      if level then
        -- A colored image can't be recolored by macOS. Dark mode always uses a
        -- white menu bar; in light mode it varies, so use the battery color.
        ink = dark and { white = 1.0, alpha = 1.0 } or BATTERY_COLORS[level]
      end
      local function bar(x, y, w, h)
        return {
          type = "rectangle", action = "fill",
          frame = { x = x, y = y, w = w, h = h },
          roundedRectRadii = { xRadius = 0.9, yRadius = 0.9 },
          fillColor = ink,
        }
      end

      local parts = { fill and {
        type = "rectangle", action = "fill",
        frame = { x = 1, y = 1, w = 16, h = 16 },
        roundedRectRadii = { xRadius = 4.6, yRadius = 4.6 },
        fillColor = fill,
      } or {
        type = "rectangle", action = "stroke",
        frame = { x = 1.75, y = 1.75, w = 14.5, h = 14.5 },
        roundedRectRadii = { xRadius = 4.2, yRadius = 4.2 },
        strokeColor = level and { red = ink.red or 1, green = ink.green or 1, blue = ink.blue or 1, alpha = 0.30 } or ink,
        strokeWidth = level and 1.9 or 1.5,
      } }
      if level then
        parts[#parts + 1] = {
          type = "segments", action = "stroke", closed = false,
          coordinates = outline(share),
          strokeColor = BATTERY_COLORS[level], strokeWidth = 1.9,
          strokeCapStyle = "round", strokeJoinStyle = "round",
        }
      end

      if iconState == "recording" or iconState == "dictation" then
        parts[#parts + 1] = bar(4.2, 7.0, 1.8, 4.0)
        parts[#parts + 1] = bar(8.1, 4.2, 1.8, 9.6)
        parts[#parts + 1] = bar(12.0, 6.0, 1.8, 6.0)
      elseif iconState == "attention" then
        parts[#parts + 1] = bar(8.0, 4.0, 2.0, 6.2)
        parts[#parts + 1] = bar(8.0, 11.8, 2.0, 2.0)
      else
        -- The keypad: its dial and three keys.
        parts[#parts + 1] = {
          type = "circle", action = "fill",
          center = { x = 7.0, y = 9.0 }, radius = 2.7, fillColor = ink,
        }
        for _, y in ipairs({ 4.9, 8.1, 11.3 }) do
          parts[#parts + 1] = bar(11.4, y, 2.2, 1.8)
        end
        if iconState == "paused" then
          parts[#parts + 1] = {
            type = "segments", action = "stroke",
            coordinates = { { x = 2.6, y = 15.4 }, { x = 15.4, y = 2.6 } },
            strokeColor = { white = 0.0, alpha = 1.0 }, strokeWidth = 1.6, strokeCapStyle = "round",
          }
        end
      end

      c:appendElements(parts)
      local rendered = c:imageFromCanvas()
      if c.delete then c:delete() end
      if rendered and type(rendered.template) == "function" then
        rendered:template(fill == nil and level == nil)
      end
      return rendered
    end)

    if ok and img then
      iconCache[cacheKey] = img
      return img, level ~= nil
    end
    return nil
  end
  inst._renderIcon = renderIcon

  function inst.popupMenuAtPointer()
    if not menuItem or type(menuItem.popupMenu) ~= "function" then
      return false
    end
    local pt = nil
    if H and H.mouse and type(H.mouse.absolutePosition) == "function" then
      local ok, p = pcall(H.mouse.absolutePosition)
      if ok and type(p) == "table" and type(p.x) == "number" and type(p.y) == "number" then
        pt = { x = math.floor(p.x), y = math.floor(p.y) }
      end
    end
    if not pt then
      local _, sf = getPrimaryScreenGeometry()
      pt = { x = math.floor((sf.x or 0) + (sf.w or 1440) - 260), y = math.floor((sf.y or 33) + 28) }
    end
    local ok = pcall(function()
      menuItem:popupMenu(pt)
    end)
    return ok
  end

  -- "Title        ⌃⌥A": right-aligned detail when styled text is available.
  local function row(title, detail, bold)
    if not (H and H.styledtext and type(H.styledtext.new) == "function") then
      return detail and (title .. "  " .. detail) or title
    end
    local ok, st = pcall(function()
      local font = { name = bold and ".AppleSystemUIFontBold" or ".AppleSystemUIFont", size = 13 }
      local para = { tabStops = { { location = 250, tabStopType = "right" } } }
      local text = H.styledtext.new(title, { font = font, paragraphStyle = para })
      if detail then
        text = text .. H.styledtext.new("\t" .. detail, {
          font = { name = ".AppleSystemUIFont", size = 13 },
          paragraphStyle = para,
          color = { list = "System", name = "secondaryLabelColor" },
        })
      end
      return text
    end)
    return ok and st or (detail and (title .. "  " .. detail) or title)
  end

  function inst.diagnosticsText(statusOverride)
    local st = readStatus(statusOverride, { live = true })
    local dev = type(st.deviceSummary) == "table" and st.deviceSummary or {}
    return table.concat({
      "Vibe Key diagnostics",
      "Guard: " .. (st.guardEnabled == false and "paused" or "on"),
      "Teams: " .. formatTeamsState(st.teamsState),
      "Keypad keys: " .. tostring(st.receiverKeys or "unknown"),
      "Receiver: " .. tostring(dev.receiverLabel or "unknown"),
      "Keypad: " .. tostring(dev.headline or "not checked") .. " · " .. tostring(dev.detail or ""),
      "Dial: " .. tostring(dev.wheelLabel or "not checked"),
      "Speech: " .. tostring(st.speechSummary or "not checked"),
      "Cite voice: " .. tostring(st.citeVoiceMode) .. " · hold: " .. tostring(st.holdMode)
        .. " (hardware " .. (st.holdVerified == true and "verified" or "unverified") .. ")",
      "App switcher: " .. tostring(st.appSwitcherMode),
      "Menu icon: " .. tostring(visibilityState.reason),
      formatLastEvent(st.lastEvent),
    }, "\n")
  end

  function inst.buildMenuItems(statusOverride)
    -- Opening the menu is explicit user demand: allow a live Teams/T3 read.
    local st = readStatus(statusOverride, { live = true })
    local dev = type(st.deviceSummary) == "table" and st.deviceSummary or {}
    local items = {}
    local function add(item) items[#items + 1] = item end
    local function sep() add({ title = "-" }) end
    local paused = (st.guardEnabled == false)

    add({ title = row("Vibe Key", formatBattery(dev), true), disabled = true })
    add({ title = formatStatusLine(st), disabled = true })

    -- Problems appear only while they exist.
    if dev.wheelMismatch == true then
      add({ title = "⚠ Dial direction was reset", disabled = true })
    end
    if keypadKeysLost(st) then
      add({ title = "⚠ Keypad keys not recognized · replug the receiver", disabled = true })
    end
    if isLowBattery(dev) then
      add({ title = "⚠ Keypad battery is low", disabled = true })
    end

    sep()
    local waiting = tonumber(st.waitingThreads) or 0
    if waiting > 0 then
      add({ title = waiting == 1 and "1 thread is waiting on you" or (waiting .. " threads are waiting on you"),
        disabled = paused, fn = function() invoke("openNavigator", "attention") end })
    end
    add({ title = row("Switch App", "⌃⌥A"), disabled = paused, fn = function() invoke("openAppSwitcher") end })
    add({ title = row("Go to Thread", "⌃⌥N"), disabled = paused, fn = function() invoke("openNavigator") end })
    if st.speechReady == true then
      add({ title = row("Go to Thread by Voice", "⌃⌥V"), disabled = paused, fn = function() invoke("openVoiceTarget") end })
    end

    sep()
    add({ title = "Keypad Guide", menu = {
      { title = row("Mic", "record in T3"), disabled = true },
      { title = row("Mic again", "finish"), disabled = true },
      { title = row("×", "delete, or cancel"), disabled = true },
      { title = row("× twice, empty draft", "stop the thread"), disabled = true },
      { title = row("✓", "Return"), disabled = true },
      { title = row("✓ twice in T3", "your threads"), disabled = true },
      { title = row("Dial", "scroll"), disabled = true },
      { title = row("Dial press", "⌘N, or select"), disabled = true },
      { title = row("Dial press, then turn", "switch app"), disabled = true },
    } })

    local tapOnly = (st.holdMode == "tap_only" or st.holdMode == "tap")
    local dialOn = (st.appSwitcherMode == "momentary_chord" or st.appSwitcherMode == "hold_chord")
    local settings = {
      { title = "Switch Apps from the Dial", checked = dialOn, fn = function()
        invoke("setAppSwitcherMode", dialOn and "off" or "momentary_chord")
      end },
      { title = "Hold Mic to Talk", checked = not tapOnly, fn = function()
        invoke("setHoldMode", tapOnly and "auto" or "tap_only")
      end },
      { title = "Mute Teams for Mouse Clicks Too", checked = (st.guardMouseClicks == true), fn = function()
        invoke("toggleMouseGuard")
      end },
      { title = "-" },
    }
    if st.speechReady ~= true then
      settings[#settings + 1] = { title = "Set Up Voice Search…", fn = function() invoke("authorizeSpeech") end }
    end
    settings[#settings + 1] = {
      title = dev.queryInFlight and "Checking Keypad…" or "Check Battery and Dial",
      disabled = (dev.queryInFlight == true),
      fn = function() invoke("checkBatteryNow") end,
    }
    settings[#settings + 1] = { title = "Show Error Log", fn = function()
      invoke("openErrorLog", inst.diagnosticsText())
    end }
    add({ title = "Settings", menu = settings })
    add({ title = paused and "Resume Vibe Key" or "Pause Vibe Key", fn = function() invoke("toggleGuard") end })
    return items
  end

  function inst.update(statusOverride, opts)
    opts = opts or {}
    -- Passive updates request lightweight status so app switches never crawl Teams/T3 AX trees.
    local st = readStatus(statusOverride, { live = false })
    if not menuItem then
      return inst
    end

    local iconState = resolveIconState(st)
    local icon, colored = renderIcon(iconState, type(st.deviceSummary) == "table" and st.deviceSummary or nil)

    if icon and type(menuItem.setIcon) == "function" then
      pcall(function() menuItem:setIcon(icon, FILL[iconState] == nil and not colored) end)
      if type(menuItem.setTitle) == "function" then
        pcall(function() menuItem:setTitle("") end)
      end
    elseif type(menuItem.setTitle) == "function" then
      pcall(function() menuItem:setTitle("VK") end)
    end

    if type(menuItem.setTooltip) == "function" then
      local battery = formatBattery(type(st.deviceSummary) == "table" and st.deviceSummary or {})
      pcall(function()
        menuItem:setTooltip("Vibe Key · " .. formatStatusLine(st) .. (battery and (" · " .. battery) or ""))
      end)
    end

    inst.probeNativeVisibility({ forceAX = opts.forceAX == true })
    return inst
  end

  function inst.refreshVisibility()
    return inst.update(nil, { forceAX = true })
  end

  function inst.getVisibilityState()
    return {
      nativeVisible = visibilityState.nativeVisible == true,
      reason = visibilityState.reason,
      isInMenuBar = visibilityState.isInMenuBar == true,
      frame = copyRect(visibilityState.frame),
      axChecked = visibilityState.axChecked == true,
      axExtrasCount = visibilityState.axExtrasCount,
      shortcut = visibilityState.shortcut,
    }
  end

  function inst.hideDestinationPill()
    if pillCanvas then
      local c = pillCanvas
      pillCanvas = nil
      pcall(function()
        if c.delete then
          c:delete()
        end
      end)
    end
    pillState = nil
    return inst
  end

  function inst.showDestinationPill(title, changed)
    inst.hideDestinationPill()

    local isChanged = (changed == true)
    local label
    if isChanged then
      label = "Destination changed → stays unsent"
    else
      local threadName = (type(title) == "string" and title ~= "") and truncate(title, 44) or "Active T3 Thread"
      label = "Recording → " .. threadName
    end

    pillState = {
      visible = true,
      title = title,
      changed = isChanged,
      label = label,
    }

    if not (H and H.canvas and type(H.canvas.new) == "function") then
      return inst
    end

    local _, screenFrame = getPrimaryScreenGeometry()
    local pillW = math.max(230, math.min(520, math.floor(#label * 7.6 + 46)))
    local pillH = 34
    local pillX = math.floor((screenFrame.x or 0) + ((screenFrame.w or 1440) - pillW) / 2)
    local pillY = math.floor((screenFrame.y or 0) + 42)

    local borderColor = isChanged
        and { red = 0.96, green = 0.65, blue = 0.14, alpha = 0.98 }
      or { red = 0.14, green = 0.78, blue = 0.58, alpha = 0.95 }
    local dotColor = borderColor
    local bgColor = { red = 0.09, green = 0.11, blue = 0.13, alpha = 0.92 }

    local ok, c = pcall(function()
      local canvas = H.canvas.new({ x = pillX, y = pillY, w = pillW, h = pillH })
      if not canvas then
        return nil
      end
      if canvas.level and H.canvas.windowLevels and H.canvas.windowLevels.overlay then
        canvas:level(H.canvas.windowLevels.overlay)
      end
      if canvas.behaviorAsLabels then
        canvas:behaviorAsLabels({ "canJoinAllSpaces", "stationary", "ignoresCycle" })
      elseif canvas.behavior and H.canvas.windowBehaviors and H.canvas.windowBehaviors.canJoinAllSpaces then
        canvas:behavior(H.canvas.windowBehaviors.canJoinAllSpaces)
      end
      if canvas.clickActivating then
        canvas:clickActivating(false)
      end

      canvas:appendElements({
        {
          type = "rectangle",
          action = "strokeAndFill",
          frame = { x = 1, y = 1, w = pillW - 2, h = pillH - 2 },
          roundedRectRadii = { xRadius = 16, yRadius = 16 },
          fillColor = bgColor,
          strokeColor = borderColor,
          strokeWidth = isChanged and 2.0 or 1.6,
        },
        {
          type = "circle",
          action = "fill",
          center = { x = 17, y = pillH / 2 },
          radius = 4.2,
          fillColor = dotColor,
        },
        {
          type = "text",
          frame = { x = 28, y = 8, w = pillW - 40, h = pillH - 12 },
          text = label,
          textColor = { white = 0.97, alpha = 1.0 },
          textFont = ".AppleSystemUIFontMedium",
          textSize = 13,
          textAlignment = "left",
        },
      })
      if canvas.show then
        canvas:show()
      end
      return canvas
    end)

    if ok and c then
      pillCanvas = c
    end
    return inst
  end

  function inst.getDestinationPillState()
    return pillState
  end

  function inst.start()
    if menuItem then
      return inst.update(nil, { forceAX = true })
    end
    if H and H.menubar and type(H.menubar.new) == "function" then
      local ok, item = pcall(H.menubar.new, true, "VibeKey")
      if ok and item then
        menuItem = item
        if type(menuItem.returnToMenuBar) == "function" then
          pcall(function() menuItem:returnToMenuBar() end)
        end
        if type(menuItem.setMenu) == "function" then
          menuItem:setMenu(function()
            return inst.buildMenuItems()
          end)
        end
      end
    end

    return inst.update(nil, { forceAX = true })
  end

  function inst.stop()
    inst.hideDestinationPill()
    if menuItem then
      local item = menuItem
      menuItem = nil
      pcall(function()
        if item.delete then
          item:delete()
        end
      end)
    end
    iconCache = {}
    lastCheckedFrameKey = nil
    lastAXCheckAt = -1000
    return inst
  end

  return inst
end

return M
