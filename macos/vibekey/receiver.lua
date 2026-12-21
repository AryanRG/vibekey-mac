-- The receiver exposes keyboard and consumer usages on ONE USB event service.
-- Keep AU05 D, Escape and Return distinct from ordinary typing. This mapping lives in
-- macOS until USB disconnect, never in the keypad's flash or the global keymap.
local M = {}
local match = '{"VendorID":65521,"ProductID":221,"Transport":"USB","Product":"AU05"}'
local mapping = [[{"UserKeyMapping":[
 {"HIDKeyboardModifierMappingSrc":0x700000007,"HIDKeyboardModifierMappingDst":0x70000006b},
 {"HIDKeyboardModifierMappingSrc":0x700000029,"HIDKeyboardModifierMappingDst":0x70000006c},
 {"HIDKeyboardModifierMappingSrc":0x700000028,"HIDKeyboardModifierMappingDst":0x70000006d}]}]]

function M.classify(text)
    local _, count = text:gsub("UserKeyMapping","")
    if count == 0 then return "absent" end
    if count ~= 1 then return "conflict" end
    local _, keys = text:gsub("HIDKeyboardModifierMappingSrc","")
    if keys == 0 and (text:find("(null)",1,true) or text:match("UserKeyMapping%s+%(%s*%)")) then return "empty" end
    local pairsFound = {}
    for pair in text:gmatch("{(.-)}") do
        local src = tonumber(pair:match("MappingSrc%s*=%s*(%d+)"))
        local dst = tonumber(pair:match("MappingDst%s*=%s*(%d+)"))
        if src and dst then pairsFound[src] = dst end
    end
    if keys == 3 and pairsFound[0x700000028] == 0x70000006d
        and pairsFound[0x700000007] == 0x70000006b
        and pairsFound[0x700000029] == 0x70000006c then return "mapped" end
    return "conflict"
end

function M.new(hs)
    local self = {state = "unknown"}
    local watcher, retry, wake
    local function run(args)
        local out, ok = hs.execute("/usr/bin/hidutil property --matching '"..match.."' "..args)
        return ok and M.classify(out) or "error"
    end
    function self.refresh()
        self.state = run("--get UserKeyMapping")
        if self.state == "empty" then
            self.state = run("--set '"..mapping.."'")
            if self.state ~= "error" then self.state = run("--get UserKeyMapping") end
        end
        return self.state
    end
    local function schedule(attempt)
        if retry then retry:stop() end
        retry = hs.timer.doAfter(attempt == 1 and 0.25 or 1, function()
            if self.refresh()=="absent" and attempt < 3 then schedule(attempt+1) end
        end)
    end
    function self.start()
        watcher = hs.usb.watcher.new(function(evt)
            if evt.vendorID ~= 0xfff1 or evt.productID ~= 0xdd then return end
            self.state = "absent"
            if evt.eventType == "added" then schedule(1) end
        end):start()
        wake = hs.caffeinate.watcher.new(function(e)
            if e==hs.caffeinate.watcher.systemDidWake then schedule(1) end
        end):start()
        self.refresh()
    end
    function self.stop()
        if retry then retry:stop() end
        if watcher then watcher:stop() end
        if wake then wake:stop() end
        if self.state == "mapped" and run("--get UserKeyMapping") == "mapped" then
            self.state = run([[--set '{"UserKeyMapping":[]}']])
        end
    end
    return self
end
return M
