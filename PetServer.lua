-- handles equipped pets: spawning them, making them follow the player,
-- and picking up coins nearby

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")

local PetData = require(ReplicatedStorage:WaitForChild("PetData"))
local PetsFolder = ServerStorage:WaitForChild("Pets")

local Events = ReplicatedStorage:WaitForChild("PetSystemEvents")
local CoinCollectedEvent = Events:WaitForChild("CoinCollected")
local EquipPetEvent = Events:WaitForChild("EquipPet")
local UnequipPetEvent = Events:WaitForChild("UnequipPet")
local SyncOwnedPets = Events:WaitForChild("SyncOwnedPets")

-- fired by other systems when a coin gets removed from the world
local CoinRemovedBE = ReplicatedStorage:WaitForChild("CoinRemoved", 10)

-- playerState[userId] = { pets = { ... }, loop = connection }
-- each pet entry holds its id, model, cached info, the cframe we're
-- currently lerping, a random bob offset, and whichever coin it's chasing
local playerState = {}

local function getPlayerData(player)
	return _G.PlayerData and _G.PlayerData[player.UserId]
end

local function moveModel(model, cf)
	local root = model and model.PrimaryPart
	if root then
		root.CFrame = cf
	end
end

local function clonePet(petId)
	local template = PetsFolder:FindFirstChild(petId)
	if not template then
		warn("[PetServer] Missing pet template:", petId)
		return nil
	end

	local clone = template:Clone()

	-- unanchor everything except the primary part so we can drive the
	-- whole model from one cframe, and turn off collisions + shadows
	for _, obj in ipairs(clone:GetDescendants()) do
		if obj:IsA("BasePart") then
			obj.Anchored = (obj == clone.PrimaryPart)
			obj.CanCollide = false
			obj.CastShadow = false
		end
	end

	return clone
end

-- figures out where the pet in `slot` should sit behind the player,
-- spread across an arc so they fan out instead of stacking
local function formationCF(hrpCF, slot, total, bob)
	local RADIUS = 4.5
	local ARC_DEGREES = 70
	local arcHalf = math.rad(ARC_DEGREES / 2)

	local fraction = (total == 1) and 0.5 or ((slot - 1) / (total - 1))
	local angle = -arcHalf + fraction * math.rad(ARC_DEGREES)

	return hrpCF * CFrame.new(
		math.sin(angle) * RADIUS,
		bob,
		math.cos(angle) * RADIUS
	)
end

-- hands out nearby coins to whichever pets aren't already chasing one
local function assignCoins(pets, playerPos)
	local maxRadius = 0
	for _, entry in ipairs(pets) do
		if entry.petInfo and entry.petInfo.CollectRadius then
			if entry.petInfo.CollectRadius > maxRadius then
				maxRadius = entry.petInfo.CollectRadius
			end
		end
	end

	local activePets = {}
	for _, entry in ipairs(pets) do
		if entry.model and entry.model.Parent then
			table.insert(activePets, entry)
		end
	end

	if #activePets == 0 then
		return
	end

	-- drop stale claims (coin got eaten or deleted since last tick)
	for _, entry in ipairs(activePets) do
		local claimed = entry.claimedCoin
		if claimed and (claimed.Name == "Coin_Collected" or not claimed.Parent) then
			entry.claimedCoin = nil
		end
	end

	local taken = {}
	for _, entry in ipairs(activePets) do
		if entry.claimedCoin then
			taken[entry.claimedCoin] = true
		end
	end

	for _, coin in ipairs(CollectionService:GetTagged("Coin")) do
		if coin.Name == "Coin_Collected" then
			continue
		end
		if taken[coin] then
			continue
		end

		local disc = coin:FindFirstChild("CoinDisc")
		if not disc then
			continue
		end

		if (disc.Position - playerPos).Magnitude > maxRadius then
			continue
		end

		-- gather whoever's free right now and pick one at random so the
		-- same pet doesn't always get the coin
		local idle = {}
		for _, entry in ipairs(activePets) do
			if not entry.claimedCoin then
				table.insert(idle, entry)
			end
		end

		if #idle == 0 then
			break
		end

		local chosen = idle[math.random(1, #idle)]
		chosen.claimedCoin = coin
		taken[coin] = true
	end
end

local function collectCoin(coin, petModel, player)
	if not coin or not coin.Parent or not petModel or not petModel.PrimaryPart then
		return
	end

	-- rename first so nothing else tries to claim this coin while the
	-- tween is still playing
	coin.Name = "Coin_Collected"

	local petPos = petModel.PrimaryPart.Position
	local tweenInfo = TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.In)
	local goal = {CFrame = CFrame.new(petPos)}

	local disc = coin:FindFirstChild("CoinDisc")
	local rim = coin:FindFirstChild("Rim")
	local star = coin:FindFirstChild("Star")

	local function finish()
		local leaderstats = player:FindFirstChild("leaderstats")
		local coinsValue = leaderstats and leaderstats:FindFirstChild("Coins")

		if coinsValue then
			coinsValue.Value += 5
		end

		CoinCollectedEvent:FireClient(player, 5)

		if CoinRemovedBE then
			CoinRemovedBE:Fire()
		end

		if coin and coin.Parent then
			coin:Destroy()
		end
	end

	-- wait for the disc tween to finish before awarding, so the visual
	-- and the currency bump line up
	if disc then
		local discTween = TweenService:Create(disc, tweenInfo, goal)
		discTween:Play()
		discTween.Completed:Once(finish)
	else
		finish()
	end

	if rim then
		TweenService:Create(rim, tweenInfo, goal):Play()
	end

	if star then
		TweenService:Create(star, tweenInfo, goal):Play()
	end
end

local function stopAllPets(userId)
	local state = playerState[userId]
	if not state then
		return
	end

	if state.loop then
		state.loop:Disconnect()
		state.loop = nil
	end

	for _, entry in ipairs(state.pets) do
		if entry.model and entry.model.Parent then
			entry.model:Destroy()
		end
	end

	playerState[userId] = nil
end

local function startLoop(player)
	local userId = player.UserId
	local state = playerState[userId]
	if not state then
		return
	end

	if state.loop then
		state.loop:Disconnect()
		state.loop = nil
	end

	state.loop = RunService.Heartbeat:Connect(function(dt)
		if not player.Parent then
			stopAllPets(userId)
			return
		end

		local character = player.Character
		if not character then
			return
		end

		local hrp = character:FindFirstChild("HumanoidRootPart")
		local humanoid = character:FindFirstChild("Humanoid")

		if not hrp or not humanoid or humanoid.Health <= 0 then
			return
		end

		local totalPets = #state.pets
		if totalPets == 0 then
			return
		end

		local now = os.clock()
		-- framerate-independent lerp factor, roughly "catch up 10x per second"
		local alpha = 1 - math.exp(-10 * dt)

		assignCoins(state.pets, hrp.Position)

		for i, entry in ipairs(state.pets) do
			if not entry.model or not entry.model.Parent or not entry.model.PrimaryPart then
				continue
			end

			local bob = math.sin(now * 2.5 + entry.bobPhase) * 0.22
			local targetCF
			local coin = entry.claimedCoin

			if coin and coin.Parent and coin.Name ~= "Coin_Collected" then
				local disc = coin:FindFirstChild("CoinDisc")

				if disc then
					local petPos = entry.model.PrimaryPart.Position
					local coinPos = disc.Position
					local direction = coinPos - petPos

					if direction.Magnitude > 0.1 then
						-- hover slightly above the coin and face it
						local hoverPos = coinPos + Vector3.new(0, 1.2, 0)
						targetCF = CFrame.new(hoverPos, hoverPos + direction.Unit)

						-- close enough, eat it and fall back into formation
						if (coinPos - petPos).Magnitude < 2.5 then
							entry.claimedCoin = nil
							collectCoin(coin, entry.model, player)
							targetCF = formationCF(hrp.CFrame, i, totalPets, bob)
						end
					else
						targetCF = formationCF(hrp.CFrame, i, totalPets, bob)
					end
				else
					-- coin somehow has no disc, abandon it
					entry.claimedCoin = nil
					targetCF = formationCF(hrp.CFrame, i, totalPets, bob)
				end
			else
				entry.claimedCoin = nil
				targetCF = formationCF(hrp.CFrame, i, totalPets, bob)
			end

			entry.currentCF = entry.currentCF:Lerp(targetCF, alpha)
			moveModel(entry.model, entry.currentCF)
		end
	end)
end

local function spawnPet(player, petId)
	local petInfo = PetData.GetPetById(petId)
	if not petInfo then
		warn("[PetServer] Unknown petId:", petId)
		return
	end

	local character = player.Character
	local hrp = character and character:FindFirstChild("HumanoidRootPart")
	if not hrp then
		warn("[PetServer] No HumanoidRootPart for", player.Name)
		return
	end

	if not playerState[player.UserId] then
		playerState[player.UserId] = {
			pets = {},
			loop = nil,
		}
	end

	local state = playerState[player.UserId]

	-- don't double-equip the same pet
	for _, entry in ipairs(state.pets) do
		if entry.petId == petId then
			return
		end
	end

	local petModel = clonePet(petId)
	if not petModel then
		return
	end

	local slot = #state.pets + 1
	local bob0 = math.sin(os.clock() * 2.5) * 0.22
	local spawnCF = formationCF(hrp.CFrame, slot, math.max(slot, 1), bob0)

	petModel.Parent = workspace
	moveModel(petModel, spawnCF)

	table.insert(state.pets, {
		petId = petId,
		model = petModel,
		petInfo = petInfo,
		currentCF = spawnCF,
		bobPhase = math.random() * math.pi * 2,
		claimedCoin = nil,
	})

	startLoop(player)
	print("[PetServer] Spawned", petId, "slot", slot, "for", player.Name)
end

local function unequipPet(player, petId)
	local state = playerState[player.UserId]
	if not state then
		return
	end

	for i, entry in ipairs(state.pets) do
		if entry.petId == petId then
			if entry.model and entry.model.Parent then
				entry.model:Destroy()
			end

			table.remove(state.pets, i)

			-- kick the loop so the remaining pets re-space themselves
			if #state.pets > 0 then
				startLoop(player)
			else
				if state.loop then
					state.loop:Disconnect()
					state.loop = nil
				end
			end

			print("[PetServer] Unequipped", petId, "for", player.Name)
			return
		end
	end
end

-- lets other server scripts request a spawn without touching playerState directly
local SpawnBindable = Instance.new("BindableEvent")
SpawnBindable.Name = "SpawnPetBindable"
SpawnBindable.Parent = script
SpawnBindable.Event:Connect(spawnPet)

-- hooks the inventory/shop systems call into
_G.OnPetEquipped = function(player, petId)
	task.defer(spawnPet, player, petId)
end

_G.OnPetUnequipped = function(player, petId)
	task.defer(unequipPet, player, petId)
end

EquipPetEvent.OnServerEvent:Connect(function(player, petId)
	local data = getPlayerData(player)
	if not data then
		return
	end

	-- make sure the client actually owns this pet before equipping
	if not table.find(data.OwnedPets, petId) then
		return
	end

	spawnPet(player, petId)
end)

UnequipPetEvent.OnServerEvent:Connect(function(player, petId)
	local data = getPlayerData(player)
	if not data then
		return
	end

	if not table.find(data.OwnedPets, petId) then
		return
	end

	unequipPet(player, petId)
end)

local function connectCharacterSpawn(player)
	-- player data loads async, so wait for it before syncing to client.
	-- bail after ~5s if it never shows up
	task.defer(function()
		local data
		local tries = 0

		repeat
			task.wait(0.25)
			tries += 1
			data = getPlayerData(player)
		until data or tries > 20

		if data and data.OwnedPets then
			SyncOwnedPets:FireClient(player, data.OwnedPets)
		end
	end)

	player.CharacterAdded:Connect(function()
		task.wait(1)

		local data = getPlayerData(player)
		if not data or not data.OwnedPets then
			return
		end

		-- old pets were tied to the previous character's hrp, wipe and respawn
		stopAllPets(player.UserId)

		for _, petId in ipairs(data.OwnedPets) do
			spawnPet(player, petId)
		end
	end)
end

Players.PlayerAdded:Connect(connectCharacterSpawn)
for _, player in ipairs(Players:GetPlayers()) do
	connectCharacterSpawn(player)
end

Players.PlayerRemoving:Connect(function(player)
	stopAllPets(player.UserId)
end)

print("[PetServer] Ready!")
