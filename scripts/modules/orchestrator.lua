return function(Class)
    local players = require("modules/players")
    local shards = require("modules/shards")
    local state_store = require("modules/state_store")
    local target_commit = require("modules/target_commit")
    local transition = require("modules/transition")
    local undo = require("modules/transition_undo")
    local world = require("modules/world")
    local world_switch = require("modules/world_switch")

    local function build_secondary_opts(opts, state, include_fallback)
        local secondary_opts =
        {
            kind = state ~= nil and state.kind or opts.kind,
            reason = opts.reason,
            target = opts.target or opts.world or opts.level or opts.current_preset,
            file_id = opts.file_id,
            reuse_existing = opts.reuse_existing,
            keep_session = opts.keep_session,
            collect_player_sessions = false,
        }
        if include_fallback then
            secondary_opts.fallback_player_sessions = false
        end
        return secondary_opts
    end

    local function save_before_transition(index, opts, next_step, cb)
        if TheWorld ~= nil and TheWorld.ismastersim then
            local roster = players.BeginTransition(index)
            roster.include_offline = opts.include_offline
            if opts.force_players_to_master and opts.force_players_to_master_modname ~= nil then
                shards.SendForcePlayersToMasterRPC(
                    opts.force_players_to_master_modname,
                    opts.force_players_to_master_rpcname,
                    roster
                )
            end
            shards.WaitForSecondaryShardPlayersEmpty(function(players_ready)
                if players_ready then
                    players.LockTransitionPlayers(index)
                    if opts.save_current == false then
                        players.SavePlayers()
                        next_step()
                    else
                        index:SaveCurrent(function(success)
                            if success == false then
                                cb(false, "save")
                            else
                                next_step()
                            end
                        end)
                    end
                elseif opts.save_current_on_wait_failure then
                    index:SaveCurrent(function()
                        cb(false, "save")
                    end)
                else
                    cb(false, "save")
                end
            end, opts.secondary_shard_wait_timeout, opts.secondary_shard_wait_poll_interval, function()
                return players.ValidateTransitionPlayers(index)
            end)
            return
        end

        players.SavePlayers()
        next_step()
    end

    local function finish_return(index, cb)
        local state = state_store.GetState(index)
        local function attempt()
            world_switch.FinalizeDeferredReturn(index, state, function(finalized)
                if finalized then
                    cb()
                else
                    print("[Shard World Index] Retrying the committed return before restarting.")
                    TheWorld:DoStaticTaskInTime(5, attempt)
                end
            end)
        end
        attempt()
    end

    function Class:RunSecondaryWorldIndexTransition(index, opts, local_transition, cb)
        index, opts, local_transition, cb = resolve_index_args(self, index, opts, local_transition, cb)
        cb = cb or noop
        opts = opts or {}
        if index == nil or index.world_index_load_failed or index.world_index_rollback_pending or
            index.world_index_player_write or
            index.world_index_transition_running or index.world_index_undo or shards.IsRestartPending() or
            shards.IsSecondaryWorldIndexRequestPending() or type(opts.secondary_operation) ~= "string" or
            opts.secondary_operation == "" or type(local_transition) ~= "function" then
            cb(false, "validate")
            return false
        end

        local ready = shards.GetReadyShardIds(index)
        if not ready then
            print("[Shard World Index] Waiting for all secondary shards before switching.")
            cb(false, "validate")
            return false
        end
        local participants = table.concat(ready, ",")
        local function same_shards()
            local current = shards.GetReadyShardIds(index)
            return current ~= nil and table.concat(current, ",") == participants
        end

        -- Claim the transition before migrating any players or starting an asynchronous save.
        index.world_index_transition_running = true
        local completed = false
        local function finish(success, phase, request, ...)
            if completed then
                return
            end
            completed = true
            players.FinishTransition(index, success)
            index.world_index_transition_running = nil
            cb(success == true, phase, request, ...)
        end

        local function apply_local(request)
            local function abort(phase)
                undo.Rollback(index, function(restored)
                    finish(false, restored and phase or "recovery", request)
                end)
            end

            local local_completed = false
            local function applied(success, ...)
                if local_completed then
                    return
                end
                local_completed = true
                if not success or not same_shards() or not players.ValidateTransitionPlayers(index) then
                    shards.AbortSecondaryWorldIndex(request)
                    abort("local")
                    return
                end

                local results = { ... }
                local function complete()
                    finish(true, "commit", request, unpack(results))
                end
                local function committed(ok)
                    if not ok then
                        abort("commit")
                    elseif opts.secondary_operation == "ReturnSecondaryWorldIndex" then
                        finish_return(index, complete)
                    else
                        complete()
                    end
                end
                if request then
                    shards.CommitSecondaryWorldIndex(request, committed, opts.secondary_shard_wait_timeout)
                else
                    undo.Commit(index, committed)
                end
            end

            undo.Begin(index, request, function(started)
                if not started then
                    shards.AbortSecondaryWorldIndex(request)
                    finish(false, "prepare", request)
                elseif not same_shards() or not players.ValidateTransitionPlayers(index) then
                    applied(false)
                else
                    local_transition(applied, request)
                end
            end)
        end

        local function after_save()
            local roster = index.world_index_players
            if not players.ValidateTransitionPlayers(index) or
                (roster and not roster.captured and not players.CaptureTransitionPlayers(index)) then
                finish(false, "save")
                return
            end
            if not same_shards() then
                print("[Shard World Index] Shards changed during preparation. Cancelling the switch.")
                finish(false, "prepare")
                return
            end
            if type(opts.before_request) == "function" then
                opts.before_request()
            end

            local secondary_data = type(opts.secondary_data) == "function" and
                opts.secondary_data(opts) or opts.secondary_data
            shards.RequestSecondaryWorldIndex(
                opts.secondary_operation,
                secondary_data or {},
                function(secondary_ready, request)
                    if not secondary_ready then
                        print("[Shard World Index] Secondary shards did not prepare the target; Master will not change worlds.")
                        finish(false, "prepare", request)
                        return
                    end

                    apply_local(request)
                end,
                opts.secondary_prepare_timeout,
                opts.rpc_namespace
            )
        end

        save_before_transition(index, opts, after_save, finish)
        return true
    end

    local function run_world_transition(self, index, opts, spec, cb)
        return self:RunSecondaryWorldIndexTransition(index,
        {
            secondary_operation = spec.secondary_operation,
            include_offline = opts.collect_player_sessions ~= false and opts.player_sessions == nil
                and not (opts.state and opts.state.managed_externally)
                and not (spec.state and spec.state.managed_externally),
            secondary_data = function()
                return build_secondary_opts(opts, spec.state, spec.include_fallback)
            end,
            secondary_shard_wait_timeout = opts.secondary_shard_wait_timeout,
            secondary_shard_wait_poll_interval = opts.secondary_shard_wait_poll_interval,
            force_players_to_master = spec.force_players,
            force_players_to_master_modname = opts.force_players_to_master_modname,
            force_players_to_master_rpcname = opts.force_players_to_master_rpcname,
            before_request = function()
                if spec.collect_player_sessions and
                    opts.player_sessions == nil and opts.collect_player_sessions ~= false then
                    opts.player_sessions = players.CollectPlayerSessions()
                end
            end,
        }, function(done)
            self[spec.local_method](self, index, opts, done)
        end, function(success)
            if success then
                local state = state_store.GetState(index)
                shards.RestartCurrentSlotAfterShardRPC(index,
                {
                    world_index_transition = opts.reason or spec.default_reason,
                    world_index_file_id = state ~= nil and state.file_id or opts.file_id,
                })
            end
            cb(success == true)
        end)
    end

    function Class:StartWorldIndex(index, opts, cb)
        index, opts, cb = resolve_index_args(self, index, opts, cb)
        cb = cb or noop
        if index == nil then
            cb(false)
            return false
        end
        if TheShard ~= nil and not shards.IsMasterShard() then
            print("[Shard World Index] StartWorldIndex must be called on the master shard.")
            cb(false)
            return false
        end

        opts = opts or {}
        local target = transition.GetTargetFromOpts(opts)
        if target ~= nil and
            (target_commit.RejectUnavailableTarget(index, target, opts.allow_unknown_world_type) or
            target_commit.RejectCurrentTarget(index, target, opts.allow_current_world_target)) then
            cb(false)
            return false
        end

        return run_world_transition(self, index, opts,
        {
            secondary_operation = "BeginSecondaryWorldIndex",
            local_method = "BeginWorldIndex",
            default_reason = "begin",
            collect_player_sessions = true,
            include_fallback = true,
            force_players = true,
        }, cb)
    end

    function Class:AdvanceWorldIndex(index, opts, cb)
        index, opts, cb = resolve_index_args(self, index, opts, cb)
        cb = cb or noop
        if index == nil or not self:IsActive(index) then
            cb(false)
            return false
        end
        if TheShard ~= nil and not shards.IsMasterShard() then
            print("[Shard World Index] AdvanceWorldIndex must be called on the master shard.")
            cb(false)
            return false
        end

        opts = opts or {}
        local state = state_store.GetState(index)
        local target = transition.GetTargetFromOpts(opts, state)
        if target == nil and opts.chapter ~= nil and type(state.level_sequence) == "table" then
            target = transition.NormalizeTarget(
                world.GetLevelForShard(state.level_sequence[opts.chapter], shards.GetIndexShard(index))
            )
        end
        if target ~= nil and
            (target_commit.RejectUnavailableTarget(index, target,
                opts.allow_unknown_world_type == true or state.allow_unknown_world_type == true) or
            target_commit.RejectCurrentTarget(index, target,
                opts.allow_current_world_target == true or state.allow_current_world_target == true)) then
            cb(false)
            return false
        end

        return run_world_transition(self, index, opts,
        {
            secondary_operation = "AdvanceSecondaryWorldIndex",
            local_method = "QueueNextWorld",
            default_reason = "advance",
            state = state,
            force_players = true,
        }, cb)
    end

    function Class:ReturnFromWorldIndex(index, reason, cb)
        index, reason, cb = resolve_index_args(self, index, reason, cb)
        cb = cb or noop
        local state = index and state_store.GetState(index)
        -- Externally managed runs restore their own home inventories.
        if not state or not state.active or state.managed_externally then
            cb(false)
            return false
        end

        return self:RunSecondaryWorldIndexTransition(index,
        {
            secondary_operation = "ReturnSecondaryWorldIndex",
            include_offline = true,
            force_players_to_master = true,
            force_players_to_master_modname = RPC_NAMESPACE,
            force_players_to_master_rpcname = "ForcePlayersToMaster",
            secondary_data =
            {
                reason = reason or "return",
            },
        }, function(done)
            local player_sessions = players.CollectPlayerSessions()
            self:ReturnToStoredWorld(index, reason or "return", done, player_sessions, { defer_cleanup = true })
        end, function(success)
            if success then
                shards.RestartCurrentSlotAfterShardRPC(index, {
                    world_index_transition = reason or "return",
                })
            end
            cb(success == true)
        end)
    end
end
