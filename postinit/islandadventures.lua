local G = GLOBAL
local enabled = false
local world = require("modules/world")
local selecting = {}
local offers = {}

local function get_switch_target(destination)
    local index = G.ShardGameIndex and G.ShardGameIndex.worldindex
    if index == nil then
        return
    end
    local dimensions = G.CONSTANT_DIMENSIONS
    local target
    if destination == dimensions.SHIPWRECKED then
        target = "shipwrecked"
    elseif destination == dimensions.FOREST then
        target = "forest"
    elseif destination == dimensions.PORKLAND then
        target = "porkland"
    end
    if target == nil or target == index:GetRuntimeWorldType() then
        return
    end
    local state = index:GetState()
    if state and state.active and state.managed_externally then
        return
    end
    if target == "porkland" and not world.ValidateWorldIndexGeneratedLevel({ world_type = target }) then
        return
    end
    return target
end

local function patch_portal(inst)
    if not G.TheWorld.ismastersim then
        return
    end
    local portal = inst.components.worthyportal
    if portal == nil then
        return
    end
    local start_selecting = portal.StartSelecting
    function portal:StartSelecting(player)
        -- The destination popup is populated synchronously by the selection state.
        selecting[inst] = player
        local started = start_selecting(self, player)
        selecting[inst] = nil
        return started
    end

    local stop_selecting = portal.StopSelecting
    function portal:StopSelecting(player)
        if player ~= nil then
            offers[player] = nil
        end
        return stop_selecting(self, player)
    end

    local start_voyage = portal.StartVoyage
    function portal:StartVoyage(player, destination)
        local offered = offers[player]
        if not enabled or offered == nil or offered.portal ~= inst or not offered.targets[destination] then
            if enabled and not G.Shard_GetConnectedDimensions()[destination] then
                self:StopSelecting(player)
                return false, "WORLDNOTAVAILABLE"
            end
            return start_voyage(self, player, destination)
        end
        local target = get_switch_target(destination)
        if not target or G.Shard_GetConnectedDimensions()[destination] or
            not G.ShardWorldIndex:CanPlayerSwitchWorld(player) or self:IsOccupied() or
            not self.selectors[player] or not player:IsNear(inst, self.range) then
            self:StopSelecting(player)
            return false, "WORLDNOTAVAILABLE"
        end

        self:StopSelecting(player)
        G.ShardGameIndex.worldindex:RequestWorldDestination(target, {
            reason = inst.prefab,
            return_if_home = true,
        }, function(success)
            if not success and player:IsValid() then
                player:PushEvent("actionfailed", {
                    action = G.BufferedAction(player, inst, G.ACTIONS.MIGRATE),
                    reason = "WORLDNOTAVAILABLE",
                })
            end
        end)
        return true
    end
end

AddPrefabPostInit("seaworthy", patch_portal)
AddPrefabPostInit("skyworthy", patch_portal)

local pending_checks = {}
local function check_dimension(shardid)
    if not enabled or not G.TheWorld or not G.TheWorld.ismastershard or pending_checks[shardid] then
        return
    end
    pending_checks[shardid] = true
    G.TheWorld:DoStaticTaskInTime(0, function()
        pending_checks[shardid] = nil
        if G.Shard_IsWorldAvailable(shardid) then
            local rpc = G.GetShardModRPC(G.RPC_NAMESPACE, "CheckIslandDimension")
            G.SendModRPCToShard(rpc, shardid, G.TheWorld.meta.session_identifier)
        end
    end)
end

local on_connected = G.rawget(G, "Shard_OnShardConnected")
if on_connected then
    function G.Shard_OnShardConnected(id, ...)
        on_connected(id, ...)
        check_dimension(id)
    end
end

AddSimPostInit(function()
    if not G.TheWorld or not G.TheWorld.ismastersim or not G.rawget(G, "GetValidWorthyPortalDestinations") then
        return
    end
    local levels = require("map/levels")
    local shipwrecked = "SURVIVAL_SHIPWRECKED_CLASSIC"
    local volcano = "SURVIVAL_VOLCANO_CLASSIC"
    if not levels.GetDataForWorldGenID(shipwrecked, true) or not levels.GetDataForSettingsID(shipwrecked, true) or
        not levels.GetDataForWorldGenID(volcano, true) or not levels.GetDataForSettingsID(volcano, true) then
        return
    end
    if not G.GetRegisteredWorld("shipwrecked") then
        local ok = G.RegisterWorld({
            id = "shipwrecked",
            aliases = { "sw" },
            world_type = "shipwrecked",
            world_tags = { "island" },
            worldgen_preset = shipwrecked,
            settings_preset = shipwrecked,
            secondary_file_id = "volcano",
            secondary = {
                world_type = "volcano",
                location = "volcanoworld",
                worldgen_preset = volcano,
                settings_preset = volcano,
            },
        })
        if not ok then
            return
        end
    end

    enabled = true
    if G.TheWorld.ismastershard then
        for id in G.pairs(G.ShardList) do
            check_dimension(id)
        end
    end
    local get_destinations = G.GetValidWorthyPortalDestinations
    G.GetValidWorthyPortalDestinations = function(inst)
        local destinations = get_destinations(inst)
        local player = selecting[inst]
        if player == nil or not G.ShardWorldIndex:CanPlayerSwitchWorld(player) then
            return destinations
        end
        local targets = {}
        offers[player] = { portal = inst, targets = targets }
        local dimensions = G.CONSTANT_DIMENSIONS
        local connected = G.Shard_GetConnectedDimensions()
        for _, id in ipairs({ dimensions.FOREST, dimensions.SHIPWRECKED, dimensions.PORKLAND }) do
            if not table.contains(destinations, id) and not connected[id] and get_switch_target(id) then
                targets[id] = true
                table.insert(destinations, id)
            end
        end
        return destinations
    end
end)
