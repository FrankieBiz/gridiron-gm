--!nocheck
-- Pre-v2 save migration (FranchiseData_v1 -> FranchiseData_v2, backup first), headless.
-- The three DataStore keys are in-memory stand-ins. Run: `lune run tests/migration.luau`

local SaveMigration = require("../src/server/Data/SaveMigration")
local Generator = require("../src/server/Data/Generator")
local Teams = require("../src/shared/Data/Teams")
local Facilities = require("../src/shared/Data/Facilities")
local Schedule = require("../src/server/League/Schedule")
local Standings = require("../src/server/League/Standings")
local SeasonController = require("../src/server/League/SeasonController")
local CareerController = require("../src/server/League/CareerController")
local Engine = require("../src/server/Sim/Engine")

local deps = {
	Schedule = Schedule,
	SeasonController = SeasonController,
	CareerController = CareerController,
	Facilities = Facilities,
}

local USER = 31337
local BACKUP_KEY = SaveMigration.backupKey(USER)

local function deepCopy(v)
	if type(v) ~= "table" then
		return v
	end
	local out = {}
	for k, x in v do
		out[k] = deepCopy(x)
	end
	return out
end

local function deepEqual(a, b): boolean
	if type(a) ~= "table" or type(b) ~= "table" then
		return a == b
	end
	for k, x in a do
		if not deepEqual(x, b[k]) then
			return false
		end
	end
	for k in b do
		if a[k] == nil then
			return false
		end
	end
	return true
end

local function isEmpty(t): boolean
	return next(t) == nil
end

-- A v1 record exactly as Slice 1 saved it: 8 teams, teams without prestige, players
-- without devTrait, inside the ProfileStore envelope ProfileStore writes to the key.
local function makeV1Record()
	local identities = {}
	for i = 1, 8 do
		identities[i] = Teams[i]
	end
	local league = Generator.buildLeague(identities, 777)
	for _, team in league do
		team.prestige = nil
		for _, p in team.roster do
			p.devTrait = nil
		end
	end
	return {
		Data = {
			franchise = {
				teamId = "RED",
				seed = 777,
				league = league,
				gamesPlayed = 5,
				wins = 3,
				losses = 2,
			},
		},
		MetaData = { ProfileCreateTime = 1752771465, SessionLoadCount = 4, MetaTags = {} },
		GlobalUpdates = { 0, {} },
	}
end

-- One player's three keys: the v1 record, the backup store, and the v2 franchise.
local function newWorld(v1Record)
	local world = {
		v1 = v1Record,
		backups = {},
		v2 = nil,
		writes = {}, -- order of successful writes: "backup" / "v2"
		backupWrites = 0,
		v2Writes = 0,
		failRead = false,
		failBackup = false,
		failV2 = false,
		backupReturns = nil, -- override writeBackup's return value
	}
	world.io = {
		readV1 = function()
			if world.failRead then
				error("DataStore request failed (502): Internal error")
			end
			return deepCopy(world.v1) -- DataStore hands back a fresh copy on every read
		end,
		writeBackup = function(key, payload)
			if world.failBackup then
				error("DataStore request was throttled (503)")
			end
			if world.backupReturns ~= nil then
				return world.backupReturns
			end
			if world.backups[key] ~= nil then
				return "exists"
			end
			world.backups[key] = deepCopy(payload)
			world.backupWrites += 1
			table.insert(world.writes, "backup")
			return "written"
		end,
		writeV2 = function(franchise)
			if world.failV2 then
				error("profile save failed")
			end
			world.v2 = deepCopy(franchise)
			world.v2Writes += 1
			table.insert(world.writes, "v2")
		end,
	}
	function world.join()
		return SaveMigration.run(USER, world.v2, world.io, deps)
	end
	return world
end

-- 1. Normal conversion -----------------------------------------------------------------
local original = makeV1Record()
local snapshot = deepCopy(original)
local world = newWorld(original)
local r = world.join()

assert(r.status == "migrated", "expected migrated, got " .. tostring(r.status))
assert(r.backup == "written", "first migration must write the backup")
assert(deepEqual(world.writes, { "backup", "v2" }), "backup must be written before v2")
assert(deepEqual(world.v1, snapshot), "v1 record was modified")

local backup = world.backups[BACKUP_KEY]
assert(BACKUP_KEY == "FranchiseData_v1_backup_31337", "unexpected backup key " .. BACKUP_KEY)
assert(backup.sourceStore == "FranchiseData_v1", "backup sourceStore")
assert(backup.sourceKey == "player_31337", "backup sourceKey")
assert(backup.userId == USER, "backup userId")
assert(deepEqual(backup.record, snapshot), "backup is not an exact copy of the v1 record")

local v1f = snapshot.Data.franchise
local v2 = world.v2
assert(v2.teamId == "RED" and v2.seed == 777, "teamId/seed not carried over")
assert(v2.coachingCredits == 0 and v2.pendingCareer == false, "fresh v2 economy fields")
assert(deepEqual(v2.facilities, Facilities.default), "facilities should start at default")
assert(v2.coach.careerWins == 3 and v2.coach.careerLosses == 2, "v1 record -> coach career")
assert(deepEqual(v2.coach.teamsCoached, { "RED" }), "coach starts at the v1 team")
assert(v2.season.year == 1 and v2.season.week == 1, "season starts at year 1 week 1")
assert(v2.season.phase == "regular", "season starts in the regular phase")
assert(#v2.season.teamIds == 8 and #v2.season.schedule == 14, "8-team, 14-week season")
assert(v2.season.teamIds[1] == "AVL", "season teamIds sorted")

local players = 0
for id, team in v1f.league do
	local newTeam = v2.league[id]
	assert(newTeam ~= nil, "team dropped: " .. id)
	assert(newTeam.prestige == nil, "migration must not invent prestige (server defaults to 3)")
	assert(#newTeam.roster == #team.roster, "roster size changed for " .. id)
	for i, p in team.roster do
		local q = newTeam.roster[i]
		for field, value in p do
			assert(q[field] == value, string.format("%s.%s changed", p.id, field))
		end
		assert(q.devTrait == "normal", "missing devTrait must backfill to normal")
		players += 1
	end
end

-- An existing devTrait is kept, and convertV1 never mutates its input.
local withTrait = deepCopy(v1f)
withTrait.league.RED.roster[1].devTrait = "star"
local beforeConvert = deepCopy(withTrait)
local ok, converted = SaveMigration.convertV1(withTrait, deps)
assert(ok and converted.league.RED.roster[1].devTrait == "star", "existing devTrait kept")
assert(deepEqual(withTrait, beforeConvert), "convertV1 mutated its input")

-- The migrated franchise runs through the real season code.
local simFn = function(h, a, seed)
	return Engine.simulate(v2.league[h], v2.league[a], seed)
end
SeasonController.advanceWeek(v2.season, simFn, Standings.compute, 50000)
local rec = Standings.recordFor(v2.season.teamIds, v2.season.results, v2.teamId)
assert(rec.gamesPlayed == 1, "migrated franchise could not sim a week")
world.v2 = deepCopy(r.franchise) -- undo the sim so the idempotence check compares saves

print(
	string.format(
		"1. Normal conversion: %d teams / %d players carried over, coach %d-%d, week 1 simmed ✓",
		#v2.season.teamIds,
		players,
		v2.coach.careerWins,
		v2.coach.careerLosses
	)
)

-- 2. Idempotence ----------------------------------------------------------------------
local firstV2 = deepCopy(world.v2)
local again = world.join()
assert(again.status == "v2_present", "second join must use the v2 save")
assert(world.backupWrites == 1 and world.v2Writes == 1, "second join wrote something")
assert(deepEqual(world.v2, firstV2), "v2 record changed on second join")
assert(deepEqual(world.backups[BACKUP_KEY].record, snapshot), "backup changed")

local okA, a1 = SaveMigration.convertV1(deepCopy(v1f), deps)
local okB, b1 = SaveMigration.convertV1(deepCopy(v1f), deps)
assert(okA and okB and deepEqual(a1, b1), "convertV1 is not deterministic")
assert(deepEqual(a1, firstV2), "pure conversion differs from the migrated save")

-- Interrupted run: backup lands, the v2 write fails, the player rejoins.
local crash = newWorld(makeV1Record())
crash.failV2 = true
local c1 = crash.join()
assert(c1.status == "failed" and c1.reason == "v2_write_failed" and c1.retryable, "v2 fail")
assert(crash.backupWrites == 1 and crash.v2 == nil, "backup written, v2 not")
local storedBackup = deepCopy(crash.backups[BACKUP_KEY])
crash.failV2 = false
local c2 = crash.join()
assert(c2.status == "migrated" and c2.backup == "exists", "rerun must reuse the backup")
assert(crash.backupWrites == 1, "backup was re-written")
assert(deepEqual(crash.backups[BACKUP_KEY], storedBackup), "backup content changed")
assert(deepEqual(crash.v2, firstV2), "rerun produced a different v2 record")
print("2. Idempotence: rejoin uses v2, backup written once, interrupted run converges ✓")

-- 3. Missing v1 record ----------------------------------------------------------------
local fresh = newWorld(nil)
local m = fresh.join()
assert(m.status == "no_v1" and m.reason == "no_v1_record", "missing v1 -> no_v1")
assert(fresh.backupWrites == 0 and fresh.v2Writes == 0 and isEmpty(fresh.backups), "wrote")
assert(fresh.v2 == nil, "v2 written for a player with no v1 save")

local noFranchise = makeV1Record()
noFranchise.Data.franchise = false -- joined in v1 but never picked a team
local nf = newWorld(noFranchise)
local n = nf.join()
assert(n.status == "no_v1" and n.reason == "no_v1_franchise", "empty v1 -> no_v1")
assert(nf.backupWrites == 0 and nf.v2Writes == 0, "wrote for an empty v1 save")
print("3. Missing v1 record: nothing to migrate, nothing written ✓")

-- 4. Unreadable / unknown-shape v1 record ---------------------------------------------
local down = newWorld(makeV1Record())
local downSnap = deepCopy(down.v1)
down.failRead = true
local d = down.join()
assert(d.status == "failed" and d.reason == "v1_read_failed", "read error -> v1_read_failed")
assert(d.retryable == true, "a read error is retryable")
assert(type(d.detail) == "string" and d.detail:find("502"), "error detail kept for the log")
assert(down.backupWrites == 0 and down.v2Writes == 0 and isEmpty(down.backups), "wrote")
assert(deepEqual(down.v1, downSnap), "v1 touched")

local function corrupt(mutate)
	local rec1 = makeV1Record()
	mutate(rec1)
	return rec1
end
local badRecords = {
	["not a table"] = "corrupt-string",
	["no Data"] = { MetaData = {} },
	["Data not a table"] = { Data = "x" },
	["franchise is a number"] = corrupt(function(x)
		x.Data.franchise = 42
	end),
	["teamId wrong type"] = corrupt(function(x)
		x.Data.franchise.teamId = 5
	end),
	["league missing"] = corrupt(function(x)
		x.Data.franchise.league = nil
	end),
	["wins missing"] = corrupt(function(x)
		x.Data.franchise.wins = nil
	end),
	["teamId not in league"] = corrupt(function(x)
		x.Data.franchise.teamId = "ZZZ"
	end),
	["odd team count"] = corrupt(function(x)
		x.Data.franchise.league.RED = nil
		x.Data.franchise.teamId = "AVL"
	end),
	["player missing overall"] = corrupt(function(x)
		x.Data.franchise.league.RED.roster[3].overall = nil
	end),
	["already has a season"] = corrupt(function(x)
		x.Data.franchise.season = { year = 2 }
	end),
}
local badCount = 0
for label, rec2 in badRecords do
	local w = newWorld(rec2)
	local before = deepCopy(w.v1)
	local res = w.join()
	assert(res.status == "failed", label .. ": expected failed, got " .. tostring(res.status))
	assert(res.reason == "v1_unknown_shape", label .. ": reason " .. tostring(res.reason))
	assert(res.retryable == false, label .. ": unknown shape is not retryable")
	assert(type(res.detail) == "string" and #res.detail > 0, label .. ": no detail")
	assert(w.backupWrites == 0 and w.v2Writes == 0 and isEmpty(w.backups), label .. ": wrote")
	assert(deepEqual(w.v1, before), label .. ": v1 touched")
	badCount += 1
end
-- An unexpected error inside the conversion comes back as a result, still with no writes.
local boom = newWorld(makeV1Record())
local brokenDeps = table.clone(deps)
brokenDeps.Schedule = {
	generate = function()
		error("schedule exploded")
	end,
}
local bx = SaveMigration.run(USER, nil, boom.io, brokenDeps)
assert(bx.status == "failed" and bx.reason == "convert_failed", "conversion error -> failed")
assert(bx.retryable == false and bx.detail:find("schedule exploded"), "conversion detail")
assert(boom.backupWrites == 0 and boom.v2Writes == 0 and isEmpty(boom.backups), "wrote")

print(
	string.format(
		"4. Unreadable v1: read error + %d malformed records -> error, nothing written ✓",
		badCount
	)
)

-- 5. Failed backup write blocks migration ---------------------------------------------
local blocked = newWorld(makeV1Record())
local blockedSnap = deepCopy(blocked.v1)
blocked.failBackup = true
local b = blocked.join()
assert(b.status == "failed" and b.reason == "backup_failed", "backup error -> backup_failed")
assert(b.retryable == true, "a backup error is retryable")
assert(b.franchise == nil, "no franchise handed back when blocked")
assert(blocked.v2Writes == 0 and blocked.v2 == nil, "v2 written despite failed backup")
assert(isEmpty(blocked.backups), "partial backup recorded")
assert(deepEqual(blocked.v1, blockedSnap), "v1 touched")

blocked.failBackup = false
blocked.backupReturns = "maybe" -- a writer that does not confirm the write also blocks
local b2 = blocked.join()
assert(b2.status == "failed" and b2.reason == "backup_failed", "unconfirmed backup blocks")
assert(blocked.v2Writes == 0, "v2 written on an unconfirmed backup")

blocked.backupReturns = nil -- the store recovers; the next join migrates normally
local b3 = blocked.join()
assert(b3.status == "migrated" and b3.backup == "written", "recovers once backup works")
assert(deepEqual(blocked.writes, { "backup", "v2" }), "backup before v2 on retry")
print("5. Failed backup write: v2 not written, player stays on v1 until backup succeeds ✓")

print("\nSave migration verified. ✓")
