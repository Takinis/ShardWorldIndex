local modimport = modimport
GLOBAL.setfenv(1, GLOBAL)

modimport("scripts/map/levels/hamlet_secondary")
if not ModManager.worldgen and IsInFrontEnd() then
    return
end

modimport("scripts/map/tasksets/hamlet_secondary")
modimport("scripts/map/tasks/hamlet_secondary")
modimport("scripts/map/hamlet_secondary_layout")
modimport("scripts/map/hamlet_secondary_startlocation")
