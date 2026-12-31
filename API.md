# ShardWorldIndex 1.2.1 接口说明

本文用一个独立模组 `SWIPinewood` 演示如何给《饥荒联机版》增加第二片森林。玩家可以从原来的基地出发，在新森林中建家，返回原世界，再次进入时继续使用之前的基地。

示例使用原版 `RELAXED` 预设，将地图尺寸改为小型，并为这片森林分配独立的存档标识。已有洞穴分片的服务器会同时切换到配套洞穴。两个世界分别保存进度，当前运行的世界推进时间。切换以全服为单位，玩家会经历一次重新加载。

## 1. 创建模组

订阅并启用 [ShardWorldIndex](https://steamcommunity.com/sharedfiles/filedetails/?id=3866551568)。在游戏的 `mods` 目录下新建 `SWIPinewood`，放入以下两个文件。在同一存档的各个分片启用这两个模组，参与联机的客户端也需要安装。

### modinfo.lua

```lua
name = "Pinewood"
description = "A separate small forest for ShardWorldIndex."
author = "Example"
version = "1.0.0"
api_version = 10
dst_compatible = true
client_only_mod = false
all_clients_require_mod = true

mod_dependencies = {
    {
        ["ShardWorldIndex"] = false,
        workshop = "workshop-3866551568",
    },
}
```

### modmain.lua

```lua
local G = GLOBAL
local WORLD_ID = "pinewood_forest"

AddSimPostInit(function()
    if G.TheWorld == nil or not G.TheWorld.ismastersim then
        return
    end

    local register = G.rawget(G, "RegisterWorld")
    if register == nil then
        G.print("[Pinewood] Enable ShardWorldIndex first.")
        return
    end

    local ok, result = register({
        id = WORLD_ID,
        label = "Pinewood",
        aliases = { "pinewood" },
        worldgen_preset = "RELAXED",
        settings_preset = "RELAXED",
        overrides = { world_size = "small" },
        secondary = {
            worldgen_preset = "DST_CAVE",
            settings_preset = "DST_CAVE",
            overrides = { world_size = "small" },
        },
    })

    if not ok then
        G.print("[Pinewood] Registration failed: " .. tostring(result))
        return
    end
    G.print("[Pinewood] Registered " .. result.id)
end)
```

`AddSimPostInit` 在游戏实例初始化时执行。注册表保存在内存中，每次加载都要重新注册，包括进入新森林和返回原世界之后。`TheWorld.ismastersim` 在各分片的服务端均为真，确保它们使用相同的定义。

复用原版预设时，以上两个文件就足够了。示例通过服务器控制台触发切换。需要游戏内入口时，可在传送门的服务端激活回调中调用第 3 节的函数。

## 2. 进入、返回和回访

从原版「生存」预设（`SURVIVAL_TOGETHER`）的森林开始，在主分片的服务器控制台逐条执行。每次切换后等待玩家重新进入世界，再执行下一步。

1. 在原世界放一个箱子，存入 1 个金块。确认别名解析结果为 `pinewood_forest`。

   ```lua
   print(GetRegisteredWorld("pinewood").id)
   ```

2. 首次进入新森林。生成完成后，在出生点附近放另一个箱子，存入 2 个金块。

   ```lua
   c_switchworld("pinewood")
   ```

3. 在新森林的主分片查看当前存档标识，预期为 `pinewood_forest`。

   ```lua
   local state = ShardGameIndex.worldindex:GetState(); print(state and state.file_id)
   ```

4. 返回原世界，确认原来的箱子里有 1 个金块。

   ```lua
   c_returnworld()
   ```

5. 用完整 ID 再次进入。确认新森林中的箱子仍有 2 个金块。别名和完整 ID 指向同一份存档。

   ```lua
   c_switchworld("pinewood_forest")
   ```

## 3. 从传送门发起切换

将以下函数放在传送门 prefab 的服务端脚本里，在激活回调中传入实际操作者 `doer`。示例只允许房主或管理员在主分片操作。位于原世界时进入新森林，位于新森林时返回，其他世界交由各自的模组管理。

```lua
local function OnActivate(inst, doer)
    local index = ShardGameIndex and ShardGameIndex.worldindex
    if not TheWorld.ismastersim or not index or not index:IsMasterShard()
        or not index:CanPlayerSwitchWorld(doer) then
        return false
    end

    local function OnResult(success)
        if not success then
            print("[Pinewood] Travel failed.")
        end
    end

    if index:IsActive() then
        local state = index:GetState()
        if state.managed_externally or state.file_id ~= "pinewood_forest" then
            return false
        end
        return index:RequestWorldReturn("pinewood_return", OnResult)
    end

    return SwitchWorld("pinewood_forest", { reason = "pinewood_enter" }, OnResult)
end
```

如果使用 `activatable` 组件，将 `inst.components.activatable.OnActivate` 设置为 `OnActivate`。两个世界都需要提供能触发该回调的入口。示例中的全局函数按 prefab 脚本环境书写，在 `modmain.lua` 中请通过 `GLOBAL` 访问。

切换请求可能立即失败，也可能在保存、分片协调或重新加载阶段失败。返回值用于判断请求是否被接受，回调接收布尔结果。需要在目标世界执行的逻辑应放在新实例的初始化回调中，再检查当前世界标识。

## 4. 接口速查

以下接口在服务器端调用。`index` 表示 `ShardGameIndex.worldindex`。普通客户端通过服务器端动作或 RPC 提交请求，服务器校验操作者和目的地。

| 接口 | 用途 | 返回值 |
| --- | --- | --- |
| `RegisterWorld(definition)` | 注册或更新世界定义，也支持 `RegisterWorld(id, definition)` | 成功返回 `true, world`，失败返回 `false, reason` |
| `GetRegisteredWorld(id)` | 按 ID 或别名查询 | 定义副本或 `nil` |
| `GetRegisteredWorlds()` | 列出已注册世界 | 按 ID 排序的数组 |
| `SwitchWorld(id, opts, cb)` | 请求切换，副分片会转发给主分片 | 布尔值 |
| `index:RequestWorldSwitch(id, opts, cb)` | 与全局切换函数对应的实例方法 | 布尔值 |
| `index:RequestWorldReturn(reason, cb)` | 请求回到本次切换的原世界 | 布尔值 |
| `index:IsActive()` | 查询当前是否有活动的世界切换记录 | 布尔值 |
| `index:GetState()` | 读取当前记录，按只读方式使用 | 状态表或 `nil` |
| `index:IsMasterShard()` | 判断当前是否为主分片 | 布尔值 |
| `index:CanPlayerSwitchWorld(player)` | 检查房主或管理员权限 | 布尔值 |
| `index:GetRuntimeWorldType()` | 识别当前地图类型 | 例如 `forest` 或 `cave` |
| `index:BuildWorldSwitchOptions(id, opts)` | 展开注册定义，便于检查实际切换参数 | `options, world` 或 `nil, reason` |

`opts` 可省略。传入回调时应保留参数位置，例如 `SwitchWorld("pinewood", nil, OnResult)`。`opts.reason` 用于标记切换原因，`opts.reuse_existing` 可以覆盖注册时的复用选项。切换到其他已注册世界时，若已有活动记录，系统会继续当前切换流程。返回原世界请使用 `RequestWorldReturn`。

## 5. 世界定义

| 字段 | 含义 |
| --- | --- |
| `id` | 全局唯一且稳定的世界 ID。建议使用模组前缀和小写字母、数字、下划线 |
| `label` | 展示名称，省略时使用 `name` 或 ID。注册后可供自己的界面读取 |
| `aliases` | 字符串或字符串数组。别名与其他世界的 ID、别名共享命名空间 |
| `file_id` | 主分片存档标识，默认使用规范化后的 ID |
| `secondary_file_id` | 副分片存档标识，默认为 `file_id .. "_secondary"` |
| `worldgen_preset` | 地图生成预设，决定地图的生成方式 |
| `settings_preset` | 世界设置预设，决定世界运行规则 |
| `overrides` | 覆盖预设中的指定选项，例如 `world_size = "small"` |
| `master`、`secondary` | 分别定义主分片和副分片的预设。省略 `master` 时使用顶层生成字段 |
| `shards` | 按分片 ID 指定生成参数，适合多个副分片 |
| `world_type` | 地图类型。普通森林可从预设推断。不同存档可以使用同一种地图类型 |
| `world_type_aliases`、`world_tags` | 自定义地图类型的别名和运行时识别标签 |
| `reuse_existing` | 默认 `true`，回访时优先加载已保存的目标世界 |
| `force_players_to_master` | 默认 `true`，切换时请求将玩家集中到主分片 |

### 如何区分两片森林

原世界和新森林的地图类型都可能是 `forest`。主分片可通过 `state.active` 和 `state.file_id` 判断是否已经进入新森林。示例副分片使用 `pinewood_forest_secondary`。如果只改展示名称，保留原来的 ID 和存档标识即可。

ID 和存档标识会转成小写，仅保留英文字母、数字、下划线和连字符。其他字符会替换成下划线，连续下划线会合并，首尾下划线会去掉。避免使用 `manifest`、`time` 等保留名。重复注册相同 ID 会更新定义，两个模组应使用各自独立的 ID。

### 两个世界使用同一预设时如何切换

当当前世界与目标世界都能解析出预设 ID 时，系统默认拒绝切换到相同预设。缺少预设 ID 时会比较地图类型。如果原世界也使用 `RELAXED`，请在原世界用下列调用代替第 2 节的两次 `c_switchworld`。传送门也可以在进入分支的选项表中加入同一参数。

```lua
local index = ShardGameIndex.worldindex
if not index:IsActive() and GetRegisteredWorld("pinewood_forest") then
    SwitchWorld("pinewood_forest", { allow_current_world_target = true })
end
```

这里用独立的存档标识区分两片森林，并用 `IsActive()` 避免从新森林再次请求进入自身。

### 如何增加自定义地图

若只想增加另一片森林，可复制示例并更换 `id`、`aliases` 和地图选项。若要使用自定义地形、任务集和出生点，在提供地图的模组中通过 `modworldgenmain.lua` 注册相应内容，再把已注册的预设 ID 填入世界定义。可先在服务端核对两个预设是否可用。

```lua
local Levels = require("map/levels")
print(Levels.GetDataForWorldGenID("RELAXED") ~= nil)
print(Levels.GetDataForSettingsID("RELAXED") ~= nil)
```

注册成功表示定义已写入当前实例。生成预设和设置预设在切换阶段还会接受检查。已保存的地图回访时沿用原有地形，用新的 ID 和存档标识可以验证首次生成效果。

### 如何配置多个分片

单分片服务器只使用主世界定义。已有洞穴分片时，示例会用 `secondary` 生成配套洞穴。若要为多个副分片指定不同预设，可将示例中的 `secondary` 字段换为以下字段。将 `"2"` 改为实际分片 ID。

```lua
shards = {
    ["2"] = {
        worldgen_preset = "DST_CAVE",
        settings_preset = "DST_CAVE",
    },
    default = {
        worldgen_preset = "DST_CAVE",
        settings_preset = "DST_CAVE",
        overrides = { world_size = "small" },
    },
},
```

配置了 `shards` 时，副分片依次查找实际 ID、`Caves`、`caves`、`secondary` 和 `default` 这些表内键。建议提供 `shards.default`。服务器实际运行的分片数量由集群配置决定。

## 6. 常见问题

| 现象 | 检查项 |
| --- | --- |
| 找不到 `RegisterWorld` | 确认服务器已启用前置模组，并在 `AddSimPostInit` 的服务端回调中访问 `GLOBAL.RegisterWorld` |
| 查询世界得到 `nil` | 检查每次重载后的注册日志、ID 和别名，确认主分片也执行了注册 |
| 注册成功，切换失败 | 核对两个预设 ID、分片连接状态、是否有正在进行的切换，以及 `state.managed_externally` |
| 返回后再进生成了另一张地图 | 核对存档槽、`file_id`、`secondary_file_id` 和 `reuse_existing` |
| 地图类型始终是 `forest` | 在主分片查看活动记录中的 `file_id`，区分使用同一预设的多个世界 |

## 源码位置

- [全局接口和实例方法](postinit/shardworldindex.lua)
- [注册表与字段默认值](scripts/modules/registry.lua)
- [预设解析与分片选择](scripts/modules/world.lua)
- [请求转发与返回](scripts/modules/forwarding.lua)
- [岛屿冒险的海难与火山注册示例](postinit/islandadventures.lua)
