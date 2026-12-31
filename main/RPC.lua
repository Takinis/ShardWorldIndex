local AddModRPCHandler = AddModRPCHandler
local AddClientModRPCHandler = AddClientModRPCHandler
local AddShardModRPCHandler = AddShardModRPCHandler
GLOBAL.setfenv(1, GLOBAL)

local shards = require("modules/shards")
local secondary_operation = nil
local forwarded_requests = {}

local function is_master_shard_id(shardid)
    if shardid == nil then
        return false
    end
    shardid = tostring(shardid)
    return shardid == tostring(SHARDID.MASTER) or shardid == "Master"
end

local function is_master_shard_runtime()
    return ShardWorldIndex ~= nil and ShardWorldIndex:IsMasterShard()
end

local function is_secondary_request_from_master(shardid)
    return not is_master_shard_runtime() and is_master_shard_id(shardid)
end

local function is_master_request_from_secondary(shardid)
    return is_master_shard_runtime() and shardid ~= nil and not is_master_shard_id(shardid)
end

local function decode_shard_payload(data)
    if data == nil then
        return {}
    end
    data = DecodeAndUnzipString(data)
    return type(data) == "table" and data or {}
end

local function get_world_index()
    return ShardGameIndex ~= nil and ShardGameIndex.worldindex or nil
end

-- The advertised world settings can still describe the previous session.
AddShardModRPCHandler(RPC_NAMESPACE, "CheckIslandDimension", function(shardid, session)
    if not is_secondary_request_from_master(shardid) or type(session) ~= "string" or not TheWorld or
        not rawget(_G, "GetWorldType") then
        return
    end
    TheWorld:DoStaticTaskInTime(0, function()
        shards.SendRPCToMasterShard(RPC_NAMESPACE, "IslandDimensionReady", {
            session = session, dimension = GetWorldType(),
        })
    end)
end)

AddShardModRPCHandler(RPC_NAMESPACE, "IslandDimensionReady", function(shardid, payload)
    shardid = tostring(shardid)
    if not is_master_request_from_secondary(shardid) or not TheWorld or
        not Shard_IsWorldAvailable(shardid) or not rawget(_G, "Shard_UpdateDimensionalState") then
        return
    end
    local response = decode_shard_payload(payload)
    local dimension = response.dimension
    if response.session == TheWorld.meta.session_identifier and
        ((TheWorld:HasTag("island") and dimension == CONSTANT_DIMENSIONS.VOLCANOWORLD) or
        (TheWorld:HasTag("forest") and dimension == CONSTANT_DIMENSIONS.CAVE)) then
        local linked = Shard_GetConnectedDimensions()[dimension]
        if linked == shardid or not linked or not Shard_IsWorldAvailable(linked) then
            Shard_UpdateDimensionalState(dimension, shardid)
        end
    end
end)

local function get_runtime_session_id()
    local session_id = TheWorld ~= nil and TheWorld.meta ~= nil and
        TheWorld.meta.session_identifier or nil
    return type(session_id) == "string" and session_id ~= "" and session_id or nil
end

local function get_restart_params(operation)
    local transition = operation == "BeginSecondaryWorldIndex" and "secondary_begin" or
        operation == "AdvanceSecondaryWorldIndex" and "secondary_advance" or "secondary_return"
    return { world_index_transition = transition }
end

local function restart_secondary_transition(worldindex, operation)
    worldindex:RestartCurrentSlotAfterShardRPC(get_restart_params(operation))
end

local function begin_secondary_operation(request_id, phase)
    if type(request_id) ~= "string" or request_id == "" then
        return nil
    end

    if secondary_operation == nil then
        secondary_operation =
        {
            request_id = request_id,
        }
    elseif secondary_operation.request_id ~= request_id or secondary_operation.running then
        return nil
    end

    secondary_operation.phase = phase
    secondary_operation.running = true
    return secondary_operation
end

local function finish_secondary_operation(operation, retain)
    if secondary_operation ~= operation then
        return
    end

    operation.running = false
    if not retain then
        secondary_operation = nil
    end
end

local function reply(worldindex, shardid, opts, operation, phase, success, file_id)
    if type(opts.request_id) ~= "string" or opts.request_id == "" then
        return
    end

    local function send_reply()
        worldindex:SendShardRPC(RPC_NAMESPACE, "SecondaryWorldIndexReply", shardid,
        {
            request_id = opts.request_id,
            operation = operation,
            phase = phase,
            success = success == true,
            file_id = file_id,
        })
    end

    if TheWorld ~= nil then
        TheWorld:DoStaticTaskInTime(0, send_reply)
    else
        send_reply()
    end
end

local function report_migration_roster(shardid, request_id, include_offline)
    if not is_secondary_request_from_master(shardid) or type(request_id) ~= "string" then
        return
    end
    local users = {}
    for _, player in ipairs(AllPlayers) do
        if player.userid and player.userid ~= "" then
            users[#users + 1] = player.userid
        end
    end
    local sessions = include_offline and TheWorld.components.swi_playersessions
    local offline = sessions and sessions:GetOffline()
    TheWorld:DoStaticTaskInTime(0, function()
        ShardWorldIndex:SendShardRPC(RPC_NAMESPACE, "MigratingPlayers", shardid,
            { request_id = request_id, users = users, offline = offline })
    end)
end

AddShardModRPCHandler(RPC_NAMESPACE, "RequestMigrationRoster", report_migration_roster)

AddShardModRPCHandler(RPC_NAMESPACE, "ForcePlayersToMaster", function(shardid, request_id, include_offline)
    if is_secondary_request_from_master(shardid) then
        report_migration_roster(shardid, request_id, include_offline)
        ShardWorldIndex:ForceLocalPlayersToMaster()
    end
end)

AddShardModRPCHandler(RPC_NAMESPACE, "MigratingPlayers", function(shardid, data)
    if is_master_request_from_secondary(shardid) then
        shards.HandleMigratingPlayers(ShardGameIndex, shardid, decode_shard_payload(data))
    end
end)

AddShardModRPCHandler(RPC_NAMESPACE, "ForwardWorldIndexTransition", function(shardid, data)
    if not is_master_request_from_secondary(shardid) then
        return
    end

    local worldindex = get_world_index()
    if worldindex == nil then
        return
    end

    local request = decode_shard_payload(data)
    if type(request.request_id) ~= "string" or request.request_id == "" or
        type(request.operation) ~= "string" or request.operation == "" or
        type(request.opts) ~= "table" then
        return
    end
    local existing = forwarded_requests[request.request_id]
    if existing ~= nil then
        if existing.completed then
            local function send_cached_reply()
                worldindex:SendShardRPC(RPC_NAMESPACE, "ForwardWorldIndexTransitionReply", shardid,
                {
                    request_id = request.request_id,
                    success = existing.success == true,
                })
            end
            if TheWorld ~= nil then
                TheWorld:DoStaticTaskInTime(0, send_cached_reply)
            else
                send_cached_reply()
            end
        end
        return
    end
    local request_state = {}
    forwarded_requests[request.request_id] = request_state

    local replied = false
    local function reply_forwarded(success)
        if replied then
            return
        end
        replied = true
        request_state.completed = true
        request_state.success = success == true
        local function send_reply()
            worldindex:SendShardRPC(RPC_NAMESPACE, "ForwardWorldIndexTransitionReply", shardid,
            {
                request_id = request.request_id,
                success = success == true,
            })
        end
        if TheWorld ~= nil then
            TheWorld:DoStaticTaskInTime(0, send_reply)
            TheWorld:DoStaticTaskInTime(FORWARDED_TRANSITION_TIMEOUT, function()
                if forwarded_requests[request.request_id] == request_state then
                    forwarded_requests[request.request_id] = nil
                end
            end)
        else
            send_reply()
            forwarded_requests[request.request_id] = nil
        end
    end

    local function execute_forwarded()
        if not worldindex:ExecuteForwardedTransition(request.operation, request.opts, reply_forwarded) then
            reply_forwarded(false)
        end
    end
    if TheWorld ~= nil then
        TheWorld:DoStaticTaskInTime(0, execute_forwarded)
    else
        execute_forwarded()
    end
end)

AddShardModRPCHandler(RPC_NAMESPACE, "ForwardWorldIndexTransitionReply", function(shardid, data)
    if not is_secondary_request_from_master(shardid) then
        return
    end
    local worldindex = get_world_index()
    if worldindex ~= nil then
        worldindex:HandleForwardedTransitionReply(decode_shard_payload(data))
    end
end)

local function add_prepare_handler(operation)
    AddShardModRPCHandler(RPC_NAMESPACE, operation, function(shardid, data)
        if not is_secondary_request_from_master(shardid) then
            return
        end

        local worldindex = get_world_index()
        if worldindex == nil then
            return
        end

        local opts = decode_shard_payload(data)
        local secondary = begin_secondary_operation(opts.request_id, "prepare")
        if secondary == nil then
            reply(worldindex, shardid, opts, operation, "prepare", false)
            return
        end

        worldindex:PrepareSecondaryTransition(operation, opts, function(success, file_id)
            reply(worldindex, shardid, opts, operation, "prepare", success, file_id)
            finish_secondary_operation(secondary, success == true)
        end)
    end)
end

add_prepare_handler("BeginSecondaryWorldIndex")
add_prepare_handler("AdvanceSecondaryWorldIndex")
add_prepare_handler("ReturnSecondaryWorldIndex")

AddShardModRPCHandler(RPC_NAMESPACE, "SecondaryWorldIndexReply", function(shardid, data)
    if not is_master_request_from_secondary(shardid) then
        return
    end

    local worldindex = get_world_index()
    if worldindex ~= nil then
        worldindex:HandleSecondaryWorldIndexReply(shardid, decode_shard_payload(data))
    end
end)

AddShardModRPCHandler(RPC_NAMESPACE, "CheckSecondaryWorldIndexDecision", function(shardid, data)
    if not is_master_request_from_secondary(shardid) or TheWorld == nil then
        return
    end
    local query = decode_shard_payload(data)
    TheWorld:DoStaticTaskInTime(0, function()
        shards.ResolvePreparedDecision(ShardGameIndex, shardid, query)
    end)
end)

AddShardModRPCHandler(RPC_NAMESPACE, "CommitSecondaryWorldIndex", function(shardid, data)
    if not is_secondary_request_from_master(shardid) then
        return
    end

    local worldindex = get_world_index()
    if worldindex == nil then
        return
    end

    local opts = decode_shard_payload(data)
    local secondary = begin_secondary_operation(opts.request_id, "commit")
    if secondary == nil then
        reply(worldindex, shardid, opts, opts.operation, "commit", false)
        return
    end

    worldindex:CommitPreparedSecondaryTransition(opts.request_id, opts.file_id, function(success, file_id)
        reply(worldindex, shardid, opts, opts.operation, "commit", success, file_id)
        finish_secondary_operation(secondary, success == true)
    end)
end)

AddShardModRPCHandler(RPC_NAMESPACE, "AbortSecondaryWorldIndex", function(shardid, data)
    if not is_secondary_request_from_master(shardid) then
        return
    end

    local worldindex = get_world_index()
    if worldindex == nil then
        return
    end

    local opts = decode_shard_payload(data)
    local abort_transition
    abort_transition = function()
        if secondary_operation ~= nil then
            if secondary_operation.request_id ~= opts.request_id then
                return
            end
            if not secondary_operation.running then
                secondary_operation = nil
            else
                if TheWorld ~= nil then
                    TheWorld:DoStaticTaskInTime(0, abort_transition)
                end
                return
            end
        end

        local secondary = begin_secondary_operation(opts.request_id, "abort")
        if secondary == nil then
            return
        end

        worldindex:AbortPreparedSecondaryTransition(opts.request_id, opts.file_id, function(success)
            if not success then
                finish_secondary_operation(secondary, true)
                shards.CheckPreparedDecision(ShardGameIndex)
                return
            end

            local running_session_id = get_runtime_session_id()
            local indexed_session_id = ShardGameIndex ~= nil and ShardGameIndex:GetSession() or nil
            local restart_required = running_session_id ~= nil and indexed_session_id ~= nil and
                running_session_id ~= indexed_session_id
            if restart_required then
                restart_secondary_transition(worldindex, opts.operation)
            end
            finish_secondary_operation(secondary, false)
        end)
    end
    abort_transition()
end)

AddShardModRPCHandler(RPC_NAMESPACE, "FinalizeSecondaryWorldIndex", function(shardid, data)
    if not is_secondary_request_from_master(shardid) then
        return
    end

    local worldindex = get_world_index()
    if worldindex == nil then
        return
    end

    local opts = decode_shard_payload(data)
    local secondary = begin_secondary_operation(opts.request_id, "finalize")
    if secondary == nil then
        return
    end

    worldindex:FinalizeSecondaryTransition(opts.request_id, opts.file_id, function(success, committed)
        reply(worldindex, shardid, opts, opts.operation, "finalize", success == true, opts.file_id)
        if success and committed then
            restart_secondary_transition(worldindex, opts.operation)
            finish_secondary_operation(secondary, false)
        else
            finish_secondary_operation(secondary, not success)
        end
    end)
end)

AddModRPCHandler(RPC_NAMESPACE, "PorklandEntranceTravel", function(player, guid, target)
    if player == nil or not player:IsValid() or type(guid) ~= "number" or
        (target ~= "forest" and target ~= "shipwrecked" and target ~= "porkland") then
        return
    end

    local inst = Ents[guid]
    if inst ~= nil and inst:IsValid() and inst.prefab == "porkland_entrance" and
        inst.TravelToWorld ~= nil then
        inst:TravelToWorld(player, target)
    end
end)

AddClientModRPCHandler(RPC_NAMESPACE, "WorldSwitchDenied", function(message)
    if ThePlayer ~= nil and ThePlayer.components.talker ~= nil then
        ThePlayer.components.talker:Say(message or STRINGS.UI.TELEPORTFAIL or "World switching is unavailable.")
    end
end)

local PopupDialogScreen = require("screens/redux/popupdialog")
AddClientModRPCHandler(RPC_NAMESPACE, "PorklandEntranceDialog", function(guid, porkland, shipwrecked, forest)
    if type(guid) ~= "number" then
        return
    end

    local available = { porkland = porkland, shipwrecked = shipwrecked, forest = forest }
    local labels =
    {
        forest = STRINGS.UI.PORKLAND_ENTRANCE.FOREST,
        shipwrecked = STRINGS.UI.PORKLAND_ENTRANCE.SHIPWRECKED,
        porkland = STRINGS.UI.PORKLAND_ENTRANCE.PORKLAND,
    }
    local buttons = {}
    for _, target in ipairs({ "porkland", "shipwrecked", "forest" }) do
        if available[target] then
            local destination = target
            table.insert(buttons,
            {
                text = labels[destination],
                cb = function()
                    TheFrontEnd:PopScreen()
                    SendModRPCToServer(GetModRPC(RPC_NAMESPACE, "PorklandEntranceTravel"), guid, destination)
                end,
            })
        end
    end
    table.insert(buttons,
    {
        text = STRINGS.UI.PORKLAND_ENTRANCE.CANCEL,
        cb = function()
            TheFrontEnd:PopScreen()
        end,
    })

    TheFrontEnd:PushScreen(PopupDialogScreen(
        STRINGS.UI.PORKLAND_ENTRANCE.TITLE,
        STRINGS.UI.PORKLAND_ENTRANCE.BODY,
        buttons,
        nil,
        "big",
        "dark_wide"
    ))
end)

AddModRPCHandler(RPC_NAMESPACE, "CloseWorthySelection", function(player, id)
    if not player or player ~= ThePlayer or type(id) ~= "number" then
        return
    end
    local inst = player.ia_currently_interacted_worthy
    local portal = inst and inst.components.worthyportal
    if portal and portal.CloseWorldIndexSelection then
        portal:CloseWorldIndexSelection(player, id)
    end
end)
