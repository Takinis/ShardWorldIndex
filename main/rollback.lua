local AddShardModRPCHandler = AddShardModRPCHandler
GLOBAL.setfenv(1, GLOBAL)

local shards = require("modules/shards")
local snapshot = require("modules/snapshot")
local rollback = WorldRollbackFromSim
local serial = 0

local function refuse()
    print("[Shard World Index] Rollback refused: a shard is unavailable or the snapshot is outside the current visit.")
    return false
end

-- Vanilla truncates Master immediately. Ask all secondaries before entering
-- that path and let the native autosaver synchronize the approved rollback.
local function finish(index, request, approved)
    if index.world_index_rollback_pending ~= request then
        return
    end
    index.world_index_rollback_pending = nil
    request.timeout:Cancel()
    local ids = approved and index == ShardGameIndex and shards.GetReadyShardIds(index) or nil
    if not ids or table.concat(ids, ",") ~= request.participants or
        index:GetSession() ~= request.session or snapshot.RollbackTarget(request.count) ~= request.target or
        not snapshot.CanRollbackTo(index, request.target) or not snapshot.HasWorldFile(index, request.target) then
        return refuse()
    end
    return rollback(request.count)
end

function WorldRollbackFromSim(count)
    local index = ShardGameIndex
    if not index or not TheWorld or not TheWorld.ismastershard then
        return rollback(count)
    end
    if index.world_index_rollback_pending or index.world_index_transition_running or shards.IsRestartPending() or
        shards.IsSecondaryWorldIndexRequestPending() or not snapshot.CanRollback(index, count) then
        return refuse()
    end
    if count <= 0 then
        return rollback(count)
    end
    local ids = shards.GetReadyShardIds(index)
    if not ids or not snapshot.HasWorldFile(index, snapshot.RollbackTarget(count)) then
        return refuse()
    end
    if #ids == 0 then
        return rollback(count)
    end

    serial = serial + 1
    local request = {
        id = tostring(index:GetSession())..":"..os.time()..":"..serial,
        session = index:GetSession(),
        count = count,
        target = snapshot.RollbackTarget(count),
        participants = table.concat(ids, ","),
        waiting = {},
    }
    index.world_index_rollback_pending = request
    request.timeout = TheWorld:DoStaticTaskInTime(SECONDARY_SHARD_WAIT_TIMEOUT, function()
        finish(index, request, false)
    end)
    for _, shardid in ipairs(ids) do
        request.waiting[shardid] = true
        shards.SendShardRPC(RPC_NAMESPACE, "CheckRollback", shardid, {
            id = request.id, target = request.target,
        })
    end
    return true
end

AddShardModRPCHandler(RPC_NAMESPACE, "CheckRollback", function(shardid, payload)
    if not TheWorld or not TheWorld.ismastersim or TheWorld.ismastershard or
        tostring(shardid) ~= tostring(SHARDID.MASTER) then
        return
    end
    local request = DecodeAndUnzipString(payload)
    if type(request) ~= "table" or type(request.id) ~= "string" or type(request.target) ~= "number" then
        return
    end
    TheWorld:DoStaticTaskInTime(0, function()
        local index = ShardGameIndex
        local approved = index ~= nil and not shards.IsRestartPending() and
            request.target < TheNet:GetCurrentSnapshot() and snapshot.CanRollbackTo(index, request.target) and
            snapshot.HasWorldFile(index, request.target)
        shards.SendRPCToMasterShard(RPC_NAMESPACE, "CheckRollbackReply", {
            id = request.id, approved = approved,
        })
    end)
end)

AddShardModRPCHandler(RPC_NAMESPACE, "CheckRollbackReply", function(shardid, payload)
    local index = ShardGameIndex
    local request = index and index.world_index_rollback_pending
    shardid = tostring(shardid)
    if not request or not TheWorld or not TheWorld.ismastershard or not request.waiting[shardid] then
        return
    end
    local reply = DecodeAndUnzipString(payload)
    if type(reply) ~= "table" or reply.id ~= request.id then
        return
    end
    request.waiting[shardid] = nil
    if reply.approved ~= true then
        finish(index, request, false)
    elseif next(request.waiting) == nil then
        TheWorld:DoStaticTaskInTime(0, function() finish(index, request, true) end)
    end
end)
