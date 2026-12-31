local world = require("modules/world")

local function is_available(target)
    if target == "forest" then
        return true
    end
    if target ~= "shipwrecked" and target ~= "porkland" then
        return false
    end
    return GetRegisteredWorld(target) ~= nil or world.ValidateWorldIndexGeneratedLevel({ world_type = target })
end

local function get_departure(player)
    local x, y, z = player.Transform:GetWorldPosition()
    local departure = { x = x, y = y, z = z }
    local platform = player:GetCurrentPlatform()
    if platform then
        departure.puid = platform.components.walkableplatform:GetUID()
        departure.rx, departure.ry, departure.rz = platform.entity:WorldToLocalSpace(x, y, z)
    end
    return departure
end

return {
    IsAvailable = is_available,
    GetDeparture = get_departure,
}
