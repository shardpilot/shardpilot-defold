package.path = "./?.lua;./?/init.lua;" .. package.path
local shelf = require "shardpilot.promotions_shelf"
local actions = require "shardpilot.promotions_actions"
local clock = require "shardpilot.clock"

local function word(number)
	return string.char(math.floor(number / 256), number % 256)
end
local function png(width, height)
	return "\137PNG\13\10\26\10\0\0\0\13IHDR\0\0" .. word(width) .. "\0\0" .. word(height) .. string.rep("\0", 9)
end
local function jpeg(width, height, frame)
	return "\255\216\255" .. string.char(frame) .. "\0\11\8" .. word(height) .. word(width) .. "\1\1\17\0\255\218\0\8\1\1\0\0\63\0"
end
local function metadata(bytes, kind, width, height)
	return { bytes = #bytes, content_type = kind, width_px = width, height_px = height }
end

local decoded = 0
local function load_icon()
	decoded = decoded + 1
	return { width = 2, height = 3, type = "rgb", buffer = "pixels" }
end

for _, sample in ipairs({{png(2, 3), "image/png"}, {jpeg(2, 3, 192), "image/jpeg"}, {jpeg(2, 3, 194), "image/jpeg"}}) do
	local bytes, kind = sample[1], sample[2]
	assert(shelf.decode_icon(bytes, metadata(bytes, kind, 2, 3), load_icon))
	local prior = decoded
	assert(not shelf.decode_icon(bytes, metadata(bytes, kind, 3, 3), load_icon), "signed dimensions do not match the header")
	local truncated = bytes:sub(1, #bytes - 1)
	assert(not shelf.decode_icon(truncated, metadata(truncated, kind, 2, 3), load_icon))
	assert(not shelf.decode_icon(bytes, metadata(bytes, kind, 1025, 3), load_icon))
	local other_type = kind == "image/png" and "image/jpeg" or "image/png"
	assert(not shelf.decode_icon(bytes, metadata(bytes, other_type, 2, 3), load_icon))
	assert(decoded == prior, "an invalid icon reached the decoder")
	assert(not shelf.decode_icon(bytes, metadata(bytes, kind, 2, 3), function() error("format") end))
	assert(not shelf.decode_icon(bytes, metadata(bytes, kind, 2, 3), function() return { width = 3, height = 3, buffer = "bad" } end))
end

socket = { now = 1700000000, gettime = function() return socket.now end }
local stage, events, opened = {}, {}, {}
local snapshot = { tag = "first", scope = "scope", delivery = "ready" }
local function card(key, data, width, window_end)
	local item = { title = key, line = "Description for " .. key, kind = "shelf",
		store = "google_play", tag = snapshot.tag, scope = snapshot.scope,
		promotion_key = key, promoted_game_key = key, placement_key = "shelf", creative_version_id = key,
		window = { basis = "utc", ["end"] = window_end }, store_id = "com.example." .. key,
		rendition = metadata(data or "", "image/png", width or 2, 3) }
	item.rendition.fixture = data
	return item
end
local valid = png(2, 3)
local selector = { lineup = {
	cached_media = function(_, rendition) return rendition.fixture end,
	shelf_identity = function(_, store)
		if store == "google_play" and snapshot.delivery == "ready" then return snapshot.tag, snapshot.scope end
	end,
} }
function selector:promotion_lineup()
	return { card("unavailable"), card("wrong", valid, 3), card("reject", valid),
		card("first", valid, 2, clock.utc_second((socket.now + 1) * 1000)), card("second", valid), card("overflow", valid) }
end
function selector:record(item, context)
	if context.presentation_allowed and item.tag == snapshot.tag and item.scope == snapshot.scope then return item end
end
function selector:observe_child(child) self.child = child end

local runtime = actions.new(selector, function() return true end, function(name, item)
	if name == "promotion_shown" then assert(stage[item.promotion_key], "impression reported before render") end
	events[#events + 1] = name .. ":" .. item.promotion_key
end, function(url) opened[#opened + 1] = url; return true end)
local renderer = { max_cards = 2, decode = load_icon, set_open = function(self, open) self.open = open end }
function renderer:add(_, title, line)
	assert(line == "Description for " .. title)
	if title ~= "reject" then stage[title] = true; return title end
end
function renderer:remove(title) stage[title] = nil end
local view = shelf.new(selector, runtime, renderer)
local context = { presentation_allowed = true }
assert(view:show("google_play", "shelf", context) and renderer.open)
assert(events[1] == "promotion_shown:first" and events[2] == "promotion_shown:second" and #events == 2)
assert(view:show("google_play", "shelf", context) and #events == 2, "retained cards were counted again")
assert(view:click(1, context) and opened[1] == "https://play.google.com/store/apps/details?id=com.example.first")

socket.now = socket.now + 1
assert(view:update(context) and not stage.first and stage.second)
assert(events[4] == "promotion_closed:first" and not view:click(1, context))
snapshot.delivery = "holdout"
assert(not view:update(context) and not renderer.open and next(stage) == nil)
assert(events[5] == "promotion_closed:second" and not view:dismiss() and #events == 5)

snapshot.delivery, snapshot.tag = "ready", "next"
assert(view:show("google_play", "shelf", context))
snapshot.scope = "other"
assert(not view:click(2, context) and #opened == 1 and not renderer.open, "scope change left a visible store action")
assert(view:show("google_play", "shelf", context))
context.child = true
assert(not view:update(context) and selector.child and not renderer.open and next(stage) == nil)
local prior = #events
context.presentation_allowed = false
assert(not view:show("google_play", "shelf", context) and #events == prior)

print("Promotions shelf header checks and visible lifecycle: passed")
