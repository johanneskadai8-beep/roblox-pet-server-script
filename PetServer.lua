--// Services
local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local RunService = game:GetService("RunService")
local CollectionService = game:GetService("CollectionService")
local TweenService = game:GetService("TweenService")

--// Modules / folders
local PetData = require(ReplicatedStorage:WaitForChild("PetData"))
local PetsFolder = ServerStorage:WaitForChild("Pets")

--// Remote events
-- RemoteEvents are used here because they are meant for communication
-- between the client and server.
local Events = ReplicatedStorage:WaitForChild("PetSystemEvents")
local CoinCollectedEvent = Events:WaitForChild("CoinCollected")
local EquipPetEvent = Events:WaitForChild("EquipPet")
local UnequipPetEvent = Events:WaitForChild("UnequipPet")
local SyncOwnedPets = Events:WaitForChild("SyncOwnedPets")

-- This appears to be another event used elsewhere in the project.
local CoinRemovedBE = ReplicatedStorage:WaitForChild("CoinRemoved", 10)

--[[
	playerState format:
	playerState[userId] = {
		pets = {
			{
				petId = "...",
				model = Model,
				petInfo = table,
				currentCF = CFrame,
				bobPhase = number,
				claimedCoin = Instance | nil,
			}
		},
		loop = RBXScriptConnection | nil
	}
]]
local playerState = {}

--// Utility: safely get saved data for a player
local function getPlayerData(player)
	return _G.PlayerData and _G.PlayerData[player.UserId]
end

--// Utility: move a pet model by setting its PrimaryPart CFrame
local function moveModel(model, cf)
	local root = model and model.PrimaryPart
	if root then
		root.CFrame = cf
	end
end

--// Clone a pet model from ServerStorage
-- ServerStorage is correct here because pet templates should stay on the server.
local function clonePet(petId)
	local template = PetsFolder:FindFirstChild(petId)
	if not template then
		warn("[PetServer] Missing pet template:", petId)
		return nil
	end

	local clone = template:Clone()

	-- Prepare parts for follower-style movement.
	for _, obj in ipairs(clone:GetDescendants()) do
		if obj:IsA("BasePart") then
			-- Only the PrimaryPart stays anchored so the model can be moved by CFrame.
			obj.Anchored = (obj == clone.PrimaryPart)
			obj.CanCollide = false
			obj.CastShadow = false
		end
	end

	return clone
end

--// Calculate where a pet should stand in formation behind the player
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

--// Assign nearby coins to idle pets
local function assignCoins(pets, playerPos)
	local maxRadius = 0

	-- Find the largest collection radius among the equipped pets.
	for _, entry in ipairs(pets) do
		if entry.petInfo and entry.petInfo.CollectRadius then
			if entry.petInfo.CollectRadius > maxRadius then
				maxRadius = entry.petInfo.CollectRadius
			end
		end
	end

	local activePets = {}

	-- Only use valid spawned pets.
	for _, entry in ipairs(pets) do
		if entry.model and entry.model.Parent then
			table.insert(activePets, entry)
		end
	end

	if #activePets == 0 then
		return
	end

	-- Clear claims to coins that were already collected or removed.
	for _, entry in ipairs(activePets) do
		local claimed = entry.claimedCoin
		if claimed and (claimed.Name == "Coin_Collected" or not claimed.Parent) then
			entry.claimedCoin = nil
		end
	end

	-- Track which coins are already taken by another pet.
	local alreadyClaimed = {}
	for _, entry in ipairs(activePets) do
		if entry.claimedCoin then
			alreadyClaimed[entry.claimedCoin] = true
		end
	end

	-- CollectionService is appropriate here because coins are being grouped by tag.
	for _, coin in ipairs(CollectionService:GetTagged("Coin")) do
		if coin.Name == "Coin_Collected" then
			continue
		end

		if alreadyClaimed[coin] then
			continue
		end

		local disc = coin:FindFirstChild("CoinDisc")
		if not disc then
			continue
		end

		if (disc.Position - playerPos).Magnitude > maxRadius then
			continue
		end

		local idlePets = {}
		for _, entry in ipairs(activePets) do
			if not entry.claimedCoin then
				table.insert(idlePets, entry)
			end
		end

		if #idlePets == 0 then
			break
		end

		local chosenPet = idlePets[math.random(1, #idlePets)]
		chosenPet.claimedCoin = coin
		alreadyClaimed[coin] = true
	end
end

--// Handle a pet collecting a coin
local function collectCoin(coin, petModel, player)
	if not coin or not coin.Parent or not petModel or not petModel.PrimaryPart then
		return
	end

	-- Mark this coin so no other pet tries to collect it.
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

		-- FireClient is correct because the server is informing one specific client.
		CoinCollectedEvent:FireClient(player, 5)

		if CoinRemovedBE then
			CoinRemovedBE:Fire()
		end

		if coin and coin.Parent then
			coin:Destroy()
		end
	end

	-- Tween visual parts of the coin toward the pet.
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

--// Clean up all pets and the movement loop for a player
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

--// Start or restart the follow / collect loop for one player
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

	-- Heartbeat is appropriate for continuous server-side movement updates.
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
						local hoverPos = coinPos + Vector3.new(0, 1.2, 0)
						targetCF = CFrame.new(hoverPos, hoverPos + direction.Unit)

						if (coinPos - petPos).Magnitude < 2.5 then
							entry.claimedCoin = nil
							collectCoin(coin, entry.model, player)
							targetCF = formationCF(hrp.CFrame, i, totalPets, bob)
						end
					else
						targetCF = formationCF(hrp.CFrame, i, totalPets, bob)
					end
				else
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

--// Spawn one equipped pet for a player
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

	-- Prevent duplicate equips of the same pet.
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

--// Unequip one pet for a player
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

			-- Restart loop so formation updates cleanly after a pet is removed.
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

--[[
	Server-to-server communication:
	BindableEvents are meant for scripts on the same side (server/server or client/client),
	not client/server communication.

	If another SERVER script needs to request a pet spawn, it can use this BindableEvent.
]]
local SpawnBindable = Instance.new("BindableEvent")
SpawnBindable.Name = "SpawnPetBindable"
SpawnBindable.Parent = script
SpawnBindable.Event:Connect(spawnPet)

-- These globals appear to be hooks used by other systems in the game.
-- task.defer is used so the caller is not blocked and the spawn happens safely.
_G.OnPetEquipped = function(player, petId)
	task.defer(spawnPet, player, petId)
end

_G.OnPetUnequipped = function(player, petId)
	task.defer(unequipPet, player, petId)
end

--// Client requests to equip a pet
EquipPetEvent.OnServerEvent:Connect(function(player, petId)
	local data = getPlayerData(player)
	if not data then
		return
	end

	-- Security check: only allow equipping pets the player actually owns.
	if not table.find(data.OwnedPets, petId) then
		return
	end

	spawnPet(player, petId)
end)

--// Client requests to unequip a pet
UnequipPetEvent.OnServerEvent:Connect(function(player, petId)
	local data = getPlayerData(player)
	if not data then
		return
	end

	-- Security check: only allow unequipping pets the player actually owns.
	if not table.find(data.OwnedPets, petId) then
		return
	end

	unequipPet(player, petId)
end)

--// Set up character-related behavior for a player
local function connectCharacterSpawn(player)
	-- Send the player's owned pet list to the client once data is available.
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

		-- Remove old pets from previous character, then respawn owned pets.
		stopAllPets(player.UserId)

		for _, petId in ipairs(data.OwnedPets) do
			spawnPet(player, petId)
		end
	end)
end

--// Existing players
Players.PlayerAdded:Connect(connectCharacterSpawn)
for _, player in ipairs(Players:GetPlayers()) do
	connectCharacterSpawn(player)
end

--// Cleanup when players leave
Players.PlayerRemoving:Connect(function(player)
	stopAllPets(player.UserId)
end)

print("[PetServer] Ready!")
