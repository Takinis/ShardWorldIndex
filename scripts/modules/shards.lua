local state_store = require("modules/state_store")
local transaction = require("modules/transaction")
local default_rpc_namespace = RPC_NAMESPACE
local wait_timeout = SECONDARY_SHARD_WAIT_TIMEOUT
local wait_poll_interval = SECONDARY_SHARD_WAIT_POLL_INTERVAL
local settle_delay = SECONDARY_SHARD_SETTLE_DELAY

    local request_serial = 0
    local pending_request = nil
    local retry_request = nil
    local prepared_requests = {}
    local restart_pending = false
    local finish_request
    local persist_pending_secondary_finalize
    local complete_pending_secondary_finalize
    local retry_pending_secondary_finalize

    -- A durable commit cannot be aborted. Keep the original caller suspended
    -- until every acknowledgement and the final local write have succeeded.
    local function schedule_pending_retry(request)
        prepared_requests[request.id] = nil
        retry_request = request
        TheWorld:DoStaticTaskInTime(5, function()
            if retry_request == request then
                retry_pending_secondary_finalize(ShardGameIndex)
            end
        end)
    end

    local function get_finalize_state(index, request_id)
        local function matches(state)
            local pending = state ~= nil and state.secondary_finalize_pending or nil
            return pending ~= nil and (request_id == nil or pending.request_id == request_id)
        end
        local current = index ~= nil and state_store.GetState(index) or nil
        if matches(current) then
            return current
        end
        for _, state in pairs(index ~= nil and index.world_index_states or {}) do
            if matches(state) then
                return state
            end
        end
    end

    local function get_durable_pending_request()
        local state = get_finalize_state(ShardGameIndex)
        return state ~= nil and state.secondary_finalize_pending or nil
    end

    local function is_master_shard()
        if Shard_IsMaster ~= nil then
            return Shard_IsMaster()
        end
        if TheShard ~= nil and TheShard.IsMaster ~= nil and TheShard:IsMaster() then
            return true
        end
        return TheNet ~= nil and TheShard ~= nil and
            TheNet:GetIsMasterSimulation() and
            (TheShard.IsSecondary == nil or not TheShard:IsSecondary())
    end

    local get_index_shard = state_store.GetIndexShard

    local function is_master_shard_id(shardid)
        return shardid == nil or shardid == "" or shardid == SHARDID.MASTER or shardid == "Master"
    end

    local function get_runtime_shard_id(index)
        local shardid = TheShard ~= nil and TheShard.GetShardId ~= nil and TheShard:GetShardId() or nil
        if shardid ~= nil and shardid ~= "" then
            return shardid
        end

        shardid = get_index_shard(index)
        return is_master_shard_id(shardid) and SHARDID.MASTER or shardid
    end

    local function force_local_players_to_master()
        if TheWorld == nil or not TheWorld.ismastersim or TheShard == nil or is_master_shard() then
            return
        end

        local players = {}
        for _, player in ipairs(AllPlayers) do
            table.insert(players, player)
        end

        for _, player in ipairs(players) do
            if player:IsValid() and player.userid ~= nil and player.userid ~= "" then
                TheWorld:PushEvent("ms_playerdespawnandmigrate",
                {
                    player = player,
                    portalid = nil,
                    worldid = SHARDID.MASTER,
                    x = 0,
                    y = 0,
                    z = 0,
                })
            end
        end
    end

    local function send_force_players_to_master_rpc(modname, rpcname, roster)
        if SendModRPCToShard == nil or GetShardModRPC == nil or ShardList == nil or TheShard == nil then
            return
        end

        local rpc = GetShardModRPC(modname, rpcname or "ForcePlayersToMaster")
        if rpc == nil then
            return
        end

        -- The replicated counts and client list may both lag behind. Every
        -- connected shard must report its departing users, even if empty.
        if roster then
            request_serial = request_serial + 1
            roster.id = tostring(os.time())..":"..tostring(request_serial)
            if modname ~= default_rpc_namespace or (rpcname and rpcname ~= "ForcePlayersToMaster") then
                roster.custom_rpc = rpc
                rpc = GetShardModRPC(default_rpc_namespace, "RequestMigrationRoster")
            end
        end
        local self_shard = TheShard:GetShardId()
        for shardid in pairs(ShardList) do
            if shardid ~= nil and shardid ~= self_shard and shardid ~= SHARDID.MASTER then
                if roster then
                    roster.waiting = roster.waiting or {}
                    roster.waiting[tostring(shardid)] = true
                    SendModRPCToShard(rpc, shardid, roster.id, roster.include_offline == true)
                else
                    SendModRPCToShard(rpc, shardid)
                end
            end
        end
    end

    local function handle_migrating_players(index, shardid, reply)
        local roster = index and index.world_index_players
        if not roster or not roster.waiting or not roster.waiting[tostring(shardid)] or
            type(reply) ~= "table" or reply.request_id ~= roster.id or type(reply.users) ~= "table" then
            return false
        end
        for _, userid in ipairs(reply.users) do
            if type(userid) ~= "string" or userid == "" then
                return false
            end
            roster.expected[userid] = true
        end
        if roster.include_offline and reply.offline then
            if type(reply.offline) ~= "table" then
                return false
            end
            roster.secondary_offline = roster.secondary_offline or {}
            for _, session in ipairs(reply.offline) do
                if type(session) ~= "table" or type(session.userid) ~= "string" or session.userid == "" or
                    type(session.data) ~= "string" then
                    return false
                end
                session.from_secondary = true
                table.insert(roster.secondary_offline, session)
            end
        end
        if roster.custom_rpc then
            TheWorld:DoStaticTaskInTime(0, function()
                if index.world_index_players == roster then
                    SendModRPCToShard(roster.custom_rpc, shardid)
                end
            end)
        end
        roster.waiting[tostring(shardid)] = nil
        if next(roster.waiting) == nil then
            roster.waiting = nil
        end
        return true
    end

    local function send_shard_rpc(modname, name, shardid, data)
        if SendModRPCToShard == nil or GetShardModRPC == nil then
            return
        end

        local rpc = GetShardModRPC(modname, name)
        if rpc == nil then
            return
        end

        local payload = data ~= nil and ZipAndEncodeString(data) or nil
        if payload ~= nil then
            SendModRPCToShard(rpc, shardid, payload)
        else
            SendModRPCToShard(rpc, shardid)
        end
    end

    local function get_secondary_shard_ids()
        local shardids = {}
        if ShardList == nil or TheShard == nil then
            return shardids
        end

        local self_shard = tostring(TheShard:GetShardId())
        local master_shard = tostring(SHARDID.MASTER)
        for shardid in pairs(ShardList) do
            shardid = shardid ~= nil and tostring(shardid) or nil
            if shardid ~= nil and shardid ~= self_shard and shardid ~= master_shard then
                table.insert(shardids, shardid)
            end
        end
        table.sort(shardids, function(a, b)
            return tostring(a) < tostring(b)
        end)
        return shardids
    end

    -- ShardList contains only READY shards. Keep the observed IDs across
    -- disconnects and restarts so a partial cluster cannot commit a switch.
    local function note_shard_connected(index, shardid, name)
        if index == nil or shardid == nil or not is_master_shard() then
            return
        end
        shardid = tostring(shardid)
        if is_master_shard_id(shardid) or shardid == tostring(TheShard:GetShardId()) then
            return
        end
        index.world_index_shards = index.world_index_shards or {}
        index.world_index_shards[shardid] = true
        require("modules/manifest").Mutate(index, function(data)
            data.shard_ids = data.shard_ids or {}
            local value = type(name) == "string" and name ~= "" and name or data.shard_ids[shardid] or true
            if data.shard_ids[shardid] == value then
                return false
            end
            data.shard_ids[shardid] = value
        end, function(saved)
            if not saved then
                print("[Shard World Index] Could not persist the connected shard list.")
            end
        end)
    end

    local function get_ready_shard_ids(index)
        local ids = get_secondary_shard_ids()
        local slots = rawget(_G, "ShardSaveGameIndex")
        local slot = index:GetSlot()
        if #ids == 0 and ((TheShard and TheShard:IsMaster()) or
            (slot and slot > 0 and slots and slots:IsSlotMultiLevel(slot))) then
            return nil
        end
        local ready = {}
        for _, id in ipairs(ids) do
            ready[id] = true
        end
        local data = index.world_index_manifest
        for id in pairs(data and data.shard_ids or {}) do
            if not ready[id] then
                return nil
            end
        end
        for id in pairs(index.world_index_shards or {}) do
            if not ready[id] then
                return nil
            end
        end
        return ids
    end

    local function send_request_rpc(request, rpc)
        for _, shardid in ipairs(request.shardids) do
            local prepared = request.prepared ~= nil and request.prepared[shardid] or nil
            SendModRPCToShard(rpc, shardid, ZipAndEncodeString({
                request_id = request.id,
                operation = request.operation,
                file_id = prepared ~= nil and prepared.file_id or nil,
            }))
        end
    end

    local function start_waiting_for_replies(request, phase, timeout, label)
        request.phase = phase
        request.waiting = {}
        for _, shardid in ipairs(request.shardids) do
            request.waiting[shardid] = true
        end
        pending_request = request
        request.timeout_task = TheWorld:DoStaticTaskInTime(timeout or wait_timeout, function()
            request.timeout_task = nil
            if pending_request ~= request then
                return
            end
            local missing = {}
            for shardid in pairs(request.waiting) do
                missing[#missing + 1] = tostring(shardid)
            end
            table.sort(missing)
            print("[Shard World Index] Timed out waiting for "..tostring(label)..
                " replies from shards: "..table.concat(missing, ", ")..".")
            finish_request(request, false)
        end)
    end

    local function send_secondary_world_index_abort(request)
        if request == nil or request.commit_decision_persisted then
            return
        end
        prepared_requests[request.id] = nil
        local rpc = GetShardModRPC(request.rpc_namespace or default_rpc_namespace, "AbortSecondaryWorldIndex")
        if rpc == nil then
            return
        end
        send_request_rpc(request, rpc)
    end

    local function send_secondary_world_index_finalize(request, timeout)
        local rpc = GetShardModRPC(request.rpc_namespace or default_rpc_namespace, "FinalizeSecondaryWorldIndex")
        if rpc == nil then
            return false
        end

        start_waiting_for_replies(request, "finalize", timeout, "finalize")
        send_request_rpc(request, rpc)
        return true
    end

    local function send_secondary_world_index_commit(request, timeout)
        local rpc = GetShardModRPC(request.rpc_namespace or default_rpc_namespace, "CommitSecondaryWorldIndex")
        if rpc == nil then
            return false
        end

        start_waiting_for_replies(request, "commit", timeout, "commit")
        send_request_rpc(request, rpc)
        return true
    end

    finish_request = function(request, success)
        if pending_request ~= request then
            return
        end

        pending_request = nil
        if request.timeout_task ~= nil then
            request.timeout_task:Cancel()
            request.timeout_task = nil
        end
        if not success and request.commit_decision_persisted then
            print("[Shard World Index] Retrying "..request.phase.." after incomplete acknowledgements.")
            schedule_pending_retry(request)
            return
        end

        -- Also hold the request between RPC phases and during the final write.
        prepared_requests[request.id] = request
        if request.phase == "finalize" then
            complete_pending_secondary_finalize(ShardGameIndex, request.id, function(saved)
                if not saved then
                    schedule_pending_retry(request)
                    return
                end
                prepared_requests[request.id] = nil
                request.cb(true, request)
            end)
            return
        end

        local function finish()
            if not success then
                send_secondary_world_index_abort(request)
                request.cb(false)
            elseif request.phase == "commit" then
                if not send_secondary_world_index_finalize(request, request.timeout) then
                    schedule_pending_retry(request)
                end
            else
                request.cb(true, request)
            end
        end
        if TheWorld ~= nil then
            TheWorld:DoStaticTaskInTime(0, finish)
        else
            finish()
        end
    end

    -- Dedicated secondary indexes have no directory name at load time. Resolve
    -- explicit routing on Master while both the ID and name are available.
    local function resolve_shard_targets(index, target, ids)
        local level = type(target) == "table" and (target.level or target)
        if type(level) ~= "table" or type(level.shards) ~= "table" then
            return nil
        end
        local manifest = index.world_index_manifest
        local names = manifest and manifest.shard_ids or {}
        local connected = Shard_GetConnectedShards and Shard_GetConnectedShards() or {}
        local result = {}
        for _, id in ipairs(ids) do
            local name = connected[id] and connected[id].shard_name or names[id]
            local preset = level.shards[id] or level.shards[tonumber(id)] or
                (type(name) == "string" and (level.shards[name] or level.shards[string.lower(name)])) or
                level.shards.secondary or level.shards.default or level.secondary
            if not preset then
                print("[Shard World Index] Missing destination for shard "..id..".")
                return false
            end
            local selected = deepcopy_safe(target)
            selected.level = { secondary = preset }
            result[id] = selected
        end
        return result
    end

    local function request_secondary_world_index(name, data, cb, timeout, rpc_namespace)
        cb = cb or noop
        if not is_master_shard() or not ShardGameIndex or SendModRPCToShard == nil or GetShardModRPC == nil or TheWorld == nil then
            print("[Shard World Index] Cannot request secondary WorldIndex preparation from this shard.")
            cb(false)
            return false
        end
        if pending_request ~= nil or next(prepared_requests) ~= nil or get_durable_pending_request() ~= nil then
            print("[Shard World Index] Another secondary WorldIndex request is still pending.")
            cb(false)
            return false
        end

        local shardids = get_ready_shard_ids(ShardGameIndex)
        if shardids == nil then
            cb(false)
            return false
        end
        if #shardids == 0 then
            cb(true, nil)
            return true
        end

        rpc_namespace = rpc_namespace or default_rpc_namespace
        local rpc = GetShardModRPC(rpc_namespace, name)
        if rpc == nil then
            print("[Shard World Index] Missing shard RPC for "..tostring(name)..".")
            cb(false)
            return false
        end

        request_serial = request_serial + 1
        local request_id = table.concat({ tostring(TheShard:GetShardId()), tostring(os.time()), tostring(request_serial) }, ":")
        local payload_data = deepcopy_safe(data) or {}
        payload_data.request_id = request_id
        payload_data.coordinator_namespace = rpc_namespace
        local targets = resolve_shard_targets(ShardGameIndex, payload_data.target, shardids)
        if targets == false then
            cb(false)
            return false
        end

        local request =
        {
            id = request_id,
            operation = name,
            rpc_namespace = rpc_namespace,
            shardids = shardids,
            prepared = {},
            cb = cb,
            timeout = timeout,
        }
        start_waiting_for_replies(request, "prepare", timeout, name)

        local payload = not targets and ZipAndEncodeString(payload_data)
        for _, shardid in ipairs(shardids) do
            if targets then
                local data_for_shard = deepcopy_safe(payload_data)
                data_for_shard.target = targets[shardid]
                payload = ZipAndEncodeString(data_for_shard)
            end
            print("[Shard World Index] Requesting "..tostring(name).." from shard "..tostring(shardid).." ("..request_id..").")
            SendModRPCToShard(rpc, shardid, payload)
        end
        return true
    end

    local function commit_secondary_world_index_request(request, cb, timeout)
        cb = cb or noop
        if request == nil then
            cb(true)
            return true
        end
        if prepared_requests[request.id] ~= request or pending_request ~= nil then
            cb(false)
            return false
        end

        local rpc = GetShardModRPC(request.rpc_namespace or default_rpc_namespace, "CommitSecondaryWorldIndex")
        if rpc == nil then
            send_secondary_world_index_abort(request)
            cb(false)
            return false
        end

        pending_request = request
        request.phase = "persist_commit"
        request.cb = cb
        request.timeout = timeout
        persist_pending_secondary_finalize(ShardGameIndex, request, function(saved)
            if pending_request == request then
                pending_request = nil
            end
            if not saved then
                send_secondary_world_index_abort(request)
                cb(false)
                return
            end
            request.commit_decision_persisted = true
            if not send_secondary_world_index_commit(request, timeout) then
                schedule_pending_retry(request)
            end
        end)
        return true
    end

    local function abort_secondary_world_index_request(request)
        if request == nil or request.commit_decision_persisted or request.phase == "persist_commit" then
            return
        end
        if pending_request == request then
            pending_request = nil
            if request.timeout_task ~= nil then
                request.timeout_task:Cancel()
                request.timeout_task = nil
            end
        end
        send_secondary_world_index_abort(request)
    end

    local function handle_secondary_world_index_reply(shardid, data)
        local request = pending_request
        shardid = shardid ~= nil and tostring(shardid) or nil
        if request == nil or type(data) ~= "table" or data.request_id ~= request.id or
            data.operation ~= request.operation or data.phase ~= request.phase or request.waiting[shardid] ~= true then
            return false
        end

        if data.success ~= true then
            print("[Shard World Index] Shard "..tostring(shardid).." failed during "..tostring(request.phase)..
                " for "..tostring(request.operation)..".")
            finish_request(request, false)
            return true
        end

        request.waiting[shardid] = nil
        if request.phase == "prepare" then
            request.prepared[shardid] = { file_id = data.file_id }
        end
        print("[Shard World Index] Shard "..tostring(shardid).." completed "..tostring(request.phase)..
            " for "..tostring(request.operation).." ("..request.id..").")
        if next(request.waiting) == nil then
            finish_request(request, true)
        end
        return true
    end

    persist_pending_secondary_finalize = function(index, request, cb)
        cb = cb or noop
        if index == nil or request == nil then
            cb(false)
            return
        end

        local state = state_store.GetState(index)
        if state == nil then
            cb(false)
            return
        end

        local previous_pending = deepcopy_safe(state.secondary_finalize_pending)
        local previous_transaction = deepcopy_safe(state.transaction)
        local previous_epoch = state.transaction_epoch
        local previous_revision = state.revision
        local previous_updated_at = state.updated_at
        state.secondary_finalize_pending =
        {
            request_id = request.id,
            operation = request.operation,
            status = "commit",
            rpc_namespace = request.rpc_namespace,
            shardids = deepcopy_safe(request.shardids),
            prepared = deepcopy_safe(request.prepared),
            timeout = request.timeout,
            file_id = state.file_id,
            updated_at = os.time(),
        }
        transaction.SetPhase(state, "finalize_pending")
        local function done(saved)
            if not saved then
                state.secondary_finalize_pending = previous_pending
                state.transaction = previous_transaction
                state.transaction_epoch = previous_epoch
                state.revision = previous_revision
                state.updated_at = previous_updated_at
            end
            cb(saved == true)
        end
        state_store.WriteSidecar(index, state, function(saved)
            if not saved then
                done(false)
                return
            end
            require("modules/transition_undo").Commit(index, done)
        end, state.file_id)
    end

    complete_pending_secondary_finalize = function(index, request_id, cb)
        cb = cb or noop
        local state = get_finalize_state(index, request_id)
        local pending = state ~= nil and state.secondary_finalize_pending or nil
        if pending == nil or pending.request_id ~= request_id then
            cb(false)
            return
        end

        state.secondary_finalize_pending = nil
        transaction.SetPhase(state, "finalized")
        state_store.WriteSidecar(index, state, function(saved)
            if not saved then
                state.secondary_finalize_pending = pending
                transaction.SetPhase(state, "finalize_pending")
            end
            cb(saved == true)
        end, state.file_id)
    end

    retry_pending_secondary_finalize = function(index)
        if index == nil or TheWorld == nil or not is_master_shard() or
            index.world_index_load_failed or index.world_index_undo or
            pending_request ~= nil or next(prepared_requests) ~= nil then
            return false
        end

        local state = get_finalize_state(index)
        local pending = state ~= nil and state.secondary_finalize_pending or nil
        if pending == nil or type(pending.request_id) ~= "string" or pending.request_id == "" then
            return false
        end

        local request = retry_request or
        {
            id = pending.request_id,
            operation = pending.operation,
            rpc_namespace = pending.rpc_namespace or default_rpc_namespace,
            phase = "finalize",
            shardids = deepcopy_safe(pending.shardids) or {},
            prepared = deepcopy_safe(pending.prepared) or {},
            timeout = pending.timeout,
            cb = function(success)
                if success and state.secondary_finalize_pending == nil and
                    state.deferred_return == true and state.secondary_transition == nil then
                    require("modules/world_switch").FinalizeDeferredReturn(index, state, noop)
                end
            end,
            commit_decision_persisted = true,
        }
        if request.id ~= pending.request_id or #request.shardids == 0 then
            return false
        end
        retry_request = nil
        prepared_requests[request.id] = request
        local sent = send_secondary_world_index_commit(request, request.timeout)
        if not sent then
            schedule_pending_retry(request)
        end
        return sent
    end

    local function send_rpc_to_master_shard(modname, name, data)
        send_shard_rpc(modname, name, SHARDID.MASTER, data)
    end

    -- Only the coordinator can distinguish an abandoned prepare from one
    -- whose commit decision survived a disconnect. Never infer abort locally.
    local function check_prepared_decision(index)
        if index == nil or index.world_index_load_failed or TheWorld == nil or not TheWorld.ismastersim or
            is_master_shard() or index.world_index_decision_task ~= nil then
            return
        end
        for file_id, state in pairs(index.world_index_states or {}) do
            local txn = state.secondary_transition
            if txn ~= nil and txn.status == "prepared" then
                index.world_index_decision_task = TheWorld:DoStaticTaskInTime(5, function()
                    index.world_index_decision_task = nil
                    local current = state_store.GetState(index, file_id)
                    local pending = current and current.secondary_transition
                    if pending and pending.status == "prepared" and pending.request_id == txn.request_id then
                        send_rpc_to_master_shard(default_rpc_namespace, "CheckSecondaryWorldIndexDecision", {
                            request_id = txn.request_id,
                            operation = txn.operation,
                            file_id = file_id,
                            rpc_namespace = txn.opts and txn.opts.coordinator_namespace,
                        })
                    end
                    check_prepared_decision(index)
                end)
                return
            end
        end
    end

    local function resolve_prepared_decision(index, shardid, query)
        if index == nil or index.world_index_load_failed or index.world_index_undo or
            not is_master_shard() or type(query) ~= "table" or type(query.request_id) ~= "string" or
            type(query.file_id) ~= "string" or type(query.operation) ~= "string" then
            return
        end
        local id = query.request_id
        if prepared_requests[id] or (pending_request and pending_request.id == id) then
            return
        end
        if get_finalize_state(index, id) then
            retry_pending_secondary_finalize(index)
            return
        end
        local namespace = query.rpc_namespace or default_rpc_namespace
        if namespace ~= default_rpc_namespace and not (SHARD_MOD_RPC and SHARD_MOD_RPC[namespace]) then
            return
        end
        send_shard_rpc(namespace, "AbortSecondaryWorldIndex", shardid, query)
    end

    local function get_secondary_shard_player_counts()
        if TheWorld == nil or TheShard == nil or TheShard.GetSecondaryShardPlayerCounts == nil or not is_master_shard() then
            return 0, 0
        end

        local secondary_players, secondary_ghosts = TheShard:GetSecondaryShardPlayerCounts(USERFLAGS.IS_GHOST)
        return secondary_players or 0, secondary_ghosts or 0
    end

    local function get_secondary_shard_player_count()
        local secondary_players = get_secondary_shard_player_counts()
        return secondary_players
    end

    -- Empty standalone dedicated servers can suspend both schedulers. There
    -- are no remote migrations or outgoing shard replies to drain here.
    local function is_empty_standalone()
        return TheNet:IsDedicated() and #AllPlayers == 0 and TheShard and
            not TheShard:IsSecondary() and not TheShard:IsMaster() and not next(ShardList or {})
    end

    local function wait_for_secondary_shard_players_empty(cb, timeout, poll_interval, arrived)
        cb = cb or noop

        if TheWorld == nil or TheShard == nil or TheShard.GetSecondaryShardPlayerCounts == nil or
            not is_master_shard() or is_empty_standalone() then
            cb(not arrived or arrived())
            return
        end

        timeout = timeout or wait_timeout
        poll_interval = poll_interval or wait_poll_interval

        local started_at = GetStaticTime()
        local function poll(settled)
            local secondary_players = get_secondary_shard_player_counts()
            if secondary_players <= 0 and not settled then
                TheWorld:DoStaticTaskInTime(settle_delay, function() poll(true) end)
                return
            end
            if secondary_players <= 0 and (not arrived or arrived()) then
                cb(true)
                return
            end

            if GetStaticTime() - started_at >= timeout then
                print("[Shard World Index] Timed out waiting for secondary shard players to return to master. Remaining secondary players: "..tostring(secondary_players))
                cb(false)
                return
            end

            TheWorld:DoStaticTaskInTime(poll_interval, function() poll(secondary_players <= 0) end)
        end

        poll()
    end

    local function restart_current_slot(index, extra_params)
        local params = extra_params or {}
        params.reset_action = RESET_ACTION.LOAD_SLOT
        params.save_slot = index:GetSlot()
        StartNextInstance(params)
    end

    local function restart_current_slot_after_shard_rpc(index, extra_params)
        if restart_pending then
            return false
        end
        restart_pending = true

        if TheWorld ~= nil and not is_empty_standalone() then
            TheWorld:DoStaticTaskInTime(settle_delay, function()
                restart_current_slot(index, extra_params)
            end)
        else
            restart_current_slot(index, extra_params)
        end
        return true
    end

    return
    {
        IsMasterShard = is_master_shard,
        GetIndexShard = get_index_shard,
        GetRuntimeShardId = get_runtime_shard_id,
        ForceLocalPlayersToMaster = force_local_players_to_master,
        SendForcePlayersToMasterRPC = send_force_players_to_master_rpc,
        HandleMigratingPlayers = handle_migrating_players,
        SendShardRPC = send_shard_rpc,
        RequestSecondaryWorldIndex = request_secondary_world_index,
        GetSecondaryShardIds = get_secondary_shard_ids,
        GetReadyShardIds = get_ready_shard_ids,
        NoteShardConnected = note_shard_connected,
        IsRestartPending = function() return restart_pending end,
        CommitSecondaryWorldIndex = commit_secondary_world_index_request,
        AbortSecondaryWorldIndex = abort_secondary_world_index_request,
        IsSecondaryWorldIndexRequestPending = function()
            return pending_request ~= nil or next(prepared_requests) ~= nil or
                get_durable_pending_request() ~= nil
        end,
        HandleSecondaryWorldIndexReply = handle_secondary_world_index_reply,
        PersistPendingSecondaryFinalize = persist_pending_secondary_finalize,
        CompletePendingSecondaryFinalize = complete_pending_secondary_finalize,
        RetryPendingSecondaryFinalize = retry_pending_secondary_finalize,
        CheckPreparedDecision = check_prepared_decision,
        ResolvePreparedDecision = resolve_prepared_decision,
        SendRPCToMasterShard = send_rpc_to_master_shard,
        GetSecondaryShardPlayerCount = get_secondary_shard_player_count,
        WaitForSecondaryShardPlayersEmpty = wait_for_secondary_shard_players_empty,
        RestartCurrentSlotAfterShardRPC = restart_current_slot_after_shard_rpc,
    }
