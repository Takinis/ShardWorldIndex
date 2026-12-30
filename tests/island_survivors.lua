-- Loaded by the offline console harness only. Use actual DST character and item prefabs.
local cases = {
    wolfgang = function(p)
        p.components.mightiness:SetPercent(.61)
    end,
    wendy = function(p)
        p.components.inventory:GiveItem(SpawnPrefab("abigail_flower"))
        p.components.ghostlybond:SetBondLevel(3)
    end,
    willow = function(p)
        p.components.skinner:SetSkinName("willow_none")
        p.components.inventory:GiveItem(SpawnPrefab("bernie_inactive"))
        p.components.inventory:GiveItem(SpawnPrefab("lighter"))
        p.components.inventory:Equip(SpawnPrefab("armorwood"))
        p.components.moisture:SetMoistureLevel(37)
        p.components.temperature:SetTemperature(19)
        p.components.temperature:SetTemperatureInBelly(4, 40)
        p.components.poisonable:Poison(nil, 1, 23)
    end,
    wx78 = function(p)
        local owner = p.components.upgrademoduleowner
        owner:PushModule(nil, SpawnPrefab("wx78module_maxhealth"), true)
        owner:SetChargeLevel(3)
    end,
    wanda = function(p)
        p.components.health:SetPercent(.42)
        p.components.inventory:GiveItem(SpawnPrefab("pocketwatch_heal"))
    end,
    winona = function(p)
        p.components.inventory:GiveItem(SpawnPrefab("sewing_tape"))
        p.components.inventory:GiveItem(SpawnPrefab("winona_remote"))
    end,
    woodie = function(p)
        p:OnPreLoad({ isbeaver = true })
        p.components.wereness:SetWereMode("beaver")
        p.components.wereness:SetPercent(.61, true)
    end,
    walter = function(p)
        assert(p.woby).components.container:GiveItem(SpawnPrefab("purplegem"))
    end,
    wilson = function(p)
        local inventory = p.components.inventory
        local bag = SpawnPrefab("backpack")
        inventory:Equip(bag)
        for i = 1, 8 do
            bag.components.container:GiveItem(SpawnPrefab("axe"), i)
        end
        inventory:Equip(SpawnPrefab("spear"))
        inventory:Equip(SpawnPrefab("footballhat"))
        inventory:SetActiveItem(SpawnPrefab("redgem"))
    end,
    wes = function(p)
        local item = SpawnPrefab("sculpture_rooknose")
        p.components.inventory:Equip(item)
        assert(p.components.inventory:IsHeavyLifting())
    end,
}
local function seed(prefab)
    local p = assert(SpawnPrefab(prefab))
    p.userid = "SWI_"..prefab
    p.is_snapshot_user_session = true
    p:DoTaskInTime(.15, function()
        local ok, err = pcall(function()
            cases[prefab](p)
            p:OnDespawn()
            local record = p:GetSaveRecord()
            assert(record.prefab == prefab)
        end)
        print("SWISEED", prefab, ok, err)
        p:Remove()
    end)
end
local expected = {
    wolfgang = { "mightiness=61" },
    wendy = { 'prefab="abigail_flower"', 'prefab="abigail"', "bondlevel=3" },
    willow = { 'prefab="bernie_inactive"', 'prefab="lighter"', 'prefab="armorwood"' },
    wx78 = { 'prefab="wx78module_maxhealth"', "charge_level=3" },
    woodie = { 'mode="beaver"', "isbeaver=true", "current=61" },
    wanda = { "health=25.2", 'prefab="pocketwatch_heal"' },
    winona = { 'prefab="sewing_tape"', 'prefab="winona_remote"' },
    walter = { 'prefab="wobysmall"', 'prefab="purplegem"' },
    wilson = { 'prefab="backpack"', 'prefab="spear"', 'prefab="footballhat"', 'prefab="redgem"' },
    wes = {},
}
local function inspect()
    local records = TheWorld.components.swi_playersessions.records
    local count = 0
    for prefab, fields in pairs(expected) do
        local record = assert(records["SWI_"..prefab], prefab)
        assert(record.prefab == prefab)
        for _, field in ipairs(fields) do
            assert(record.data:find(field, 1, true), prefab.." missing "..field)
        end
        if prefab == "willow" then
            local ok, r = RunInSandboxSafe(record.data)
            assert(ok)
            local d = r.data
            print("SWICONDITION", d.skinner.skin_name, d.moisture.moisture, d.temperature.current,
                d.temperature.bellytime, d.poisonable.poisoned, d.poisonable.poisontimeelapsed)
            assert(d.skinner.skin_name == "willow_none" and d.moisture.moisture == 37, "skin or moisture")
            assert(d.temperature.bellytime and d.temperature.bellytime > 39, "temperature timer")
            assert(d.poisonable.poisoned and d.poisonable.poisontimeelapsed >= 23, "poison timer")
        elseif prefab == "wilson" then
            local _, axes = record.data:gsub('prefab="axe"', "")
            assert(axes == 8)
        elseif prefab == "wes" then
            assert(not record.data:find("sculpture_rooknose"))
        end
        count = count + 1
    end
    return count
end
local function start()
    for prefab in pairs(cases) do
        seed(prefab)
    end
end
local function boats()
    local x
    for i = -300, 300, 8 do
        if TheWorld.Map:IsOceanAtPoint(i, 0, 0) and TheWorld.Map:IsOceanAtPoint(i + 8, 0, 0) then
            x = i
            break
        end
    end
    assert(x)
    for i = 1, 2 do
        local boat = SpawnPrefab("boat")
        boat.Transform:SetPosition(x, 0, 0)
        boat:DoTaskInTime(.25, function()
            boat.components.boatphysics:ApplyForce(1, 0, 2)
            local p = SpawnPrefab("wilson")
            p.is_snapshot_user_session = true
            p.userid = "SWI_boat"..i
            local bx, _, bz = boat.Transform:GetWorldPosition()
            p.Physics:Teleport(bx + 1, 0, bz)
            p.components.walkableplatformplayer:TestForPlatform()
            p.components.inventory:GiveItem(SpawnPrefab("bluegem"))
            p:DoTaskInTime(.25, function()
                p:OnDespawn()
                local r = p:GetSaveRecord()
                assert(r.puid and boat.components.boatphysics:GetVelocity() > 0)
                print("SWIBOAT", i, r.puid, r.x, r.rx)
                p:Remove()
                if i == 2 then boat:Remove() end
            end)
        end)
        x = x + 12
        while not TheWorld.Map:IsOceanAtPoint(x, 0, 0) and x < 700 do x = x + 8 end
    end
end

local function check_boats()
    for i = 1, 2 do
        local record = assert(TheWorld.components.swi_playersessions.records["SWI_boat"..i])
        local ok, r = RunInSandboxSafe(record.data)
        assert(ok and r.data.inventory.items[1].prefab == "bluegem")
        if i == 1 and TheWorld:HasTag("forest") then
            local platform = TheWorld.components.walkableplatformmanager:GetPlatformWithUID(r.puid)
            assert(platform and math.abs(r.rx - 1) < .15)
        else
            assert(not r.puid and TheWorld.Map:IsPassableAtPoint(r.x, 0, r.z))
        end
        print("SWILANDING", i, r.x, r.z, r.puid)
    end
    return 2
end

local function add_characters()
    cases.inoue = function(p)
        local ammo = SpawnPrefab("inoue_mp9_ammo")
        ammo.components.stackable:SetStackSize(7)
        p.components.inoueammostorage.container:GiveItem(ammo)
    end
    cases.manutsawee = function(p)
        p.components.kenjutsuka:SetLevel(0)
        p.components.kenjutsuka:ExpDelta(17, true, true)
        p.components.kenjutsuka:CycleImmortalSlashStyle()
    end
    expected.inoue = { "inoueammostorage=", 'prefab="inoue_mp9_ammo"', "stack=7" }
    expected.manutsawee = { "kenjutsuka=", "exp=17", 'immortalslash_style="wide"' }
end

local function map_record(reveal)
    local user = "SWI_maps"
    local id = TheNet:GetSessionIdentifier()
    local file = TheNet:GetUserSessionFile(id, user)
    local p
    local function spawn()
        p = SpawnPrefab("wilson")
        p.is_snapshot_user_session = true
        p.userid = user
        return p.player_classified.entity
    end
    if file then
        TheNet:DeserializeUserSession(file, function(ok, str)
            assert(ok)
            local entity = spawn()
            local parsed, record = RunInSandboxSafe(str)
            assert(parsed)
            p:SetPersistData(record.data)
            return entity
        end)
    else
        assert(reveal and TheWorld:HasTag("forest"))
        spawn()
    end
    local explorer = p.player_classified.MapExplorer
    if reveal then
        if TheWorld:HasTag("forest") then
            explorer:RevealArea(80, 0, 80)
        else
            explorer:RevealArea(-72, 0, -72)
            explorer:RevealArea(140, 0, 112)
        end
    end
    local data = explorer:RecordAllMaps()[id]
    if reveal then
        p:OnDespawn()
        SerializeUserSession(p, false)
    end
    p:Remove()
    assert(data and #data > 0)
    return tostring(#data).."/"..hash(data)
end

return {
    start = start,
    inspect = inspect,
    boats = boats,
    check_boats = check_boats,
    add_characters = add_characters,
    map_record = map_record,
}
