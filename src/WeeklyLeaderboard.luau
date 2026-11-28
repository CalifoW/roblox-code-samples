--!strict
--[[
	WeeklyLeaderboard

	All-time and weekly leaderboards on OrderedDataStores. The weekly board resets every
	Monday 00:00 UTC with no cleanup job and no migration: each week writes to its own store,
	"<name>_W<weekIndex>". Past weeks stay readable if you want a "last week's winners" board.

	Writes go through UpdateAsync, so increments are atomic across servers.
	Reads are cached, so a lobby with several boards does not burn the DataStore budget,
	and a failed read keeps showing the last good data instead of an empty board.

	Generalised from the TOP SURVIVORS boards of Bad Frequency.
]]

local DataStoreService = game:GetService("DataStoreService")

local Retry = require(script.Parent.Shared.Retry)

local WEEK = 7 * 86400
-- 1970-01-01 was a Thursday, so the first Monday 00:00 UTC is 4 days later
local FIRST_MONDAY = 4 * 86400

export type Kind = "AllTime" | "Weekly"
export type Entry = { rank: number, userId: number, value: number }
export type Options = {
	cacheTime: number?, -- seconds a top list is reused before being fetched again
	pageSize: number?, -- how many entries a top list holds (max 100)
}

type Cache = { at: number, week: number, entries: { Entry } }

local KINDS: { Kind } = { "AllTime", "Weekly" }

local WeeklyLeaderboard = {}
WeeklyLeaderboard.__index = WeeklyLeaderboard

type Data = {
	name: string,
	cacheTime: number,
	pageSize: number,
	cache: { [Kind]: Cache },
}

export type WeeklyLeaderboard = typeof(setmetatable({} :: Data, WeeklyLeaderboard))

local function keyOf(userId: number): string
	return `u_{userId}`
end

-- Index of the UTC week (Monday to Sunday) containing `at`. Must be identical in every place
-- that writes or reads the board, so keep it in this shared module.
function WeeklyLeaderboard.weekIndex(at: number?): number
	return math.floor(((at or os.time()) - FIRST_MONDAY) / WEEK)
end

function WeeklyLeaderboard.secondsUntilReset(at: number?): number
	local t = at or os.time()
	return FIRST_MONDAY + (WeeklyLeaderboard.weekIndex(t) + 1) * WEEK - t
end

function WeeklyLeaderboard.new(name: string, options: Options?): WeeklyLeaderboard
	local opts: Options = options or {}
	return setmetatable({
		name = name,
		cacheTime = opts.cacheTime or 60,
		pageSize = math.clamp(opts.pageSize or 100, 1, 100),
		cache = {},
	} :: Data, WeeklyLeaderboard)
end

function WeeklyLeaderboard._store(self: WeeklyLeaderboard, kind: Kind): OrderedDataStore
	if kind == "AllTime" then
		return DataStoreService:GetOrderedDataStore(self.name)
	end
	return DataStoreService:GetOrderedDataStore(`{self.name}_W{WeeklyLeaderboard.weekIndex()}`)
end

-- Adds `delta` to the player's all-time and weekly scores. Returns false if a write failed.
function WeeklyLeaderboard.IncrementAsync(self: WeeklyLeaderboard, userId: number, delta: number): boolean
	local amount = math.floor(delta)
	if amount == 0 then
		return true
	end
	local allOk = true
	for _, kind in KINDS do
		local store = self:_store(kind)
		local ok = Retry.call(function()
			return store:UpdateAsync(keyOf(userId), function(old: number?): number
				return math.max(0, (old or 0) + amount)
			end)
		end, 3, 1)
		allOk = allOk and ok
	end
	return allOk
end

-- Top entries, highest first. Cached for `cacheTime` seconds and dropped when the week changes.
function WeeklyLeaderboard.GetTopAsync(self: WeeklyLeaderboard, kind: Kind): { Entry }
	local week = WeeklyLeaderboard.weekIndex()
	local cached = self.cache[kind]
	if cached and cached.week == week and os.clock() - cached.at < self.cacheTime then
		return cached.entries
	end

	local store = self:_store(kind)
	local ok, pages = Retry.call(function()
		return store:GetSortedAsync(false, self.pageSize, 1)
	end, 3, 1)
	if not ok then
		-- keep showing the last good data rather than an empty board
		return if cached and cached.week == week then cached.entries else {}
	end

	local entries: { Entry } = {}
	for _, item in (pages :: DataStorePages):GetCurrentPage() do
		local userId = tonumber(string.match(item.key, "^u_(%d+)$"))
		local value = tonumber(item.value)
		if userId and value and value > 0 then
			table.insert(entries, { rank = #entries + 1, userId = userId, value = value })
		end
	end
	self.cache[kind] = { at = os.clock(), week = week, entries = entries }
	return entries
end

-- One player's score, or nil if the read failed (0 means "no score yet").
function WeeklyLeaderboard.GetValueAsync(self: WeeklyLeaderboard, kind: Kind, userId: number): number?
	local store = self:_store(kind)
	local ok, value = Retry.call(function()
		return store:GetAsync(keyOf(userId))
	end, 3, 1)
	if not ok then
		return nil
	end
	return tonumber(value) or 0
end

return WeeklyLeaderboard
