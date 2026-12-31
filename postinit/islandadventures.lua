local SWI = env
GLOBAL.setfenv(1, GLOBAL)

function SWI.RegisterIslandAdventures()
    if not TheWorld or not TheWorld.ismastersim or not rawget(_G, "GetValidWorthyPortalDestinations") then
        return
    end
    local levels = require("map/levels")
    local shipwrecked = "SURVIVAL_SHIPWRECKED_CLASSIC"
    local volcano = "SURVIVAL_VOLCANO_CLASSIC"
    if not levels.GetDataForWorldGenID(shipwrecked, true) or not levels.GetDataForSettingsID(shipwrecked, true) or
        not levels.GetDataForWorldGenID(volcano, true) or not levels.GetDataForSettingsID(volcano, true) then
        return
    end
    if not GetRegisteredWorld("shipwrecked") then
        local ok = RegisterWorld({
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

    TheWorld.swi_islandadventures = true
end
