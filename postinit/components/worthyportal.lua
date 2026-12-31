local AddComponentPostInit = AddComponentPostInit
GLOBAL.setfenv(1, GLOBAL)

local travel = require("modules/world_travel")
local offer_id = 0

local function supports_world_switch(inst)
    return TheWorld.swi_islandadventures and (inst.prefab == "seaworthy" or inst.prefab == "skyworthy")
end

local function get_switch_target(destination)
    local index = ShardGameIndex and ShardGameIndex.worldindex
    if index == nil then
        return
    end
    local dimensions = CONSTANT_DIMENSIONS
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
    if not travel.IsAvailable(target) then
        return
    end
    return target
end

AddComponentPostInit("worthyportal", function(portal, inst)
    if not TheWorld.ismastersim then
        return
    end
    portal.swi_offers = {}

    function portal:AddWorldIndexDestinations(destinations)
        local player = self.swi_selecting
        if not ShardWorldIndex:CanPlayerSwitchWorld(player) then
            return
        end
        local targets = {}
        offer_id = offer_id + 1
        self.swi_offers[player] = { targets = targets, id = offer_id }
        local dimensions = CONSTANT_DIMENSIONS
        local connected = Shard_GetConnectedDimensions()
        for _, id in ipairs({ dimensions.FOREST, dimensions.SHIPWRECKED, dimensions.PORKLAND }) do
            if not table.contains(destinations, id) and not connected[id] then
                targets[id] = get_switch_target(id)
            end
            if targets[id] then
                table.insert(destinations, id)
            end
        end
    end

    local start_selecting = portal.StartSelecting
    function portal:StartSelecting(player)
        if not supports_world_switch(inst) then
            return start_selecting(self, player)
        end
        -- The destination popup is populated synchronously by the selection state.
        self.swi_selecting = player
        local started = start_selecting(self, player)
        self.swi_selecting = nil
        return started
    end

    -- The host closes the popup synchronously, before the queued destination RPC.
    -- Queue cancellation behind confirmation and ignore it once the offer ends.
    local onclosepopup = portal.onclosepopup
    portal.onclosepopup = function(player, data)
        local offer = portal.swi_offers[player]
        if player == ThePlayer and offer and
            data.popup == POPUPS.WORTHY_SELECT_DESTINATION then
            SendModRPCToServer(GetModRPC(RPC_NAMESPACE, "CloseWorthySelection"), offer.id)
            return
        end
        return onclosepopup(player, data)
    end

    function portal:CloseWorldIndexSelection(player, id)
        local offer = self.swi_offers[player]
        if offer and offer.id == id then
            self:StopSelecting(player)
        end
    end

    local stop_selecting = portal.StopSelecting
    function portal:StopSelecting(player)
        if player then
            self.swi_offers[player] = nil
        end
        return stop_selecting(self, player)
    end

    local function can_travel(player, destination, target)
        return portal.enabled and player:IsValid() and player:IsNear(inst, portal.range)
            and ShardWorldIndex:CanPlayerSwitchWorld(player)
            and not Shard_GetConnectedDimensions()[destination] and target == get_switch_target(destination)
    end

    function portal:RequestWorldIndexDestination(player, destination, target, onfailed)
        local function complete(success)
            if not success and player:IsValid() then
                if onfailed then
                    onfailed()
                end
                player:PushEvent("actionfailed", {
                    action = BufferedAction(player, inst, ACTIONS.MIGRATE),
                    reason = "WORLDNOTAVAILABLE",
                })
            end
        end
        -- Permissions and shard availability can change while the player boards.
        if not can_travel(player, destination, target) then
            complete(false)
            return
        end
        ShardGameIndex.worldindex:RequestWorldDestination(target, {
            reason = inst.prefab,
            return_if_home = true,
        }, complete)
    end

    local start_voyage = portal.StartVoyage
    function portal:StartVoyage(player, destination)
        if not supports_world_switch(inst) then
            return start_voyage(self, player, destination)
        end
        local offered = self.swi_offers[player]
        local target = offered and offered.targets[destination]
        if not target then
            if not Shard_GetConnectedDimensions()[destination] then
                self:StopSelecting(player)
                return false, "WORLDNOTAVAILABLE"
            end
            return start_voyage(self, player, destination)
        end
        if self:IsOccupied() or not self.selectors[player] or not can_travel(player, destination, target) then
            self:StopSelecting(player)
            return false, "WORLDNOTAVAILABLE"
        end

        if not player:HasTag("playerghost") then
            return start_voyage(self, player, destination)
        end
        self:StopSelecting(player)
        self:RequestWorldIndexDestination(player, destination, target)
        return true
    end
end)
