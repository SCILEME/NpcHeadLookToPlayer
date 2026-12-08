--Connected Discord-GitHub
--!strict

--[[
	NpcHeadLook(LocalScript > StarterPlayer > StarterPlayerScripts)

	NPCs with the "LookAtPlayer" tag turn their head to the local player when he is close, and go back to the normal pose when he walks away. Works with R6 and R15.

	Parts:
		TargetTracker - keeps the players head, so i dont search for it every frame
		HeadLook - controller of one NPC, does the angles and the smoothing
		Manager - makes a HeadLook for every tagged NPC and updates all of them in one RenderStepped

	I move the neck joint and not Head.CFrame, because setting Head.CFrame fights with the joint and the animations every frame. This way the animations keeps working fine
]]

local collection_service : CollectionService = game:GetService("CollectionService")
local players : Players = game:GetService("Players")
local run_service : RunService = game:GetService("RunService")

--LocalPlayer only exists on the client, so this must be a LocalScript
local local_player : Player = players.LocalPlayer

--Config

type HeadConfig = {
	tag : string,
	look_range : number,
	release_margin : number,
	max_yaw : number,
	max_pitch : number,
	field_of_view : number,
	smooth_speed : number,
	settle_epsilon : number,
	sway_amount : number,
	sway_speed : number,
	build_retries : number,
	build_retry_delay : number
}

--All angles are in radians, that is what CFrame and math functions use
local CONFIG : HeadConfig = {
	tag = "LookAtPlayer", --Put this tag on a model and it works, no code change needed
	look_range = 24, --Distance in studs where the NPC starts looking, can be changed per NPC with the LookRange attribute
	release_margin = 4, --Extra studs before it stops looking, so the head doesnt flicker on the border
	max_yaw = math.rad(70), --Max turn to the sides
	max_pitch = math.rad(35), --Max tilt up and down
	field_of_view = math.rad(130), --If the player is further than this angle(behind), the head looks forward
	smooth_speed = 9, --Higher is faster follow
	settle_epsilon = math.rad(0.1), --Under this angle the head counts as back at rest
	sway_amount = math.rad(2.5), --Small random movement so the head doesnt look frozen
	sway_speed = 0.4, --Speed of that random movement
	build_retries = 12, --How many times to search the neck if the model is not fully loaded yet
	build_retry_delay = 0.5 --Seconds between the tries
}

--TargetTracker

local TargetTracker = {}
TargetTracker.__index = TargetTracker --Instances use the methods from this table

type TargetTrackerFields = {
	player : Player,
	head : BasePart?,
	connections : {RBXScriptConnection}
}

--This is how you type a class made with setmetatable in strict mode
type TargetTracker = typeof(setmetatable({} :: TargetTrackerFields, TargetTracker))

function TargetTracker.new(player : Player) : TargetTracker
	local self : TargetTracker = setmetatable({
		player = player,
		head = nil,
		connections = {}
	}, TargetTracker)

	--Events so the head is found once per spawn and not every frame
	table.insert(self.connections, player.CharacterAdded:Connect(function(character : Model)
		self:bind(character)
	end))
	table.insert(self.connections, player.CharacterRemoving:Connect(function()
		self.head = nil --Clear it so NPCs dont look at a dead character
	end))

	if player.Character then
		--bind waits for the Head, so it goes in a new thread and doesnt block .new
		task.spawn(self.bind, self, player.Character)
	end

	return self
end

function TargetTracker.bind(self : TargetTracker, character : Model)
	--The Head can load a bit later than the character, so I wait for it
	local head : Instance? = character:WaitForChild("Head", 5)

	--Player could have respawned while waiting, so check it is still the same character
	if head and head:IsA("BasePart") and self.player.Character == character then
		self.head = head
	end
end

function TargetTracker.get_position(self : TargetTracker) : Vector3?
	local head : BasePart? = self.head
	return if head and head.Parent then head.Position else nil
end

--Neck lookup

type NeckInfo = {
	torso : BasePart,
	head : BasePart,
	base_c0 : CFrame,
	apply_pose : (CFrame) -> ()
}

--Hair and hats are welded to the head too(Handle is Part0, head is Part1), so they look like a neck
--Without this check only the hair rotated and the head stayed
local function is_accessory_part(part : BasePart) : boolean
	return part:FindFirstAncestorWhichIsA("Accoutrement") ~= nil
end

--R6 uses a Motor6D and the offset is C0. New R15 uses an AnimationConstraint, there the offset is Attachment0.CFrame
--apply_pose hides this, so the rest of the code doesnt care which one it is
local function find_neck(model : Model) : NeckInfo?
	--Direct child first, accessories can have a part named Head too
	local head : Instance? = model:FindFirstChild("Head") or model:FindFirstChild("Head", true)
	if not head or not head:IsA("BasePart") then
		return nil
	end

	--I look for the joint that moves the head, so the name of the joint doesnt matter
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("JointInstance") then
			local joint : JointInstance = descendant
			local torso : BasePart? = joint.Part0
			if torso and joint.Part1 == head and not is_accessory_part(torso) then
				return {
					torso = torso,
					head = head,
					base_c0 = joint.C0,
					apply_pose = function(pose : CFrame)
						joint.C0 = pose
					end
				}
			end
		elseif descendant:IsA("AnimationConstraint") then
			local constraint : AnimationConstraint = descendant
			local anchor : Attachment? = constraint.Attachment0
			local target : Attachment? = constraint.Attachment1
			local torso : Instance? = if anchor then anchor.Parent else nil
			if anchor and target and target.Parent == head and torso and torso:IsA("BasePart") and not is_accessory_part(torso) then
				return {
					torso = torso,
					head = head,
					base_c0 = anchor.CFrame,
					apply_pose = function(pose : CFrame)
						anchor.CFrame = pose
					end
				}
			end
		end
	end

	return nil
end

--Prints the joints of the model, so it is easy to see why the neck was not found
local function report_missing_neck(model : Model)
	warn("For model: "..model:GetFullName().." no neck joint found")
	for _, descendant in model:GetDescendants() do
		if descendant:IsA("JointInstance") or descendant:IsA("Constraint") then
			warn(descendant.ClassName.." "..descendant.Name.." at "..descendant:GetFullName())
		end
	end
end

--HeadLook

local HeadLook = {}
HeadLook.__index = HeadLook

type HeadLookFields = {
	model : Model,
	head : BasePart,
	torso : BasePart, --Head rotates relative to this, Torso in R6 and UpperTorso in R15
	apply_pose : (CFrame) -> (),
	base_c0 : CFrame, --Original neck offset, I go back to it when the head is at rest
	pivot : CFrame, --Only the position of base_c0
	rotation : CFrame, --Only the rotation of base_c0, R6 and R15 have different ones
	seed : number,
	enter_sq : number,
	exit_sq : number,
	yaw : number,
	pitch : number,
	tracking : boolean,
	settled : boolean,
	connections : {RBXScriptConnection}
}

type HeadLook = typeof(setmetatable({} :: HeadLookFields, HeadLook))

--Gets the LookRange attribute, if it is missing or not a number the default is used
local function read_range(model : Model) : number
	local value : any = model:GetAttribute("LookRange")
	return if typeof(value) == "number" then value else CONFIG.look_range
end

function HeadLook.new(model : Model, neck : NeckInfo) : HeadLook
	local base_c0 : CFrame = neck.base_c0
	local self : HeadLook = setmetatable({
		model = model,
		head = neck.head,
		torso = neck.torso,
		apply_pose = neck.apply_pose,
		base_c0 = base_c0,
		--Split once here, so it is not done every frame
		pivot = CFrame.new(base_c0.Position),
		rotation = base_c0.Rotation,
		--Random seed with decimals, math.noise gives 0 on whole numbers and all NPCs would move the same
		seed = Random.new():NextNumber(1, 1000),
		enter_sq = 0,
		exit_sq = 0,
		yaw = 0,
		pitch = 0,
		tracking = false,
		settled = true,
		connections = {}
	}, HeadLook)

	self:set_range(read_range(model))

	--The attribute can be changed while the game runs, so update the range when it changes
	table.insert(self.connections, model:GetAttributeChangedSignal("LookRange"):Connect(function()
		self:set_range(read_range(model))
	end))

	return self
end

--Squared distances, so I can compare with Dot and skip the square root every frame
function HeadLook.set_range(self : HeadLook, range : number)
	local exit_range : number = range + CONFIG.release_margin
	self.enter_sq = range * range
	self.exit_sq = exit_range * exit_range
end

function HeadLook.should_track(self : HeadLook, target_position : Vector3?) : boolean
	if not target_position then return false end

	local offset : Vector3 = target_position - self.head.Position
	--Bigger radius to stop than to start, so it doesnt flicker on the edge
	return offset:Dot(offset) <= (if self.tracking then self.exit_sq else self.enter_sq)
end

--Turns a world position into yaw and pitch relative to the torso
function HeadLook.get_target_angles(self : HeadLook, target_position : Vector3) : (number, number)
	--In torso space it doesnt matter where the NPC stands or where it faces
	--Minus the pivot so the direction starts from the neck and not the center of the torso
	local local_direction : Vector3 = self.torso.CFrame:PointToObjectSpace(target_position) - self.pivot.Position

	local distance : number = local_direction.Magnitude
	if distance < 0.01 then
		return 0, 0 --Too close, dividing by this would give NaN
	end

	local unit : Vector3 = local_direction / distance

	--Models look at -Z, so the yaw is atan2(-x, -z)
	local yaw : number = math.atan2(-unit.X, -unit.Z)
	if math.abs(yaw) > CONFIG.field_of_view then
		return 0, 0 --Player is behind, look forward instead of breaking the neck
	end

	--Y of a unit vector is sin of the pitch. Clamp because asin gives NaN if float error makes it 1.0000001
	local pitch : number = math.asin(math.clamp(unit.Y, -1, 1))

	return math.clamp(yaw, -CONFIG.max_yaw, CONFIG.max_yaw), math.clamp(pitch, -CONFIG.max_pitch, CONFIG.max_pitch)
end

--Small smooth random movement, every NPC has its own seed
function HeadLook.get_sway(self : HeadLook, now : number) : (number, number)
	local time_value : number = now * CONFIG.sway_speed
	return math.noise(time_value, self.seed) * CONFIG.sway_amount,
		math.noise(time_value, self.seed + 7.3) * CONFIG.sway_amount
end

function HeadLook.update(self : HeadLook, alpha : number, now : number, target_position : Vector3?)
	local tracking : boolean = self:should_track(target_position)
	self.tracking = tracking

	--Resting and nobody near, nothing to do
	if not tracking and self.settled then return end

	--Targets stay 0 when not tracking, so the same lerp brings the head back
	local target_yaw : number = 0
	local target_pitch : number = 0
	if tracking and target_position then
		target_yaw, target_pitch = self:get_target_angles(target_position)

		local sway_yaw : number, sway_pitch : number = self:get_sway(now)
		target_yaw += sway_yaw
		target_pitch += sway_pitch
	end

	--Lerping two numbers is cheaper than a CFrame. alpha uses delta time, so the speed is the same on any FPS
	self.yaw = math.lerp(self.yaw, target_yaw, alpha)
	self.pitch = math.lerp(self.pitch, target_pitch, alpha)

	if not tracking and math.abs(self.yaw) < CONFIG.settle_epsilon and math.abs(self.pitch) < CONFIG.settle_epsilon then
		--Close enough, set the exact original pose and stop updating until the player comes back
		self.yaw, self.pitch = 0, 0
		self.settled = true
		self.apply_pose(self.base_c0)
		return
	end

	self.settled = false

	--Order is important: keep the neck position, rotate in torso space, then the original rotation
	--fromOrientation does the turn first and the nod second, which looks natural
	self.apply_pose(self.pivot * CFrame.fromOrientation(self.pitch, self.yaw, 0) * self.rotation)
end

function HeadLook.destroy(self : HeadLook)
	for _, connection in self.connections do
		connection:Disconnect()
	end
	table.clear(self.connections)

	--Put the head back to normal if the NPC still exists
	if self.model:IsDescendantOf(game) then
		self.apply_pose(self.base_c0)
	end
end

--Manager

local Manager = {}
Manager.__index = Manager

type ManagerFields = {
	controllers : {[Model] : HeadLook},
	pending : {[Model] : boolean},
	tracker : TargetTracker,
	connections : {RBXScriptConnection}
}

type Manager = typeof(setmetatable({} :: ManagerFields, Manager))

function Manager.new(tracker : TargetTracker) : Manager
	return setmetatable({
		controllers = {},
		pending = {},
		tracker = tracker,
		connections = {},
	}, Manager)
end

function Manager.register(self : Manager, instance : Instance)
	--Only models, and skip the ones that already have a controller or are being built
	if not instance:IsA("Model") or self.controllers[instance] or self.pending[instance] then return end

	self.pending[instance] = true
	--build can wait for the neck, so it runs in its own thread
	task.spawn(self.build, self, instance)
end

function Manager.build(self : Manager, model : Model)
	local neck : NeckInfo? = nil

	--The model can get the tag before its parts are loaded(streaming or another script building it)
	for _ = 1, CONFIG.build_retries do
		neck = find_neck(model)
		if neck or not collection_service:HasTag(model, CONFIG.tag) then break end
		task.wait(CONFIG.build_retry_delay)
	end

	self.pending[model] = nil

	--The tag could be removed while waiting, then dont create anything
	if not collection_service:HasTag(model, CONFIG.tag) then return end
	if not neck then
		report_missing_neck(model)
		return
	end

	self.controllers[model] = HeadLook.new(model, neck)
end

function Manager.unregister(self : Manager, instance : Instance)
	if not instance:IsA("Model") then return end
	local model : Model = instance
	local controller : HeadLook? = self.controllers[model]
	if controller then
		controller:destroy()
		self.controllers[model] = nil --Also lets the model be garbage collected
	end
end

function Manager.step(self : Manager, delta : number)
	--These are the same for every NPC, so they are calculated once per frame
	local alpha : number = 1 - math.exp(-CONFIG.smooth_speed * delta)
	local now : number = os.clock()
	local target_position : Vector3? = self.tracker:get_position()

	for _, controller in self.controllers do
		controller:update(alpha, now, target_position)
	end
end

function Manager.start(self : Manager)
	--NPCs that are already in the game
	for _, instance in collection_service:GetTagged(CONFIG.tag) do
		self:register(instance)
	end

	--NPCs that get the tag later
	table.insert(self.connections, collection_service:GetInstanceAddedSignal(CONFIG.tag):Connect(function(instance : Instance)
		self:register(instance)
	end))

	--Fires when the tag is removed and also when the model is destroyed
	table.insert(self.connections, collection_service:GetInstanceRemovedSignal(CONFIG.tag):Connect(function(instance : Instance)
		self:unregister(instance)
	end))

	--RenderStepped runs before the frame is drawn, so the new pose shows up right away
	table.insert(self.connections, run_service.RenderStepped:Connect(function(delta : number)
		self:step(delta)
	end))
end

--Start

local manager : Manager = Manager.new(TargetTracker.new(local_player))
manager:start()
