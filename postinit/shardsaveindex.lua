-- Protect retained worlds when a missing shard index makes a slot look empty.

GLOBAL.setfenv(1, GLOBAL)

if rawget(ShardSaveIndex, "_swi_slot_guard") then
    return
end
ShardSaveIndex._swi_slot_guard = true

local Slot = require("modules/slot")

local function SlotIsReserved(index, slot)
    return index.world_index_slot_states ~= nil and index.world_index_slot_states[slot] ~= nil
end

local function RefreshWorldIndexSlots(index, cb)
    local reserved = {}
    index.world_index_slot_states = reserved
    local slots = {}
    for slot in pairs(index.slots) do
        local cached = index.slot_cache[slot] and index.slot_cache[slot].Master
        if not cached or cached:IsEmpty() then
            reserved[slot] = true
            table.insert(slots, slot)
        end
    end

    local function read_next()
        local slot = table.remove(slots)
        if slot == nil then
            cb()
            return
        end
        local function checked(occupied)
            if not occupied then
                reserved[slot] = nil
            end
            read_next()
        end
        Slot.HasRetainedState(slot, "Master", function(occupied)
            if not occupied and index.slots[slot] then
                Slot.HasRetainedState(slot, "Caves", checked)
            else
                checked(occupied)
            end
        end)
    end
    read_next()
end

local _IsSlotEmpty = ShardSaveIndex.IsSlotEmpty
function ShardSaveIndex:IsSlotEmpty(slot)
    if SlotIsReserved(self, slot) then
        return false
    end
    return _IsSlotEmpty(self, slot)
end

local _GetNextNewSlot = ShardSaveIndex.GetNextNewSlot
function ShardSaveIndex:GetNextNewSlot(force_slot_type)
    if force_slot_type == "cloud" or (force_slot_type ~= "local" and Profile:GetDefaultCloudSaves()) then
        return _GetNextNewSlot(self, force_slot_type)
    end

    local i = 1
    while true do
        if (self.failed_slot_conversions or {})[i] == nil and
            not SlotIsReserved(self, i) and
            (self.slots[i] == nil or self:IsSlotEmpty(i)) then
            return i
        end
        i = i + 1
    end
end

local _Load = ShardSaveIndex.Load
function ShardSaveIndex:Load(callback)
    if not IsInFrontEnd() then
        return _Load(self, callback)
    end
    _Load(self, function(...)
        local args = { ... }
        RefreshWorldIndexSlots(self, function()
            if callback ~= nil then
                callback(unpack(args))
            end
        end)
    end)
end

local _DeleteSlot = ShardSaveIndex.DeleteSlot
function ShardSaveIndex:DeleteSlot(slot, cb, save_options)
    return _DeleteSlot(self, slot, function(...)
        if not save_options and self.world_index_slot_states ~= nil then
            self.world_index_slot_states[slot] = nil
        end
        if cb ~= nil then
            cb(...)
        end
    end, save_options)
end

-- Server mods can first be enabled after the initial frontend slot scan.
if rawget(_G, "ShardSaveGameIndex") and IsInFrontEnd() then
    RefreshWorldIndexSlots(ShardSaveGameIndex, function() end)
end
