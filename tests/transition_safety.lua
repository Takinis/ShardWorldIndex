local env = ...
local undo = require("modules/transition_undo")
local storage = require("modules/storage")

local function setup()
    local ctx = env.ctx()
    local index = ctx.index
    index.worldindex = ShardWorldIndex(index)
    assert(RegisterWorld({
        id = "alternate", target = { type = "existing", session_id = "C", world_type = "forest" },
    }))
    index.world.options = { id = "SURVIVAL_TOGETHER", location = "forest" }
    function TheWorld:HasTag(tag) return tag == "forest" end
    ctx.disk[env.key(1, "Master", "world_mock")] = DataDumper({
        map = { prefab = "forest", topology = {} }, meta = { session_identifier = "HOME" },
    })
    ctx.override = "return { override_enabled = true, original = true }"
    ctx.disk[env.key(1, "Master", WORLDGENOVERRIDE_FILE)] = ctx.override
    index:Save(assert)
    return ctx
end

local function can_save(index)
    local saved
    env.snapshot.BeforeSave(index, function(ok) saved = ok end)
    return saved
end

local function assert_recovered(ctx, index)
    assert(index:GetSession() == "B" and index.world.options.id == "SURVIVAL_TOGETHER")
    local ok, primary = RunInSandboxSafe(ctx.disk[env.key(1, "Master", "shardindex")])
    assert(ok and primary.session_id == "B" and primary.world.options.id == "SURVIVAL_TOGETHER")
    assert(ctx.disk[env.key(1, "Master", WORLDGENOVERRIDE_FILE)] == ctx.override)
    env.manifest.Read(index, function(_, valid) assert(valid) end)
    assert(not index.world_index_undo and not index.world_index_manifest.transition_undo)
    assert(not index.world_index_transition_running and not index.world_index_load_failed)
    assert(#ctx.deleted == 0 and can_save(index))
end

local function reload()
    local loaded = ShardIndex()
    ShardGameIndex = loaded
    local finished
    loaded:LoadShardInSlot(1, "Master", function(ok) finished = ok ~= false end)
    assert(finished)
    return loaded
end

env.test("reserved native and manifest names cannot be registered, written or cleared", function()
    local ctx = setup()
    for _, id in ipairs({ "TIME", "_Manifest_" }) do
        local filename = "shardindex_"..env.manifest.NormalizeFileID(id)
        local key = env.key(1, "Master", filename)
        ctx.disk[key] = "return { keep = true }"
        assert(not RegisterWorld({ id = id, worldgen_preset = "RELAXED" }))
        assert(not RegisterWorld({ id = "alt_reserved", secondary_file_id = id, level = "RELAXED" }))
        assert(not ShardWorldIndex:RegisterWorldIndexFileID(id))
        local result
        storage.WriteSidecar(ctx.index, env.active(id), function(ok) result = ok end)
        assert(result == false)
        result = nil
        storage.WriteSidecar(ctx.index, nil, function(ok) result = ok end, id)
        assert(result == false and ctx.disk[key] == "return { keep = true }")
    end
end)

env.test("normalized world file collisions are rejected without replacing aliases", function()
    local first = { id = "first_test", file_id = "My Map", secondary_file_id = "test_depths",
        level = "RELAXED", aliases = { "first_alias" } }
    assert(RegisterWorld(first))
    assert(RegisterWorld(first))
    assert(not RegisterWorld({ id = "second_test", file_id = "my_map", level = "RELAXED" }))
    assert(not RegisterWorld({ id = "other_test", secondary_file_id = "Test Depths", level = "RELAXED" }))
    assert(not RegisterWorld({ id = "swapped", file_id = "Test Depths", level = "RELAXED" }))
    assert(not RegisterWorld({ id = "first test", file_id = "other_file", level = "RELAXED" }))
    assert(GetRegisteredWorld("first_alias").file_id == "my_map" and not GetRegisteredWorld("second_test"))
end)

env.test("dedicated secondary retains its identity before the shard network starts", function()
    local ctx = setup()
    local index = ctx.index
    function index:GetSlot() return 0 end
    function index:GetShard() return nil end
    local original = TheShard.IsSecondary
    function TheShard:IsSecondary() return true end
    TheWorld.ismastershard = false
    env.manifest.Register(index, "volcano", assert)
    local world = TheWorld
    TheWorld, TheShard.IsSecondary = nil, original
    index.world_index_manifest = nil
    env.manifest.Read(index, function(_, valid) assert(valid) end)
    assert(env.shards.GetIndexShard(index) == "Caves", "cold start misidentified secondary")
    assert(world_index_state_matches_index(index, { slot = 0, shard = "Caves" }))
    assert(not world_index_state_matches_index(index, { slot = 0, shard = "Master" }))
    TheWorld = world
end)

env.test("offline secondaries block switches before any player migration or save", function()
    local ctx = setup()
    local master = TheShard.IsMaster
    function TheShard:IsMaster() return true end
    assert(not SwitchWorld("alternate") and #ctx.sent == 0 and env.ctx().saves == 0)
    TheShard.IsMaster = master
    ShardList = { ["2"] = true, ["3"] = true }
    env.shards.NoteShardConnected(ctx.index, "2")
    env.shards.NoteShardConnected(ctx.index, "3")
    assert(#env.shards.GetReadyShardIds(ctx.index) == 2)
    ShardList["3"] = nil
    assert(not SwitchWorld("alternate"))
    local fresh = reload()
    assert(not env.shards.GetReadyShardIds(fresh))
    ShardList["3"] = true
    assert(#env.shards.GetReadyShardIds(fresh) == 2)
end)

env.test("failed world generation restores the source configuration and permits saving", function()
    local ctx = setup()
    local old = package.loaded["map/levels"]
    local function level(id) return { id = id, location = "forest", overrides = {} } end
    package.loaded["map/levels"] = { GetDataForWorldGenID = level, GetDataForSettingsID = level }
    assert(RegisterWorld({ id = "test_generate", worldgen_preset = "RELAXED", settings_preset = "RELAXED" }))
    for _, file in ipairs({ WORLDGENOVERRIDE_FILE, "shardindex_test_generate", "shardindex" }) do
        local result
        ctx.failures[file] = true
        assert(SwitchWorld("test_generate", {}, function(ok) result = ok end))
        ctx.tasks[#ctx.tasks].fn()
        assert(result == false and not ctx.failures[file])
        assert(not ctx.index.worldindex:IsActive() and not env.read("test_generate"))
        assert_recovered(ctx, ctx.index)
    end
    package.loaded["map/levels"] = old
end)

env.test("a failed return clears the intent and can be retried after reload", function()
    local ctx = setup()
    env.store(env.active(), true)
    ctx.failures[WORLDGENOVERRIDE_FILE] = true
    local result
    assert(ctx.index.worldindex:RequestWorldReturn("return", function(ok) result = ok end))
    ctx.tasks[1].fn()
    assert(result == false and not env.read("porkland").return_pending)
    assert_recovered(ctx, ctx.index)
    local loaded = reload()
    assert(loaded.worldindex:IsActive() and can_save(loaded))
    loaded.worldindex:ReturnToStoredWorld("retry", function(ok) result = ok end)
    assert(result and loaded:GetSession() == "HOME" and not loaded.worldindex:IsActive())
    assert(not env.read("porkland").rollback_session_id)
end)

env.test("legacy interrupted return to an unchanged source no longer blocks saves", function()
    setup()
    local state = env.active()
    state.return_pending = { reason = "return" }
    state.return_player_sessions = { { userid = "offline" } }
    env.store(state)
    local loaded = reload()
    local restored = env.read("porkland")
    assert(restored.active and not restored.return_pending and not restored.return_player_sessions)
    assert(can_save(loaded))
end)

env.test("an existing master destination must match its saved session", function()
    local ctx = setup()
    local result
    assert(SwitchWorld("alternate", {}, function(ok) result = ok end))
    ctx.tasks[1].fn()
    assert(result == false and not env.read("alternate"))
    assert_recovered(ctx, ctx.index)
end)

env.test("a finalized generation resumes if the process stops before restart", function()
    local ctx = setup()
    local state = env.active("forest")
    state.current_session_id = nil
    state.current_target = { type = "generated", id = "RELAXED" }
    state.generation_source_session_id = "B"
    env.store(state)
    local loaded = reload()
    assert(loaded.worldindex:NeedsGenerationOnLoad())
    assert(env.read("forest").active and loaded:GetSession() == "B" and #ctx.deleted == 0)
end)

env.test("repeated visits retain the latest inventory across a cold start before the home save", function()
    local ctx = setup()
    local resolver = TheNet.GetWorldSessionFileInClusterSlot
    local restart = env.shards.RestartCurrentSlotAfterShardRPC
    local serialize = SerializeUserSession
    SerializeUserSession = noop
    env.shards.RestartCurrentSlotAfterShardRPC = noop
    function TheNet:GetWorldSessionFileInClusterSlot(slot, shard, id)
        assert(slot == 1 and shard == "Master")
        return "world_"..id
    end
    local function save_world(id, map)
        ctx.disk[env.key(1, "Master", "world_"..id)] = DataDumper({
            map = map, meta = { session_identifier = id }, ents = {},
        })
    end
    save_world("C", { prefab = "forest", topology = {}, persistdata = {} })
    local player = { userid = "returning", prefab = "wilson" }
    function player:GetSaveRecord()
        return { prefab = self.prefab, data = { inventory = { gold = self.gold } } }
    end
    AllPlayers = { player }
    ThePlayer = { Transform = { GetWorldPosition = function() return 0, 0, 0 end } }
    function ctx.index:SaveCurrent(cb)
        assert(can_save(self) and require("modules/players").CaptureTransitionPlayers(self))
        local map = { prefab = "forest", topology = {}, persistdata = {} }
        local output = env.snapshot.Attach(self, { map = DataDumper(map) }, self:GetSession())
        local ok, saved = RunInSandboxSafe(output.map)
        assert(ok)
        save_world(self:GetSession(), saved)
        self:Save(assert)
        env.snapshot.AfterSave(self, cb)
    end
    for i, number in ipairs({ 1, 6, 3, 10 }) do
        env.set_snapshot(number)
        player.gold = i == 4 and 17 or i
        local destination = i % 2 == 1 and "C" or "B"
        local result
        local function done(ok) result = ok end
        if destination == "C" then
            assert(SwitchWorld("alternate", {}, done))
        else
            assert(ctx.index.worldindex:RequestWorldReturn("return", done))
        end
        ctx.tasks[#ctx.tasks].fn()
        assert(result and ctx.index:GetSession() == destination)
        TheWorld.meta.session_identifier = destination
        if i < 4 then
            local state = ctx.index.worldindex:GetState()
            state.pending_player_sessions = nil
            state.pending_player_session_id = nil
            env.store(state, true)
        end
    end
    local loaded = reload()
    loaded:GetSaveData(function(data) assert(data.snapshot.players[1] == player.userid) end)
    local state = env.read("alternate")
    local ok, record = RunInSandboxSafe(state.pending_player_sessions[1].data)
    assert(ok and record.data.inventory.gold == 17 and state.pending_player_session_id == "B")
    assert(not env.snapshot.CanRollbackTo(loaded, 3))
    TheNet.GetWorldSessionFileInClusterSlot = resolver
    env.shards.RestartCurrentSlotAfterShardRPC = restart
    SerializeUserSession = serialize
end)

env.test("a committed return retries local cleanup before reporting success", function()
    local ctx = setup()
    env.store(env.active(), true)
    local original = TheSim.SetPersistentStringInClusterSlot
    local restart = env.shards.RestartCurrentSlotAfterShardRPC
    local restarts, callbacks = 0, 0
    env.shards.RestartCurrentSlotAfterShardRPC = function() restarts = restarts + 1 end
    local injected = false
    function TheSim:SetPersistentStringInClusterSlot(slot, shard, file, value, ...)
        if not injected and file == "shardindex_porkland" then
            local _, state = RunInSandboxSafe(value)
            if not state.active and not state.deferred_return then
                ctx.failures[file] = true
                injected = true
            end
        end
        return original(self, slot, shard, file, value, ...)
    end
    assert(ctx.index.worldindex:RequestWorldReturn("return", function(ok)
        assert(ok)
        callbacks = callbacks + 1
    end))
    ctx.tasks[1].fn()
    TheSim.SetPersistentStringInClusterSlot = original
    assert(injected and restarts == 0 and callbacks == 0 and ctx.index.world_index_transition_running)
    assert(env.read("porkland").deferred_return and ctx.tasks[#ctx.tasks].delay == 5)
    ctx.tasks[#ctx.tasks].fn()
    assert(restarts == 1 and callbacks == 1 and not ctx.index.world_index_transition_running)
    assert(not env.read("porkland").deferred_return)
    env.shards.RestartCurrentSlotAfterShardRPC = restart
end)

local function fail_decision(fail_manifest)
    local ctx = setup()
    ctx.disk[env.key(1, "Master", "world_mock")] = DataDumper({
        map = { prefab = "forest" }, meta = { session_identifier = "C" },
    })
    ShardList = { ["2"] = true }
    local original = TheSim.SetPersistentStringInClusterSlot
    local decided = false
    function TheSim:SetPersistentStringInClusterSlot(slot, shard, file, value, ...)
        if file == "shardindex_alternate" and value:find("secondary_finalize_pending", 1, true) then
            ctx.failures[fail_manifest and "shardindex_manifest" or file] = true
            decided = true
        end
        return original(self, slot, shard, file, value, ...)
    end
    local result
    assert(SwitchWorld("alternate", {}, function(ok) result = ok end))
    assert(env.shards.HandleMigratingPlayers(ctx.index, "2", { request_id = ctx.sent[1].data, users = {} }))
    ctx.tasks[1].fn()
    local request = ctx.sent[#ctx.sent].data
    assert(env.shards.HandleSecondaryWorldIndexReply("2", {
        request_id = request.request_id, operation = "BeginSecondaryWorldIndex",
        phase = "prepare", file_id = "alternate_secondary", success = true,
    }))
    ctx.tasks[#ctx.tasks].fn()
    TheSim.SetPersistentStringInClusterSlot = original
    assert(decided and result == false and not env.shards.IsSecondaryWorldIndexRequestPending())
    assert(ctx.sent[#ctx.sent].rpc == "AbortSecondaryWorldIndex")
    assert(not env.read("alternate") and not ctx.index.worldindex:IsActive())
    assert_recovered(ctx, ctx.index)
    assert(not reload().worldindex:IsActive())
end

env.test("a failed commit decision restores the master before the next switch", function()
    fail_decision(false)
end)

env.test("a failed manifest commit cannot replay an aborted decision", function()
    fail_decision(true)
end)

env.test("a crash before commit and a second failure during recovery preserve both worlds", function()
    local ctx = setup()
    env.store(env.active(), true)
    env.store({ file_id = "shipwrecked", current_session_id = "C", active = false })
    undo.Begin(ctx.index, { id = "crash" }, assert)
    storage.WriteWorldGenOverride(ctx.index, "return { partial = true }", assert)
    ctx.index.session_id = "C"
    ctx.index:Save(assert)
    env.store({ file_id = "porkland", active = false })
    env.store(env.active("shipwrecked"))
    ctx.failures.shardindex_shipwrecked = true
    local interrupted = ShardIndex()
    ShardGameIndex = interrupted
    interrupted:LoadShardInSlot(1, "Master", noop)
    assert(interrupted.world_index_load_failed and interrupted.world_index_manifest.transition_undo)
    local loaded = reload()
    assert_recovered(ctx, loaded)
    assert(env.read("porkland").active and not env.read("shipwrecked").active)
    assert(env.read("shipwrecked").current_session_id == "C")
end)

env.test("a shard joining during preparation cancels a switch before local changes", function()
    local ctx = setup()
    local result
    assert(SwitchWorld("alternate", {}, function(ok) result = ok end))
    ShardList["7"] = true
    env.run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
    assert(result == false and not ctx.index.world_index_transition_running)
    assert(#ctx.sent == 0 and not ctx.index.worldindex:IsActive())
    assert_recovered(ctx, ctx.index)
end)

env.test("a failed third shard save aborts both prepares and allows retry", function()
    local ctx = setup()
    ShardList = { ["2"] = true, ["7"] = true }
    local operation = "BeginSecondaryWorldIndex"
    local first
    for _ = 1, 2 do
        local result
        assert(SwitchWorld("alternate", {}, function(ok) result = ok end))
        for _ = 1, 2 do
            local msg = table.remove(ctx.sent, 1)
            assert(msg.rpc == "ForcePlayersToMaster")
            assert(env.shards.HandleMigratingPlayers(ctx.index, msg.shardid, { request_id = msg.data, users = {} }))
        end
        env.run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
        local function reply(id, saved, payload)
            return env.shards.HandleSecondaryWorldIndexReply(id, {
                request_id = payload, operation = operation, phase = "prepare",
                file_id = "alternate_secondary", success = saved,
            })
        end
        local id = table.remove(ctx.sent, 1).data.request_id
        assert(table.remove(ctx.sent, 1).data.request_id == id)
        if first then
            assert(first ~= id and not reply("7", true, first))
        end
        first = id
        assert(reply("2", true, id))
        assert(not reply("2", true, id) and result == nil)
        assert(reply("7", false, id))
        env.run_task(ctx, 0)
        assert(result == false and not env.shards.IsSecondaryWorldIndexRequestPending())
        for _, shard in ipairs({ "2", "7" }) do
            local abort = table.remove(ctx.sent, 1)
            assert(abort.rpc == "AbortSecondaryWorldIndex" and abort.shardid == shard)
        end
        assert_recovered(ctx, ctx.index)
    end
end)

env.test("two forwarded administrator requests share a single transition lock", function()
    local ctx = setup()
    local handlers, _, restore = env.install_rpc()
    ShardList = { ["2"] = true, ["7"] = true }
    for _, id in ipairs({ "2", "7" }) do
        handlers.ForwardWorldIndexTransition(id, {
            request_id = id..":1", operation = "registered_switch", opts = { world_id = "alternate" },
        })
    end
    env.run_task(ctx, 0)
    env.run_task(ctx, 0)
    env.run_task(ctx, 0)
    assert(#ctx.sent == 3 and ctx.sent[1].rpc == "ForcePlayersToMaster" and ctx.sent[2].rpc == "ForcePlayersToMaster")
    local rejected = ctx.sent[3]
    assert(rejected.shardid == "7" and rejected.data.success == false)
    assert(ctx.index.world_index_transition_running)
    for _, id in ipairs({ "2", "7" }) do
        assert(env.shards.HandleMigratingPlayers(ctx.index, id, { request_id = ctx.sent[1].data, users = {} }))
    end
    ShardList["7"] = nil
    env.run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
    env.run_task(ctx, 0)
    assert(ctx.sent[4].shardid == "2" and ctx.sent[4].data.success == false)
    assert_recovered(ctx, ctx.index)
    restore()
end)

env.test("a renamed secondary keeps its slot, and changing its ID requires explicit retirement", function()
    local ctx = setup()
    local index = ctx.index
    TheWorld.ismastershard = true
    ShardList = { ["2"] = true, ["7"] = true }
    env.shards.NoteShardConnected(index, "2", "Caves")
    env.shards.NoteShardConnected(index, "7", "East")
    env.shards.NoteShardConnected(index, "7", "West")
    assert(index.world_index_manifest.shard_ids["7"] == "West")
    assert(#env.shards.GetReadyShardIds(index) == 2)
    local old = TheNet.IsDedicated
    function TheNet:IsDedicated() return true end
    assert(not c_swi_retire_shard("7") and not c_swi_retire_shard("1"))
    ShardList["7"] = nil
    ShardList["12"] = true
    env.shards.NoteShardConnected(index, "12", "West")
    assert(not env.shards.GetReadyShardIds(index))
    index.world_index_transition_running = true
    assert(not c_swi_retire_shard("7"))
    index.world_index_transition_running = nil
    ctx.failures.shardindex_manifest = true
    c_swi_retire_shard("7")
    assert(not env.shards.GetReadyShardIds(index))
    assert(c_swi_retire_shard("7"))
    assert(#env.shards.GetReadyShardIds(index) == 2 and not index.world_index_manifest.shard_ids["7"])
    assert(not c_swi_retire_shard("7"))
    ShardList["12"] = nil
    assert(not env.shards.GetReadyShardIds(index))
    assert(c_swi_retire_shard("12"))
    TheNet.IsDedicated = old
    local loaded = reload()
    assert(#env.shards.GetReadyShardIds(loaded) == 1 and loaded:GetSession() == "B")
    assert(#ctx.deleted == 0)
end)

env.test("the all-ghost island reset preserves the forest index and session", function()
    local ctx = setup()
    local index = reload()
    index.world.options = { location = "shipwrecked", id = "SURVIVAL_SHIPWRECKED_CLASSIC" }
    local state = env.active("shipwrecked")
    state.home.world = { options = { location = "forest", id = "SURVIVAL_TOGETHER" } }
    state.current_target = { type = "generated", world_type = "shipwrecked" }
    state.current_preset = "SURVIVAL_SHIPWRECKED_CLASSIC"
    env.store(state, true)
    env.state_store.SetState(index, state)
    local home = env.key(1, "Master", "world_mock")
    local original = ctx.disk[home]
    ShardGameIndex = index
    -- WorldResetFromSim uses Delete(cb, true); TheNet.DeleteSession is a test double.
    local reset
    index:Delete(function(ok) reset = ok ~= false end, true)
    assert(reset and #ctx.deleted == 1 and ctx.deleted[1] == "B")
    assert(ctx.disk[home] == original and not index:GetSession())
    local recovered = reload()
    assert(recovered.worldindex:NeedsGenerationOnLoad())
    local replacement = { meta = { session_identifier = "NEW" }, map = { prefab = "shipwrecked", topology = {} } }
    local serialize = SerializeWorldSession
    SerializeWorldSession = function(data, session, cb)
        ctx.disk[env.key(1, "Master", "world_"..session)] = DataDumper(data)
        cb()
    end
    recovered:OnGenerateNewWorld(replacement, "", "NEW", function(ok) assert(ok ~= false) end)
    SerializeWorldSession = serialize
    local live = recovered.worldindex:GetState()
    assert(live.current_session_id == "NEW" and live.home.session_id == "HOME")
    assert(ctx.disk[home] == original and #ctx.deleted == 1)
end)

local function interrupt_roster(after_report)
    local ctx = setup()
    local index = ctx.index
    local user = { userid = "owner", prefab = "wilson" }
    function user:GetSaveRecord()
        return { prefab = self.prefab, data = { inventory = { gold = 17 } } }
    end
    AllPlayers = { user }
    local component = require("components/swi_playersessions")(TheWorld)
    component:Record(user, user:GetSaveRecord())
    local saved = DataDumper(component:OnSave())
    ShardList = { ["2"] = true }
    assert(SwitchWorld("alternate"))
    if after_report then
        local msg = ctx.sent[1]
        assert(env.shards.HandleMigratingPlayers(index, "2", { request_id = msg.data, users = { "guest" } }))
        env.run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
        assert(not require("modules/players").ValidateTransitionPlayers(index))
    end
    assert(env.ctx().saves == 0)
    -- Discard the transient roster and scheduled work just as a process exit would.
    AllPlayers = {}
    local loaded = reload()
    local restored = require("components/swi_playersessions")(TheWorld)
    local ok, records = RunInSandboxSafe(saved)
    assert(ok)
    restored:OnLoad(records)
    local list = restored:GetOffline()
    assert(#list == 1 and list[1].userid == "owner")
    local parsed, data = RunInSandboxSafe(list[1].data)
    assert(parsed and data.data.inventory.gold == 17)
    assert(not loaded.world_index_players and not loaded.worldindex:IsActive())
    assert_recovered(ctx, loaded)
end

env.test("a stop before migration preserves the saved source roster", function()
    interrupt_roster(false)
end)

env.test("a stop while awaiting a cave arrival creates no destination player", function()
    interrupt_roster(true)
end)
