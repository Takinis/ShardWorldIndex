local modimport = modimport
GLOBAL.setfenv(1, GLOBAL)

modimport("postinit/shardsaveindex")
if not TheNet:IsDedicated() and IsInFrontEnd() then
    return
end

local prefab_posts = {
    "world",
    "player_common",
    "worthy_portals",
}

local components_posts = {
    "autosaver",
    "clock",
    "worthyportal",
}

local stategraphs_posts = {
    "SGwilson",
}

modimport("postinit/shardworldindex")
modimport("postinit/shardindex")
modimport("postinit/networking")
modimport("postinit/islandadventures")
modimport("postinit/componentutil")
modimport("postinit/shardnetworking")
modimport("postinit/sim")

for _, file_name in ipairs(prefab_posts) do
    modimport("postinit/prefabs/" .. file_name)
end

for _, file_name in ipairs(components_posts) do
    modimport("postinit/components/" .. file_name)
end

for _, file_name in ipairs(stategraphs_posts) do
    modimport("postinit/stategraphs/" .. file_name)
end
