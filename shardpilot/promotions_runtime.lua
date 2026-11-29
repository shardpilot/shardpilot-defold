local clock = require "shardpilot.clock"
local facade = require "shardpilot.internal.facade"
local lineup = require "shardpilot.promotions_lineup"
local selection = require "shardpilot.promotions_selection"
local shelf = require "shardpilot.promotions_shelf"

local M, Runtime = {}, {}
Runtime.__index = Runtime
local stores = { android = "google_play", ios = "app_store" }
local shelf_methods = { show = 3, update = 1, click = 2, dismiss = 0 }

function M.configure(normalized, config)
	normalized.store = stores[normalized.platform]
	if not normalized.promotions_enabled or normalized.source ~= "client" or not normalized.store then return end
	local placements = config.promotions_placements
	local _, err = lineup.build_url(normalized.app_url, normalized.workspace_id, normalized.app_id,
		normalized.environment_id, normalized.store, normalized.app_version, placements)
	if err then return err end
	normalized.placements = {}
	for i, key in ipairs(placements or {}) do normalized.placements[i] = key end
end

function M.new(host)
	local reader = lineup.new(host.config)
	local selector = selection.new(reader)
	return setmetatable({ host = host, lineup = reader, selection = selector,
		actions = host:_new_promotions_actions(selector) }, Runtime)
end

function Runtime:live(store)
	return not self.closed and self.actions.live() and self.selection ~= nil and store ~= nil and store == self.host.config.store
end

local function shelf_icons(document)
	local files, seen = {}, {}
	for _, placement in ipairs(document.placements) do
		if placement.kind == "shelf" then
			for _, entry in ipairs(placement.entries) do
				for _, variant in ipairs(entry.variants) do
					for _, file in ipairs(variant.renditions) do
						if variant.kind == "icon" and file.width_px <= 1024 and file.height_px <= 1024 and not seen[file.sha256] then
							seen[file.sha256] = true
							files[#files + 1] = file
						end
					end
				end
			end
		end
	end
	return files
end

function Runtime:tick()
	local store = self.host.config.store
	if self.host.backgrounded or not self:live(store) then return end
	local now = clock.unix_ms()
	local since = self.last_refresh_ms and now - self.last_refresh_ms
	if (not since or since < 0 or since >= 30000) and self.lineup:needs_refresh(now) then
		self.last_refresh_ms = now
		self.lineup:fetch({}, function(result)
			local document = result.lineup
			if document and document.delivery == "ready" then
				self.warm = { files = shelf_icons(document), next_file = 1 }
			else
				self.warm = nil
			end
		end)
	end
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
	self.lineup:close()
end

return M
