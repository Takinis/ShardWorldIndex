local SWI = env
GLOBAL.setfenv(1, GLOBAL)

-- During a shard restart, clockdirty can arrive before the phase and its
-- segments agree. Keep the last complete clock until the next valid update.
local function guard_clock(inst, event)
    local listeners = TheWorld.event_listeners and TheWorld.event_listeners[event]
    local handlers = listeners and listeners[inst]
    if not handlers then
        return
    end
    for _, handler in ipairs({ unpack(handlers) }) do
        inst:RemoveEventCallback(event, handler, TheWorld)
        inst:ListenForEvent(event, function(src, data)
            if data and data.segs and data.segs[data.phase] ~= nil then
                return handler(src, data)
            end
            print("[Shard World Index] Skipping incomplete "..event.." phase "..tostring(data and data.phase))
        end, TheWorld)
    end
end

function SWI.InitSecondaryClocks()
    if TheWorld and TheWorld.ismastersim and not TheWorld.ismastershard and TheWorld.net then
        guard_clock(TheWorld.net, "secondary_clockupdate")
        guard_clock(TheWorld.net, "secondary_clockupdate_tropical")
        guard_clock(TheWorld.net, "secondary_clockupdate_plateau")
    end
end
