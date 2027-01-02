package.path = "./?.lua;./?/init.lua;" .. package.path
local selection = require "shardpilot.promotions_selection"
local storage = require "shardpilot.storage"
local store = "google_play"
local disk, writes, removals, block_removal
socket = { gettime = function() return socket.now end }

local function copy(value)
	if type(value) ~= "table" then return value end
	local result = {}
	for key, item in pairs(value) do result[key] = copy(item) end
	return result
end
storage.load_promotion_record = function(_, name) return copy(disk[name] or {}) end
storage.write_promotion_record = function(_, name, value)
	if value == false then
		if block_removal then return false end
		removals, disk[name] = removals + 1, nil
	else
		writes, disk[name] = writes + 1, copy(value)
	end
	return true
end

local function rendition(width)
	return { width_px = width, height_px = 64, bytes = 4, sha256 = string.rep("a", 64) }
end
local function entry(key, tier, weight)
	return { promotion_key = key, promoted_game_key = key, store_id = "com.example.game",
		minimum_age = 0, default_language = "en", tier = tier or "normal", weight = weight or 1,
		window = { basis = "utc" }, caps = { rest_after_click_days = 0 },
		texts = {{ language = "en", title = key, line = "Line" }},
		variants = {{ language = "en", kind = "icon", orientation = "any", creative_version_id = "icon", renditions = {rendition(64)} },
			{ language = "en", kind = "image", orientation = "portrait", creative_version_id = "image", renditions = {rendition(64)} }} }
end
local function placement(key, kind, entries)
	return { placement_key = key, kind = kind, entries = entries, caps = { minimum_gap_minutes = 0 } }
end
local function fixture(placements, draw)
	disk, writes, removals, block_removal = {}, 0, 0, false
	socket.now = 1700000000
	local lineup = { document = { delivery = "ready", host_minimum_age = 16, placements = placements }, tag = "tag", scope = "lineup-scope" }
	function lineup:counter_scope() return "counter-scope", { workspace_id = "ws", app_id = "app" } end
	function lineup:selection_snapshot(wanted)
		if wanted == store then return copy(self.document), self.tag, self.scope end
	end
	function lineup:cached_media(file) if not file.missing then return "data" end end
	local context = { presentation_allowed = true, orientation = "portrait" }
	return assert(selection.new(lineup, draw or function() return 1 end)), context, lineup
end

do
	local localized = entry("game")
	localized.minimum_age = 16
	localized.window = { basis = "utc", start = os.date("!%Y-%m-%dT%H:%M:%SZ", 1700000000) }
	localized.texts[2] = { language = "es", title = "Base", line = "Line" }
	localized.texts[3] = { language = "es-MX", title = "Full", line = "Line" }
	localized.variants[1].renditions = {rendition(1025), rendition(1024)}
	local pick, context, lineup = fixture({placement("shelf", "shelf", {localized})})
	context.language = "ES-mx"
	local card = assert(pick:promotion_lineup(store, "shelf", context)[1])
	assert(card.title == "Full" and card.rendition.width_px == 1024)
	context.language = "es-AR"
	assert(pick:promotion_lineup(store, "shelf", context)[1].title == "Base")
	context.language, context.age = "fr-CA", 15
	assert(not pick:is_promotion_ready(store, "shelf", context))
	context.age = 16
	assert(pick:promotion_lineup(store, "shelf", context)[1].title == "game")
	lineup.document.placements[1].entries[1].window = { basis = "local", ["end"] = os.date("%Y-%m-%dT%H:%M:%S", socket.now + 1) }
	assert(pick:record(card, context, false))
	socket.now = socket.now + 1
	assert(not pick:is_promotion_ready(store, "shelf", context) and not pick:record(card, context, true))
end

do
	local first, second, normal, filler = entry("one", "campaign", 1), entry("two", "campaign", 3), entry("normal"), entry("filler", "filler")
	first.share_percent, second.share_percent = 70, 70
	local slot = 70
	local pick, context = fixture({placement("native", "native", {first, second, normal, filler})}, function(limit)
		return limit == 100 and slot or math.min(2, limit)
	end)
	assert(pick:promotion_lineup(store, "native", context)[1].promotion_key == "two")
	slot = 71
	assert(pick:promotion_lineup(store, "native", context)[1].promotion_key == "normal")
	first.share_percent, second.share_percent, normal.minimum_age = 0, 0, 18
	assert(not pick:is_promotion_ready(store, "native", context) and #pick:promotion_lineup(store, "native", context) == 0)
	first.minimum_age, second.minimum_age = 18, 18
	assert(pick:promotion_lineup(store, "native", context)[1].promotion_key == "filler")
end

do
	local first, alternative = entry("first"), entry("alternative")
	first.caps.lifetime = 1
	local pick, context = fixture({placement("one", "native", {first}), placement("two", "native", {first}),
		placement("screen", "interstitial", {first, alternative}), placement("second_screen", "interstitial", {alternative})})
	local card = assert(pick:promotion_lineup(store, "one", context)[1])
	assert(pick:record(card, context, false) and not pick:is_promotion_ready(store, "two", context))
	card = assert(pick:promotion_lineup(store, "screen", context)[1])
	assert(card.creative_version_id == "image" and pick:record(card, context, false))
	assert(not pick:is_promotion_ready(store, "second_screen", context))
	pick:start_session()
	assert(pick:is_promotion_ready(store, "second_screen", context) and writes == 0 and removals == 0)
end

do
	local e = entry("native")
	e.caps.lifetime = 2
	local pick, context, lineup = fixture({placement("one", "native", {e}), placement("shelf", "shelf", {e})})
	local card = assert(pick:promotion_lineup(store, "one", context)[1])
	assert(pick:record(card, context, false) and writes == 0)
	pick:set_promotions_counters_consent(true, false)
	local shelf = assert(pick:promotion_lineup(store, "shelf", context)[1])
	assert(pick:record(shelf, context, false) and pick:record(shelf, context, true) and writes == 0)
	assert(pick:record(card, context, false) and not pick:is_promotion_ready(store, "one", context))
	assert(disk.counters.rows[card.promo_count_key].total == 1, "pre-grant impression was persisted")
	local restored = assert(selection.new(lineup))
	assert(restored:is_promotion_ready(store, "one", context), "unknown consent read stored caps")
	restored:set_promotions_counters_consent(true, false)
	assert(restored:record(card, context, false) and not restored:is_promotion_ready(store, "one", context))
	context.child = true
	assert(restored:is_promotion_ready(store, "shelf", context) and disk.counters == nil and removals == 1)
	context.child = false
	local prior_writes = writes
	assert(restored:record(card, context, false) and writes == prior_writes, "adult state restored permission without a fresh grant")
	lineup.tag = "different"
	assert(not restored:record(card, context, true))
	card = assert(restored:promotion_lineup(store, "one", context)[1])
	lineup.scope = "rotated"
	assert(not restored:record(card, context, true))
end

do
	local e = entry("game")
	e.caps.per_day, e.caps.rest_after_click_days = 2, 1
	local p = placement("main", "native", {e})
	p.caps.minimum_gap_minutes, p.caps.skip_first_session, p.caps.per_day, p.caps.per_session = 1, true, 2, 2
	local pick, context = fixture({p})
	assert(not pick:is_promotion_ready(store, "main", context))
	pick:start_session()
	pick:set_promotions_counters_consent(true, false)
	local card = assert(pick:promotion_lineup(store, "main", context)[1])
	assert(pick:record(card, context, false) and not pick:is_promotion_ready(store, "main", context))
	socket.now = socket.now + 60
	assert(pick:record(card, context, false) and not pick:is_promotion_ready(store, "main", context))
	assert(pick:record(card, context, true))
	pick:start_session()
	socket.now = socket.now + 86399
	assert(not pick:is_promotion_ready(store, "main", context))
	socket.now = socket.now + 1
	assert(pick:is_promotion_ready(store, "main", context))
	block_removal = true
	pick:set_promotions_counters_consent(false, false)
	pick:set_promotions_counters_consent(true, false)
	assert(not pick:is_promotion_ready(store, "main", context), "could read old counters before withdrawal completed")
	block_removal = false
	assert(pick:is_promotion_ready(store, "main", context) and next(disk.counters.rows) == nil)
end

for _, child in ipairs({false, true}) do
	local _, context, fixture_lineup = fixture({placement("one", "native", {entry("example")})})
	local config = { promotions_enabled = true, app_url = "https://app.example.com", workspace_key = "ws",
		app_key = "app", environment_key = "live" }
	local lineup = require("shardpilot.promotions_lineup").new(config)
	function lineup:selection_snapshot(wanted) return fixture_lineup:selection_snapshot(wanted) end
	function lineup:cached_media(file) return fixture_lineup:cached_media(file) end
	local pick = assert(selection.new(lineup))
	pick:set_promotions_counters_consent(true, false)
	local card = assert(pick:promotion_lineup(store, "one", context)[1])
	assert(pick:record(card, context, false) and disk.counters.rows[card.promo_count_key].total == 1)
	config.promotions_enabled = false
	pick:set_promotions_counters_consent(child, child)
	assert(not pick.counters.granted and disk.counters == nil, "disabled Promotions retained withdrawn counters")
	pick:set_promotions_counters_consent(true, false)
	config.promotions_enabled = true
	local prior_writes = writes
	assert(pick:record(card, context, false) and writes == prior_writes, "disabled grant affected re-enabled Promotions")
end

do
	local _, context, lineup = fixture({placement("main", "native", {entry("one"), entry("two")})})
	local pick = assert(selection.new(lineup))
	math.randomseed(512)
	local expected = math.random()
	math.randomseed(512)
	for _ = 1, 100 do
		local chosen = assert(pick:promotion_lineup(store, "main", context)[1])
		assert(chosen.promotion_key == "one" or chosen.promotion_key == "two")
	end
	assert(math.random() == expected, "selection changed the game's random stream")
end

for _, method in ipairs({"has_promotion_demo", "open_promotion_demo"}) do
	local item = entry("preview")
	item.demo = {url = "https://play.example.org/23456789abcdefgh"}
	local pick, context = fixture({placement("one", "native", {item})})
	pick:set_promotions_counters_consent(true, false)
	local actions = require("shardpilot.promotions_actions").new(pick, function() return true end,
		function() end, function() error("unexpected launch") end)
	local card = assert(pick:promotion_lineup(store, "one", context)[1])
	local handle = actions:bind(card)
	assert(actions:report_promotion_shown(handle, context))
	assert(disk.counters and pick.counters.granted)
	assert(not actions[method](actions, handle, {child = true, presentation_allowed = false}))
	assert(not disk.counters and not pick.counters.granted, method .. " retained counters")
	local before = writes
	assert(pick:record(card, context, false) and writes == before, "a new grant is needed")
end

print("test_promotions_selection: 10 passed")
