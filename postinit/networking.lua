GLOBAL.setfenv(1, GLOBAL)

local delete_session = DeleteUserSession
function DeleteUserSession(player)
    local sessions = TheWorld and TheWorld.components.swi_playersessions
    if sessions and player and player.userid then
        sessions:Forget(player.userid)
    end
    return delete_session(player)
end
