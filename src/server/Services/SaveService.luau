--!strict
-- Service: session-locked per-player saves via ProfileStore. Franchise state lives in
-- profile.Data.franchise of the FranchiseData_v2 store. A player whose v2 profile has no
-- franchise yet gets their pre-v2 save migrated on join (Data/SaveMigration): the v1
-- record is copied to FranchiseData_v1_backup first, and v2 is written only after that.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")
local DataStoreService = game:GetService("DataStoreService")

local ProfileStore = require(ServerStorage:WaitForChild("ProfileStore"))
local Facilities = require(ReplicatedStorage.Shared.Data.Facilities)
local SaveMigration = require(script.Parent.Parent.Data.SaveMigration)
local Schedule = require(script.Parent.Parent.League.Schedule)
local SeasonController = require(script.Parent.Parent.League.SeasonController)
local CareerController = require(script.Parent.Parent.League.CareerController)

local TEMPLATE = {
	franchise = false,
}

local MIGRATION_DEPS: SaveMigration.Deps = {
	Schedule = Schedule,
	SeasonController = SeasonController,
	CareerController = CareerController,
	Facilities = Facilities,
}

local SaveService = {}
local profiles: { [Player]: any } = {}
local store: any = nil
local dataStores: { [string]: DataStore } = {}

function SaveService.get(player: Player): any?
	return profiles[player]
end

-- Raw DataStore handle for the migration's direct (non-ProfileStore) calls.
local function dataStore(name: string): DataStore
	local cached: DataStore? = dataStores[name]
	if cached then
		return cached
	end
	local ds = DataStoreService:GetDataStore(name)
	dataStores[name] = ds
	return ds
end

-- Migrate a pre-v2 save into this player's empty v2 profile. Returns false when the
-- player should be kicked: a retryable failure (v1 read or backup write) left the v1
-- record as their only save, and letting them start a new franchise would hide it.
local function migrateV1(player: Player, profile: any): boolean
	-- Mock mode (Studio without API access) has no real v1 data to read.
	if ProfileStore.DataStoreState ~= "Access" then
		return true
	end
	local userId = player.UserId
	local result = SaveMigration.run(userId, profile.Data.franchise, {
		readV1 = function()
			-- A plain read: no session lock, so the v1 key is never written.
			return dataStore(SaveMigration.V1_STORE):GetAsync(SaveMigration.profileKey(userId))
		end,
		writeBackup = function(key: string, payload: any)
			local existed = false
			dataStore(SaveMigration.BACKUP_STORE):UpdateAsync(key, function(current: any)
				existed = current ~= nil
				if existed then
					return nil -- keep the first backup; never overwrite it
				end
				return payload, { userId }
			end)
			return if existed then "exists" else "written"
		end,
		writeV2 = function(franchise: any)
			if not profile:IsActive() then
				error("v2 profile session ended during migration")
			end
			profile.Data.franchise = franchise
			profile:Save()
		end,
	}, MIGRATION_DEPS)

	if result.status == "migrated" then
		print(
			string.format(
				"[GRIDIRON] %s: v1 save migrated to v2 (backup %s at %s/%s).",
				player.Name,
				tostring(result.backup),
				SaveMigration.BACKUP_STORE,
				SaveMigration.backupKey(userId)
			)
		)
	elseif result.status == "failed" then
		warn(
			string.format(
				"[GRIDIRON] v1 save migration failed for user %d: %s (%s). v1 record left as is%s.",
				userId,
				tostring(result.reason),
				tostring(result.detail),
				if result.retryable then "; will retry on next join" else ""
			)
		)
		return not result.retryable
	end
	return true
end

local function onPlayerAdded(player: Player)
	local profile = store:StartSessionAsync("player_" .. player.UserId, {
		Cancel = function()
			return player.Parent ~= Players
		end,
	})
	if profile == nil then
		player:Kick("Data load failed — please rejoin.")
		return
	end
	profile:AddUserId(player.UserId)
	profile:Reconcile()
	if not profile.Data.franchise and not migrateV1(player, profile) then
		profile:EndSession()
		player:Kick("Couldn't move your older save yet — please rejoin. It is safe.")
		return
	end
	profile.OnSessionEnd:Connect(function()
		profiles[player] = nil
		player:Kick("Data session ended — please rejoin.")
	end)
	if not profile:IsActive() then
		-- The session ended (e.g. taken by another server) while the migration yielded.
		player:Kick("Data session ended — please rejoin.")
		return
	end
	if player.Parent == Players then
		profiles[player] = profile
		print(string.format("[GRIDIRON] %s data loaded.", player.Name))
	else
		profile:EndSession()
	end
end

function SaveService:Init()
	store = ProfileStore.New("FranchiseData_v2", TEMPLATE)
	Players.PlayerAdded:Connect(onPlayerAdded)
	Players.PlayerRemoving:Connect(function(player)
		local profile = profiles[player]
		if profile then
			profile:EndSession()
		end
	end)
	for _, player in Players:GetPlayers() do
		task.spawn(onPlayerAdded, player)
	end
end

return SaveService
