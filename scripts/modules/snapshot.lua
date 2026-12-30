local state_store = require("modules/state_store")
local restored_savedata = setmetatable({}, { __mode = "k" })
local durable_fields =
{
    "secondary_transition",
    "secondary_finalize_pending",
    "secondary_completed_request",
}

local function get_transaction_id(state)
    return state ~= nil and state.transaction ~= nil and state.transaction.id or nil
end

local function begin_visit(state)
    state.rollback_session_id = nil
    state.rollback_transaction_id = nil
    state.rollback_min_snapshot = nil
    state.rollback_checkpoint_saved = nil
    state.last_saved_snapshot = nil
end

local function has_visit_checkpoint(state, session_id)
    return state ~= nil and state.rollback_checkpoint_saved == true and
        state.rollback_session_id == session_id and
        state.rollback_transaction_id == get_transaction_id(state)
end

local function before_save(index, cb)
    if index.world_index_load_failed or index.world_index_undo or
        (index.world_index_manifest and index.world_index_manifest.transition_undo) then
        cb(false)
        return
    end
    local state = state_store.GetState(index)
    local session_id = TheWorld ~= nil and TheWorld.meta ~= nil and TheWorld.meta.session_identifier or nil
    if session_id ~= nil and index:GetSession() ~= session_id then
        print("[Shard World Index] Refusing to save a world after its index has switched sessions.")
        cb(false)
        return
    end
    -- A prepared marker can live on an inactive destination while the
    -- simulation and the selected index still belong to the source.
    for _, stored in pairs(index.world_index_states or {}) do
        if stored.secondary_transition or stored.secondary_finalize_pending then
            print("[Shard World Index] Refusing to save during an incomplete shard transaction.")
            cb(false)
            return
        end
    end
    if state == nil or session_id == nil then
        cb(true)
        return
    end
    if state_store.HasPendingRecovery(state) or
        (state.active == true and state.current_session_id ~= session_id) then
        print("[Shard World Index] Refusing to save during an incomplete world transition.")
        cb(false)
        return
    end

    local transaction_id = get_transaction_id(state)
    local previous = deepcopy_safe(state)
    local same_visit = state.rollback_session_id == session_id and state.rollback_transaction_id == transaction_id
    state.rollback_session_id = session_id
    state.rollback_transaction_id = transaction_id
    if not same_visit then
        state.rollback_min_snapshot = TheNet:GetCurrentSnapshot()
        state.rollback_checkpoint_saved = nil
    end
    state.last_saved_snapshot = TheNet:GetCurrentSnapshot()
    state_store.WriteSidecar(index, state, function(saved)
        if not saved then
            state.rollback_session_id = previous.rollback_session_id
            state.rollback_transaction_id = previous.rollback_transaction_id
            state.rollback_min_snapshot = previous.rollback_min_snapshot
            state.rollback_checkpoint_saved = previous.rollback_checkpoint_saved
            state.last_saved_snapshot = previous.last_saved_snapshot
        end
        cb(saved == true)
    end)
end

local function after_save(index, cb)
    local state = state_store.GetState(index)
    if state == nil or state.rollback_checkpoint_saved == true then
        cb(true)
        return
    end
    state.rollback_checkpoint_saved = true
    state_store.WriteSidecar(index, state, function(saved)
        if not saved then
            state.rollback_checkpoint_saved = nil
        end
        cb(saved == true)
    end)
end

local function attach(index, data, session_id)
    if index == nil or type(data) ~= "table" or type(data.map) ~= "string" then
        return data
    end
    local state = state_store.GetState(index)
    if state == nil then
        return data
    end
    local success, map = RunInSandboxSafe(data.map)
    if not success or type(map) ~= "table" then
        return data
    end
    -- PersistData is excluded from the server's client-facing temporary save.
    map.persistdata = map.persistdata or {}
    map.persistdata.world_index_checkpoint =
    {
        version = 1,
        session_id = session_id,
        snapshot = TheNet:GetCurrentSnapshot(),
        state = deepcopy_safe(state),
    }
    local out = {}
    for key, value in pairs(data) do
        out[key] = value
    end
    out.map = DataDumper(map, nil, BRANCH ~= "dev")
    return out
end

local function restore(index, savedata, cb)
    if type(savedata) ~= "table" or restored_savedata[savedata] or
        not TheNet:GetIsServer() or
        (Settings ~= nil and Settings.world_index_transition ~= nil) then
        cb(true)
        return
    end
    local map = savedata.map
    local checkpoint = map ~= nil and map.persistdata ~= nil and
        map.persistdata.world_index_checkpoint or nil
    local live = state_store.GetState(index)
    local session_id = savedata.meta ~= nil and savedata.meta.session_identifier or nil
    if checkpoint == nil then
        -- Legacy saves remain loadable until this visit has a checkpoint.
        cb(not has_visit_checkpoint(live, session_id))
        return
    end
    if type(checkpoint) ~= "table" or checkpoint.version ~= 1 or
        checkpoint.session_id ~= session_id or checkpoint.session_id ~= index:GetSession() or
        (checkpoint.state ~= nil and not require("modules/storage").IsValidState(checkpoint.state)) then
        cb(false)
        return
    end
    local state = checkpoint.state
    -- The latest world file can still belong to the last visit. Keep the
    -- incoming player records until this visit has made its first save.
    if live ~= nil and not has_visit_checkpoint(live, session_id) then
        restored_savedata[savedata] = true
        cb(true)
        return
    end
    if live ~= nil and (state == nil or state.file_id ~= live.file_id or
        get_transaction_id(state) ~= get_transaction_id(live) or
        (tonumber(checkpoint.snapshot) or -1) < (tonumber(live.rollback_min_snapshot) or 0)) then
        cb(false)
        return
    end
    if live ~= nil and (state_store.HasPendingRecovery(live) or
        (tonumber(checkpoint.snapshot) or 0) >= (tonumber(live.last_saved_snapshot) or 0)) then
        restored_savedata[savedata] = true
        cb(true)
        return
    end
    if state == nil then
        restored_savedata[savedata] = true
        cb(true)
        return
    end
    state = deepcopy_safe(state)
    if live ~= nil then
        for _, field in ipairs(durable_fields) do
            state[field] = deepcopy_safe(live[field])
        end
        state.rollback_session_id = live.rollback_session_id
        state.rollback_transaction_id = live.rollback_transaction_id
        state.rollback_min_snapshot = live.rollback_min_snapshot
        state.rollback_checkpoint_saved = live.rollback_checkpoint_saved
        state.last_saved_snapshot = checkpoint.snapshot
        state.transaction = deepcopy_safe(live.transaction)
        state.transaction_epoch = live.transaction_epoch
        state.revision = live.revision
    end
    state_store.WriteSidecar(index, state, function(saved)
        if saved then
            state_store.SetState(index, state, state.file_id)
            restored_savedata[savedata] = true
        end
        cb(saved == true)
    end)
end

local function can_rollback_to(index, snapshot_id)
    if index.world_index_load_failed or index.world_index_transition_running or index.world_index_undo or
        (index.world_index_manifest and index.world_index_manifest.transition_undo) or
        type(snapshot_id) ~= "number" or snapshot_id <= 0 then
        return false
    end
    local session_id = index:GetSession()
    if not session_id or session_id == "" then
        return false
    end
    local state = index.world_index_state
    local pending
    for _, stored in pairs(index.world_index_states or {}) do
        if state_store.HasPendingRecovery(stored) then
            return false
        end
        if stored.active then
            state = stored
        elseif stored.pending_player_session_id == session_id then
            pending = stored
        end
    end
    state = state or pending or state_store.ReturnedState(index)
    if state == nil then
        return true
    end
    return not state_store.HasPendingRecovery(state) and has_visit_checkpoint(state, session_id) and
        type(state.rollback_min_snapshot) == "number" and snapshot_id >= state.rollback_min_snapshot
end

-- The visit boundary alone cannot tell whether a shard retained the file.
local function has_world_file(index, snapshot_id, online_mode)
    local session = index:GetSession()
    local files
    local limit = 10
    if online_mode == nil then
        limit = math.max(limit, TheNet:GetCurrentSnapshot() - snapshot_id)
        if not TheNet:IsDedicated() and index.GetServerData and not index:GetServerData().use_legacy_session_path then
            online_mode = TheNet:IsOnlineMode()
        end
    end
    if online_mode ~= nil then
        files = TheNet:ListSnapshotsInClusterSlot(index:GetSlot(), index:GetShard(), session, online_mode, limit)
    else
        files = TheNet:ListSnapshots(session, TheNet:IsOnlineMode(), limit)
    end
    for _, file in ipairs(files or {}) do
        if file.snapshot_id == snapshot_id and file.world_file and file.world_file ~= "" then
            return true
        end
    end
    return false
end

local function rollback_target(count)
    local autosaver = TheWorld ~= nil and TheWorld.net ~= nil and TheWorld.net.components.autosaver or nil
    if autosaver == nil or GetTime() - autosaver:GetLastSaveTime() < 30 then
        count = count + 1
    end
    return TheNet:GetCurrentSnapshot() - count
end

local function can_rollback(index, count)
    return count <= 0 or can_rollback_to(index, rollback_target(count))
end

return
{
    BeginVisit = begin_visit,
    BeforeSave = before_save,
    AfterSave = after_save,
    Attach = attach,
    Restore = restore,
    CanRollback = can_rollback,
    CanRollbackTo = can_rollback_to,
    HasWorldFile = has_world_file,
    RollbackTarget = rollback_target,
}
