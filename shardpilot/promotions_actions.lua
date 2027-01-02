local clock = require "shardpilot.clock"

local M = {}
-- One maximum-size shelf (20 cards), each with a shown and closed report.
local MAX_SHELF_REPORTS = 40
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

function Actions:finish_demo(closing)
	local panel = self.panel
	if not panel or (not closing and panel.native.is_open()) then return end
	self.panel = nil
	if closing then pcall(panel.native.close) end
	pcall(sound.set_group_gain, "master", panel.gain)
	pcall(panel.resume)
end

local function open_demo(self, url)
	if self.custom_open then return self.custom_open(url) end
	local native = rawget(_G, "shardpilot_demo")
	if not native or not native.open then return open_listing(url) end
	if not native.is_open then return native.open(url) end -- Android pauses the host activity.
	if not self.pause_demo or not sound or not sound.get_group_gain or not sound.set_group_gain then return open_listing(url) end
	if self.panel or native.is_open() then return false end
	local gain = sound.get_group_gain("master")
	if type(gain) ~= "number" then return open_listing(url) end
	local resume = self.pause_demo()
	if type(resume) ~= "function" then return false end
	self.panel = {native = native, gain = gain, resume = resume}
	local muted = pcall(sound.set_group_gain, "master", 0)
	if muted and self.live() then
		local ok, opened = pcall(native.open, url)
		if ok and opened then return true end
	end
	self:finish_demo(true)
	return false
end

function M.new(selection, live, emit, open_url, dropped, attribution)
	return setmetatable({ selection = selection, live = live, emit = emit, open_url = open_url or open_listing, attribution = attribution,
		custom_open = open_url, handles = setmetatable({}, { __mode = "k" }), shelf_reports = {}, dropped = dropped }, Actions)
end

function Actions:bind(card, media_bytes, shelf)
	local file = card.rendition
	local view = { placement_key = card.placement_key, promotion_key = card.promotion_key,
		promoted_game_key = card.promoted_game_key, creative_version_id = card.creative_version_id,
		store = card.store, title = card.title, line = card.line,
		width_px = file.width_px, height_px = file.height_px, content_type = file.content_type, image_bytes = media_bytes }
	self.handles[view] = { card = card, shelf = shelf }
	return view
end

function Actions:active(handle)
	local state = self.live() and self.handles[handle]
	if state and not state.closed and not state.retry then return state end
end

-- The built-in shelf owns its handles and can be dismissed before a flush.
-- Keep only the frozen report, never its texture, node or renderer.
function Actions:retry_shelf_reports()
	while self.shelf_reports[1] do
		local item = self.shelf_reports[1]
		local _, _, pending = self.emit(item.name, nil, item.time_ms, false, item, "passive")
		if pending then return end
		table.remove(self.shelf_reports, 1)
	end
end

-- A full queue leaves one repeatable report on the caller's handle. Retrying
-- it only attempts delivery. The local impression and cap are already recorded.
local function report(self, state, name, occurred_at)
	local retry = state.retry
	if retry and retry.name ~= name then return false end
	if state.shelf then self:retry_shelf_reports() end
	-- A passive retry can still be waiting for a session even with queue space.
	local delivery = state.shelf and #self.shelf_reports > 0 and "defer" or nil
	local _, err, pending = self.emit(name, state.card, occurred_at, false, retry, delivery)
	if pending and state.shelf then
		if #self.shelf_reports < MAX_SHELF_REPORTS then
			self.shelf_reports[#self.shelf_reports + 1] = pending
		elseif self.dropped then
			self.dropped()
		end
		return true
	end
	state.retry = pending
	if pending then return false, "queue_full" end
	if err == "stale" then state.closed = true; return false end
	return true
end

function Actions:report_promotion_shown(handle, context)
	local state = self.live() and self.handles[handle]
	if state and state.retry then return report(self, state, SHOWN, state.retry.time_ms) end
	if not state or state.shown then return false end
	local occurred_at = clock.unix_ms()
	local current = self.selection:record(state.card, context, false)
	if not current then return false end
	state.card, state.shown = current, true
	return report(self, state, SHOWN, occurred_at)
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
	local state = self.live() and self.handles[handle]
	if state and state.retry then return report(self, state, CLOSED, state.retry.time_ms) end
	if not state or state.closed or not state.shown then return false end
	state.closed = true
	return report(self, state, CLOSED, clock.unix_ms())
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

function Actions:has_promotion_demo(handle, context)
	if type(context) == "table" and context.child == true then
		if self.live() and self.selection then self.selection:observe_child(true) end
		return false
	end
	local state = self:active(handle)
	return state ~= nil and self.selection:can_play(state.card, context)
		and store_address(state.card.store, state.card.store_id) ~= nil
end

local function link_for_tap(self, card, context)
	return card.link_code and not context.child and self.attribution and self.attribution() and card.link_code
end

function Actions:open_promotion_demo(handle, context)
	if not self:has_promotion_demo(handle, context) then return false end
	local state = self.handles[handle]
	if not state.shown then return false end
	local card = state.card
	local code = link_for_tap(self, card, context)
	local fragment = code and "link:" .. code or card.store .. ":" .. card.store_id
	local ok, opened = pcall(open_demo, self, card.demo .. "#" .. fragment)
	return ok and opened == true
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
	local code = link_for_tap(self, state.card, context)
	local ok, opened = pcall(self.open_url, code and "https://shpl.app/l/" .. code or url)
	return ok and opened == true
end

return M
