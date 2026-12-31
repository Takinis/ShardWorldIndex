local AddSimPostInit = AddSimPostInit
local SWI = env
GLOBAL.setfenv(1, GLOBAL)

local shards = require("modules/shards")

AddSimPostInit(function()
    if not TheWorld or not TheWorld.ismastersim then
        return
    end

    if shards.IsMasterShard() then
        TheWorld:DoStaticTaskInTime(0, function()
            if ShardGameIndex then
                shards.RetryPendingSecondaryFinalize(ShardGameIndex)
            end
        end)
    else
        SWI.InitSecondaryClocks()
        shards.CheckPreparedDecision(ShardGameIndex)
    end

    SWI.RegisterIslandAdventures()
    if TheWorld.swi_islandadventures then
        SWI.InitWorthyDestinations()
        SWI.CheckConnectedDimensions()
    end
end)
