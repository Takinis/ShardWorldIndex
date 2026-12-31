require("prefabutil")
local travel = require("modules/world_travel")

local assets = {
	Asset("ANIM", "anim/portal_hamlet.zip"),
	Asset("ANIM", "anim/portal_hamlet_build.zip"),
	Asset("ANIM", "anim/wormhole_hamlet.zip"),
}

local prefabs = {
	"collapse_small",
	"wormhole_porkland_fx",
}

local function GetWorldIndex()
	return ShardGameIndex ~= nil and ShardGameIndex.worldindex or nil
end

local function GetCurrentWorldType()
	local worldindex = GetWorldIndex()
	if worldindex ~= nil and worldindex.GetRuntimeWorldType ~= nil then
		return worldindex:GetRuntimeWorldType() or "forest"
	end
	if TheWorld ~= nil and TheWorld:HasTag("island") then
		return "shipwrecked"
	end
	if TheWorld ~= nil then
		for _, world_type in ipairs({ "porkland", "volcano", "shipwrecked", "forest" }) do
			if TheWorld:HasTag(world_type) then
				return world_type
			end
		end
	end
	return "forest"
end

local function Deny(doer, message)
	if doer ~= nil and doer.userid ~= nil and doer.userid ~= "" then
		SendModRPCToClient(GetClientModRPC(RPC_NAMESPACE, "WorldSwitchDenied"), doer.userid, message)
	end
end

local function EndTravel(inst, trip)
	if inst._trip ~= trip then
		return
	end
	inst._trip = nil
	trip.player.is_teleporting = nil
	inst:RemoveEventCallback("onremove", trip.onremove, trip.player)
	inst:RemoveEventCallback("onremove", trip.onremove)
	if inst:IsValid() then
		inst:Show()
		inst.Physics:SetActive(true)
		inst.components.activatable.inactive = true
		inst.components.workable:SetWorkable(true)
	end
end

local function CancelTravel(inst, trip)
	if inst._trip ~= trip then
		return
	end
	local player = trip.player
	EndTravel(inst, trip)
	if player:IsValid() and player.sg and player.sg.statemem.trip == trip then
		player.sg:GoToState("idle")
	end
end

local function CheckAccess(worldindex, doer)
	local strings = STRINGS.UI.PORKLAND_ENTRANCE
	if not worldindex then
		return strings.UNAVAILABLE
	end
	if not worldindex:CanPlayerSwitchWorld(doer) then
		return strings.ADMIN_ONLY
	end
	local state = worldindex:GetState()
	if state and state.active and state.managed_externally then
		return strings.MANAGED_EXTERNALLY
	end
end

local function BeginWorldSwitch(inst, trip)
	if inst._trip ~= trip or trip.requested then
		return
	end
	local player = trip.player
	local worldindex = GetWorldIndex()
	local function oncomplete(success)
		if not success and inst._trip == trip then
			CancelTravel(inst, trip)
			if player:IsValid() then
				Deny(player, STRINGS.UI.PORKLAND_ENTRANCE.TRANSITION_FAILED)
			end
		end
	end
	if not player:IsValid() or not player:IsNear(inst, 10) or CheckAccess(worldindex, player)
			or not travel.IsAvailable(trip.destination) or trip.destination == GetCurrentWorldType() then
		oncomplete(false)
		return
	end

	trip.requested = true
	local started = worldindex:RequestWorldDestination(trip.destination, {
		reason = inst.prefab,
		reuse_existing = true,
		return_if_home = true,
	}, oncomplete)
	if started == false then
		oncomplete(false)
	end
end

local function TravelToWorld(inst, doer, target)
	if doer == nil or not doer:IsValid() or not doer:IsNear(inst, 10) or
			type(target) ~= "string" or not PORKLAND_ENTRANCE_DESTINATIONS[target] then
		return false
	end
	local reason = CheckAccess(GetWorldIndex(), doer)
	if reason then
		Deny(doer, reason)
		return false
	end
	if target == GetCurrentWorldType() then
		Deny(doer, STRINGS.UI.PORKLAND_ENTRANCE.ALREADY_THERE)
		return false
	end
	if inst._trip or doer.is_teleporting then
		Deny(doer, STRINGS.UI.PORKLAND_ENTRANCE.IN_PROGRESS)
		return false
	end
	if not travel.IsAvailable(target) or not doer.sg then
		Deny(doer, STRINGS.UI.PORKLAND_ENTRANCE.UNAVAILABLE)
		return false
	end

	local trip = { entrance = inst, player = doer, destination = target }
	trip.onremove = function() CancelTravel(inst, trip) end
	inst._trip = trip
	inst.components.activatable.inactive = false
	inst.components.workable:SetWorkable(false)
	inst:ListenForEvent("onremove", trip.onremove, doer)
	inst:ListenForEvent("onremove", trip.onremove)
	doer.is_teleporting = true
	if doer:HasTag("playerghost") then
		BeginWorldSwitch(inst, trip)
	else
		doer.sg:GoToState("player_porkland_portal_pre", trip)
	end
	return true
end

local function OnActivate(inst, doer)
	inst.components.activatable.inactive = inst._trip == nil
	if doer == nil or doer.userid == nil or doer.userid == "" then
		return false
	end
	local reason = CheckAccess(GetWorldIndex(), doer)
	if reason then
		Deny(doer, reason)
		return false
	end
	if inst._trip or doer.is_teleporting then
		Deny(doer, STRINGS.UI.PORKLAND_ENTRANCE.IN_PROGRESS)
		return false
	end

	local current = GetCurrentWorldType()
	local porkland = current ~= "porkland" and travel.IsAvailable("porkland")
	local shipwrecked = current ~= "shipwrecked" and travel.IsAvailable("shipwrecked")
	local forest = current ~= "forest"
	if not (porkland or shipwrecked or forest) then
		Deny(doer, STRINGS.UI.PORKLAND_ENTRANCE.UNAVAILABLE)
		return false
	end
	SendModRPCToClient(GetClientModRPC(RPC_NAMESPACE, "PorklandEntranceDialog"),
		doer.userid, inst.GUID, porkland, shipwrecked, forest)
	return true
end

local function OnHammered(inst, worker)
	inst.components.lootdropper:DropLoot()
	local fx = SpawnPrefab("collapse_small")
	if fx ~= nil then
		fx.Transform:SetPosition(inst.Transform:GetWorldPosition())
		fx:SetMaterial("wood")
	end
	inst.SoundEmitter:PlaySound("dontstarve/common/destroy_wood")
	inst:Remove()
end

local function OnHit(inst)
	inst.AnimState:PlayAnimation("place")
	inst.AnimState:SetTime(0.65 * inst.AnimState:GetCurrentAnimationLength())
	inst.AnimState:PushAnimation("idle_off")
end

local function OnBuilt(inst)
	inst.AnimState:PlayAnimation("place")
	inst.AnimState:PushAnimation("idle_off")
	inst.SoundEmitter:PlaySound("dontstarve/common/place_structure_wood")
end

local function fn()
	local inst = CreateEntity()
	inst.entity:AddTransform()
	inst.entity:AddAnimState()
	inst.entity:AddSoundEmitter()
	inst.entity:AddMiniMapEntity()
	inst.entity:AddNetwork()

	MakeObstaclePhysics(inst, 1)

	inst.MiniMapEntity:SetIcon("portal.png")
	inst.AnimState:SetBank("hamportal")
	inst.AnimState:SetBuild("portal_hamlet_build")
	inst.AnimState:PlayAnimation("idle_off")

	inst:AddTag("porkland_portal")
	inst.no_wet_prefix = true

	inst.entity:SetPristine()

	if not TheWorld.ismastersim then
		return inst
	end

	inst:AddComponent("inspectable")
	inst.components.inspectable:RecordViews()

	inst:AddComponent("lootdropper")

	inst:AddComponent("activatable")
	inst.components.activatable.OnActivate = OnActivate
	inst.components.activatable.inactive = true
	inst.components.activatable.quickaction = true

	inst:AddComponent("workable")
	inst.components.workable:SetWorkAction(ACTIONS.HAMMER)
	inst.components.workable:SetWorkLeft(4)
	inst.components.workable:SetOnFinishCallback(OnHammered)
	inst.components.workable:SetOnWorkCallback(OnHit)

	inst.TravelToWorld = TravelToWorld
	inst.BeginWorldSwitch = BeginWorldSwitch
	inst.EndTravel = EndTravel
	inst:ListenForEvent("onbuilt", OnBuilt)

	return inst
end

local function wormhole_fn()
	local inst = CreateEntity()
	inst.entity:AddTransform()
	inst.entity:AddAnimState()
	inst.entity:AddNetwork()

	inst:AddTag("FX")
	inst.AnimState:SetBank("teleporter_worm")
	inst.AnimState:SetBuild("wormhole_hamlet")
	inst.AnimState:PlayAnimation("in")
	inst.AnimState:PushAnimation("out", false)
	inst.persists = false

	inst.entity:SetPristine()

	if TheWorld.ismastersim then
		inst:ListenForEvent("animqueueover", inst.Remove)
	end

	return inst
end

return Prefab("porkland_entrance", fn, assets, prefabs),
	MakePlacer("porkland_entrance_placer", "hamportal", "portal_hamlet_build", "idle_off"),
	Prefab("wormhole_porkland_fx", wormhole_fn, assets)
