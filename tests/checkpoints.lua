local env = ...
local snapshot = env.snapshot

local function save_checkpoint(index)
    snapshot.BeforeSave(index, assert)
    local out = snapshot.Attach(index, { map = DataDumper({ persistdata = {} }) }, index:GetSession())
    snapshot.AfterSave(index, assert)
    local ok, map = RunInSandboxSafe(out.map)
    assert(ok)
    return { map = map, meta = { session_identifier = index:GetSession() } }
end

env.test("a cold start before the first home save keeps the returning player's inventory", function()
    local index = env.get_index()
    local previous = env.active()
    previous.active = false
    previous.home.session_id = "B"
    previous.current_session_id = "AWAY"
    previous.finished_at = 1
    env.store(previous, true)
    env.set_snapshot(3)
    local old = save_checkpoint(index)
    local latest = env.copy(previous)
    latest.transaction.id = "new_return"
    latest.finished_at = 2
    latest.rollback_session_id = "AWAY"
    latest.last_saved_snapshot = 10
    latest.pending_player_session_id = "B"
    latest.pending_player_sessions = { { userid = "wilson", data = "17 gold" } }
    env.store(latest, true)

    local disk = env.ctx().disk
    index:Save(assert)
    disk[env.key(1, "Master", "world_mock")] = DataDumper(old)
    local loaded = ShardIndex()
    ShardGameIndex = loaded
    loaded:LoadShardInSlot(1, "Master", function(ok) assert(ok ~= false) end)
    local data
    loaded:GetSaveData(function(value) data = value end)
    assert(data and data.snapshot.players[1] == "wilson")
    assert(env.read(latest.file_id).pending_player_sessions[1].data == "17 gold")
    assert(not snapshot.CanRollbackTo(loaded, 3))
end)

env.test("a checkpoint cannot restore a different world index with the same session", function()
    local index = env.get_index()
    env.store(env.active(), true)
    local old = save_checkpoint(index)
    old.map.persistdata.world_index_checkpoint.state.file_id = "forest"
    env.set_snapshot(12)
    save_checkpoint(index)
    local restored
    snapshot.Restore(index, old, function(ok) restored = ok end)
    assert(restored == false and env.read("forest") == nil)
end)

env.test("a restored parent starts a fresh visit before the next save", function()
    local index = env.get_index()
    index.worldindex = ShardWorldIndex(index)
    local parent = env.store(env.active("forest"), true)
    save_checkpoint(index)
    parent.active = false
    env.store(parent, true)
    local child = {
        file_id = "adventure", active = false, parent_world_index_state = env.copy(parent),
        home = { session_id = "B" }, current_session_id = "CHAPTER",
    }
    env.store(child)
    env.set_snapshot(12)
    index.worldindex:RestoreParentWorldIndex(child, assert)
    assert(not snapshot.CanRollbackTo(index, 10))
    assert(env.read("forest").transaction.id ~= parent.transaction.id)
    save_checkpoint(index)
    assert(not snapshot.CanRollbackTo(index, 10) and snapshot.CanRollbackTo(index, 12))
end)

env.test("a missing or empty primary shard index cannot erase an inactive world", function()
    local parked = env.active()
    parked.active = false
    parked.finished_at = 1
    env.store(parked)
    local disk = env.ctx().disk
    local key = env.key(1, "Master", "shardindex_porkland")
    local original = disk[key]
    for _, raw in ipairs({ "", DataDumper({ version = 5, world = { options = {} }, server = {} }) }) do
        disk[env.key(1, "Master", "shardindex")] = raw
        local loaded = ShardIndex()
        ShardGameIndex = loaded
        loaded:LoadShardInSlot(1, "Master", noop)
        assert(loaded.world_index_load_failed and not pcall(loaded.IsEmpty, loaded))
        loaded:Delete(function(ok) assert(ok == false) end, true)
        assert(original == disk[key])
    end
    local fresh = ShardIndex()
    fresh:NewShardInSlot(1, "Master")
    local saved
    fresh:Save(function(ok) saved = ok end)
    assert(saved == false and original == disk[key])
    fresh:NewShardInSlot(2, "Master")
    fresh:Save(function(ok) saved = ok end)
    assert(saved and original == disk[key])
end)

env.test("frontend slot allocation reserves inactive worlds on either shard", function()
    local disk = env.ctx().disk
    local old_frontend, old_getfiles, old_save = IsInFrontEnd, TheSim.GetSaveFiles, SaveGameIndex
    IsInFrontEnd = function() return true end
    SaveGameIndex = {}
    function TheSim:GetSaveFiles() return { [1] = false, [2] = true, [3] = false } end
    local parked = env.active()
    parked.active = false
    disk[env.key(1, "Master", "shardindex_porkland")] = DataDumper(parked)
    disk[env.key(2, "Caves", "shardindex_caves")] = DataDumper({ file_id = "caves", current_session_id = "D" })
    local slots = ShardSaveIndex()
    local loaded
    slots:Load(function() loaded = true end)
    assert(loaded and not slots:IsSlotEmpty(1) and not slots:IsSlotEmpty(2))
    assert(slots:GetNextNewSlot("local") == 3)
    local old_slots = ShardSaveGameIndex
    ShardSaveGameIndex = slots
    local module = "screens/redux/servercreationscreen"
    local original = package.loaded[module]
    local screen = { ValidateSettings = function() return true end }
    package.loaded[module] = screen
    dofile("main/frontend.lua")
    assert(not screen.ValidateSettings({ save_slot = 1 }))
    assert(screen.ValidateSettings({ save_slot = 3 }))
    package.loaded[module], ShardSaveGameIndex = original, old_slots
    IsInFrontEnd, TheSim.GetSaveFiles, SaveGameIndex = old_frontend, old_getfiles, old_save
end)

env.test("frontend rejects rollback while transition recovery is pending", function()
    local disk = env.ctx().disk
    disk[env.key(1, "Master", "shardindex")] = DataDumper({ session_id = "B", world = { options = {} } })
    disk[env.key(1, "Master", "shardindex_manifest")] = DataDumper({ transition_undo = {} })
    local accepted
    require("modules/slot").Read(1, "Master", function(index) accepted = index ~= nil end)
    assert(accepted == false)
end)

env.test("a prepared inactive destination blocks source saves until resolved", function()
    local index = env.get_index()
    env.store(env.active("forest"), true)
    local target = { file_id = "caves", active = false }
    for _, field in ipairs({ "secondary_transition", "secondary_finalize_pending" }) do
        target[field] = { request_id = "pending" }
        env.store(target, true)
        local result
        snapshot.BeforeSave(index, function(ok) result = ok end)
        assert(result == false and env.read("forest").last_saved_snapshot == nil)
        target[field] = nil
    end
    index.world_index_undo = {}
    snapshot.BeforeSave(index, function(ok) assert(ok == false) end)
    index.world_index_undo = nil
    index.world_index_transition_running = true
    snapshot.BeforeSave(index, assert)
end)

local function with_rollback(fn)
    local original_handler, original_decode = AddShardModRPCHandler, DecodeAndUnzipString
    local original_rollback, original_shards = WorldRollbackFromSim, ShardList
    local handlers, truncations = {}, {}
    AddShardModRPCHandler = function(_, name, handler) handlers[name] = handler end
    DecodeAndUnzipString = function(value) return value end
    WorldRollbackFromSim = function(count) table.insert(truncations, count) end
    dofile("main/rollback.lua")
    TheWorld.ismastershard = true
    ShardList = { ["2"] = true }
    local ctx = env.ctx()
    env.store(env.active(), true)
    save_checkpoint(ctx.index)
    env.set_snapshot(12)
    fn(ctx, handlers, truncations)
    WorldRollbackFromSim, ShardList = original_rollback, original_shards
    AddShardModRPCHandler, DecodeAndUnzipString = original_handler, original_decode
end

env.test("a secondary rejecting the target snapshot prevents Master truncation", function()
    with_rollback(function(ctx, handlers, truncations)
        assert(WorldRollbackFromSim(2))
        local check = ctx.sent[1]
        assert(check.rpc == "CheckRollback" and check.data.target == 10 and #truncations == 0)
        local caves = { rollback_session_id = "D", rollback_min_snapshot = 11, rollback_checkpoint_saved = true }
        TheWorld.ismastershard = false
        ShardGameIndex = { world_index_state = caves, GetSession = function() return "D" end }
        handlers.CheckRollback("1", check.data)
        ctx.tasks[#ctx.tasks].fn()
        local reply = ctx.sent[2]
        assert(reply.rpc == "CheckRollbackReply" and reply.data.approved == false)
        TheWorld.ismastershard = true
        ShardGameIndex = ctx.index
        handlers.CheckRollbackReply("2", reply.data)
        assert(not ctx.index.world_index_rollback_pending and #truncations == 0)
    end)
end)

env.test("online rollback waits for every shard and ignores repeated or stale replies", function()
    with_rollback(function(ctx, handlers, truncations)
        ShardList["3"] = true
        assert(WorldRollbackFromSim(2))
        assert(WorldRollbackFromSim(2) == false)
        local yes = { id = ctx.sent[1].data.id, approved = true }
        handlers.CheckRollbackReply("2", yes)
        handlers.CheckRollbackReply("2", yes)
        handlers.CheckRollbackReply("3", { id = "earlier", approved = true })
        assert(#truncations == 0 and ctx.index.world_index_rollback_pending)
        handlers.CheckRollbackReply("3", yes)
        ctx.tasks[#ctx.tasks].fn()
        handlers.CheckRollbackReply("3", yes)
        assert(#truncations == 1 and truncations[1] == 2)
        assert(ctx.tasks[1].cancelled and not ctx.index.world_index_rollback_pending)
    end)
end)

env.test("a missing file on the third shard vetoes rollback before truncation", function()
    with_rollback(function(ctx, handlers, truncations)
        ShardList["7"] = true
        local list = TheNet.ListSnapshots
        function TheNet:ListSnapshots(id)
            return { { snapshot_id = id == "D" and 9 or 10, world_file = "saved" } }
        end
        assert(WorldRollbackFromSim(2))
        local check = ctx.sent[1].data
        handlers.CheckRollbackReply("2", { id = check.id, approved = true })
        TheWorld.ismastershard = false
        ShardGameIndex = { GetSession = function() return "D" end }
        handlers.CheckRollback("1", check)
        ctx.tasks[#ctx.tasks].fn()
        local reply = ctx.sent[3].data
        assert(reply.approved == false, "missing target snapshot was approved")
        TheWorld.ismastershard, ShardGameIndex = true, ctx.index
        handlers.CheckRollbackReply("7", reply)
        assert(#truncations == 0 and not ctx.index.world_index_rollback_pending)
        TheNet.ListSnapshots = list
    end)
end)

env.test("a timeout, changed snapshot or disconnected shard cancels online rollback", function()
    with_rollback(function(ctx, handlers, truncations)
        assert(WorldRollbackFromSim(2))
        ctx.tasks[1].fn()
        handlers.CheckRollbackReply("2", { id = ctx.sent[1].data.id, approved = true })
        assert(#truncations == 0 and not ctx.index.world_index_rollback_pending)
        assert(WorldRollbackFromSim(2))
        handlers.CheckRollbackReply("2", { id = ctx.sent[2].data.id, approved = true })
        env.set_snapshot(13)
        ctx.tasks[#ctx.tasks].fn()
        assert(#truncations == 0 and not ctx.index.world_index_rollback_pending)
        assert(WorldRollbackFromSim(2))
        handlers.CheckRollbackReply("2", { id = ctx.sent[3].data.id, approved = true })
        ShardList = {}
        ctx.tasks[#ctx.tasks].fn()
        assert(#truncations == 0 and not ctx.index.world_index_rollback_pending)
        WorldRollbackFromSim(2)
        assert(#truncations == 1)
    end)
end)

env.test("rollback restores offline arrivals and the post-trade chest before returning home", function()
    local index = env.get_index()
    local players = require("modules/players")
    local state = env.active("shipwrecked")
    state.home.session_id = "FOREST"
    env.store(state, true)
    -- Forest and cave records after Alice split ten gold with Bob and the chest.
    local function session(userid, origin, gold)
        local data = { prefab = "wilson", data = { inventory = { gold = gold } } }
        return { userid = userid, origin_session_id = origin, data = DataDumper(data) }
    end
    local roster = { session("alice", "FOREST", 3), session("bob", "FOREST", 4), session("carol", "CAVE", 2) }
    local function migrate(input, destination)
        local records
        players.InjectPlayerSessionsIntoWorld(index, input, destination, DataDumper({ ents = {} }),
            function(ok, output) assert(ok) records = output end)
        return assert(records)
    end
    local function checkpoint(number, gold)
        env.set_snapshot(number)
        snapshot.BeforeSave(index, assert)
        local saved = snapshot.Attach(index, { map = DataDumper({ persistdata = { chest = gold } }) }, "B")
        snapshot.AfterSave(index, assert)
        local ok, map = RunInSandboxSafe(saved.map)
        assert(ok)
        return { map = map, meta = { session_identifier = "B" } }
    end
    state.pending_player_sessions = migrate(roster, "B")
    state.pending_player_session_id = "B"
    assert(not snapshot.CanRollbackTo(index, 2))
    local original = checkpoint(3, 3)
    state.pending_player_sessions = { session("bob", "B", 1) }
    checkpoint(4, 0)
    assert(snapshot.CanRollbackTo(index, 3))
    snapshot.Restore(index, original, assert)
    local restored = env.state_store.GetState(index)
    assert(restored.last_saved_snapshot == 3)
    local returning = migrate(restored.pending_player_sessions, "FOREST")
    local total = original.map.persistdata.chest
    local expected = { alice = 3, bob = 4, carol = 2 }
    for _, record in ipairs(returning) do
        local ok, parsed = RunInSandboxSafe(record.data)
        local gold = parsed.data.inventory.gold
        assert(ok and gold == expected[record.userid])
        expected[record.userid] = nil
        total = total + gold
    end
    assert(not next(expected) and total == 12)
    assert(not snapshot.CanRollbackTo(index, 2))
end)

env.test("returning to a saved forest starts a new rollback range", function()
    local index = env.get_index()
    local state = env.active("shipwrecked")
    state.active = false
    state.current_session_id = "ISLANDS"
    state.home.session_id = "B"
    state.finished_at = 1
    env.store(state, true)
    env.set_snapshot(3)
    local forest = save_checkpoint(index)
    state.active = true
    state.transaction.id = "voyage"
    index.session_id = "ISLANDS"
    TheWorld.meta.session_identifier = index.session_id
    snapshot.BeginVisit(state)
    env.set_snapshot(5)
    save_checkpoint(index)
    state.active, state.finished_at, state.transaction.id = false, 2, "return"
    index.session_id, TheWorld.meta.session_identifier = "B", "B"
    snapshot.BeginVisit(state)
    assert(not snapshot.CanRollbackTo(index, 3))
    env.set_snapshot(4)
    local returned = save_checkpoint(index)
    env.set_snapshot(5)
    save_checkpoint(index)
    local ok
    snapshot.Restore(index, forest, function(success) ok = success end)
    assert(ok == false and not snapshot.CanRollbackTo(index, 3))
    assert(snapshot.CanRollbackTo(index, 4))
    snapshot.Restore(index, returned, assert)
    assert(index:GetSession() == "B" and env.state_store.GetState(index).last_saved_snapshot == 4)
end)
