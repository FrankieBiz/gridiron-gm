--!strict
-- Pre-v2 save migration: FranchiseData_v1 -> FranchiseData_v2, with a backup first.
-- Pure Luau (no Roblox APIs, no requires) so Lune can test it. SaveService passes the
-- DataStore calls in as `io`; module dependencies come in as `deps`, the same way
-- OffseasonController takes them.
--
-- Write order (the safety contract):
--   1. The v2 profile already has a franchise -> use it. Nothing is read or written.
--   2. Read the v1 record. Empty key -> nothing to migrate. Read error -> stop.
--   3. Validate and convert (pure). Unknown shape or a conversion error -> stop.
--      Nothing has been written.
--   4. Write the backup, only if the backup key is empty. An existing backup is never
--      rewritten. Write error -> stop, and v2 is not written.
--   5. Write the v2 franchise.
-- The v1 record is only ever read, so it stays as the original.

local SaveMigration = {}

SaveMigration.V1_STORE = "FranchiseData_v1"
SaveMigration.BACKUP_STORE = "FranchiseData_v1_backup"

export type Deps = {
	Schedule: { generate: ({ string }) -> any },
	SeasonController: { new: ({ string }, any) -> any },
	CareerController: { newCoach: (string) -> any },
	Facilities: { default: { [string]: number } },
}

export type IO = {
	-- The raw value at FranchiseData_v1/player_<userId>, or nil when the key is empty.
	readV1: () -> any,
	-- Store `payload` at `key` only if the key is empty: "written" or "exists".
	writeBackup: (key: string, payload: any) -> any,
	-- Persist the converted franchise to the v2 profile.
	writeV2: (franchise: any) -> (),
}

-- status: "v2_present" | "no_v1" | "migrated" | "failed"
-- reason: "no_v1_record" | "no_v1_franchise" (no_v1), or "v1_read_failed" |
--         "v1_unknown_shape" | "convert_failed" | "backup_failed" | "v2_write_failed"
--         (failed)
export type Result = {
	status: string,
	reason: string?,
	detail: string?, -- error text for the log
	retryable: boolean, -- failed only: nothing was migrated and a later join may succeed
	backup: string?, -- migrated only: "written" | "exists"
	franchise: any?, -- migrated only: the v2 franchise that was written
}

local PLAYER_STRINGS = { "id", "name", "position" }
local PLAYER_NUMBERS = {
	"age",
	"overall",
	"speed",
	"strength",
	"awareness",
	"potential",
	"contractYears",
	"salary",
	"morale",
}

function SaveMigration.profileKey(userId: number): string
	return "player_" .. tostring(userId)
end

function SaveMigration.backupKey(userId: number): string
	return "FranchiseData_v1_backup_" .. tostring(userId)
end

local function deepCopy(value: any): any
	if type(value) ~= "table" then
		return value
	end
	local out = {}
	for k, v in value do
		out[k] = deepCopy(v)
	end
	return out
end

-- The v1 franchise shape Slice 1 saved: { teamId, seed, league, gamesPlayed, wins, losses }
-- with league = { [teamId]: { id, ..., roster = { Player } } }.
local function validateV1(f: any): (boolean, string?)
	if type(f) ~= "table" then
		return false, "franchise is a " .. type(f)
	end
	if type(f.teamId) ~= "string" then
		return false, "teamId is not a string"
	end
	for _, field in { "seed", "gamesPlayed", "wins", "losses" } do
		if type(f[field]) ~= "number" then
			return false, field .. " is not a number"
		end
	end
	if f.season ~= nil then
		return false, "franchise already has a v2 season"
	end
	if type(f.league) ~= "table" then
		return false, "league is not a table"
	end
	local teamCount = 0
	for id, team in f.league do
		if type(id) ~= "string" or type(team) ~= "table" or team.id ~= id then
			return false, "league entry " .. tostring(id) .. " is malformed"
		end
		if type(team.roster) ~= "table" then
			return false, "team " .. id .. " has no roster"
		end
		for i, p in team.roster do
			if type(p) ~= "table" then
				return false, string.format("team %s player %s is not a table", id, tostring(i))
			end
			for _, field in PLAYER_STRINGS do
				if type(p[field]) ~= "string" then
					return false, string.format("team %s player %s: bad %s", id, tostring(i), field)
				end
			end
			for _, field in PLAYER_NUMBERS do
				if type(p[field]) ~= "number" then
					return false, string.format("team %s player %s: bad %s", id, tostring(i), field)
				end
			end
		end
		teamCount += 1
	end
	if f.league[f.teamId] == nil then
		return false, "teamId " .. f.teamId .. " is not in the league"
	end
	-- Schedule.generate needs an even team count.
	if teamCount < 2 or teamCount % 2 ~= 0 then
		return false, string.format("league has %d teams; need an even count", teamCount)
	end
	return true, nil
end

-- Pull the franchise out of a raw v1 DataStore value (the ProfileStore record
-- { Data = { franchise = ... }, MetaData = ..., GlobalUpdates = ... }).
-- Returns (true, franchise), (true, false) when v1 never had a franchise, or
-- (false, reason) when the record is not a ProfileStore profile.
function SaveMigration.readV1Franchise(raw: any): (boolean, any)
	if type(raw) ~= "table" or type(raw.Data) ~= "table" then
		return false, "v1 record is not a ProfileStore profile"
	end
	local f = raw.Data.franchise
	if f == nil or f == false then
		return true, false
	end
	return true, f
end

-- Pure v1 franchise -> v2 franchise. Never mutates `v1`; same input -> same output.
-- Keeps teamId, seed and the league/rosters as saved. Players saved before dev traits
-- existed get devTrait = "normal" (the value the server already assumes for a missing
-- trait; the roster UI needs the field). Team prestige stays absent: the server reads
-- it as `prestige or 3`. The v1 win-loss record becomes the coach's career record. The
-- rest starts fresh, as FranchiseService does for a new franchise.
-- Returns (true, franchise) or (false, reason).
function SaveMigration.convertV1(v1: any, deps: Deps): (boolean, any)
	local ok, why = validateV1(v1)
	if not ok then
		return false, why
	end

	local league = deepCopy(v1.league)
	local teamIds = {}
	for id, team in league do
		table.insert(teamIds, id)
		for _, p in team.roster do
			if p.devTrait == nil then
				p.devTrait = "normal"
			end
		end
	end
	table.sort(teamIds)

	local coach = deps.CareerController.newCoach(v1.teamId)
	coach.careerWins = v1.wins
	coach.careerLosses = v1.losses

	return true,
		{
			teamId = v1.teamId,
			seed = v1.seed,
			league = league,
			coachingCredits = 0,
			facilities = table.clone(deps.Facilities.default),
			coach = coach,
			pendingCareer = false,
			season = deps.SeasonController.new(teamIds, deps.Schedule.generate(teamIds)),
		}
end

-- What goes to the backup key: the v1 record exactly as read, plus where it came from.
function SaveMigration.buildBackup(userId: number, raw: any): any
	return {
		sourceStore = SaveMigration.V1_STORE,
		sourceKey = SaveMigration.profileKey(userId),
		userId = userId,
		record = deepCopy(raw),
	}
end

local function failed(reason: string, detail: any, retryable: boolean): Result
	return { status = "failed", reason = reason, detail = tostring(detail), retryable = retryable }
end

-- Run the migration for one player. `currentFranchise` is profile.Data.franchise from
-- the v2 profile. Safe to call on every join: once v2 holds a franchise it does nothing,
-- and a rerun after an interrupted migration reuses the existing backup.
function SaveMigration.run(userId: number, currentFranchise: any, io: IO, deps: Deps): Result
	if currentFranchise then
		return { status = "v2_present", retryable = false }
	end

	local readOk, raw = pcall(io.readV1)
	if not readOk then
		return failed("v1_read_failed", raw, true)
	end
	if raw == nil then
		return { status = "no_v1", reason = "no_v1_record", retryable = false }
	end

	local shapeOk, v1 = SaveMigration.readV1Franchise(raw)
	if not shapeOk then
		return failed("v1_unknown_shape", v1, false)
	end
	if v1 == false then
		return { status = "no_v1", reason = "no_v1_franchise", retryable = false }
	end

	-- pcall: an unexpected error here must come back as a result, not kill the caller's
	-- join thread while it holds the v2 session.
	local callOk, convertOk, franchise = pcall(SaveMigration.convertV1, v1, deps)
	if not callOk then
		return failed("convert_failed", convertOk, false)
	end
	if not convertOk then
		return failed("v1_unknown_shape", franchise, false)
	end

	local backupOk, backupState = pcall(
		io.writeBackup,
		SaveMigration.backupKey(userId),
		SaveMigration.buildBackup(userId, raw)
	)
	if not backupOk then
		return failed("backup_failed", backupState, true)
	end
	if backupState ~= "written" and backupState ~= "exists" then
		return failed(
			"backup_failed",
			"backup write not confirmed: " .. tostring(backupState),
			true
		)
	end

	-- Wrapped so pcall's error value is typed (writeV2 itself returns nothing).
	local writeOk, writeErr = pcall(function(): any
		io.writeV2(franchise)
		return nil
	end)
	if not writeOk then
		return failed("v2_write_failed", writeErr, true)
	end

	return { status = "migrated", retryable = false, backup = backupState, franchise = franchise }
end

return SaveMigration
