local clock = require "shardpilot.clock"

local M = {}
local Actions = {}
Actions.__index = Actions

local SHOWN, CLICKED, CLOSED = "promotion_shown", "promotion_clicked", "promotion_closed"
local RESERVED = {
	[SHOWN] = true, [CLICKED] = true, [CLOSED] = true,
	promotion_reward_given = true, promotion_install_matched = true,
}

function M.reserved(name) return RESERVED[name] == true end

function M.properties(card, preview)
	return { placement_key = card.placement_key, promotion_key = card.promotion_key,
		creative_version_id = card.creative_version_id, promoted_app_key = card.promoted_game_key,
		store = card.store, preview = preview == true }
end

local function open_listing(url)
	if not sys or type(sys.open_url) ~= "function" then return false end
	return sys.open_url(url)
end

function M.new(selection, live, emit, open_url)
	return setmetatable({ selection = selection, live = live, emit = emit, open_url = open_url or open_listing,
		handles = setmetatable({}, { __mode = "k" }) }, Actions)
end

function Actions:bind(card, media_bytes)
	local file = card.rendition
	local view = { placement_key = card.placement_key, promotion_key = card.promotion_key,
		promoted_game_key = card.promoted_game_key, creative_version_id = card.creative_version_id,
		store = card.store, title = card.title, line = card.line,
		width_px = file.width_px, height_px = file.height_px, content_type = file.content_type, image_bytes = media_bytes }
	self.handles[view] = { card = card }
	return view
end

function Actions:active(handle)
	local state = self.live() and self.handles[handle]
	if state and not state.closed then return state end
end

function Actions:report_promotion_shown(handle, context)
	local state = self:active(handle)
	if not state or state.shown then return false end
	local occurred_at = clock.unix_ms()
	local current = self.selection:record(state.card, context, false)
	if not current then return false end
	state.card, state.shown = current, true
	self.emit(SHOWN, current, occurred_at, false)
	return true
end

function Actions:report_promotion_clicked(handle, context)
	local state = self:active(handle)
	if not state or not state.shown or type(context) ~= "table" then return false end
	local occurred_at = clock.unix_ms()
	self.selection:record(state.card, context, true)
	if context.presentation_allowed == false then return false end
	self.emit(CLICKED, state.card, occurred_at, false)
	return true
end

function Actions:report_promotion_closed(handle)
	local state = self:active(handle)
	if not state or not state.shown then return false end
	state.closed = true
	self.emit(CLOSED, state.card, clock.unix_ms(), false)
	return true
end

local function store_address(store, listing)
	if type(listing) ~= "string" then return nil end
	if store == "google_play" and listing:match("^[A-Za-z0-9._]+$") then
		return "https://play.google.com/store/apps/details?id=" .. listing
	end
	if store == "app_store" and listing:match("^[0-9]+$") then
		return "https://apps.apple.com/app/id" .. listing
	end
end

function Actions:open_promotion_store(handle, context)
	local state = self:active(handle)
	if not state or not state.shown then return false end
	local occurred_at = clock.unix_ms()
	local url = store_address(state.card.store, state.card.store_id)
	if not url then return false end
	local current = self.selection:record(state.card, context, true)
	if not current then return false end
	self.emit(CLICKED, state.card, occurred_at, false)
	local ok, opened = pcall(self.open_url, url)
	return ok and opened == true
end

return M
