--!strict
-- Example: wiring PartyService and WeeklyLeaderboard in a lobby place.
-- With the Rojo project in this repo, the modules live in ServerStorage.Samples.

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local ServerStorage = game:GetService("ServerStorage")

local Samples = ServerStorage:WaitForChild("Samples")
local PartyService = require(Samples:WaitForChild("PartyService"))
local WeeklyLeaderboard = require(Samples:WaitForChild("WeeklyLeaderboard"))

local function makeRemote(name: string): RemoteEvent
	local remote = Instance.new("RemoteEvent")
	remote.Name = name
	remote.Parent = ReplicatedStorage
	return remote
end

-- Parties: up to 4 players, 15 s ready check, 5 s countdown, then a reserved server of GAME_PLACE_ID
local GAME_PLACE_ID = 0 -- replace with your game place id
local parties = PartyService.new({
	placeId = GAME_PLACE_ID,
	maxSize = 4,
	readyCheckTime = 15,
	countdownTime = 5,
})
parties:BindRemotes(makeRemote("PartyRequest"), makeRemote("PartyState"))

-- Leaderboard: the game place calls wins:IncrementAsync(userId, 1) when a run is won
local wins = WeeklyLeaderboard.new("Wins", { cacheTime = 60 })

task.spawn(function()
	while true do
		local top = wins:GetTopAsync("Weekly")
		local hours = WeeklyLeaderboard.secondsUntilReset() // 3600
		print(`[Lobby] weekly board: {#top} players, resets in {hours} h`)
		task.wait(60)
	end
end)
