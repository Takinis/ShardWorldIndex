local AddPrefabPostInit = AddPrefabPostInit
GLOBAL.setfenv(1, GLOBAL)

local travel = require("modules/world_travel")

local function patch_portal(inst)
    local portal = inst.components.worthyportal
    if not TheWorld.ismastersim or not portal then
        return
    end

    local voyage
    local function on_state_changed(player)
        if portal.voyager ~= player then
            return
        end
        if player.sg.statemem.portal ~= inst then
            portal:CancelVoyage(player)
        elseif portal.embarked then
            -- Embark teleports the player to the centre of the portal.
            player.sg.statemem.swi_departure = voyage.departure
        end
    end

    local select_destination = portal.ondestinationselectedfn
    portal:SetOnDestinationSelectedFn(function(entity, player, destination)
        local offer = portal.swi_offers[player]
        local target = offer and offer.targets[destination]
        if not target then
            return select_destination(entity, player, destination)
        end

        -- Let Island Adventures handle dismounting, the jump and the seated loop
        -- without attempting to link this portal to a live shard.
        voyage = { destination = destination, target = target, departure = travel.GetDeparture(player) }
        inst:ListenForEvent("newstate", on_state_changed, player)
        return true
    end)

    local cancel_voyage = portal.CancelVoyage
    function portal:CancelVoyage(player)
        if voyage and player and self.voyager == player then
            inst:RemoveEventCallback("newstate", on_state_changed, player)
            if not self.embarked and player:IsValid() then
                player:Show()
                player.DynamicShadow:Enable(true)
            end
            voyage = nil
        end
        return cancel_voyage(self, player)
    end

    local migrate = portal.onmigratefn
    portal:SetOnMigrateFn(function(entity, player)
        if not voyage then
            return migrate(entity, player)
        end
        -- Quick worthies also calls FinishVoyage before the boarding state starts.
        if not portal.embarked or voyage.requested then
            return
        end
        local current = voyage
        current.requested = true
        -- The world transition owns completion now, including slow shard replies.
        player.sg:SetTimeout(nil)
        portal:RequestWorldIndexDestination(player, current.destination, current.target, function()
            if voyage == current then
                portal:CancelVoyage(player)
            end
        end)
    end)
end

AddPrefabPostInit("seaworthy", patch_portal)
AddPrefabPostInit("skyworthy", patch_portal)
