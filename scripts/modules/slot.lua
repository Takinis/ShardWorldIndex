-- Read the selected slot without running ShardIndex upgrades, recovery or cleanup.
local manifest = require("modules/manifest")
local storage = require("modules/storage")
local Slot = {}
Slot.__index = Slot

function Slot:GetSlot()
    return self.slot
end

function Slot:GetShard()
    return self.shard
end

function Slot:GetSession()
    return self.session_id
end

function Slot:GetShardIndexName()
    return "shardindex"
end

local function read_states(index, cb)
    manifest.Read(index, function(data, valid)
        if not valid then
            cb(nil, "Invalid world manifest")
            return
        end
        if data.transition_undo ~= nil then
            cb(nil, "World transition recovery pending")
            return
        end
        local ids = manifest.GetFileIDs(index)
        local function read_next()
            local id = table.remove(ids)
            if id == nil then
                cb(index)
                return
            end
            storage.ReadNamedSidecar(index, id, function(state, _, ok)
                if not ok or (state and state.file_id ~= id) then
                    cb(nil, "Invalid world index: "..id)
                    return
                end
                index.world_index_states[id] = state
                read_next()
            end)
        end
        read_next()
    end)
end

function Slot.HasRetainedState(slot, shard, cb)
    local index = setmetatable({ slot = slot, shard = shard, world_index_states = {} }, Slot)
    read_states(index, function(loaded)
        cb(not loaded or next(loaded.world_index_states) ~= nil)
    end)
end

function Slot.Read(slot, shard, cb)
    TheSim:GetPersistentStringInClusterSlot(slot, shard, "shardindex", function(success, raw)
        if not success or type(raw) ~= "string" or raw == "" then
            cb(nil, "Missing shard index")
            return
        end
        local valid, data = RunInSandboxSafe(raw)
        if not valid or type(data) ~= "table" or type(data.session_id) ~= "string" or
            data.session_id == "" or type(data.world) ~= "table" or type(data.world.options) ~= "table" or
            (data.server ~= nil and type(data.server) ~= "table") then
            cb(nil, "Invalid shard index")
            return
        end
        local index = setmetatable({
            slot = slot, shard = shard, session_id = data.session_id,
            world_index_states = {},
        }, Slot)
        read_states(index, cb)
    end)
end

return Slot
