local modname = modname
GLOBAL.setfenv(1, GLOBAL)

local Slot = require("modules/slot")
local snapshot = require("modules/snapshot")
local PopupDialogScreen = require("screens/redux/popupdialog")

local function show_error(title, zh, en)
    local locale = LOC.GetLocaleCode()
    local chinese = locale == "zh" or locale == "zhr" or locale == "zht"
    TheFrontEnd:PushScreen(PopupDialogScreen(title, chinese and zh or en, {
        { text = STRINGS.UI.POPUPDIALOG.OK, cb = function() TheFrontEnd:PopScreen() end },
    }))
end

local function guard_rollback(tab)
    if rawget(tab, "_swi_rollback_guard") then
        return
    end
    tab._swi_rollback_guard = true
    local click = tab.OnClickSnapshot
    function tab:OnClickSnapshot(position)
        local selected = self.snapshots[position]
        if not selected or not selected.snapshot_id or not KnownModIndex:IsModEnabledAny(modname) then
            return click(self, position)
        end
        if self._swi_checking then
            return
        end
        self._swi_checking = true
        local slot, session, id = self.save_slot, self.session_id, selected.snapshot_id
        local function checked(index)
            self._swi_checking = nil
            if not self.inst:IsValid() or slot ~= self.save_slot or session ~= self.session_id or
                self.snapshots[position] ~= selected or selected.snapshot_id ~= id then
                return
            end
            if not index or not snapshot.CanRollbackTo(index, id) then
                show_error(STRINGS.UI.SERVERCREATIONSCREEN.SNAPSHOTS,
                    "所选快照超出本次进入世界的回档范围，或分片存档尚未就绪。",
                    "The snapshot is outside the current world visit or a shard is not ready.")
                return
            end
            click(self, position)
        end
        Slot.Read(slot, "Master", function(index)
            if not index or index.session_id ~= session or not snapshot.CanRollbackTo(index, id) then
                checked(nil)
                return
            end
            local names, seen = {}, { Master = true }
            for _, name in pairs(index.world_index_manifest.shard_ids or {}) do
                if name == true then name = "Caves" end
                if type(name) ~= "string" or name == "" or name == "." or name == ".." or
                    name:find("[/\\]") or seen[name] then
                    checked(nil)
                    return
                end
                seen[name] = true
                names[#names + 1] = name
            end
            if self.multi_level and #names == 0 then
                names[1] = "Caves"
            end
            local function check_next()
                local name = table.remove(names)
                if not name then
                    checked(index)
                    return
                end
                Slot.Read(slot, name, function(secondary)
                    if secondary and snapshot.CanRollbackTo(secondary, id) and
                        snapshot.HasWorldFile(secondary, id, self.online_mode ~= false) then
                        check_next()
                    else
                        checked(nil)
                    end
                end)
            end
            check_next()
        end)
    end
end

guard_rollback(require("widgets/redux/snapshottab"))
guard_rollback(require("widgets/snapshottab"))

-- The frontend may have picked the slot before enabling this server mod.
local function guard_creation(screen, field)
    if type(screen) ~= "table" or rawget(screen, "_swi_creation_guard") then
        return
    end
    screen._swi_creation_guard = true
    local validate = screen.ValidateSettings
    function screen:ValidateSettings(...)
        local slot = self[field]
        local reserved = ShardSaveGameIndex and ShardSaveGameIndex.world_index_slot_states
        if reserved and reserved[slot] and KnownModIndex:IsModEnabledAny(modname) then
            local session = ShardSaveGameIndex:GetSlotSession(slot, "Master")
            if not session or session == "" then
                show_error(STRINGS.UI.SERVERCREATIONSCREEN.HOST_GAME,
                    "当前槽位仍有世界存档，但主分片索引缺失。请恢复原索引或选择其他槽位。",
                    "This slot contains saved worlds but has no Master session. Restore its shard index or choose another slot.")
                return false
            end
        end
        return validate(self, ...)
    end
end

guard_creation(package.loaded["screens/redux/servercreationscreen"], "save_slot")
guard_creation(package.loaded["screens/servercreationscreen"], "saveslot")
