local env, setup_seaworthy = ...

-- Vanilla worldgen passes a serialized world to the index and loads the
-- updated string from the completion callback's savedata upvalue.
local function generate(index, id, data)
    local original_util, original_serialize = ToolUtil, SerializeWorldSession
    local globals = setmetatable({ debug = env.copy(debug) }, { __index = _G })
    setfenv(assert(loadfile("main/toolutil.lua")), { GLOBAL = globals, env = {} })()
    ToolUtil = globals.ToolUtil
    SerializeWorldSession = function(raw, ...)
        local ok, decoded = RunInSandboxSafe(raw)
        assert(ok)
        original_serialize(decoded, ...)
    end
    local savedata = DataDumper(data)
    local snapshot
    index:OnGenerateNewWorld(savedata, "", id, function(ok)
        assert(ok ~= false)
        local parsed, loaded = RunInSandboxSafe(savedata)
        assert(parsed)
        snapshot = loaded
    end)
    ToolUtil, SerializeWorldSession = original_util, original_serialize
    return assert(snapshot)
end

local function rollback_before_login(index, state)
    local function save(number)
        env.set_snapshot(number)
        env.snapshot.BeforeSave(index, assert)
        local encoded = env.snapshot.Attach(index, { map = DataDumper({ persistdata = {} }) }, index:GetSession())
        env.snapshot.AfterSave(index, assert)
        local ok, map = RunInSandboxSafe(encoded.map)
        assert(ok)
        return { map = map, meta = { session_identifier = index:GetSession() } }
    end
    local first = save(3)
    local offline = require("modules/players").SessionListToMap(state.pending_player_sessions).carol
    local ok, data = RunInSandboxSafe(offline.data)
    assert(ok and data.data.inventory.log == 13)
    data.data.inventory.log = 1
    offline.data = DataDumper(data)
    save(4)
    assert(env.snapshot.CanRollbackTo(index, 3))
    env.snapshot.Restore(index, first, assert)
    return index.worldindex:GetState()
end

local function run_voyage(with_caves, offline_until_return, six, admin_only, remote)
    local ctx = env.ctx()
    local index = ctx.index
    local portal = setup_seaworthy()
    local saved = {
        SpawnPrefab, Ents, RestoreSnapshotUserSession, ResumeExistingUserSession,
        TheNet.GetUserSessionFile, TheNet.DeserializeUserSession, TheNet.GetWorldSessionFileInClusterSlot,
        env.shards.RestartCurrentSlotAfterShardRPC, DeleteUserSession, AddPlayerPostInit, AddPrefabPostInit,
    }
    env.shards.RestartCurrentSlotAfterShardRPC = noop
    index.world.options = { id = "SURVIVAL_TOGETHER", location = "forest" }
    local levels = package.loaded["map/levels"]
    local function level(id)
        local location = id == "SURVIVAL_VOLCANO_CLASSIC" and "volcanoworld" or "shipwrecked"
        return { id = id, location = location, overrides = {} }
    end
    package.loaded["map/levels"] = { GetDataForWorldGenID = level, GetDataForSettingsID = level }
    assert(RegisterWorld({ id = "shipwrecked", world_type = "shipwrecked",
        worldgen_preset = "SURVIVAL_SHIPWRECKED_CLASSIC", settings_preset = "SURVIVAL_SHIPWRECKED_CLASSIC",
        secondary_file_id = "volcano", secondary = {
            world_type = "volcano", location = "volcanoworld",
            worldgen_preset = "SURVIVAL_VOLCANO_CLASSIC", settings_preset = "SURVIVAL_VOLCANO_CLASSIC",
        } }))
    function TheWorld:HasTag(tag)
        return tag == (self.meta.session_identifier == "B" and "forest" or "shipwrecked")
    end
    function TheNet:GetWorldSessionFileInClusterSlot(_, _, id) return "world_"..id end
    local function world_data(id, prefab)
        return {
            meta = { session_identifier = id }, map = { prefab = prefab, topology = {} },
            ents = { multiplayer_portal = { { x = 12, z = 7 } } },
        }
    end
    ctx.disk[env.key(1, "Master", "world_B")] = DataDumper(world_data("B", "forest"))

    local init_player, init_world
    AddPlayerPostInit = function(fn) init_player = fn end
    AddPrefabPostInit = function(_, fn) init_world = fn end
    DeleteUserSession = noop
    dofile("postinit/playersessions.lua")
    function TheWorld:AddComponent(name)
        self.components[name] = require("components/"..name)(self)
    end
    local function load_world(data)
        TheWorld.components = {}
        init_world(TheWorld)
        local sessions = TheWorld.components.swi_playersessions
        if data then
            local ok, restored = RunInSandboxSafe(DataDumper(data))
            assert(ok)
            sessions:OnLoad(restored)
        end
        return sessions
    end
    local sessions = load_world()
    local accounts = {
        { id = "admin", prefab = "wilson", item = "goldnugget", count = 7 },
        { id = "bob", prefab = "wendy", item = "flint", count = 5 },
        { id = "carol", prefab = "willow", item = "log", count = 11 },
    }
    if six then
        accounts[4] = { id = "dan", prefab = "woodie", item = "rocks", count = 14 }
        accounts[5] = { id = "eve", prefab = "winona", item = "twigs", count = 15 }
        accounts[6] = { id = "frank", prefab = "wes", item = "cutgrass", count = 16 }
    end
    local temporary
    SpawnPrefab = function(prefab)
        local p = { prefab = prefab, Physics = { Teleport = noop }, player_classified = { entity = {} } }
        p.Transform = { GetWorldPosition = function() return 0, 0, 0 end }
        function p:GetSaveRecord()
            return { prefab = self.prefab, x = self.x, z = self.z, data = env.copy(self.data) }
        end
        function p:SetPersistData(data) self.data = env.copy(data) end
        function p:IsNear() return true end
        function p:IsValid() return true end
        function p:PushEvent(event) error(event) end
        init_player(p)
        temporary = p
        return p
    end
    local files = {}
    function TheNet:GetUserSessionFile(id, userid)
        local key = id.."/"..userid
        return files[key] and key
    end
    function TheNet:DeserializeUserSession(file, cb) cb(true, DataDumper(files[file])) end
    local function save_player(p)
        files[index:GetSession().."/"..p.userid] = p:GetSaveRecord()
    end
    ResumeExistingUserSession = function(data, guid)
        Ents[guid]:SetPersistData(data.data)
        return Ents[guid]
    end
    RestoreSnapshotUserSession = function() error("Missing migrated record") end
    dofile("scripts/modules/players.lua").InstallSnapshotHooks(function(record)
        return record.x, record.y or 0, record.z
    end)
    for i, account in ipairs(accounts) do
        local p = SpawnPrefab(account.prefab)
        p.userid = account.id
        p.data = { inventory = { [account.item] = account.count }, durability = 80 + i }
        AllPlayers[i] = p
        save_player(p)
    end
    local caves
    if with_caves then
        caves = assert(loadfile("tests/cave_voyage.lua"))(env, ctx, load_world, world_data, six and 2 or 1)
    end
    local function logout()
        if admin_only then
            save_player(table.remove(AllPlayers))
            save_player(table.remove(AllPlayers))
            assert(#AllPlayers == 1 and AllPlayers[1].userid == "admin" and #sessions:GetOffline() == 2)
            return
        end
        if six then
            for i = 6, 4, -2 do
                local offline, online = table.remove(AllPlayers), table.remove(AllPlayers)
                for _, migrant in ipairs({ offline, online }) do
                    migrant.migration = { worldid = "1" }
                    save_player(migrant)
                    migrant.migration = nil
                end
                accounts[i].count = accounts[i].count + 2
                offline.data.inventory[accounts[i].item] = accounts[i].count
                caves.logout(offline, tostring(i / 2), online)
            end
            save_player(table.remove(AllPlayers))
            assert(#AllPlayers == 1 and #sessions:GetOffline() == 1)
            if remote then
                save_player(table.remove(AllPlayers))
                assert(#AllPlayers == 0)
            end
            return
        end
        local p = table.remove(AllPlayers, 3)
        if caves then
            p.migration = { worldid = "1" }
            save_player(p)
            p.migration = nil
            assert(not sessions:GetOffline())
            accounts[3].count = accounts[3].count + 2
            p.data.inventory.log = accounts[3].count
            caves.logout(p)
            return
        end
        save_player(p)
        sessions = load_world(sessions:OnSave())
        assert(#sessions:GetOffline() == 1)
    end
    local maps = {}
    local function travel(id, dimension, stay_offline)
        local source = index:GetSession()
        maps[source] = env.copy(sessions:OnSave())
        for _, p in ipairs(AllPlayers) do save_player(p) end
        local sender
        if remote and id == "C" then
            sender = maps.C and "3" or "2"
            caves.forward(sender, portal, dimension)
        else
            local admin = AllPlayers[1]
            assert(portal:StartSelecting(admin))
            assert(portal:StartVoyage(admin, dimension) == true)
        end
        if caves then
            caves.switch(id, sender)
        else
            ctx.tasks[#ctx.tasks].fn()
        end
        Settings.world_index_transition = "seaworthy"
        local loaded = ShardIndex()
        ShardGameIndex = loaded
        loaded:LoadShardInSlot(1, "Master", function(ok) assert(ok ~= false) end)
        local snapshot
        if id == "C" and not maps.C then
            snapshot = generate(loaded, id, world_data(id, "shipwrecked"))
            ctx.disk[env.key(1, "Master", "world_C")] = DataDumper(snapshot)
            if admin_only then
                -- Discard runtime state after worldgen and before restoring any player.
                Settings.world_index_transition = nil
                loaded = ShardIndex()
                ShardGameIndex = loaded
                loaded:LoadShardInSlot(1, "Master", function(ok) assert(ok ~= false) end)
                snapshot = nil
                loaded:GetSaveData(function(data) snapshot = data end)
            end
        else
            loaded:GetSaveData(function(data) snapshot = data end)
        end
        assert(loaded:GetSession() == id)
        assert(snapshot and #snapshot.snapshot.players == #accounts)
        loaded.SaveCurrent = index.SaveCurrent
        index = loaded
        Settings.world_index_transition = nil
        TheWorld.meta.session_identifier = id
        AllPlayers, Ents = {}, {}
        sessions = load_world(maps[id])
        local state = index.worldindex:GetState()
        assert(state.pending_player_session_id == id and #state.pending_player_sessions == #accounts)
        if six then
            local by_id = require("modules/players").SessionListToMap(state.pending_player_sessions)
            assert(GetTableSize(by_id) == 6)
            if id == "C" then
                assert(by_id.dan.origin_session_id == "D" and by_id.frank.origin_session_id == "D2")
                assert(by_id.bob.origin_session_id == "B")
            end
        elseif caves and id == "C" then
            if not maps.C and not offline_until_return then
                state = rollback_before_login(index, state)
            end
            local session = assert(state.pending_player_sessions[3])
            assert(session.userid == "carol" and session.origin_session_id == "D" and session.from_secondary)
            local ok, data = RunInSandboxSafe(session.data)
            assert(ok and (data.x - 12)^2 + (data.z - 7)^2 <= 65)
            assert(data.data.migration.worldid == "1")
        elseif offline_until_return and id == "B" then
            local session = assert(require("modules/players").SessionListToMap(state.pending_player_sessions).carol)
            assert(session.userid == "carol" and session.origin_session_id == "C")
            local ok, data = RunInSandboxSafe(session.data)
            assert(ok and data.data.migration.worldid == "1" and data.data.migration.sessionid == "C")
            assert(data.prefab == "willow" and data.data.inventory.log == accounts[3].count)
            assert(index:GetShard() == "Master" and index.worldindex:GetRuntimeWorldType() == "forest")
        end
        for _, userid in ipairs(snapshot.snapshot.players) do
            temporary = nil
            RestoreSnapshotUserSession(id, userid)
            assert(temporary and temporary.userid == userid and temporary.is_snapshot_user_session)
            save_player(temporary)
        end
        for i, account in ipairs(accounts) do
            local record = assert(files[id.."/"..account.id])
            assert(record.prefab == account.prefab)
            assert(record.data.inventory[account.item] == account.count)
            local offline = six and i % 2 == 0 or not six and (i == 3 or admin_only and i == 2)
            if not stay_offline or not offline then
                local p = SpawnPrefab(record.prefab)
                p.userid = account.id
                Ents[i] = p
                assert(ResumeExistingUserSession(record, i))
                table.insert(AllPlayers, p)
                assert(p.data.inventory[account.item] == account.count and p.data.durability == 80 + i)
                assert(GetTableSize(p.data.inventory) == 1)
                if caves and i == 3 then
                    assert(TheShard:IsMaster() and index:GetShard() == "Master")
                    local world = index.worldindex:GetRuntimeWorldType()
                    assert(world == (id == "C" and "shipwrecked" or "forest"))
                end
            end
        end
        if stay_offline then
            local count = six and 3 or admin_only and 2 or 1
            assert(#AllPlayers == #accounts - count and #state.pending_player_sessions == count)
            assert(#sessions:GetOffline() == count)
            for _, offline in ipairs(state.pending_player_sessions) do
                for _, p in ipairs(AllPlayers) do assert(p.userid ~= offline.userid) end
            end
            return
        end
        assert(not state.pending_player_sessions)
    end
    logout()
    travel("C", CONSTANT_DIMENSIONS.SHIPWRECKED, offline_until_return)
    if not offline_until_return then
        accounts[3].count = 6
        AllPlayers[3].data.inventory.log = 6
    end
    travel("B", CONSTANT_DIMENSIONS.FOREST)
    accounts[3].count = 9
    AllPlayers[3].data.inventory.log = 9
    logout()
    travel("C", CONSTANT_DIMENSIONS.SHIPWRECKED, offline_until_return or not with_caves)
    travel("B", CONSTANT_DIMENSIONS.FOREST)
    local departed = table.remove(AllPlayers, 3)
    departed.migration = { worldid = "1" }
    save_player(departed)
    assert(not sessions:GetOffline())
    departed.migration = nil
    save_player(departed)
    DeleteUserSession(departed)
    assert(not sessions:GetOffline())
    if caves then caves.restore() end
    SpawnPrefab, Ents, RestoreSnapshotUserSession, ResumeExistingUserSession,
        TheNet.GetUserSessionFile, TheNet.DeserializeUserSession, TheNet.GetWorldSessionFileInClusterSlot,
        env.shards.RestartCurrentSlotAfterShardRPC, DeleteUserSession, AddPlayerPostInit, AddPrefabPostInit =
        unpack(saved, 1, 11)
    AllPlayers = {}
    package.loaded["map/levels"] = levels
end

env.test("seaworthy carries a disconnected third player across two round trips", function()
    run_voyage(false)
end)

env.test("one administrator can return with both other players offline", function()
    run_voyage(false, true, false, true)
end)

env.test("seaworthy restores a cave logout on the shipwrecked master across two round trips", function()
    run_voyage(true)
end)

env.test("cave player stays offline until the other two survivors return to the forest", function()
    run_voyage(true, true)
end)

env.test("six players from three shards resume on the islands and return with owned items", function()
    run_voyage(true, false, true)
end)

env.test("three offline players in separate shards resume after the others return", function()
    run_voyage(true, true, true)
end)

env.test("both caves can initiate a voyage with all connected players away from Master", function()
    run_voyage(true, false, true, false, true)
end)
