# Roblox code samples · Califo

Production code from my own games, cleaned up into standalone modules. Strict Luau, no dependencies, ready to sync with Rojo.

Portfolio and contact: **[califow.github.io](https://califow.github.io)** · Discord `.califo`

| Module | What it does | Taken from |
|---|---|---|
| [`PartyService`](src/PartyService.luau) | Lobby parties with a ready check, a cancellable countdown and a teleport of the whole party into a reserved server | Bad Frequency (co-op horror, 1 to 4 players) |
| [`WeeklyLeaderboard`](src/WeeklyLeaderboard.luau) | All-time and weekly OrderedDataStore boards that reset every Monday 00:00 UTC with no cleanup job | Bad Frequency's TOP SURVIVORS boards |
| [`Retry`](src/Shared/Retry.luau) | Retries a call that can error (DataStores, teleports) with exponential backoff | Shared helper |

## PartyService

```lua
local parties = PartyService.new({ placeId = GAME_PLACE_ID, maxSize = 4, readyCheckTime = 15, countdownTime = 5 })
parties:BindRemotes(partyRequestRemote, partyStateRemote)
```

- **The server owns the state.** Clients send one request at a time (`"Create"`, `"Join"`, `"SetReady"`, `"Start"`...). Every request is type-checked, rate-limited and checked against the party before anything changes. Clients only receive snapshots of their own party.
- **Ready check.** When the leader starts, only the members who are not ready get a prompt. Once everyone accepts, the countdown begins. A timeout lists who was not ready.
- **Cancellation is built into the state.** A member un-readying, someone leaving or being kicked, or the leader cancelling all stop the countdown. The timer loops compare a token, so a cancelled countdown can never fire late.
- **Edge cases handled:** the leader leaves (the oldest member inherits), a friend check yields (the party is checked again after it), players leave between teleport retries, and `TeleportInitFailed` arrives after the call returned.
- **Snapshots send the time left**, never a server clock value, so clients count down locally without clock sync.

## WeeklyLeaderboard

```lua
local wins = WeeklyLeaderboard.new("Wins", { cacheTime = 60 })
wins:IncrementAsync(player.UserId, 1)    -- game place: a run was won
local top = wins:GetTopAsync("Weekly")   -- lobby: { { rank, userId, value } }
local resetIn = WeeklyLeaderboard.secondsUntilReset()
```

- **One store per week** (`Wins_W<weekIndex>`). The reset happens on its own at Monday 00:00 UTC: nothing to wipe, nothing to migrate, and past weeks stay readable.
- **Atomic writes** with `UpdateAsync`, so two servers can increment the same player at once.
- **Cached reads.** If a read fails, the board keeps the last good data instead of going empty.

## Tests

[`tests/PartyService.test.luau`](tests/PartyService.test.luau) runs 25 checks with fake players and a fake remote, straight from the Studio command bar. It covers join rules, ready-check timeout, countdown cancellation, leader handover, kick permissions, size limits and friends-only.

## Layout

```
src/                 -> ServerStorage.Samples        (modules)
examples/            -> ServerScriptService.Examples (wiring in a lobby place)
tests/               -> ServerScriptService.Tests
default.project.json    Rojo project
```

These samples show my code style and are not licensed for reuse. Want something like this in your game? Message me on Discord.
