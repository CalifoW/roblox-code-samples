--!strict
-- PartyService tests. Run from the Studio command bar (Edit mode) after syncing with Rojo:
--   require(game.ServerScriptService.Tests["PartyService.test"])
-- Uses fake players and a fake state remote, so no playtest and no second account are needed.
-- Last run: 25 checks, 0 failed.

local PartyService = require(game:GetService("ServerStorage"):WaitForChild("Samples"):WaitForChild("PartyService"))

local results: { string } = {}
local failures = 0
local function check(name: string, condition: any)
	if not condition then
		failures += 1
	end
	table.insert(results, (if condition then "PASS " else "FAIL ") .. name)
end

type LogEntry = { to: string, kind: string, text: string?, reason: string? }
local log: { LogEntry } = {}
local remote = {
	FireClient = function(_, player: any, message: any)
		table.insert(log, { to = player.DisplayName, kind = message.kind, text = message.text, reason = message.reason })
	end,
}
local function last(kind: string, to: string?): LogEntry?
	for i = #log, 1, -1 do
		local entry = log[i]
		if entry.kind == kind and (to == nil or entry.to == to) then
			return entry
		end
	end
	return nil
end

local friends: { [string]: boolean } = {}
local function fakePlayer(userId: number, name: string): any
	return {
		UserId = userId,
		DisplayName = name,
		Parent = workspace,
		IsFriendsWith = function(self, otherId: number)
			return friends[`{self.UserId}:{otherId}`] == true
		end,
	}
end

local A, B, C, D, E, F, G =
	fakePlayer(1, "A"), fakePlayer(2, "B"), fakePlayer(3, "C"), fakePlayer(4, "D"),
	fakePlayer(5, "E"), fakePlayer(6, "F"), fakePlayer(7, "G")

local service = PartyService.new({ placeId = 123, readyCheckTime = 0.6, countdownTime = 0.4, maxSize = 4 })
service.stateRemote = remote :: any

local party = service:Create(A) :: PartyService.Party
check("create", party ~= nil and party.leader == A)
check("join B", (service:Join(B, party.id)))
check("join C", (service:Join(C, party.id)))
check("3 members", #party.members == 3)
service:Create(D)
local okD, whyD = service:Join(D, party.id)
check("already in a party rejected", not okD and whyD == "You are already in a party.")

service:SetReady(B, true)
service:Start(A)
check("ready check started (C not ready)", party.check ~= nil and party.countdown == nil)
check("ReadyCheck prompt sent to C only", last("ReadyCheck", "C") ~= nil and last("ReadyCheck", "B") == nil)
local okLocked, whyLocked = service:Join(E, party.id)
check("party locked during check", not okLocked and whyLocked == "This party is about to start.")
service:SetReady(C, true)
check("all ready -> countdown", party.check == nil and party.countdown ~= nil)
service:SetReady(C, false)
check("unready during countdown cancels", party.check == nil and party.countdown == nil)

service:Start(A)
task.wait(0.95)
check("ready check times out", party.check == nil and party.countdown == nil)
local timeout = last("Notice")
check("timeout notice names C", timeout ~= nil and timeout.text == "Ready check failed. Not ready: C")

service:SetReady(C, true)
service:Start(A)
check("everyone ready -> straight to countdown", party.countdown ~= nil)
task.wait(0.8)
local teleport = last("Notice")
check(
	"countdown ends -> teleport attempted (Studio refuses) -> party unlocked",
	party.starting == false and teleport ~= nil and string.find(teleport.text or "", "Studio") ~= nil
)

service:Leave(A)
check("leader leaves -> oldest member B leads", party.leader == B and party.ready[B] == nil and #party.members == 2)
service:Kick(B, C)
local kicked = last("PartyLeft", "C")
check("kick sends PartyLeft(kicked)", kicked ~= nil and kicked.reason == "kicked" and service:GetParty(C) == nil)
service:Kick(C, B)
check("non-leader cannot kick", service:GetParty(B) == party)

service:SetMaxPlayers(B, 2)
check("max players clamped to 2", party.maxPlayers == 2)
check("join E", (service:Join(E, party.id)))
local okFull, whyFull = service:Join(F, party.id)
check("full party rejected", not okFull and whyFull == "This party is full.")
service:SetMaxPlayers(B, 99)
check("max players clamped to config max (4)", party.maxPlayers == 4)

service:Promote(B, E)
check("promote: E leads, old leader marked ready", party.leader == E and party.ready[B] == true)
service:SetFriendsOnly(E, true)
local okStranger, whyStranger = service:Join(G, party.id)
check("friends only rejects a stranger", not okStranger and whyStranger == "This party is friends only.")
friends["5:6"] = true
check("friends only accepts a friend", (service:Join(F, party.id)))

service:Leave(B)
service:Leave(E)
service:Leave(F)
check("empty party is removed", service.parties[party.id] == nil)

print(`[PartyService.test] {#results} checks, {failures} failed\n{table.concat(results, "\n")}`)
return failures == 0
