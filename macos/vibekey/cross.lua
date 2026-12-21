-- AU05 cross: repeated Backspace while editing, two separate taps to interrupt.
-- A sequence that started by deleting text cannot turn into a stop gesture.
local M = {}
function M.new(hs, deps)
    local armed, held, repeatTimer, lastDelete, lastStop
    local window = 0.42
    local self = {}

    local function release()
        if repeatTimer then repeatTimer:stop();repeatTimer=nil end
        held = nil
    end

    function self.reset()
        release()
        armed = nil
    end

    local function same(a,b)
        return a and b and a.window==b.window and a.field==b.field and a.label==b.label
    end

    local function erase(target)
        local current = deps.target()
        if not same(current,target) or not current.editing then release();return end
        lastDelete = deps.now()
        deps.send("delete")
    end

    function self.key(down, autoRepeat)
        if not down then release();return end
        if autoRepeat then armed=nil;return end
        local t = deps.now()
        if held and t-held < 4 then return end
        release()
        held = t
        local prior = armed
        armed = nil
        local target = deps.target()
        if not target then return end
        if target.cancel then
            deps.send("escape")
        elseif target.editing then
            lastDelete = t
            deps.send("delete")
            if hs.timer then
                repeatTimer=hs.timer.doAfter(0.40,function()
                    if held~=t then return end
                    repeatTimer=hs.timer.doEvery(0.08,function()
                        if held~=t or deps.now()-t>4 then release();return end
                        erase(target)
                    end)
                    erase(target)
                end)
            end
        elseif target.empty and target.running then
            if (lastDelete and t-lastDelete<0.65) or (lastStop and t-lastStop<1) then
                lastDelete = t
                return
            end
            if same(prior,target) and t-prior.at<=window and t-prior.at>=0.055 then
                lastStop = t
                deps.send("escape")
            else
                target.at=t
                armed=target
            end
        end
    end
    return self
end
return M
