local env = ...
local players = require("modules/players")
local shards = env.shards

env.test("conflicting offline records never depend on shard reply order", function()
    local index = env.get_index()
    for _, order in ipairs({ { "2", "3" }, { "3", "2" } }) do
        local roster = players.BeginTransition(index)
        roster.include_offline = true
        roster.id, roster.waiting = "transfer", { ["2"] = true, ["3"] = true }
        for _, id in ipairs(order) do
            local offline = { userid = "alice", data = DataDumper({ prefab = "willow", gold = tonumber(id) }) }
            assert(shards.HandleMigratingPlayers(index, id, {
                request_id = roster.id, users = {}, offline = { offline },
            }))
        end
        players.LockTransitionPlayers(index)
        assert(not players.CaptureTransitionPlayers(index), "ambiguous offline ownership accepted")
        players.FinishTransition(index, false)
    end
end)

local function player(userid, inventory)
    local p = { userid = userid, prefab = "wilson", stored = inventory or {} }
    function p:GetSaveRecord()
        return { prefab = self.prefab, data = { inventory = env.copy(self.stored) } }
    end
    function p:SetPersistData(data)
        self.stored = env.copy(data.inventory)
    end
    return p
end

local function reply(ctx, request_id, operation, phase)
    assert(shards.HandleSecondaryWorldIndexReply("2", {
        request_id = request_id, operation = operation, file_id = "caves", phase = phase, success = true,
    }))
    if phase ~= "finalize" then
        local task = ctx.tasks[#ctx.tasks]
        assert(task.delay == 0)
        task.fn()
    end
end

env.test("return uses the inventory from the source save even when preparation is delayed", function()
    local ctx = env.ctx()
    local index = ctx.index
    index.worldindex = ShardWorldIndex(index)
    env.store(env.active(), true)
    local restart = shards.RestartCurrentSlotAfterShardRPC
    shards.RestartCurrentSlotAfterShardRPC = noop
    local p = player("alice", { gold = 0, flint = 1 })
    local controller = { enabled = true }
    function controller:Enable(value) self.enabled = value end
    function controller:IsEnabled() return self.enabled end
    local inventory = { isopen = true }
    function inventory:Close() self.isopen = false end
    function inventory:Open() self.isopen = true end
    p.components = { playercontroller = controller, inventory = inventory }
    AllPlayers = { p }
    ShardList = { ["2"] = true }
    local source_chest = { gold = 1, flint = 0 }
    local saved_chest
    function index:SaveCurrent(cb)
        assert(not inventory.isopen and not controller.enabled)
        assert(players.CaptureTransitionPlayers(self))
        saved_chest = env.copy(source_chest)
        cb(true)
    end
    ctx.disk[env.key(1, "Master", "world_mock")] = DataDumper({
        map = { prefab = "forest" }, meta = { session_identifier = "HOME" },
    })
    local result
    assert(index.worldindex:RequestWorldReturn("test", function(ok) result = ok end))
    assert(shards.HandleMigratingPlayers(index, "2", { request_id = ctx.sent[1].data, users = {} }))
    ctx.tasks[1].fn()
    local request = ctx.sent[#ctx.sent]
    assert(request.rpc == "ReturnSecondaryWorldIndex")
    -- Even an external script bypassing player controls must not change the saved inventory.
    p.stored, source_chest = source_chest, p.stored
    for _, phase in ipairs({ "prepare", "commit", "finalize" }) do
        reply(ctx, request.data.request_id, request.rpc, phase)
    end
    local pending = env.read("porkland").pending_player_sessions
    local valid, record = RunInSandboxSafe(pending[1].data)
    assert(result and valid and index:GetSession() == "HOME")
    assert(saved_chest.gold + record.data.inventory.gold == 1)
    assert(saved_chest.flint + record.data.inventory.flint == 1)
    ctx.tasks[#ctx.tasks].fn()
    assert(not index.world_index_players and controller.enabled and inventory.isopen)
    shards.RestartCurrentSlotAfterShardRPC = restart
    AllPlayers, ShardList = {}, {}
end)

env.test("migration waits for the departing user and aborts on a roster change before commit", function()
    local ctx = env.ctx()
    local index = ctx.index
    local clients = TheNet.GetClientTable
    function TheNet:GetClientTable() return { { userid = "alice" } } end
    AllPlayers = { player("alice") }
    ShardList = { ["2"] = true }
    local result
    local opts = { target = { type = "existing", session_id = "C" }, force_players_to_master_modname = RPC_NAMESPACE }
    assert(index.worldindex:StartWorldIndex(opts, function(ok) result = ok end))
    AllPlayers[2] = player("other")
    local id = ctx.sent[1].data
    assert(not shards.HandleMigratingPlayers(index, "3", { request_id = id, users = {} }))
    assert(not shards.HandleMigratingPlayers(index, "2", { request_id = "stale", users = {} }))
    assert(shards.HandleMigratingPlayers(index, "2", { request_id = id, users = { "bob" } }))
    ctx.tasks[1].fn()
    assert(env.ctx().saves == 0 and #ctx.sent == 1)
    AllPlayers[2] = player("bob")
    ctx.tasks[2].fn()
    local request = ctx.sent[#ctx.sent]
    assert(request.rpc == "BeginSecondaryWorldIndex")
    assert(#players.CollectPlayerSessions() == 2)
    AllPlayers[2] = nil
    reply(ctx, request.data.request_id, request.rpc, "prepare")
    assert(result == false and not index.world_index_players and index:GetSession() == "B")
    assert(ctx.sent[#ctx.sent].rpc == "AbortSecondaryWorldIndex")
    TheNet.GetClientTable = clients
    AllPlayers, ShardList = {}, {}
end)

env.test("a secondary player arriving during the settle delay prevents a switch", function()
    local ctx = env.ctx()
    local counts = TheShard.GetSecondaryShardPlayerCounts
    local result
    assert(ctx.index.worldindex:StartWorldIndex({
        target = { type = "existing", session_id = "C" }, secondary_shard_wait_timeout = 0,
    }, function(ok) result = ok end))
    function TheShard:GetSecondaryShardPlayerCounts() return 1, 0 end
    ctx.tasks[1].fn()
    assert(result == false and env.ctx().saves == 0 and not ctx.index.world_index_players)
    TheShard.GetSecondaryShardPlayerCounts = counts
end)

env.test("the secondary reports users before despawning them even with stale population counts", function()
    local ctx = env.ctx()
    local original = {
        AddModRPCHandler, AddClientModRPCHandler, AddShardModRPCHandler, AddSimPostInit,
        DecodeAndUnzipString, TheShard.IsSecondary,
    }
    local handlers = {}
    AddModRPCHandler, AddClientModRPCHandler, AddSimPostInit = noop, noop, noop
    AddShardModRPCHandler = function(_, name, fn) handlers[name] = fn end
    DecodeAndUnzipString = function(value) return value end
    dofile("main/RPC.lua")
    local roster = players.BeginTransition(ctx.index)
    roster.include_offline = true
    ShardList = { ["2"] = true }
    shards.SendForcePlayersToMasterRPC(RPC_NAMESPACE, "ForcePlayersToMaster", roster)
    assert(not players.ValidateTransitionPlayers(ctx.index))
    local sent = ctx.sent[1]
    local migrant = player("alice")
    function migrant:IsValid() return true end
    AllPlayers, ShardList = { migrant }, {}
    function TheShard:IsSecondary() return true end
    function TheWorld:PushEvent(name, data)
        assert(name == "ms_playerdespawnandmigrate" and data.player == migrant)
        AllPlayers = {}
    end
    TheWorld.components = { swi_playersessions = require("components/swi_playersessions")(TheWorld) }
    local offline = player("carol", { flint = 8 })
    local record = offline:GetSaveRecord()
    record.x, record.z = 32, 44
    TheWorld.components.swi_playersessions:Record(offline, record)
    handlers[sent.rpc]("1", sent.data, sent.include_offline)
    TheWorld.components = {}
    assert(#AllPlayers == 0)
    ctx.tasks[1].fn()
    local response = ctx.sent[2]
    assert(response.rpc == "MigratingPlayers" and response.data.users[1] == "alice")
    TheShard.IsSecondary = original[6]
    ShardList = { ["2"] = true }
    handlers[response.rpc]("2", response.data)
    assert(not players.ValidateTransitionPlayers(ctx.index))
    AllPlayers = { player("alice") }
    assert(players.ValidateTransitionPlayers(ctx.index))
    players.LockTransitionPlayers(ctx.index)
    assert(players.CaptureTransitionPlayers(ctx.index))
    local sessions = players.CollectPlayerSessions()
    assert(#sessions == 2 and sessions[2].userid == "carol")
    local ok, restored = RunInSandboxSafe(sessions[2].data)
    assert(ok and restored.data.inventory.flint == 8 and not players.GetPlayerPositions(sessions))
    players.FinishTransition(ctx.index, false)
    AddModRPCHandler, AddClientModRPCHandler, AddShardModRPCHandler, AddSimPostInit,
        DecodeAndUnzipString, TheShard.IsSecondary = unpack(original, 1, 6)
end)

env.test("a failed save restores only the controls disabled by this transition", function()
    local ctx = env.ctx()
    local alice, bob = player("alice"), player("bob")
    local function controller(enabled)
        return {
            enabled = enabled,
            Enable = function(self, value) self.enabled = value end,
            IsEnabled = function(self) return self.enabled end,
        }
    end
    alice.components = { playercontroller = controller(true) }
    bob.components = { playercontroller = controller(false) }
    AllPlayers = { alice, bob }
    function ctx.index:SaveCurrent(cb)
        assert(not alice.components.playercontroller.enabled)
        cb(false)
    end
    local result
    assert(ctx.index.worldindex:StartWorldIndex({
        target = { type = "existing", session_id = "C" },
    }, function(ok) result = ok end))
    ctx.tasks[1].fn()
    assert(result == false and alice.components.playercontroller.enabled)
    assert(not bob.components.playercontroller.enabled and not ctx.index.world_index_players)
end)

env.test("custom migration handlers receive the roster handshake before moving users", function()
    local ctx = env.ctx()
    ShardList = { ["2"] = true, ["3"] = true }
    local roster = players.BeginTransition(ctx.index)
    shards.SendForcePlayersToMasterRPC("AdventureMode", "ForcePlayersToMaster", roster)
    assert(#ctx.sent == 2)
    for _, msg in ipairs(ctx.sent) do
        assert(msg.rpc == "RequestMigrationRoster" and msg.data == roster.id)
    end
    assert(shards.HandleMigratingPlayers(ctx.index, "2", { request_id = roster.id, users = {} }))
    assert(not players.ValidateTransitionPlayers(ctx.index))
    assert(shards.HandleMigratingPlayers(ctx.index, "3", { request_id = roster.id, users = { "bob" } }))
    for _, task in ipairs(ctx.tasks) do task.fn() end
    assert(ctx.sent[3].rpc == "ForcePlayersToMaster" and ctx.sent[4].rpc == "ForcePlayersToMaster")
    assert(not players.ValidateTransitionPlayers(ctx.index))
    AllPlayers = { player("bob") }
    assert(players.ValidateTransitionPlayers(ctx.index))
    players.FinishTransition(ctx.index, false)
end)

env.test("snapshot despawn drops an irreplaceable item only once across login and write retry", function()
    local ctx = env.ctx()
    local state = env.active()
    local source = player("alice", { pearl = 1, gold = 5 })
    state.pending_player_session_id = "B"
    state.pending_player_sessions = { players.GetPlayerSaveSession(source) }
    env.store(state, true)
    local saved = {
        SpawnPrefab, Ents, RestoreSnapshotUserSession, ResumeExistingUserSession,
        TheNet.GetUserSessionFile, TheNet.DeserializeUserSession,
    }
    local temporary
    SpawnPrefab = function()
        temporary = player()
        temporary.Physics = { Teleport = noop }
        temporary.player_classified = { entity = {} }
        return temporary
    end
    Ents = { [1] = player("alice") }
    ResumeExistingUserSession = function(data, guid)
        Ents[guid]:SetPersistData(data.data)
        return Ents[guid]
    end
    local user = { prefab = "wilson", data = { inventory = {} }, world_index_arrival = "older" }
    function TheNet:GetUserSessionFile() return "user" end
    function TheNet:DeserializeUserSession(_, fn) fn(true, DataDumper(user)) end
    local hooks = dofile("scripts/modules/players.lua")
    hooks.InstallSnapshotHooks(function() return 0, 0, 0 end)
    RestoreSnapshotUserSession("B", "alice")
    -- Vanilla OnDespawn drops the pearl, then SerializeUserSession saves the remaining inventory.
    assert(temporary.stored.pearl == 1)
    temporary.stored.pearl = nil
    user = temporary:GetSaveRecord()
    ctx.failures.shardindex_porkland = true
    assert(ResumeExistingUserSession(user, 1))
    assert(Ents[1].stored.gold == 5 and not Ents[1].stored.pearl)
    assert(not env.read("porkland").pending_player_sessions)
    assert(not ctx.index.world_index_player_write)
    -- Simulate an older sidecar surviving a crash after the user file was saved.
    Ents[1].stored.gold = 2
    user = Ents[1]:GetSaveRecord()
    state.pending_player_session_id = "B"
    state.pending_player_sessions = { players.GetPlayerSaveSession(source) }
    env.store(state, true)
    RestoreSnapshotUserSession("B", "alice")
    assert(temporary.stored.gold == 2 and not temporary.stored.pearl)
    SpawnPrefab, Ents, RestoreSnapshotUserSession, ResumeExistingUserSession,
        TheNet.GetUserSessionFile, TheNet.DeserializeUserSession = unpack(saved, 1, 6)
end)

env.test("an administrator disconnect before the save releases the single-shard lock", function()
    local ctx = env.ctx()
    local admin = player("admin", { gold = 7 })
    AllPlayers = { admin }
    local result
    assert(ctx.index.worldindex:StartWorldIndex({
        target = { type = "existing", session_id = "C" }, secondary_shard_wait_timeout = 0,
    }, function(ok) result = ok end))
    AllPlayers = {}
    env.run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
    assert(result == false and not ctx.index.world_index_players and not ctx.index.world_index_transition_running)
    assert(env.ctx().saves == 0 and ctx.index:GetSession() == "B")
end)

env.test("multiple cave migrations leave one current offline owner", function()
    local component = require("components/swi_playersessions")
    local pools = { component(TheWorld), component(TheWorld) }
    local p = player("traveller", { gold = 0 })
    for i = 1, 6 do
        local current, other = pools[1 + i % 2], pools[2 - i % 2]
        TheWorld.meta.session_identifier = "cave"..(1 + i % 2)
        p.stored.gold = i
        p.migration = i < 6 and { worldid = tostring(2 + i % 2) } or nil
        current:Record(p, p:GetSaveRecord())
        assert(not other:GetOffline())
        if i < 6 then assert(not current:GetOffline()) end
    end
    local records = pools[1]:GetOffline()
    local ok, record = RunInSandboxSafe(records[1].data)
    assert(ok and #records == 1 and record.data.inventory.gold == 6)
    assert(records[1].origin_session_id == "cave1" and not pools[2]:GetOffline())
end)

local function assert_equal_records(actual, expected)
    if type(expected) ~= "table" then
        assert(actual == expected)
        return
    end
    assert(type(actual) == "table" and GetTableSize(actual) == GetTableSize(expected))
    for k, value in pairs(expected) do
        assert_equal_records(actual[k], value)
    end
end

env.test("full player records preserve nested inventory, stats and ghost state across both directions", function()
    local ctx = env.ctx()
    local source = player("carol")
    source.prefab = "willow"
    local bag = { prefab = "backpack", data = { items = {} } }
    for slot = 1, 8 do
        bag.data.items[slot] = { prefab = "meat", data = { perish = slot * 53 } }
    end
    local data = {
        health = { currenthealth = 77, penalty = 0.25 }, hunger = { hunger = 72 },
        sanity = { current = 84 }, age = { age = 12045 }, temperature = { current = 25 },
        moisture = { moisture = 61 }, debuffable = { poison = { remaining = 33 } },
        builder = { recipes = { "axe", "spear" } }, skilltreeupdater = { unlocked = { test = true } },
        skinner = { skin_name = "willow", clothing = { body = "shirt" } },
        inventory = {
            items = {
                { prefab = "axe", data = { finiteuses = 17 } },
                { prefab = "axe", data = { finiteuses = 43 } },
                { prefab = "bundle", data = { items = { { prefab = "flint", count = 9 } } } },
            },
            equip = { hands = { prefab = "spear", skinname = "custom" }, head = { prefab = "footballhat" }, body = bag },
            activeitem = { prefab = "twigs", count = 3 },
        },
        mod_component = { slots = { "first", "second" }, skills = { 2, 4 } },
    }
    local function transfer(from, to)
        TheWorld.meta.session_identifier = from
        local session = players.GetPlayerSaveSession(source, { prefab = source.prefab, data = env.copy(data) })
        local result
        players.InjectPlayerSessionsIntoWorld(ctx.index, { session }, to, DataDumper({ ents = {} }), function(ok, sessions)
            assert(ok and #sessions == 1)
            result = sessions[1]
        end)
        local ok, record = RunInSandboxSafe(result.data)
        assert(ok and record.prefab == source.prefab and result.userid == "carol")
        assert(record.data.migration.sessionid == from)
        record.data.migration = nil
        assert_equal_records(record.data, data)
        data = record.data
    end
    transfer("B", "C")
    data.is_ghost = true
    data.inventory.items[1].data.finiteuses = 13
    transfer("C", "B")
    assert(data.is_ghost and data.inventory.items[1].data.finiteuses == 13)
end)
