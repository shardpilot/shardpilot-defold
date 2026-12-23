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

## Standard game calls

Use the standard calls so every game sends the same event shapes:

<!-- doc-region: none -- standard game calls reference, outside the minimal init script -->
```lua
-- 1. Round (pair first): kind is "level", "run", or "match"
shardpilot.round_started("level", "world_1_level_3", 1, "campaign")
shardpilot.round_ended("won", 1450)                      -- "won", "lost", or "left"

-- Runs default stage to "run", have no win, and default lost reason to "run_over"
shardpilot.round_started("run", nil, 1, "endless")
shardpilot.round_ended("lost", 5000)

-- Matches: one side reports a match (your server if you have one, else the client)
shardpilot.round_started("match", "arena_north", nil, "ranked", { match_id = "m_1" })
shardpilot.round_ended("won", 3200, nil, { placement = 1 })

-- 2. First steps (tutorial)
shardpilot.tutorial_started("onboarding_v1")
shardpilot.tutorial_step("onboarding_v1", "move_camera", 1)
shardpilot.tutorial_finished("onboarding_v1")

-- 3. Screen (tracks previous_screen_name automatically)
shardpilot.screen("shop")

-- 4. In-game currency (server or client, never both; attaches match_id while a match is open)
shardpilot.currency_earned("gold", 150, "match_reward", 1150)
shardpilot.currency_spent("gems", 25, "shop_purchase")

-- 5. Feature
shardpilot.feature("daily_spin")

-- 6. Ad revenue (client)
shardpilot.track_ad_impression_revenue("imp_1", "applovin", 12500, "USD", "exact", "rewarded_main", "rewarded", "double_coins")
```

- **Rounds**: `round_started` and `round_ended` track foreground duration automatically and exclude time spent in the background (pass `{ duration_ms = ... }` to supply your own length). Calling `round_ended` without an open round returns `false, "round_not_started"` and sends nothing; calling `round_started` while a round is open begins the new round, leaves the previous round without an end event, and returns `true, nil, "previous_round_open"`.
- **Purchases**: reported by your server SDK (`purchase` v1) or through a connected store — client SDKs do not expose a purchase call.
- **Crashes**: reported via `shardpilot.crash`. Any other game-specific event goes through `shardpilot.track(name, props)`.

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
