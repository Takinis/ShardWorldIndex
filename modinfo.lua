name = "[API] ShardWorldIndex"

folder_name = folder_name or "workshop-"
if not folder_name:find("workshop-") then
    name = name .. " - Dev"
end

description = "World switching API for shard-based DST mods."
author = "Sydney"
version = "1.2.0"
api_version = 10

icon_atlas = "modicon.xml"
icon = "modicon.tex"

dst_compatible = true

client_only_mod = false
all_clients_require_mod = true

priority = 10000
server_filter_tags = {}

mod_dependencies = {}

configuration_options = {}
