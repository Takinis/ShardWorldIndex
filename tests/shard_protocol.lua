local env = ...
local shards = env.shards

local function run_task(ctx, delay)
    for _, task in ipairs(ctx.tasks) do
        if task.delay == delay and not task.cancelled then
            task.cancelled = true
            task.fn()
            return
        end
    end
    error("Missing scheduled task after "..delay.." seconds")
end

local function prepare(index, operation, opts)
    local result
    index.worldindex:PrepareSecondaryTransition(operation, opts, function(ok) result = ok end)
    return result
end

env.test("dedicated shards select explicit levels by runtime ID or configured name", function()
    local ctx = env.ctx()
    ShardList = { ["3"] = true, ["7"] = true }
    shards.NoteShardConnected(ctx.index, "3", "East")
    shards.NoteShardConnected(ctx.index, "7", "West")
    local name = "BeginSecondaryWorldIndex"
    local target = { type = "generated", level = { shards = {
        East = { worldgen_preset = "EAST_MAP", location = "cave" },
        ["7"] = { worldgen_preset = "WEST_MAP", location = "volcanoworld" },
    } } }
    local request
    assert(shards.RequestSecondaryWorldIndex(name, { target = target }, function(ok, prepared)
        assert(ok)
        request = prepared
    end))
    local transition = require("modules/transition")
    for i, preset in ipairs({ "EAST_MAP", "WEST_MAP" }) do
        local packet = ctx.sent[i]
        local resolved = transition.GetTargetForShard(packet.data.target, "Caves")
        local level = transition.GetGeneratedLevel(resolved, "Caves")
        assert(level and level.worldgen_preset == preset, "incorrect preset for "..packet.shardid)
        assert(shards.HandleSecondaryWorldIndexReply(packet.shardid, {
            request_id = packet.data.request_id, operation = name, file_id = "caves",
            phase = "prepare", success = true,
        }))
    end
    run_task(ctx, 0)
    shards.AbortSecondaryWorldIndex(request)
    local sent = #ctx.sent
    target.level.shards["7"] = nil
    assert(not shards.RequestSecondaryWorldIndex(name, { target = target }, noop))
    assert(#ctx.sent == sent and not shards.IsSecondaryWorldIndexRequestPending())
end)

env.test("secondary rejects conflicting presets before acknowledging preparation", function()
    local index = env.get_index()
    function index:GetShard() return "Caves" end
    local state = env.active("caves")
    state.secondary = true
    state.current_preset = "HAMLET_SECONDARY"
    env.store(state, true)
    local levels = package.loaded["map/levels"]
    local function lookup(id)
        if id == "DST_CAVE" then
            return { id = id, location = "cave" }
        end
    end
    package.loaded["map/levels"] = { GetDataForWorldGenID = lookup, GetDataForSettingsID = lookup }
    local opts = {
        request_id = "forest", file_id = "forest", reuse_existing = true,
        target = { type = "generated", world_type = "forest" },
    }
    assert(prepare(index, "AdvanceSecondaryWorldIndex", opts) == false)
    assert(env.ctx().saves == 0 and env.read("caves").secondary_transition == nil)
    assert(env.read("caves").current_preset == "HAMLET_SECONDARY")
    opts.reuse_existing = false
    assert(prepare(index, "AdvanceSecondaryWorldIndex", opts) == true)
    package.loaded["map/levels"] = levels
end)

env.test("secondary checks snapshot ownership and player arrivals before voting", function()
    local ctx = env.ctx()
    local index = ctx.index
    local resolver = TheNet.GetWorldSessionFileInClusterSlot
    function TheNet:GetWorldSessionFileInClusterSlot() return "world_test" end
    local file = env.key(1, "Master", "world_test")
    local opts = {
        request_id = "snapshot", file_id = "forest",
        target = { type = "existing", session_id = "C", world_type = "forest" },
    }
    local operation = "BeginSecondaryWorldIndex"
    assert(prepare(index, operation, opts) == false)
    ctx.disk[file] = "corrupt"
    assert(prepare(index, operation, opts) == false)
    ctx.disk[file] = DataDumper({ map = { prefab = "forest" }, meta = { session_identifier = "OLD" } })
    assert(prepare(index, operation, opts) == false)
    ctx.disk[file] = DataDumper({ map = { prefab = "forest" }, meta = { session_identifier = "C" } })
    AllPlayers = { { userid = "visitor" } }
    assert(prepare(index, operation, opts) == false and env.ctx().saves == 0)
    AllPlayers = {}
    function index:SaveCurrent(cb)
        AllPlayers = { { userid = "visitor" } }
        cb(true)
    end
    assert(prepare(index, operation, opts) == false)
    assert(env.read("forest") == nil)
    TheNet.GetWorldSessionFileInClusterSlot = resolver
end)

env.test("durable decisions preserve the caller until commit, finalize and local cleanup succeed", function()
    local ctx = env.ctx()
    env.store(env.active("forest"), true)
    ShardList = { ["2"] = true }
    local operation = "BeginSecondaryWorldIndex"
    local request
    local completions = 0
    assert(shards.RequestSecondaryWorldIndex(operation, {}, function(ready, prepared)
        assert(ready)
        request = prepared
        assert(shards.CommitSecondaryWorldIndex(request, function(ok)
            assert(ok)
            completions = completions + 1
        end))
    end))
    local id = ctx.sent[1].data.request_id
    local function reply(phase, success)
        assert(shards.HandleSecondaryWorldIndexReply("2", {
            request_id = id, operation = operation, phase = phase, success = success, file_id = "caves",
        }))
    end
    local function retry()
        assert(completions == 0 and not shards.IsRestartPending())
        assert(env.read("forest").secondary_finalize_pending.request_id == id)
        assert(shards.IsSecondaryWorldIndexRequestPending())
        run_task(ctx, 5)
        assert(ctx.sent[#ctx.sent].rpc == "CommitSecondaryWorldIndex")
    end
    reply("prepare", true)
    run_task(ctx, 0)
    reply("commit", false)
    shards.AbortSecondaryWorldIndex(request)
    assert(ctx.sent[#ctx.sent].rpc == "CommitSecondaryWorldIndex")
    retry()
    run_task(ctx, SECONDARY_SHARD_WAIT_TIMEOUT)
    retry()
    reply("commit", true)
    run_task(ctx, 0)
    reply("finalize", false)
    retry()
    reply("commit", true)
    run_task(ctx, 0)
    ctx.failures.shardindex_forest = true
    reply("finalize", true)
    retry()
    reply("commit", true)
    run_task(ctx, 0)
    reply("finalize", true)
    assert(completions == 1 and not shards.IsSecondaryWorldIndexRequestPending())
    assert(env.read("forest").secondary_finalize_pending == nil)
end)

local function install_rpc()
    local original = {
        AddModRPCHandler, AddClientModRPCHandler, AddShardModRPCHandler, AddSimPostInit,
        DecodeAndUnzipString,
    }
    local handlers = {}
    local on_start
    AddModRPCHandler, AddClientModRPCHandler = noop, noop
    AddShardModRPCHandler = function(_, name, fn) handlers[name] = fn end
    AddSimPostInit = function(fn) on_start = fn end
    DecodeAndUnzipString = function(data) return data end
    dofile("main/RPC.lua")
    return handlers, on_start, function()
        AddModRPCHandler, AddClientModRPCHandler, AddShardModRPCHandler, AddSimPostInit,
            DecodeAndUnzipString = unpack(original, 1, 5)
    end
end

env.install_rpc = install_rpc
env.run_task = run_task

env.test("a prepared shard asks the coordinator after lost abort and recovers without a restart", function()
    local ctx = env.ctx()
    local index = ctx.index
    index.worldindex = ShardWorldIndex(index)
    local handlers, on_start, restore_rpc = install_rpc()
    local is_secondary = TheShard.IsSecondary
    local secondary = true
    function TheShard:IsSecondary() return secondary end
    local state = env.active("forest")
    env.store(state, true)
    ctx.disk[env.key(1, "Master", "world_mock")] = DataDumper({
        map = { prefab = "forest" }, meta = { session_identifier = "HOME" },
    })
    handlers.ReturnSecondaryWorldIndex("1", { request_id = "lost" })
    run_task(ctx, 0)
    assert(ctx.sent[1].data.success and env.read("forest").secondary_transition.status == "prepared")
    handlers.ReturnSecondaryWorldIndex("1", { request_id = "different" })
    run_task(ctx, 0)
    assert(not ctx.sent[2].data.success and env.read("forest").secondary_transition.request_id == "lost")

    local function request_abort()
        run_task(ctx, 5)
        local query = ctx.sent[#ctx.sent]
        assert(query.rpc == "CheckSecondaryWorldIndexDecision")
        secondary = false
        handlers.CheckSecondaryWorldIndexDecision("2", query.data)
        run_task(ctx, 0)
        secondary = true
        local abort = ctx.sent[#ctx.sent]
        assert(abort.rpc == "AbortSecondaryWorldIndex" and abort.data.request_id == "lost")
        handlers.AbortSecondaryWorldIndex("1", abort.data)
    end
    ctx.failures[WORLDGENOVERRIDE_FILE] = true
    request_abort()
    assert(env.read("forest").secondary_transition and not shards.IsRestartPending())
    request_abort()
    assert(not env.read("forest").secondary_transition and index:GetSession() == "B")
    assert(prepare(index, "ReturnSecondaryWorldIndex", { request_id = "new" }))

    -- A cold start has the durable prepare marker but none of its timers.
    index.world_index_decision_task:Cancel()
    index.world_index_decision_task = nil
    on_start()
    run_task(ctx, 5)
    assert(ctx.sent[#ctx.sent].data.request_id == "new")
    TheShard.IsSecondary = is_secondary
    restore_rpc()
end)

env.test("abort during a delayed prepare waits for the write and cannot replace a later request", function()
    local ctx = env.ctx()
    local index = ctx.index
    index.worldindex = ShardWorldIndex(index)
    local handlers, _, restore_rpc = install_rpc()
    local is_secondary = TheShard.IsSecondary
    function TheShard:IsSecondary() return true end
    env.store(env.active("forest"), true)
    ctx.disk[env.key(1, "Master", "world_mock")] = DataDumper({
        map = { prefab = "forest" }, meta = { session_identifier = "HOME" },
    })
    local finish_save
    local save = index.SaveCurrent
    function index:SaveCurrent(cb) finish_save = cb end
    local old = { request_id = "delayed", file_id = "forest", operation = "ReturnSecondaryWorldIndex" }
    handlers.ReturnSecondaryWorldIndex("1", old)
    handlers.AbortSecondaryWorldIndex("1", old)
    run_task(ctx, 0)
    assert(not env.read("forest").secondary_transition)
    finish_save(true)
    assert(env.read("forest").secondary_transition.request_id == "delayed")
    run_task(ctx, 0)
    assert(not env.read("forest").secondary_transition)
    index.SaveCurrent = save
    handlers.ReturnSecondaryWorldIndex("1", { request_id = "later" })
    handlers.AbortSecondaryWorldIndex("1", old)
    assert(env.read("forest").secondary_transition.request_id == "later")
    TheShard.IsSecondary = is_secondary
    restore_rpc()
end)

env.test("first switch uses native shard indexes and reuses the matching Caves session", function()
    local ctx = env.ctx()
    local handlers, _, restore_rpc = install_rpc()
    local original = {
        TheShard, SaveGame, TheNet.GetWorldSessionFileInClusterSlot, shards.RestartCurrentSlotAfterShardRPC,
        package.loaded["map/levels"],
    }
    local function level(id)
        return { id = id, location = id == "DST_CAVE" and "cave" or "forest", overrides = {} }
    end
    package.loaded["map/levels"] = { GetDataForWorldGenID = level, GetDataForSettingsID = level }
    local function make_shard(shard, session_id, preset)
        local index = ShardIndex()
        index.slot, index.shard, index.session_id = 1, shard, session_id
        index.valid, index.ismaster = true, shard == "Master"
        index.world.options = level(preset)
        ctx.disk[env.key(1, shard, "world_"..session_id)] = DataDumper({
            map = { prefab = index.world.options.location }, meta = { session_identifier = session_id },
        })
        return index
    end
    local master = make_shard("Master", "M", "SURVIVAL_TOGETHER")
    local caves = make_shard("Caves", "D", "DST_CAVE")
    function TheNet:GetWorldSessionFileInClusterSlot(slot, shard, id)
        assert(slot == 1 and shard == ShardGameIndex:GetShard())
        return "world_"..id
    end
    SaveGame = function(_, cb) ShardGameIndex:Save(cb) end
    local restarts = {}
    shards.RestartCurrentSlotAfterShardRPC = function(index, params)
        restarts[index:GetShard()] = params
    end
    TheShard = setmetatable({}, { __index = original[1] })
    function TheShard:IsMaster() return ShardGameIndex == master end
    function TheShard:IsSecondary() return ShardGameIndex == caves end
    function TheShard:GetShardId() return self:IsMaster() and "1" or "2" end
    function TheWorld:HasTag(tag) return tag == (TheShard:IsMaster() and "forest" or "cave") end
    local function select_shard(index)
        ShardGameIndex = index
        ShardList = { [index == master and "2" or "1"] = true }
        TheWorld.ismastershard = index == master
        TheWorld.meta.session_identifier = index == master and "M" or "D"
    end
    -- Deliver the actual RPC payload to the opposite process's handler.
    local function deliver(name)
        local packet = assert(table.remove(ctx.sent, 1), "No "..name.." sent")
        assert(packet.rpc == name, packet.rpc)
        local sender = TheShard:GetShardId()
        select_shard(packet.shardid == "1" and master or caves)
        assert(sender ~= TheShard:GetShardId())
        handlers[name](sender, env.copy(packet.data))
    end
    select_shard(master)
    local completed
    assert(master.worldindex:RequestWorldDestination("forest", {
        target = { type = "generated", worldgen_preset = "RELAXED", settings_preset = "RELAXED" },
    }, function(ok) completed = ok end))
    deliver("ForcePlayersToMaster")
    run_task(ctx, 0)
    deliver("MigratingPlayers")
    run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
    for _, request in ipairs({ "BeginSecondaryWorldIndex", "CommitSecondaryWorldIndex", "FinalizeSecondaryWorldIndex" }) do
        assert(completed == nil and restarts.Master == nil)
        deliver(request)
        run_task(ctx, 0)
        deliver("SecondaryWorldIndexReply")
        if request ~= "FinalizeSecondaryWorldIndex" then
            run_task(ctx, 0)
        end
    end
    assert(completed and restarts.Master and restarts.Caves and #ctx.sent == 0)
    local function read(index, id)
        local state
        env.state_store.ReadSidecar(index, function(data, valid)
            assert(valid)
            state = data
        end, id)
        return assert(state)
    end
    local primary = read(master, "forest")
    local secondary = read(caves, "caves")
    assert(primary.current_preset == "RELAXED" and not primary.secondary_finalize_pending)
    assert(secondary.current_preset == "DST_CAVE" and not secondary.secondary_transition)
    assert(secondary.current_session_id == "D" and secondary.home.session_id == "D")
    assert(secondary.secondary_completed_request.status == "finalized")
    assert(not shards.IsSecondaryWorldIndexRequestPending())
    ShardGameIndex = ctx.index
    TheShard, SaveGame, TheNet.GetWorldSessionFileInClusterSlot, shards.RestartCurrentSlotAfterShardRPC,
        package.loaded["map/levels"] = unpack(original, 1, 5)
    restore_rpc()
end)

env.test("decision queries wait for the active coordinator and replay a persisted decision", function()
    local ctx = env.ctx()
    local operation = "BeginSecondaryWorldIndex"
    ShardList = { ["2"] = true }
    local query = { operation = operation, file_id = "caves" }
    local request
    assert(shards.RequestSecondaryWorldIndex(operation, {}, function(_, ready) request = ready end))
    query.request_id = ctx.sent[1].data.request_id
    shards.ResolvePreparedDecision(ctx.index, "2", query)
    assert(#ctx.sent == 1)
    local function reply(phase)
        assert(shards.HandleSecondaryWorldIndexReply("2", {
            request_id = query.request_id, operation = operation, phase = phase,
            file_id = "caves", success = true,
        }))
    end
    reply("prepare")
    run_task(ctx, 0)
    shards.ResolvePreparedDecision(ctx.index, "2", query)
    assert(#ctx.sent == 1)
    shards.AbortSecondaryWorldIndex(request)
    assert(#ctx.sent == 2)
    local state = env.active("forest")
    query.request_id = "restart"
    state.secondary_finalize_pending = {
        request_id = query.request_id, operation = operation,
        shardids = { "2" }, prepared = { ["2"] = { file_id = "caves" } },
    }
    env.store(state, true)
    shards.ResolvePreparedDecision(ctx.index, "2", query)
    assert(ctx.sent[3].rpc == "CommitSecondaryWorldIndex")
    reply("commit")
    run_task(ctx, 0)
    reply("finalize")
    assert(not shards.IsSecondaryWorldIndexRequestPending())
end)

env.test("cold Master recovers a commit acknowledged by only one of two secondaries", function()
    local ctx = env.ctx()
    local coordinator = dofile("scripts/modules/shards.lua")
    local operation = "BeginSecondaryWorldIndex"
    ShardList = { ["2"] = true, ["7"] = true }
    env.store(env.active("forest"), true)
    assert(coordinator.RequestSecondaryWorldIndex(operation, {}, function(ok, request)
        assert(ok)
        assert(coordinator.CommitSecondaryWorldIndex(request, function() error("stopped coordinator") end))
    end))
    local id = ctx.sent[1].data.request_id
    local function ack(shard, phase)
        assert(coordinator.HandleSecondaryWorldIndexReply(shard, {
            request_id = id, operation = operation, phase = phase, file_id = "caves", success = true,
        }))
    end
    ack("2", "prepare")
    ack("7", "prepare")
    run_task(ctx, 0)
    ack("2", "commit")
    local decision = env.read("forest")
    assert(decision.secondary_finalize_pending.request_id == id)
    -- Lose the in-memory request and timers. Only the persisted decision remains.
    coordinator = dofile("scripts/modules/shards.lua")
    ctx.index.world_index_states = {}
    env.state_store.SetState(ctx.index, decision)
    local offset = #ctx.sent
    assert(coordinator.RetryPendingSecondaryFinalize(ctx.index))
    for i, shard in ipairs({ "2", "7" }) do
        local packet = ctx.sent[offset + i]
        assert(packet.rpc == "CommitSecondaryWorldIndex" and packet.shardid == shard)
        assert(packet.data.request_id == id)
        ack(shard, "commit")
    end
    run_task(ctx, 0)
    ack("7", "finalize")
    assert(env.read("forest").secondary_finalize_pending)
    ack("2", "finalize")
    assert(not env.read("forest").secondary_finalize_pending)
    assert(not coordinator.IsSecondaryWorldIndexRequestPending())
end)

env.test("a secondary lost after the first prepare vote blocks partial commit", function()
    local ctx = env.ctx()
    local name = "BeginSecondaryWorldIndex"
    ShardList = { ["2"] = true, ["7"] = true }
    shards.NoteShardConnected(ctx.index, "2", "Caves")
    shards.NoteShardConnected(ctx.index, "7", "East")
    local result
    assert(shards.RequestSecondaryWorldIndex(name, {}, function(ok) result = ok end))
    local vote = { request_id = ctx.sent[1].data.request_id, operation = name,
        phase = "prepare", file_id = "caves", success = true }
    assert(shards.HandleSecondaryWorldIndexReply("2", vote))
    ShardList["7"] = nil
    run_task(ctx, SECONDARY_SHARD_WAIT_TIMEOUT)
    run_task(ctx, 0)
    assert(result == false and not shards.IsSecondaryWorldIndexRequestPending())
    assert(ctx.sent[3].rpc == "AbortSecondaryWorldIndex" and ctx.sent[4].rpc == "AbortSecondaryWorldIndex")
    assert(not shards.GetReadyShardIds(ctx.index))
    ShardList["7"] = true
    assert(not shards.HandleSecondaryWorldIndexReply("7", vote))
    assert(#shards.GetReadyShardIds(ctx.index) == 2 and ctx.index:GetSession() == "B")
end)
