--!strict
--[[
	PartyService

	Server-authoritative parties for a lobby place:
	  * create, join, leave, kick, promote, leader-only settings (size, friends only)
	  * READY CHECK: when the leader presses start, members who are not ready get a prompt with a timeout
	  * a cancellable countdown once everyone is ready
	  * the whole party is teleported together into a fresh reserved server

	Every client request goes through one RemoteEvent, is type-checked, rate-limited and validated
	against the party state on the server. Clients only ever receive snapshots of their own party.

	Generalised from the lobby of Bad Frequency, a co-op horror game for 1 to 4 players.
]]

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local TeleportService = game:GetService("TeleportService")

local Retry = require(script.Parent.Shared.Retry)

export type Config = {
	placeId: number, -- the place every party is teleported to
	minSize: number?,
	maxSize: number?,
	defaultSize: number?,
	readyCheckTime: number?, -- seconds members get to answer the ready check
	countdownTime: number?, -- seconds between "everyone is ready" and the teleport
	requestCooldown: number?, -- minimum seconds between two requests from the same player
	teleportAttempts: number?,
}

type ResolvedConfig = {
	placeId: number,
	minSize: number,
	maxSize: number,
	defaultSize: number,
	readyCheckTime: number,
	countdownTime: number,
	requestCooldown: number,
	teleportAttempts: number,
}

-- A running ready check or countdown. Timers are compared by identity: replacing or clearing
-- `party.check` / `party.countdown` is enough to cancel the loop that watches it.
type Timer = { endsAt: number }

export type Party = {
	id: number,
	leader: Player,
	members: { Player },
	maxPlayers: number,
	friendsOnly: boolean,
	ready: { [Player]: true },
	check: Timer?,
	countdown: Timer?,
	starting: boolean,
}

export type MemberSnapshot = { userId: number, name: string, ready: boolean, leader: boolean }

export type Snapshot = {
	kind: "Party",
	id: number,
	maxPlayers: number,
	friendsOnly: boolean,
	starting: boolean,
	members: { MemberSnapshot },
	readyCheckLeft: number?,
	countdownLeft: number?,
}

local PartyService = {}
PartyService.__index = PartyService

type PartyServiceData = {
	config: ResolvedConfig,
	parties: { [number]: Party },
	partyOf: { [Player]: Party },
	nextId: number,
	lastRequest: { [Player]: number },
	friendCache: { [string]: boolean },
	stateRemote: RemoteEvent?,
}

export type PartyService = typeof(setmetatable({} :: PartyServiceData, PartyService))

---------------------------------------------------------------- helpers

local function isLocked(party: Party): boolean
	return party.check ~= nil or party.countdown ~= nil
end

local function isReady(party: Party, player: Player): boolean
	return player == party.leader or party.ready[player] == true
end

local function notReady(party: Party): { Player }
	local list = {}
	for _, member in party.members do
		if not isReady(party, member) then
			table.insert(list, member)
		end
	end
	return list
end

---------------------------------------------------------------- construction

function PartyService.new(config: Config): PartyService
	assert(typeof(config.placeId) == "number", "PartyService.new: config.placeId is required")

	local resolved: ResolvedConfig = {
		placeId = config.placeId,
		minSize = config.minSize or 1,
		maxSize = config.maxSize or 4,
		defaultSize = config.defaultSize or 4,
		readyCheckTime = config.readyCheckTime or 15,
		countdownTime = config.countdownTime or 5,
		requestCooldown = config.requestCooldown or 0.35,
		teleportAttempts = config.teleportAttempts or 3,
	}

	local self = setmetatable({
		config = resolved,
		parties = {},
		partyOf = {},
		nextId = 0,
		lastRequest = {},
		friendCache = {},
		stateRemote = nil,
	} :: PartyServiceData, PartyService)

	Players.PlayerRemoving:Connect(function(player)
		self.lastRequest[player] = nil
		self:Leave(player)
	end)

	-- a teleport can still fail after TeleportAsync returned: give the party back its controls
	TeleportService.TeleportInitFailed:Connect(function(player: Player)
		local party = self.partyOf[player]
		if party and party.starting then
			party.starting = false
			self:_notify({ player }, "Teleport failed. Please try again.")
			self:_changed(party)
		end
	end)

	return self
end

---------------------------------------------------------------- state sync

function PartyService.Snapshot(self: PartyService, party: Party): Snapshot
	local members: { MemberSnapshot } = {}
	for _, member in party.members do
		table.insert(members, {
			userId = member.UserId,
			name = member.DisplayName,
			ready = isReady(party, member),
			leader = member == party.leader,
		})
	end
	local now = os.clock()
	return {
		kind = "Party",
		id = party.id,
		maxPlayers = party.maxPlayers,
		friendsOnly = party.friendsOnly,
		starting = party.starting,
		members = members,
		-- clients receive the time LEFT, never a server clock value, and count down locally
		readyCheckLeft = if party.check then math.max(0, party.check.endsAt - now) else nil,
		countdownLeft = if party.countdown then math.max(0, party.countdown.endsAt - now) else nil,
	}
end

function PartyService._changed(self: PartyService, party: Party)
	local remote = self.stateRemote
	if not remote or self.parties[party.id] ~= party then
		return
	end
	local snapshot = self:Snapshot(party)
	for _, member in party.members do
		remote:FireClient(member, snapshot)
	end
end

function PartyService._notify(self: PartyService, players: { Player }, text: string)
	local remote = self.stateRemote
	if not remote then
		return
	end
	for _, player in players do
		if player.Parent then
			remote:FireClient(player, { kind = "Notice", text = text })
		end
	end
end

function PartyService._areFriends(self: PartyService, a: Player, b: Player): boolean
	if a == b then
		return true
	end
	local key = `{math.min(a.UserId, b.UserId)}:{math.max(a.UserId, b.UserId)}`
	local cached = self.friendCache[key]
	if cached == nil then
		local ok, result = pcall(a.IsFriendsWith, a, b.UserId)
		cached = ok and result == true
		self.friendCache[key] = cached
	end
	return cached :: boolean
end

-- the party this player leads, if they can still change it
function PartyService._ledBy(self: PartyService, leader: Player): Party?
	local party = self.partyOf[leader]
	if party and party.leader == leader and not party.starting then
		return party
	end
	return nil
end

---------------------------------------------------------------- membership

function PartyService.GetParty(self: PartyService, player: Player): Party?
	return self.partyOf[player]
end

function PartyService.Create(self: PartyService, player: Player): Party?
	if self.partyOf[player] then
		return nil
	end
	self.nextId += 1
	local party: Party = {
		id = self.nextId,
		leader = player,
		members = { player },
		maxPlayers = self.config.defaultSize,
		friendsOnly = false,
		ready = {},
		check = nil,
		countdown = nil,
		starting = false,
	}
	self.parties[party.id] = party
	self.partyOf[player] = party
	self:_changed(party)
	return party
end

function PartyService.Join(self: PartyService, player: Player, id: number): (boolean, string?)
	if self.partyOf[player] then
		return false, "You are already in a party."
	end
	local party = self.parties[id]
	if not party then
		return false, "This party no longer exists."
	end
	if party.friendsOnly and not self:_areFriends(party.leader, player) then
		return false, "This party is friends only."
	end
	-- the friend check can yield: validate everything again after it
	if self.parties[id] ~= party or self.partyOf[player] or party.starting then
		return false, "This party is no longer available."
	end
	if isLocked(party) then
		return false, "This party is about to start."
	end
	if #party.members >= party.maxPlayers then
		return false, "This party is full."
	end
	table.insert(party.members, player)
	self.partyOf[player] = party
	self:_changed(party)
	return true, nil
end

function PartyService.Leave(self: PartyService, player: Player, reason: string?)
	local party = self.partyOf[player]
	if not party then
		return
	end
	self.partyOf[player] = nil
	party.ready[player] = nil
	local index = table.find(party.members, player)
	if index then
		table.remove(party.members, index)
	end
	if self.stateRemote and player.Parent then
		self.stateRemote:FireClient(player, { kind = "PartyLeft", reason = reason })
	end

	if #party.members == 0 then
		self.parties[party.id] = nil
		return
	end

	local wasLeader = party.leader == player
	if wasLeader then
		party.leader = party.members[1] -- the oldest member inherits the party
		party.ready[party.leader] = nil
		self:_notify(party.members, `{party.leader.DisplayName} is now the party leader.`)
	end

	if party.countdown or (party.check and wasLeader) then
		party.check, party.countdown = nil, nil
		self:_notify(party.members, `{player.DisplayName} left. Start cancelled.`)
	elseif party.check and #notReady(party) == 0 then
		-- the player who left was the last one not ready
		self:_beginCountdown(party)
		return
	end
	self:_changed(party)
end

function PartyService.Kick(self: PartyService, leader: Player, target: Player)
	local party = self:_ledBy(leader)
	if party and target ~= leader and self.partyOf[target] == party then
		self:Leave(target, "kicked")
	end
end

function PartyService.Promote(self: PartyService, leader: Player, target: Player)
	local party = self:_ledBy(leader)
	if not party or target == leader or self.partyOf[target] ~= party then
		return
	end
	party.check, party.countdown = nil, nil
	party.leader = target
	party.ready[target] = nil
	party.ready[leader] = true -- the old leader was ready to start
	self:_notify(party.members, `{target.DisplayName} is now the party leader.`)
	self:_changed(party)
end

---------------------------------------------------------------- leader settings

function PartyService.SetMaxPlayers(self: PartyService, leader: Player, size: number)
	local party = self:_ledBy(leader)
	if not party or isLocked(party) then
		return
	end
	local low = math.max(self.config.minSize, #party.members)
	party.maxPlayers = math.clamp(math.floor(size), low, self.config.maxSize)
	self:_changed(party)
end

function PartyService.SetFriendsOnly(self: PartyService, leader: Player, friendsOnly: boolean)
	local party = self:_ledBy(leader)
	if not party or isLocked(party) then
		return
	end
	party.friendsOnly = friendsOnly
	self:_changed(party)
end

---------------------------------------------------------------- ready check / countdown

function PartyService.SetReady(self: PartyService, player: Player, ready: boolean)
	local party = self.partyOf[player]
	if not party or party.starting or party.leader == player then
		return
	end
	if (party.ready[player] == true) == ready then
		return
	end
	party.ready[player] = if ready then true else nil

	if not ready and isLocked(party) then
		local wasCountdown = party.countdown ~= nil
		party.check, party.countdown = nil, nil
		local suffix = if wasCountdown then " is not ready. Start cancelled." else " is not ready yet."
		self:_notify(party.members, player.DisplayName .. suffix)
	elseif ready and party.check and #notReady(party) == 0 then
		self:_beginCountdown(party)
		return
	end
	self:_changed(party)
end

function PartyService.Start(self: PartyService, leader: Player)
	local party = self:_ledBy(leader)
	if not party or isLocked(party) then
		return
	end
	local waiting = notReady(party)
	if #waiting == 0 then
		self:_beginCountdown(party)
		return
	end

	local check: Timer = { endsAt = os.clock() + self.config.readyCheckTime }
	party.check = check
	self:_changed(party)

	local remote = self.stateRemote
	if remote then
		for _, member in waiting do
			remote:FireClient(member, {
				kind = "ReadyCheck",
				leader = leader.DisplayName,
				time = self.config.readyCheckTime,
			})
		end
	end

	task.spawn(function()
		while self.parties[party.id] == party and party.check == check do
			if os.clock() >= check.endsAt then
				party.check = nil
				local names: { string } = {}
				for _, member in notReady(party) do
					table.insert(names, member.DisplayName)
				end
				self:_notify(party.members, `Ready check failed. Not ready: {table.concat(names, ", ")}`)
				self:_changed(party)
				return
			end
			task.wait(0.2)
		end
	end)
end

function PartyService.CancelStart(self: PartyService, leader: Player)
	local party = self:_ledBy(leader)
	if not party or not isLocked(party) then
		return
	end
	party.check, party.countdown = nil, nil
	self:_notify(party.members, "The leader cancelled the start.")
	self:_changed(party)
end

function PartyService._beginCountdown(self: PartyService, party: Party)
	party.check = nil
	local countdown: Timer = { endsAt = os.clock() + self.config.countdownTime }
	party.countdown = countdown
	self:_changed(party)

	task.spawn(function()
		while self.parties[party.id] == party and party.countdown == countdown do
			if os.clock() >= countdown.endsAt then
				party.countdown = nil
				self:_launch(party)
				return
			end
			task.wait(0.1)
		end
	end)
end

---------------------------------------------------------------- teleport

function PartyService._launch(self: PartyService, party: Party)
	party.starting = true
	self:_changed(party)

	local ok, reason = self:_teleport(table.clone(party.members))
	if not ok and self.parties[party.id] == party then
		party.starting = false
		self:_notify(party.members, reason or "Teleport failed. Please try again.")
		self:_changed(party)
	end
end

function PartyService._teleport(self: PartyService, players: { Player }): (boolean, string?)
	if RunService:IsStudio() then
		return false, "Teleports don't work in Studio. Test from the Roblox app."
	end

	local userIds: { number } = {}
	for _, player in players do
		table.insert(userIds, player.UserId)
	end
	local options = Instance.new("TeleportOptions")
	options.ShouldReserveServer = true -- a fresh private server for this party only
	options:SetTeleportData({ party = userIds })

	local ok = Retry.call(function()
		-- players can leave between two attempts: only send the ones still here
		local present: { Player } = {}
		for _, player in players do
			if player.Parent then
				table.insert(present, player)
			end
		end
		if #present == 0 then
			return nil
		end
		return TeleportService:TeleportAsync(self.config.placeId, present, options)
	end, self.config.teleportAttempts, 2)

	if ok then
		return true, nil
	end
	return false, "Teleport failed. Please try again."
end

---------------------------------------------------------------- client requests

-- `request`: client -> server ("Create", "Join", id, ...). `state`: server -> client snapshots.
function PartyService.BindRemotes(self: PartyService, request: RemoteEvent, state: RemoteEvent)
	self.stateRemote = state

	request.OnServerEvent:Connect(function(player: Player, action: unknown, payload: unknown)
		if typeof(action) ~= "string" then
			return
		end
		local now = os.clock()
		local last = self.lastRequest[player]
		if last and now - last < self.config.requestCooldown then
			return
		end
		self.lastRequest[player] = now

		if action == "Create" then
			self:Create(player)
		elseif action == "Join" then
			if typeof(payload) == "number" then
				local ok, reason = self:Join(player, payload)
				if not ok and reason then
					self:_notify({ player }, reason)
				end
			end
		elseif action == "Leave" then
			local party = self.partyOf[player]
			if party and not party.starting then
				self:Leave(player)
			end
		elseif action == "Kick" or action == "Promote" then
			local target = if typeof(payload) == "number" then Players:GetPlayerByUserId(payload) else nil
			if target then
				if action == "Kick" then
					self:Kick(player, target)
				else
					self:Promote(player, target)
				end
			end
		elseif action == "SetReady" then
			if typeof(payload) == "boolean" then
				self:SetReady(player, payload)
			end
		elseif action == "SetMaxPlayers" then
			if typeof(payload) == "number" and payload == payload then -- rejects NaN
				self:SetMaxPlayers(player, payload)
			end
		elseif action == "SetFriendsOnly" then
			if typeof(payload) == "boolean" then
				self:SetFriendsOnly(player, payload)
			end
		elseif action == "Start" then
			self:Start(player)
		elseif action == "CancelStart" then
			self:CancelStart(player)
		end
	end)
end

return PartyService
