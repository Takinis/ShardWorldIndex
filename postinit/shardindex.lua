-- Patch vanilla ShardIndex lifecycle methods for WorldIndex state.

GLOBAL.setfenv(1, GLOBAL)

local snapshot = require("modules/snapshot")
local Slot = require("modules/slot")
local players = require("modules/players")

local _ctor = ShardIndex._ctor
function ShardIndex._ctor(self, ...)
    _ctor(self, ...)
    self.worldindex = ShardWorldIndex(self)
end

local _SaveCurrent = ShardIndex.SaveCurrent
function ShardIndex:SaveCurrent(callback, isshutdown)
    if self.world_index_load_failed or (self.world_index_players and self.world_index_players.captured) then
        (callback or noop)(false)
        return
    end
    snapshot.BeforeSave(self, function(success)
        if success then
            if not players.CaptureTransitionPlayers(self) then
                (callback or noop)(false)
                return
            end
            _SaveCurrent(self, function(...)
                local args = { ... }
                if args[1] == false then
                    (callback or noop)(false)
                    return
                end
                snapshot.AfterSave(self, function(saved)
                    if callback ~= nil then
                        if saved then
                            callback(unpack(args))
                        else
                            callback(false)
                        end
                    end
                end)
            end, isshutdown)
        elseif callback ~= nil then
            callback(false)
        end
    end)
end

local _SerializeWorldSession = SerializeWorldSession
function SerializeWorldSession(data, session_id, callback, metadata)
    return _SerializeWorldSession(snapshot.Attach(ShardGameIndex, data, session_id), session_id, callback, metadata)
end

local function restore_snapshot(index, savedata, callback)
    snapshot.Restore(index, savedata, function(success)
        assert(success, "[Shard World Index] Cannot load a snapshot before the current world transition or with an invalid checkpoint.")
        if TheNet:GetIsServer() and savedata and savedata.meta then
            local state = index.worldindex:GetState()
            if state and state.pending_player_session_id == savedata.meta.session_identifier then
                players.AddSnapshotPlayers(savedata, state.pending_player_sessions)
            end
        end
        callback(savedata)
    end)
end

local _GetSaveData = ShardIndex.GetSaveData
function ShardIndex:GetSaveData(callback)
    assert(not self.world_index_load_failed, "[Shard World Index] Refusing to load a world with an unreadable sidecar or manifest.")
    return _GetSaveData(self, function(savedata)
        restore_snapshot(self, savedata, callback)
    end)
end

local _GetSaveDataFile = ShardIndex.GetSaveDataFile
function ShardIndex:GetSaveDataFile(file, callback)
    assert(not self.world_index_load_failed, "[Shard World Index] Refusing to load a world with an unreadable sidecar or manifest.")
    return _GetSaveDataFile(self, file, function(savedata)
        restore_snapshot(self, savedata, callback)
    end)
end

local _Load = ShardIndex.Load
local function LoadWorldIndexState(self, callback)
    self.worldindex:LoadSidecar(function(success)
        self.world_index_load_failed = success == false or nil
        if callback ~= nil then
            callback(success)
        end
    end)
end

function ShardIndex:Load(callback)
    -- A listen host delegates to LoadShardInSlot. Clients never own a save.
    if self ~= ShardGameIndex or not TheNet:IsDedicated() then
        return _Load(self, callback)
    end
    _Load(self, function(...)
        local args = { ... }
        LoadWorldIndexState(self, function(success)
            if callback ~= nil then
                if success == false then
                    callback(false)
                else
                    callback(unpack(args))
                end
            end
        end)
    end)
end

local _LoadShardInSlot = ShardIndex.LoadShardInSlot
function ShardIndex:LoadShardInSlot(slot, shard, callback)
    if self ~= ShardGameIndex or TheNet:GetIsClient() or
        (Settings and Settings.save_slot ~= nil and Settings.save_slot ~= slot) then
        return _LoadShardInSlot(self, slot, shard, callback)
    end
    _LoadShardInSlot(self, slot, shard, function(...)
        local args = { ... }
        if self:GetSlot() ~= slot or self:GetShard() ~= shard then
            -- Vanilla clears both fields if the shard index is missing.
            -- Never fall back to the process-wide legacy path for this slot.
            self.slot, self.shard = slot, shard
            self.ismaster = shard == "Master"
        end
        LoadWorldIndexState(self, function(success)
            if callback ~= nil then
                if success == false then
                    callback(false)
                else
                    callback(unpack(args))
                end
            end
        end)
    end)
end

local _NewShardInSlot = ShardIndex.NewShardInSlot
function ShardIndex:NewShardInSlot(slot, shard)
    _NewShardInSlot(self, slot, shard)
    self.check_new_world_index_slot = not self.preserve_world_index_sidecar
end

local _Save = ShardIndex.Save
-- Keep the native save and its callbacks, but skip locale-sensitive key sorting
-- for the shard index just as we do for sidecars and the undo manifest.
local save_env = getfenv(_Save)
setfenv(_Save, setmetatable({
    DataDumper = function(data, name, fast, indent)
        if type(data) == "table" and data.enabled_mods and data.world and data.server then
            fast = true
        end
        return save_env.DataDumper(data, name, fast, indent)
    end,
}, { __index = save_env, __newindex = save_env }))

function ShardIndex:Save(callback)
    if self.world_index_load_failed then
        (callback or noop)(false)
        return
    end
    if not self.check_new_world_index_slot then
        return _Save(self, callback)
    end

    local slot, shard = self:GetSlot(), self:GetShard()
    Slot.HasRetainedState(slot, shard, function(reserved)
        if reserved or slot ~= self:GetSlot() or shard ~= self:GetShard() then
            print("[Shard World Index] Refusing to initialize an occupied or changed save slot.")
            if callback then
                callback(false)
            end
            return
        end
        self.check_new_world_index_slot = nil
        _Save(self, callback)
    end)
end

local _IsEmpty = ShardIndex.IsEmpty
function ShardIndex:IsEmpty()
    assert(not self.world_index_load_failed, "[Shard World Index] Refusing to generate or load a world with an unreadable sidecar or manifest.")
    if self.worldindex:NeedsGenerationOnLoad() then
        return true
    end
    if self.worldindex:ReservesSlot() then
        return false
    end
    return _IsEmpty(self)
end

local _Delete = ShardIndex.Delete
function ShardIndex:Delete(cb, save_options)
    if self.world_index_load_failed then
        (cb or noop)(false)
        return
    end
    if self.worldindex:PreservePendingGenerationOnDelete(save_options, cb) then
        return
    end

    self.worldindex:PrepareDelete(save_options, function(success)
        if success then
            _Delete(self, cb, save_options)
        elseif cb ~= nil then
            cb(false)
        end
    end)
end

local _SetServerShardData = ShardIndex.SetServerShardData
function ShardIndex:SetServerShardData(customoptions, serverdata, onsavedcb)
    local function set_server_shard_data(success)
        if success ~= false then
            _SetServerShardData(self, customoptions, serverdata, onsavedcb)
        elseif onsavedcb ~= nil then
            onsavedcb(false)
        end
    end

    if not self.worldindex:PrepareSetServerShardData(set_server_shard_data) then
        set_server_shard_data()
    end
end

local _OnGenerateNewWorld = ShardIndex.OnGenerateNewWorld
function ShardIndex:OnGenerateNewWorld(savedata, metadataStr, session_identifier, cb)
    print("ShardIndex:OnGenerateNewWorld")
    local generated_savedata = savedata
    savedata, metadataStr = self.worldindex:BeforeGenerateNewWorld(savedata, metadataStr, session_identifier)
    if savedata ~= generated_savedata then
        local callback_savedata = type(cb) == "function" and ToolUtil.GetUpvalue(cb, "savedata") or nil
        if callback_savedata ~= nil then
            ToolUtil.SetUpvalue(cb, "savedata", savedata)
        else
            print("[Shard World Index] Failed to update generated world runtime save data.")
        end
    end
    _OnGenerateNewWorld(self, savedata, metadataStr, session_identifier, function(...)
        local args = { ... }
        self.worldindex:AfterGenerateNewWorld(savedata, session_identifier, function(success)
            if cb ~= nil then
                if success == false then
                    cb(false)
                else
                    cb(unpack(args))
                end
            end
        end)
    end)
end
