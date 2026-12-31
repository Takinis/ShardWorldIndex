local SWI = env
local Asset = Asset
GLOBAL.setfenv(1, GLOBAL)

SWI.PrefabFiles =
{
    "porkland_entrance",
}

SWI.Assets =
{
    Asset("ANIM", "anim/player_portal_hamlet.zip"),
    Asset("ANIM", "anim/portal_hamlet.zip"),
    Asset("ANIM", "anim/portal_hamlet_build.zip"),
    Asset("ANIM", "anim/wormhole_hamlet.zip"),
}
