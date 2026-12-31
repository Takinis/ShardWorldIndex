local SWI = env
GLOBAL.setfenv(1, GLOBAL)

function SWI.InitWorthyDestinations()
    if not TheWorld or not TheWorld.swi_islandadventures then
        return
    end
    local get_destinations = GetValidWorthyPortalDestinations
    function GetValidWorthyPortalDestinations(inst)
        local destinations = get_destinations(inst)
        local portal = inst and inst.components.worthyportal
        if portal and portal.swi_selecting then
            portal:AddWorldIndexDestinations(destinations)
        end
        return destinations
    end
end
