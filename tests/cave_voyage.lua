local env, ctx, load_world, world_data, count = ...
local original_shard, original_save = TheShard, SaveGame
local master_handlers, _, restore_rpc = env.install_rpc()
local caves, peers = {}, {}
for i = 1, count or 1 do
    local id = tostring(i + 1)
    local name = i == 1 and "Caves" or "Caves"..i
    local home = i == 1 and "D" or "D"..i
    local index = ShardIndex()
    index.slot, index.shard, index.session_id = 1, name, home
    index.valid, index.ismaster = true, false
    index.world.options = { id = "DST_CAVE", location = "cave", overrides = {} }
    ctx.disk[env.key(1, name, "world_"..home)] = DataDumper(world_data(home, "cave"))
    caves[id] = {
        id = id, name = name, index = index, home = home, away = "V"..i,
        handlers = env.install_rpc(), components = {}, players = {}, maps = {},
    }
    peers[id] = true
end

local current, master, surface_players, surface_components, surface_session
TheShard = setmetatable({}, { __index = original_shard })
function TheShard:IsSecondary() return current ~= nil end
function TheShard:IsMaster() return current == nil end
function TheShard:GetShardId() return current and current.id or "1" end
SaveGame = function(_, cb) ShardGameIndex:Save(cb) end
local surface_tag = TheWorld.HasTag
function TheWorld:HasTag(tag)
    if current then
        return tag == (self.meta.session_identifier == current.home and "cave" or "volcano")
    end
    return surface_tag(self, tag)
end

local function enter_secondary(shard)
    assert(not current)
    current = shard
    master, surface_players = ShardGameIndex, AllPlayers
    surface_components, surface_session = TheWorld.components, TheWorld.meta.session_identifier
    ShardGameIndex, AllPlayers, ShardList = shard.index, shard.players, { ["1"] = true }
    TheWorld.ismastershard, TheWorld.components = false, shard.components
    TheWorld.meta.session_identifier = shard.index:GetSession()
end

local function enter_master()
    current.components, current.players = TheWorld.components, AllPlayers
    current = nil
    ShardGameIndex, AllPlayers, ShardList = master, surface_players, peers
    TheWorld.ismastershard, TheWorld.components = true, surface_components
    TheWorld.meta.session_identifier = surface_session
end

function TheWorld:PushEvent(event, data)
    assert(event == "ms_playerdespawnandmigrate" and data.worldid == "1")
    local p = table.remove(AllPlayers)
    assert(data.player == p)
    p.migration = { worldid = current.id }
    p:GetSaveRecord()
    p.migration = nil
    table.insert(surface_players, p)
end

local function logout(player, id, online)
    enter_secondary(caves[id or "2"])
    assert(current.index:GetSession() == current.home)
    local sessions = current.components.swi_playersessions or load_world()
    AllPlayers = { player }
    player.x, player.z = 340, 420
    player:GetSaveRecord()
    AllPlayers = {}
    sessions = load_world(sessions:OnSave())
    assert(sessions:GetOffline()[1].userid == player.userid)
    if online then
        AllPlayers = { online }
        online:GetSaveRecord()
    end
    enter_master()
end

-- Each secondary has its own RPC state. Deliver both requests before any reply.
local function exchange(name, response)
    local senders = {}
    for _ in pairs(caves) do
        local packet = assert(table.remove(ctx.sent, 1), "Missing "..name)
        assert(packet.rpc == name, packet.rpc)
        enter_secondary(caves[packet.shardid])
        current.handlers[name]("1", env.copy(packet.data), packet.include_offline)
        env.run_task(ctx, 0)
        table.insert(senders, current.id)
        enter_master()
    end
    for _, id in ipairs(senders) do
        local packet = assert(table.remove(ctx.sent, 1))
        assert(packet.rpc == response and packet.shardid == "1")
        master_handlers[response](id, env.copy(packet.data))
    end
end

local function forward(id, portal, dimension)
    enter_secondary(caves[id])
    local admin = assert(AllPlayers[1])
    local lookup = TheNet.GetClientTableForUser
    function TheNet:GetClientTableForUser(userid) return { admin = userid == admin.userid } end
    assert(portal:StartSelecting(admin))
    assert(portal:StartVoyage(admin, dimension))
    TheNet.GetClientTableForUser = lookup
    enter_master()
    local packet = assert(table.remove(ctx.sent, 1))
    assert(packet.rpc == "ForwardWorldIndexTransition" and packet.shardid == "1")
    master_handlers[packet.rpc](id, packet.data)
    master_handlers[packet.rpc](id, packet.data)
    env.run_task(ctx, 0)
end

local function switch(id, sender)
    local outbound = id == "C"
    for _, shard in pairs(caves) do
        enter_secondary(shard)
        shard.maps[shard.index:GetSession()] = env.copy(shard.components.swi_playersessions:OnSave())
        enter_master()
    end
    exchange("ForcePlayersToMaster", "MigratingPlayers")
    env.run_task(ctx, SECONDARY_SHARD_SETTLE_DELAY)
    local prepare = outbound and "BeginSecondaryWorldIndex" or "ReturnSecondaryWorldIndex"
    for _, name in ipairs({ prepare, "CommitSecondaryWorldIndex", "FinalizeSecondaryWorldIndex" }) do
        exchange(name, "SecondaryWorldIndexReply")
        if name ~= "FinalizeSecondaryWorldIndex" then env.run_task(ctx, 0) end
    end
    if sender then
        env.run_task(ctx, 0)
        local response = assert(table.remove(ctx.sent, 1))
        assert(response.rpc == "ForwardWorldIndexTransitionReply" and response.data.success)
        assert(response.shardid == sender)
        enter_secondary(caves[sender])
        current.handlers[response.rpc]("1", response.data)
        enter_master()
    end
    assert(#ctx.sent == 0)
    for _, shard in pairs(caves) do
        enter_secondary(shard)
        Settings.world_index_transition = "seaworthy"
        local loaded = ShardIndex()
        shard.index, ShardGameIndex = loaded, loaded
        loaded:LoadShardInSlot(1, shard.name, function(ok) assert(ok ~= false) end)
        if outbound and not shard.maps[shard.away] then
            local data = world_data(shard.away, "volcanoworld")
            loaded:OnGenerateNewWorld(data, "", shard.away, function(ok) assert(ok ~= false) end)
            ctx.disk[env.key(1, shard.name, "world_"..shard.away)] = DataDumper(data)
            assert(not data.snapshot or #data.snapshot.players == 0)
        end
        local target = outbound and shard.away or shard.home
        assert(loaded:GetSession() == target)
        TheWorld.meta.session_identifier = target
        assert(not loaded.worldindex:GetState().pending_player_sessions)
        assert(not load_world(shard.maps[target]):GetOffline())
        enter_master()
    end
end

local function restore()
    restore_rpc()
    TheShard, SaveGame, ShardList = original_shard, original_save, {}
end

return { logout = logout, switch = switch, restore = restore, forward = forward }
