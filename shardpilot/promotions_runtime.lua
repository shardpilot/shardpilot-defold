local clock = require "shardpilot.clock"
local facade = require "shardpilot.internal.facade"
local lineup = require "shardpilot.promotions_lineup"
local selection = require "shardpilot.promotions_selection"
local shelf = require "shardpilot.promotions_shelf"

local M, Runtime = {}, {}
Runtime.__index = Runtime
local stores = { android = "google_play", ios = "app_store" }
local shelf_methods = { show = 3, update = 1, click = 2, play = 2, dismiss = 0 }
M.methods = {
	refresh_promotions = 1, is_promotion_ready = 3, promotion_lineup = 3, set_promotions_counters_consent = 2,
	report_promotion_shown = 2, report_promotion_clicked = 2, report_promotion_closed = 1,
	open_promotion_store = 2, has_promotion_demo = 2, open_promotion_demo = 2, show_more_games_shelf = 4,
}

function M.configure(normalized, config)
	if config.promotions_store ~= nil and config.promotions_store ~= "google_play"
		and config.promotions_store ~= "app_store" then return "invalid_promotions_store" end
	normalized.store = config.promotions_store or stores[normalized.platform]
	if not normalized.promotions_enabled or normalized.source ~= "client" or not normalized.store then return end
	local pause = config.pause_for_promotion_demo
	if pause ~= nil and type(pause) ~= "function" then return "invalid_demo_pause" end
	normalized.pause_for_promotion_demo = pause
	local placements = config.promotions_placements
	local _, err = lineup.build_url(normalized.app_url, normalized.workspace_id, normalized.app_id,
		normalized.environment_id, normalized.store, normalized.app_version, placements)
	if err then return err end
	normalized.placements = {}
	for i, key in ipairs(placements or {}) do normalized.placements[i] = key end
end

function M.new(host)
	local reader = lineup.new(host.config)
	-- An explicit withdrawal can still remove this owner's records in a disabled build.
	local selector = selection.new(reader, nil, true)
	local actions = host:_new_promotions_actions(selector)
	actions.pause_demo = host.config.pause_for_promotion_demo
	return setmetatable({ host = host, lineup = reader, selection = selector, actions = actions }, Runtime)
end

function Runtime:live(store)
	return not self.closed and self.actions.live() and self.selection ~= nil and store ~= nil and store == self.host.config.store
end

local function media_files(document)
	local files, seen = {}, {}
	for _, placement in ipairs(document.placements) do
		for _, entry in ipairs(placement.entries) do
			for _, variant in ipairs(entry.variants) do
				for _, file in ipairs(variant.renditions) do
					local usable = placement.kind ~= "shelf" or (variant.kind == "icon"
						and file.width_px <= 1024 and file.height_px <= 1024)
					if usable and not seen[file.sha256] then
						seen[file.sha256] = true
						files[#files + 1] = file
					end
				end
			end
		end
	end
	return files
end

function Runtime:refresh_promotions(callback)
	if callback ~= nil and type(callback) ~= "function" then return false, "invalid_callback" end
	if not self:live(self.host.config.store) then
		if callback then pcall(callback, {ok = false, from_cache = false, error = "promotions_unavailable"}) end
		return false, "promotions_unavailable"
	end
	self.last_refresh_ms = clock.unix_ms()
	return self.lineup:fetch({if_stale = true}, function(result)
		if not self:live(self.host.config.store) then return end
		local document = result.lineup
		result.lineup = nil
		result.delivery = document and document.delivery
		if result.delivery == "ready" then
			if not self.warm or self.warm.tag ~= result.etag or
				(not result.error and result.status and not self.warm.files[self.warm.next_file]) then
				self.warm = {tag = result.etag, files = media_files(document), next_file = 1}
			end
		else
			self.warm = nil
		end
		if callback then pcall(callback, result) end
	end)
end

function Runtime:tick()
	self.actions:finish_demo(false)
	if not self.closed and not self.host.backgrounded then self.actions:retry_shelf_reports() end
	if self.host.backgrounded or not self:live(self.host.config.store) then return end
	local now = clock.unix_ms()
	local since = self.last_refresh_ms and now - self.last_refresh_ms
	if (not since or since < 0 or since >= 30000) and self.lineup:needs_refresh(now) then self:refresh_promotions() end
	local warm = self.warm
	if not warm or (warm.deadline and now < warm.deadline) then return end
	local file = warm.files[warm.next_file]
	if not file then return end
	warm.next_file = warm.next_file + 1
	local attempt = now + 8000 * (self.host.config.http_timeout_seconds or 2)
	warm.deadline = attempt
	local function finished()
		if warm.deadline == attempt then warm.deadline = nil end
	end
	if not self.lineup:prefetch(file, finished) then finished() end
end

function Runtime:pause()
	self.paused_at = self.paused_at or clock.unix_ms()
end

function Runtime:resume(boundary_ok)
	if not self.paused_at then return end
	local elapsed = clock.unix_ms() - self.paused_at
	self.paused_at = nil
	if boundary_ok and elapsed >= self.host.config.session_timeout_seconds * 1000 then
		self:start_session()
		self.reset_after = self.host.ended_session and self.host.ended_session.id
	end
	self:tick()
end

function Runtime:start_session(previous)
	-- A resume or the first promotion can precede the new session's first event.
	local id = previous and previous.id
	if self.selection and (not id or id ~= self.reset_after) then self.selection:start_session() end
	self.reset_after = id
end

function Runtime:is_promotion_ready(store, placement, context)
	return self:live(store) and self.selection:is_promotion_ready(store, placement, context)
end

function Runtime:promotion_lineup(store, placement, context)
	local views = {}
	if self:live(store) then
		for _, card in ipairs(self.selection:promotion_lineup(store, placement, context)) do
			local cached = self.lineup:cached_media(card.rendition)
			if cached then views[#views + 1] = self.actions:bind(card, cached) end
		end
	end
	return views
end

function Runtime:set_promotions_counters_consent(granted, child)
	if type(granted) ~= "boolean" or (child ~= nil and type(child) ~= "boolean") then return false, "invalid_consent" end
	if self.closed or self.host.closing or not self.selection or self.host.config.source ~= "client"
		or (granted and not child and not self:live(self.host.config.store)) then return false, "promotions_unavailable" end
	self.selection:set_promotions_counters_consent(granted, child)
	return true
end

for _, name in ipairs({"report_promotion_shown", "report_promotion_clicked", "report_promotion_closed",
		"open_promotion_store", "has_promotion_demo", "open_promotion_demo"}) do
	Runtime[name] = function(self, ...)
		if self.closed then return false end
		return self.actions[name](self.actions, ...)
	end
end

function Runtime:show_more_games_shelf(store, placement, context, renderer)
	local limit = type(renderer) == "table" and renderer.max_cards
	if not self:live(store) or type(limit) ~= "number" or limit < 1 or limit > 20 or limit % 1 ~= 0
		or type(renderer.decode) ~= "function" or type(renderer.set_open) ~= "function"
		or type(renderer.add) ~= "function" or type(renderer.remove) ~= "function" then return nil end
	local controller = shelf.new(self.selection, self.actions, renderer)
	if controller:show(store, placement, context) then return facade.new(controller, shelf_methods) end
end

function Runtime:close()
	self.closed, self.warm = true, nil
	self.actions:finish_demo(true)
	self.actions.shelf_reports = {}
	self.lineup:close()
	if self.selection then self.selection.counters:purge() end
end

return M
