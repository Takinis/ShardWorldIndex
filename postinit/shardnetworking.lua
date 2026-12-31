local SWI = env
GLOBAL.setfenv(1, GLOBAL)

local shards = require("modules/shards")
local pending_checks = {}

local function check_dimension(shardid)
    local world = TheWorld
    if not world or not world.swi_islandadventures or not world.ismastershard or pending_checks[shardid] then
        return
    end
    pending_checks[shardid] = true
    world:DoStaticTaskInTime(0, function()
        pending_checks[shardid] = nil
        if Shard_IsWorldAvailable(shardid) then
            local rpc = GetShardModRPC(RPC_NAMESPACE, "CheckIslandDimension")
            SendModRPCToShard(rpc, shardid, world.meta.session_identifier)
        end
    end)
end

local _Shard_OnShardConnected = rawget(_G, "Shard_OnShardConnected")
if type(_Shard_OnShardConnected) == "function" then
    function Shard_OnShardConnected(world_id, tags, world_data, shard_name, ...)
        _Shard_OnShardConnected(world_id, tags, world_data, shard_name, ...)
        if not shards.IsMasterShard() or TheWorld == nil then
            return
        end
        check_dimension(world_id)
        shards.NoteShardConnected(ShardGameIndex, world_id, shard_name)
        TheWorld:DoStaticTaskInTime(0, function()
            if ShardGameIndex ~= nil and ShardGameIndex.worldindex ~= nil then
                shards.RetryPendingSecondaryFinalize(ShardGameIndex)
            end
        end)
    end
end

function SWI.CheckConnectedDimensions()
    if TheWorld and TheWorld.swi_islandadventures and TheWorld.ismastershard then
        for id in pairs(ShardList) do
            check_dimension(id)
        end
    end
end
