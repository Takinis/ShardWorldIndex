local modimport = modimport
GLOBAL.setfenv(1, GLOBAL)

local modules = {
    "constants",
    "toolutil",
    "assets",
    "strings",
    "RPC",
    "rollback",
    "commands",
    "postinit",
}

for i = 1, #modules do
    modimport("main/" .. modules[i])
end
