local AddPlayerPostInit = AddPlayerPostInit
GLOBAL.setfenv(1, GLOBAL)

AddPlayerPostInit(function(player)
    if not TheWorld.ismastersim then
        return
    end
    -- Use the same record as vanilla, including inventory changes made by OnDespawn.
    local get_record = player.GetSaveRecord
    function player:GetSaveRecord(...)
        local record, refs = get_record(self, ...)
        local departure = self.sg and self.sg.statemem.swi_departure
        if departure then
            record.x, record.y, record.z = departure.x, departure.y, departure.z
            record.puid = departure.puid
            record.rx, record.ry, record.rz = departure.rx, departure.ry, departure.rz
        end
        local sessions = TheWorld.components.swi_playersessions
        if sessions and self.userid and self.userid ~= "" then
            sessions:Record(self, record)
        end
        return record, refs
    end
end)
