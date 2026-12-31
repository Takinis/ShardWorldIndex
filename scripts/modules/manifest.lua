local manifest_filename = "shardindex_manifest"
local manifest_version = 2
local mutation_queues = {}
local default_file_ids =
{
    forest = true,
    shipwrecked = true,
    porkland = true,
    caves = true,
    volcano = true,
}

local function normalize_file_id(file_id)
    if file_id == nil or file_id == "" then
        return "world"
    end
    file_id = string.lower(tostring(file_id)):gsub("[^%w_%-]", "_")
    file_id = file_id:gsub("_+", "_"):gsub("^_+", ""):gsub("_+$", "")
    return file_id ~= "" and file_id or "world"
end

local function is_reserved(file_id)
    local id = normalize_file_id(file_id)
    return id == "manifest" or id == "time"
end

local function get_slot_and_shard(index)
    if index ~= nil and index.GetSlot ~= nil and index.GetShard ~= nil then
        return index:GetSlot(), index:GetShard()
    end
end

local function read_raw(slot, shard, cb)
    if slot ~= nil and shard ~= nil then
        TheSim:GetPersistentStringInClusterSlot(slot, shard, manifest_filename, cb)
    else
        TheSim:GetPersistentString(manifest_filename, cb)
    end
end

local function write_raw(slot, shard, data, cb)
    if slot ~= nil and shard ~= nil then
        TheSim:SetPersistentStringInClusterSlot(slot, shard, manifest_filename, data, false, cb)
    else
        TheSim:SetPersistentString(manifest_filename, data, false, cb)
    end
end

local function default_manifest()
    return
    {
        version = manifest_version,
        sidecars = {},
        cleanup_queue = {},
    }
end

local function normalize_manifest(data)
    local manifest = type(data) == "table" and data or default_manifest()
    manifest.version = manifest_version
    manifest.sidecars = type(manifest.sidecars) == "table" and manifest.sidecars or {}
    manifest.cleanup_queue = type(manifest.cleanup_queue) == "table" and manifest.cleanup_queue or {}
    for file_id in pairs(default_file_ids) do
        manifest.sidecars[normalize_file_id(file_id)] = true
    end
    return manifest
end

local function read_manifest(slot, shard, cb)
    read_raw(slot, shard, function(load_success, str)
        if load_success and type(str) == "string" and #str > 0 then
            local success, data = RunInSandboxSafe(str)
            if success and type(data) == "table" and
                (data.version == nil or type(data.version) == "number" and data.version <= manifest_version) and
                (data.shard_ids == nil or type(data.shard_ids) == "table") and
                (data.secondary == nil or type(data.secondary) == "boolean") and
                (data.transition_undo == nil or type(data.transition_undo) == "table") and
                (data.sidecars == nil or type(data.sidecars) == "table") and
                (data.cleanup_queue == nil or type(data.cleanup_queue) == "table") then
                cb(normalize_manifest(data), true)
                return
            end
            cb(nil, false)
            return
        end
        cb(default_manifest(), true)
    end)
end

local function write_manifest(slot, shard, data, cb)
    -- Transition undo records include the same mod options as sidecars.
    write_raw(slot, shard, DataDumper(normalize_manifest(data), nil, true), function(success)
        cb(success == true)
    end)
end

local function mutate_at(slot, shard, fn, cb)
    cb = cb or function() end
    local key = tostring(slot or "legacy")..":"..tostring(shard or "legacy")
    local queue = mutation_queues[key]
    if queue == nil then
        queue = { running = false, items = {} }
        mutation_queues[key] = queue
    end
    queue.items[#queue.items + 1] = { fn = fn, cb = cb }
    if queue.running then
        return
    end

    local function next_mutation()
        local item = table.remove(queue.items, 1)
        if item == nil then
            queue.running = false
            mutation_queues[key] = nil
            return
        end
        queue.running = true
        read_manifest(slot, shard, function(data, valid)
            if not valid then
                item.cb(false)
                next_mutation()
                return
            end
            if item.fn(data) == false then
                item.cb(true, data)
                next_mutation()
                return
            end
            write_manifest(slot, shard, data, function(success)
                item.cb(success == true, data)
                next_mutation()
            end)
        end)
    end
    next_mutation()
end

local function mutate(index, fn, cb)
    local slot, shard = get_slot_and_shard(index)
    mutate_at(slot, shard, fn, function(saved, data)
        if saved and index ~= nil then
            index.world_index_manifest = data
        end
        if cb then
            cb(saved)
        end
    end)
end

local function read(index, cb)
    local slot, shard = get_slot_and_shard(index)
    read_manifest(slot, shard, function(data, valid)
        if index ~= nil and valid then
            index.world_index_manifest = data
        end
        (cb or function() end)(data, valid)
    end)
end

local function read_by_slot(slot, shard, cb)
    read_manifest(slot, shard or "Master", cb or function() end)
end

local function register(index, file_id, cb)
    file_id = normalize_file_id(file_id)
    if is_reserved(file_id) then
        if cb then cb(false) end
        return
    end
    mutate(index, function(data)
        -- A dedicated process loads its local files before joining the network.
        local secondary = data.secondary
        if index == ShardGameIndex and TheWorld and TheWorld.ismastersim and index:GetShard() == nil then
            secondary = TheWorld.ismastershard == false
        end
        if data.sidecars[file_id] and data.secondary == secondary then
            return false
        end
        data.secondary = secondary
        data.sidecars[file_id] = true
    end, cb)
end

local function unregister(index, file_id, cb)
    file_id = normalize_file_id(file_id)
    mutate(index, function(data)
        data.sidecars[file_id] = nil
    end, cb)
end

local function get_file_ids(index)
    local data = index ~= nil and index.world_index_manifest or nil
    local ids = {}
    local seen = {}
    for file_id in pairs(default_file_ids) do
        ids[#ids + 1] = file_id
        seen[file_id] = true
    end
    if data ~= nil and type(data.sidecars) == "table" then
        for file_id, enabled in pairs(data.sidecars) do
            file_id = normalize_file_id(file_id)
            if enabled and not seen[file_id] then
                ids[#ids + 1] = file_id
                seen[file_id] = true
            end
        end
    end
    table.sort(ids)
    return ids
end

return
{
    NormalizeFileID = normalize_file_id,
    IsReserved = is_reserved,
    Read = read,
    ReadBySlot = read_by_slot,
    Mutate = mutate,
    Register = register,
    Unregister = unregister,
    GetFileIDs = get_file_ids,
}
