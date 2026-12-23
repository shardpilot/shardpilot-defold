# ShardPilot for Defold

Send analytics events from Defold with a pure Lua library. The SDK manages
sessions, batches events and saves eligible events for retry after a restart.

## Installation

In `game.project`, add the following URL under **Project → Dependencies**.
Choose **Project → Fetch Libraries**. If you edit the file directly, use the
next free dependency index.

```ini
[project]
dependencies#0 = https://github.com/shardpilot/shardpilot-defold/archive/refs/tags/v0.27.0.zip
```

Use this archive after publication. Before a tag is available, copy
the `shardpilot/` folder from this source tree into your project instead.
Use only one installation method.

## Send your first event

Choose a test app and environment. Copy the publishable SDK key and the
workspace, app and environment keys from the setup wizard. Replace the four
placeholders in this script and attach it to a game object in your starting
collection. Use the ingest URL from the wizard if it differs.

<!-- doc-region: none -- standalone first-session script tested separately from the full policy example -->
```lua
local shardpilot = require "shardpilot.sdk"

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
        publishable_key = "YOUR_PUBLISHABLE_KEY",
        workspace_key = "YOUR_WORKSPACE_KEY",
        app_key = "YOUR_APP_KEY",
        environment_key = "YOUR_ENVIRONMENT_KEY",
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
    elseif choice == "unknown" and answer_while_testing ~= nil
        and sys.get_engine_info().is_debug then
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

Only a grant starts a session. The SDK reports `app.session_started` for
you. For mobile delivery, forward window events from your existing listener
to `shardpilot.on_window_event(event)`. See [session handling](docs/sdk-reference.md#offline-durability-event-spool).

## Screens, features, and optional Gameplay Layer

Every app can call `shardpilot.screen(name, props)` (emitting `app.screen_view`
v1 with automatic `previous_screen_name`) and `shardpilot.feature(key, props)`
(emitting `app.feature_used` v1). Games can also require the optional
`shardpilot.gameplay` module for stateful progression handles, tutorials, and
resource transactions:

<!-- doc-region: none -- optional gameplay module and core screen/feature overview -->
```lua
local shardpilot = require "shardpilot.sdk"
local gameplay = require "shardpilot.gameplay"

-- Core app calls (available without requiring shardpilot.gameplay)
shardpilot.screen("world_map", { tab = "campaign" })
shardpilot.feature("daily_spin", { source = "banner" })

-- 1. Progression objects: any studio-defined kind ([a-z0-9_], 1..40 chars).
--    Any number can be open at once; pass parent = outer to nest progressions.
local level = gameplay.start("level", "world_1_level_3", { attempt = 1, mode = "campaign" })
level:complete(1250, { stars = 3 })       -- also :fail(reason, score, props), :draw(score, props),
                                          -- :abandon(reason, props), :finish(score, props)
-- Continue after a restart without emitting a new start event:
local quest = gameplay.resume("quest_escort_01", "quest", "escort_merchant", 20000)

-- 2. Tutorial / onboarding objects (automatic step_order and foreground timing)
local tut = gameplay.tutorial("onboarding_v1")
tut:step("move_camera")
tut:complete()                            -- or tut:skip({ trigger = "skip_button" })

-- 3. Resources (any currency or resource; positive finite number including idle scales)
gameplay.earn("coins", 50, "level_reward", { balance_after = 350, progression = level })
gameplay.spend("stardust", 1.5e33, "prestige_upgrade", {
    item_type = "upgrade",
    item_id = "quantum_reactor",
    balance_after = 2.5e32,
})
```

- Progression and tutorial handles measure active foreground time automatically
  (excluding background pauses forwarded through `on_window_event`); pass
  `{ duration_ms = ... }` or call `handle:set_duration_ms(ms)` to supply your
  own length. Ending a handle more than once returns `false, "already_ended"`.
- In Lua, `end` is a reserved keyword, so the non-win ending verb is
  `handle:finish(score, props)` (emitting `result = "ended"`).
- Without consent, progression and tutorial handles still work locally and send
  nothing; refused emissions return `false` with the reason code.
- If you use `shardpilot.new(config)` instead of the module singleton, bind a
  gameplay instance with `local gp = gameplay.new(client)`.
- Existing helpers (`track_level_start`, `track_level_complete`,
  `track_level_fail`, `track_ad_impression_revenue`, `screen_view`) and custom
  `track(name, props)` calls keep their existing behavior.

## See the event

Open **Data → DebugView** in the same app and environment and look for
`app.session_started`. Keep the game running while the receipt and event send.

## If nothing arrives

- Check the engine console for initialization, consent and session errors.
  A stored denial requires a new choice from the player. With no choice,
  this script waits for the consent dialog.
- Check that your publishable key matches the app and environment. Never put
  a server token in a game. Keep calling `shardpilot.update(dt)` each frame.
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

- **Version `0.27.0`.** `game.project`, `shardpilot/version.lua`, and the top
  [`CHANGELOG.md`](CHANGELOG.md) entry all report `v0.27.0`; the `v0.27.0` tag
  is created by the owner after the version-bump merge (pending until then).

For a published tag's source archive — after owner tagging, the latest tag is `v0.27.0`:
[download the source archive](https://github.com/shardpilot/shardpilot-defold/archive/refs/tags/v0.27.0.zip).
