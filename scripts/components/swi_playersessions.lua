local players = require("modules/players")

local PlayerSessions = Class(function(self, inst)
    self.inst = inst
    self.records = {}
end)

local function current_visit()
    local state = ShardGameIndex.worldindex:GetState()
    return state and state.transaction and state.transaction.id
end

function PlayerSessions:Forget(userid)
    self.records[userid] = nil
end

function PlayerSessions:Record(player, record)
    if player.migration and not player.is_snapshot_user_session then
        self:Forget(player.userid)
    else
        self.records[player.userid] = players.GetPlayerSaveSession(player, record)
    end
end

function PlayerSessions:GetOffline()
    local online = {}
    for _, player in ipairs(AllPlayers) do
        if player.userid then
            online[player.userid] = true
        end
    end
    local offline = {}
    for userid, record in pairs(self.records) do
        if not online[userid] then
            offline[#offline + 1] = record
        end
    end
    return #offline > 0 and offline or nil
end

function PlayerSessions:OnSave()
    -- SaveGame serializes players after collecting world component data.
    return { visit = current_visit(), records = self.records }
end

function PlayerSessions:OnLoad(data)
    -- A revisited map can contain records from before the incoming transfer.
    if data and data.visit == current_visit() and type(data.records) == "table" then
        self.records = data.records
    end
end

return PlayerSessions
