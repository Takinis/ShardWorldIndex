GLOBAL.setfenv(1, GLOBAL)

RPC_NAMESPACE = "ShardWorldIndex"
WORLDGENOVERRIDE_FILE = "../worldgenoverride.lua"

SECONDARY_SHARD_WAIT_TIMEOUT = 30
SECONDARY_SHARD_WAIT_POLL_INTERVAL = 0.5
SECONDARY_SHARD_SETTLE_DELAY = 0.25
FORWARDED_TRANSITION_TIMEOUT = 150

WORLD_INDEX_KNOWN_FILE_IDS =
{
    Master =
    {
        "forest",
        "shipwrecked",
        "porkland",
    },
    Caves =
    {
        "caves",
        "volcano",
    },
}

SECONDARY_WORLD_INDEX_FILE_IDS =
{
    forest = "caves",
    cave = "caves",
    caves = "caves",
    shipwrecked = "volcano",
    volcano = "volcano",
    porkland = "caves",
}

WORLD_INDEX_WORLD_ALIASES =
{
    dst = "forest",
    forest = "forest",
    cave = "cave",
    caves = "cave",
    sw = "shipwrecked",
    shipwrecked = "shipwrecked",
    volcano = "volcano",
    hamlet = "porkland",
    porkland = "porkland",
}

PORKLAND_ENTRANCE_DESTINATIONS =
{
    forest = true,
    shipwrecked = true,
    porkland = true,
}
