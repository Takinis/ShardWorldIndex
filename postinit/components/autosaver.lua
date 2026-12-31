local AddComponentPostInit = AddComponentPostInit
GLOBAL.setfenv(1, GLOBAL)

local snapshot = require("modules/snapshot")

local function filter_initial_sync(handler)
    local initial_snapshot
    local first_update = true
    local catch_up_to, requested
    return function(src, data)
        local id = data.snapshot
        if id > 0 then
            local current = TheNet:GetCurrentSnapshot()
            local state = ShardGameIndex.worldindex:GetState()
            -- A separately stopped secondary can have local shutdown saves
            -- while Master still advertises the snapshot before this visit.
            -- Ask for ordinary cluster saves, never truncate across visits.
            if first_update and id < current - 1 and state and state.rollback_checkpoint_saved and
                state.rollback_session_id == ShardGameIndex:GetSession() and
                state.rollback_min_snapshot == id + 1 and state.last_saved_snapshot == current - 1 then
                catch_up_to = current - 1
            end
            if catch_up_to then
                if id < catch_up_to then
                    if not requested or id > requested then
                        requested = id
                        TheWorld:DoStaticTaskInTime(1.5, function()
                            if catch_up_to and requested == id then
                                print("[Shard World Index] Requesting cluster save after secondary restart", id, catch_up_to)
                                TheNet:SendWorldSaveRequestToMaster()
                            end
                        end)
                    end
                    return
                end
                catch_up_to = nil
            end
            -- Construction and dirty packets can arrive more than a second apart.
            -- Only the first, already synchronized snapshot can be a duplicate.
            if first_update then
                first_update = false
                if id == current - 1 then
                    initial_snapshot = id
                end
            elseif initial_snapshot ~= nil then
                if id == initial_snapshot and id == current - 1 then
                    if state and not state.rollback_checkpoint_saved then
                        return
                    end
                end
                initial_snapshot = nil
            end
        end
        return handler(src, data)
    end
end

AddComponentPostInit("autosaver", function(self)
    if not TheWorld.ismastersim or TheWorld.ismastershard then
        return
    end
    -- Both the dirty event and a scheduled save use the same DoRollback upvalue.
    local listeners = TheWorld.event_listeners and TheWorld.event_listeners.secondary_autosaverupdate
    for _, handler in ipairs(listeners and listeners[self.inst] or {}) do
        local rollback, scope, pos = ToolUtil.GetUpvalue(handler, "DoRollback")
        if type(rollback) == "function" then
            debug.setupvalue(scope, pos, function(snapshot_id)
                if snapshot.CanRollbackTo(ShardGameIndex, snapshot_id) then
                    return rollback(snapshot_id)
                end
                print("[Shard World Index] Secondary rollback refused for snapshot "..tostring(snapshot_id))
            end)
            self.inst:RemoveEventCallback("secondary_autosaverupdate", handler, TheWorld)
            self.inst:ListenForEvent("secondary_autosaverupdate", filter_initial_sync(handler), TheWorld)
            return
        end
    end
end)
