local index_state = require("modules/index_state")
local manifest = require("modules/manifest")
local state_store = require("modules/state_store")
local storage = require("modules/storage")

-- The master removes this record after the local writes and the distributed
-- decision have succeeded, but before sending Commit to any secondary.
local function begin(index, request, cb)
    local source = index_state.Capture(index)
    if index.world_index_undo or not source.session_id or source.session_id == "" then
        cb(false)
        return
    end
    storage.ReadWorldGenOverrideRaw(index, function(raw)
        local undo = {
            id = request and request.id or "local",
            slot = index:GetSlot(),
            shard = index:GetShard(),
            source = source,
            override = raw,
            files = {},
        }
        local added = false
        manifest.Mutate(index, function(data)
            if data.transition_undo then
                return false
            end
            if request then
                data.shard_ids = data.shard_ids or {}
                for _, id in ipairs(request.shardids or {}) do
                    local key = tostring(id)
                    data.shard_ids[key] = data.shard_ids[key] or true
                end
            end
            data.transition_undo = undo
            added = true
        end, function(saved)
            if saved and added then
                index.world_index_undo = undo
            end
            cb(saved and added)
        end)
    end)
end

local function commit(index, cb)
    local undo = index.world_index_undo
    if not undo then
        cb(true)
        return
    end
    local removed = false
    manifest.Mutate(index, function(data)
        if not data.transition_undo or data.transition_undo.id ~= undo.id then
            return false
        end
        data.transition_undo = nil
        removed = true
    end, function(saved)
        if saved and removed then
            index.world_index_undo = nil
        end
        cb(saved and removed)
    end)
end

local function valid_record(index, undo)
    if type(undo) ~= "table" or type(undo.id) ~= "string" or type(undo.files) ~= "table" or
        undo.slot ~= index:GetSlot() or undo.shard ~= index:GetShard() or
        (undo.override ~= nil and type(undo.override) ~= "string") then
        return false
    end
    local source = undo.source
    if type(source) ~= "table" or type(source.session_id) ~= "string" or source.session_id == "" or
        type(source.world) ~= "table" or type(source.server) ~= "table" then
        return false
    end
    for id, state in pairs(undo.files) do
        if manifest.IsReserved(id) or manifest.NormalizeFileID(id) ~= id or
            (state ~= false and (not storage.IsValidState(state) or state.file_id ~= id)) then
            return false
        end
    end
    return true
end

local function restore(index, undo, cb)
    if not valid_record(index, undo) then
        cb(false)
        return
    end
    index.world_index_undo = undo
    local files = {}
    for id in pairs(undo.files) do
        files[#files + 1] = id
    end
    local function restore_next(saved)
        if not saved then
            cb(false)
            return
        end
        local id = table.remove(files)
        if not id then
            commit(index, cb)
            return
        end
        storage.WriteSidecar(index, undo.files[id] or nil, restore_next, id)
    end
    index_state.Apply(index, undo.source)
    storage.RestoreWorldGenOverride(index, undo.override, function(saved)
        if not saved then
            cb(false)
            return
        end
        index_state.Save(index, restore_next)
    end)
end

local function rollback(index, cb)
    local function finish(ok)
        if not ok then
            index.world_index_load_failed = true
        end
        cb(ok)
    end
    restore(index, index.world_index_undo, function(restored)
        if not restored then
            finish(false)
            return
        end
        index.world_index_state = nil
        state_store.ReadSidecar(index, function(state, valid)
            state_store.SetState(index, state)
            finish(valid)
        end)
    end)
end

return {
    Begin = begin,
    Commit = commit,
    Restore = restore,
    Rollback = rollback,
}
