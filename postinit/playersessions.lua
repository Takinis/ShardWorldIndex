local AddPrefabPostInit = AddPrefabPostInit
local AddPlayerPostInit = AddPlayerPostInit
GLOBAL.setfenv(1, GLOBAL)

AddPrefabPostInit("world", function(inst)
    if inst.ismastersim then
        inst:AddComponent("swi_playersessions")
    end
end)

AddPlayerPostInit(function(player)
    if not TheWorld.ismastersim then
        return
    end
    -- Use the same record as vanilla, including inventory changes made by OnDespawn.
    local get_record = player.GetSaveRecord
    function player:GetSaveRecord(...)
        local record, refs = get_record(self, ...)
        local sessions = TheWorld.components.swi_playersessions
        if sessions and self.userid and self.userid ~= "" then
            sessions:Record(self, record)
        end
        return record, refs
    end
end)

local delete_session = DeleteUserSession
function DeleteUserSession(player)
    local sessions = TheWorld and TheWorld.components.swi_playersessions
    if sessions and player and player.userid then
        sessions:Forget(player.userid)
    end
    return delete_session(player)
end
