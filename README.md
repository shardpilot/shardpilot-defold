# ShardPilot for Defold

Send analytics events from Defold with a pure Lua library. The SDK manages
sessions, batches events and saves eligible events for retry after a restart.

**With an AI coding tool:** give Claude Code, Cursor or another one this link, and it
does all of the below:
[`.claude/skills/connect-a-game/SKILL.md`](.claude/skills/connect-a-game/SKILL.md).

## Installation

In `game.project`, add the following URL under **Project → Dependencies**.
Choose **Project → Fetch Libraries**. If you edit the file directly, use the
next free dependency index.

```ini
[project]
dependencies#0 = https://github.com/shardpilot/shardpilot-defold/archive/refs/tags/v0.30.7.zip
```

## Send your first event

Copy the workspace and app keys and one publishable SDK key for each environment
from the setup wizard. Replace the placeholders in this script and attach it to a
game object in your starting collection. Use the ingest URL from the wizard if it
differs.

<!-- doc-region: none -- standalone first-session script tested separately from the full policy example -->
```lua
local shardpilot = require "shardpilot.sdk"

-- The editor and debug builds are your tests, a release build is your players.
local testing = sys.get_engine_info().is_debug
-- In a separate debug installation, set your own test answer to true or false.
local answer_while_testing = nil

local function send_first_event(self)
    if self.session_started then return end
    local started, err = shardpilot.session_start()
    if not started then
        print("ShardPilot could not start a session", err)
        return
    end
    self.session_started = true
    shardpilot.flush(10, function(ok, code)
        if not ok then print("ShardPilot could not send", code) end
    end)
end

local function on_analytics_choice(self, allowed)
    if not self.ready or type(allowed) ~= "boolean" then return end
    local applied, code, warning = shardpilot.set_consent(allowed)
    if warning then print("ShardPilot consent warning", warning) end
    if not applied then
        print("ShardPilot could not apply consent", code)
    elseif allowed then
        send_first_event(self)
    else
        self.session_started = false
    end
end

function init(self)
    local ok, err = shardpilot.init({
        ingest_url = "https://ingest.shardpilot.com",
        workspace_key = "YOUR_WORKSPACE_KEY",
        app_key = "YOUR_APP_KEY",
        environment_key = testing and "develop" or "production",
        publishable_key = testing and "YOUR_DEVELOP_KEY" or "YOUR_PRODUCTION_KEY",
        app_version = sys.get_config_string("project.version", "1.0"),
    })
    if not ok then
        print("ShardPilot could not initialize", err)
        return
    end
    self.ready = true
    local choice = shardpilot.get_consent_state()
    if choice == "granted" then
        send_first_event(self)
    elseif choice == "unknown" and answer_while_testing ~= nil and testing then
        on_analytics_choice(self, answer_while_testing)
    end
end

function on_message(self, message_id, message)
    if message_id == hash("analytics_choice") then
        on_analytics_choice(self, message.allowed)
    end
end

function update(self, dt)
    if self.ready then shardpilot.update(dt) end
end

function final(self)
    if self.ready then shardpilot.shutdown() end
end
```

For your own debug test, change `answer_while_testing` to `true` and run the
game. The SDK remembers that choice. Use a separate test installation and
restore `nil` afterward. A debug choice in the script is ignored in release
builds. If the player has already chosen, the script respects the stored
answer.

In your game, have your own consent dialog send the player's actual answer.
Here `url` addresses the script above and `allowed` is a boolean.

<!-- doc-region: none -- message sent from the host dialog to the standalone script -->
```lua
msg.post(url, "analytics_choice", { allowed = allowed })
```

Only a grant starts a session. **`session_start()` is yours to call**, at every start
that finds a yes and after a new one, as the script does. It sends
`app.session_started`; without it a player who only opens the game is not counted. A
second call begins a second visit. For mobile delivery, forward window events from your existing listener
to `shardpilot.on_window_event(event)`. See [session handling](docs/sdk-reference.md#offline-durability-event-spool).
In some places a game may start without asking the player's age: see
[Start without the age question](docs/sdk-reference.md#start-without-the-age-question).

## Report crashes

Crash reports have a module, an address and a key of their own:

<!-- doc-region: none -- the smallest crash setup, for the init of the script above -->
```lua
local crash = require "shardpilot.crash"

crash.init({
    crash_url = "YOUR_CRASH_URL",
    crash_key = "YOUR_CRASH_KEY",
    app_key = "YOUR_APP_KEY",
    app_version = sys.get_config_string("project.version", "1.0"),
    crash_hooks_enabled = true, -- errors of your scripts too
})
```

They start with this call and do not wait for the answer about analytics; they carry no
player ID unless you pass one. To let them wait for a yes, add
`previous_crash_capture_enabled = false` to the call, so that a crash of the run before stays
on the device too, and run this after the start and after every answer:

<!-- doc-region: none -- the switch for the setup above -->
```lua
local yes = shardpilot.get_consent_state() == "granted"
crash.set_enabled(yes)
if yes then crash.capture_previous() end
```

A saved `false` stays until a `true` lifts it. See [crash reporting](docs/crash.md).

## Screens, features, tutorials, and optional Gameplay Layer

Every app can call `shardpilot.screen_view(name, props)` (emitting
`app.screen_view` v1 with automatic `previous_screen_name`),
`shardpilot.feature_used(key, props)` (emitting `app.feature_used` v1), and
`shardpilot.start_tutorial(id, options)` (returning a tutorial handle with
`:step(name, index, props)`, `:complete(props)`, and `:skip(props)`). Games can
also require the optional `shardpilot.gameplay` module for stateful progression
handles and resource accounting:

<!-- doc-region: none -- optional gameplay module and core screen_view/feature_used/start_tutorial overview -->
```lua
local shardpilot = require "shardpilot.sdk"
local gameplay = require "shardpilot.gameplay"

-- Core app calls (available without requiring shardpilot.gameplay)
shardpilot.screen_view("world_map", { tab = "campaign" })
shardpilot.feature_used("daily_spin", { source = "banner" })

local tut = shardpilot.start_tutorial("onboarding_v1")
tut:step("move_camera", 1)
tut:complete()                            -- or tut:skip({ trigger = "skip_button" })

-- 1. Progression objects: kind is [a-z_], 1..40 chars (no digits).
--    Any number can be open at once; pass parent = outer to nest progressions.
local level = gameplay.start_progression("level", "world_1_level_3", {
    index = 3,
    attempt = 1,
    mode = "campaign",
})
level:finish("failure", { score = 820, reason = "out_of_moves" })
level:reopen()                            -- continue the same try (increments continues)
level:finish("success", { score = 1450, props = { stars = 3 } })

-- Look up newest open progression or restore one after restart (emits no start):
local current = gameplay.current_progression("level")
local quest = gameplay.restore_progression(saved_uuid, "quest", "escort_merchant", {
    elapsed_ms = 20000,
})

-- 2. Resources (coins, energy, lives, idle scales such as 1.5e33).
--    Calls without own props aggregate per minute, at progression finish, and before background.
gameplay.earn("coins", 50, "level_reward", { balance_after = 350, progression = level })
gameplay.spend("stardust", 1.5e33, "prestige_upgrade", {
    item_type = "upgrade",
    item_id = "quantum_reactor",
    balance_after = 2.5e32,
})
```

- `start_progression` and `start_tutorial` never return `nil`: a refused call
  returns a refused handle whose methods return `false` with the reason code.
- Progression and tutorial handles measure active foreground time automatically
  (excluding background pauses forwarded through `on_window_event`); pass
  `duration_ms` in `finish(result, options)` or call `handle:set_duration_ms(ms)`
  to supply your own length. Valid `result` values are `success`, `failure`,
  `draw`, `abandoned`, and `ended`.
- Started before consent and still open when consent is granted: the SDK emits
  the start event with `late = true` in the session that the game opens next. Call
  `session_start()` right after the answer, and both make one visit. Ended before
  consent: never sent. Consent denial empties open progressions and tutorials and
  drops pending resource buckets.
- An accepted call is sent, and a refused one changed nothing. When the event queue
  is full, `finish()`, `step()`, `complete()` and `skip()` answer
  `false, "queue_full"`: call them again. A start waits by itself, and so do accepted
  resource calls, at most 64 sums at once. In the background a gameplay or tutorial
  call is saved at once, and a pause, `persist()` or `shutdown()` saves what is open or
  waits.
  [What an answer means](docs/events.md#what-an-answer-means) lists every reason.
- Custom `props` keys may not begin with `sp_`, and typed keys win over custom
  props. If you use `shardpilot.new(config)` instead of the module singleton,
  bind a gameplay instance with `local gp = gameplay.new(client)`.
- Existing helpers (`track_level_start`, `track_level_complete`,
  `track_level_fail`, `track_ad_impression_revenue`) and custom
  `track(name, props)` calls keep their existing behavior.

## See the event

Open **Settings → Events → DebugView** in the same app and environment and look for
`app.session_started`. Keep the game running while the receipt and event send.

## If nothing arrives

- Check the engine console for initialization, consent and session errors.
  A stored denial requires a new choice from the player. With no choice,
  this script waits for the consent dialog.
- Check that your publishable key matches the app and environment. Never put
  a server token in a game. Keep calling `shardpilot.update(dt)` each frame.
- `pprint(shardpilot.snapshot())` names a connection that fails in `last_error` and
  `last_consent_error`. A call that returned `true` is only queued.
- In debug builds of this source, the SDK reports the first event blocked
  by a missing choice, the first confirmed delivery and the first refusal
  once each. Check the [individual event verdicts](docs/sdk-reference.md#batch-verdicts)
  even if the server returned HTTP 202.

## Reference

- [Full SDK guide](docs/sdk-reference.md) and [configuration](docs/configuration.md)
- [Privacy and consent](docs/privacy.md) and [crash reporting](docs/crash.md)
- [Release notes](CHANGELOG.md) and [license](LICENSE)

The SDK uses `POST {ingest_url}/v1/events:batch` for events,
`POST {crash_url}/api/v1/crashes/ingest` for crashes and
`GET {app_url}/config/v1/{workspace_key}/{environment_key}` for Remote Config.

## Version

- **Version `0.30.7`.** `game.project`, `shardpilot/version.lua`, and the top
  [`CHANGELOG.md`](CHANGELOG.md) entry all report `v0.30.7`; the `v0.30.7` tag
  follows the release checks.

After publication, the latest tag is `v0.30.7`:
[download the source archive](https://github.com/shardpilot/shardpilot-defold/archive/refs/tags/v0.30.7.zip).
