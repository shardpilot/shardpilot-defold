local clock = require "shardpilot.clock"
local random = require "shardpilot.random"
local counters = require "shardpilot.promotions_counters"

local M = {}
local Selection = {}
Selection.__index = Selection
local TIERS = { "campaign", "normal" }

local function draw_slot(count)
	return 1 + math.floor(random.unit() * count)
end

function M.new(lineup, draw, include_disabled)
	local scope, disk_scope = lineup:counter_scope(include_disabled)
	if not scope then return nil end
	return setmetatable({ lineup = lineup, counters = counters.new(scope, disk_scope), draw = draw or draw_slot }, Selection)
end

function Selection:set_promotions_counters_consent(granted, child)
	child = child == true
	granted = granted == true and not child
	-- The selector still owns its counter record when Promotions is disabled.
	if not granted or self.lineup:counter_scope() == self.counters.scope then
		self.counters:set_consent(granted, child)
	end
end

function Selection:start_session()
	self.counters:start_session()
end

function Selection:observe_child(child)
	self.counters:observe_child(child)
end

function M.in_window(window, now, local_now)
	local current = window.basis == "utc" and clock.utc_second(clock.server_ms(now)) or local_now
	return (type(window.start) ~= "string" or current >= window.start)
		and (type(window["end"]) ~= "string" or current < window["end"])
end

local function languages(requested, fallback)
	requested = type(requested) == "string" and requested:lower() or ""
	local base = requested:match("^([^-]+)-")
	local out = {}
	for _, language in ipairs({requested, base or "", fallback:lower()}) do
		if language ~= "" and language ~= out[1] and language ~= out[2] then out[#out + 1] = language end
	end
	return out
end

local function find_text(rows, preferred)
	for _, language in ipairs(preferred) do
		for _, row in ipairs(rows) do if row.language:lower() == language then return row end end
	end
end

local function creative_fits(placement, variant, orientation)
	if placement.kind == "shelf" then return variant.kind == "icon" end
	return (variant.kind == "image" and variant.orientation == orientation)
		or (placement.kind == "native" and variant.kind == "icon")
end

local function find_media(lineup, placement, variants, preferred, orientation)
	for _, language in ipairs(preferred) do
		for _, variant in ipairs(variants) do
			if variant.language:lower() == language and creative_fits(placement, variant, orientation) then
				for _, rendition in ipairs(variant.renditions) do
					if (placement.kind ~= "shelf" or (rendition.width_px <= 1024 and rendition.height_px <= 1024))
						and lineup:cached_media(rendition) then return variant.creative_version_id, rendition end
				end
			end
		end
	end
end

function Selection:candidates(store, key, context, apply_caps)
	local cards = {}
	if type(context) ~= "table" or self.lineup:counter_scope() ~= self.counters.scope then return cards end
	local child = context.child == true
	self:observe_child(child)
	if context.presentation_allowed ~= true then return cards end
	if context.age ~= nil and (type(context.age) ~= "number" or context.age < 0 or context.age % 1 ~= 0) then return cards end
	local now = clock.unix_ms()
	local document, tag, scope = self.lineup:selection_snapshot(store, now, context.offline == true)
	if not document or document.delivery ~= "ready" then return cards end
	local local_now = os.date("%Y-%m-%dT%H:%M:%S", math.floor(now / 1000))
	local date_key = local_now:sub(1, 10):gsub("-", "")
	local day = tonumber(date_key)
	local age = context.age or document.host_minimum_age
	if child then age = math.min(age, 17) end
	local placement
	for _, row in ipairs(document.placements) do
		if row.placement_key == key then placement = row; break end
	end
	if not placement then return cards end
	for _, entry in ipairs(placement.entries) do
		if age >= entry.minimum_age and M.in_window(entry.window, now, local_now) then
			local preferred = languages(context.language, entry.default_language)
			local text = find_text(entry.texts, preferred)
			local version, rendition
			if text then version, rendition = find_media(self.lineup, placement, entry.variants, preferred, context.orientation) end
			if version then
				local place_count_key, promo_count_key = counters.keys(key, entry.promotion_key)
				local card = { store = store, tag = tag, scope = scope, placement_key = key, kind = placement.kind,
					link_code = entry.link and entry.link.code,
					demo = entry.demo and entry.demo.url, minimum_age = entry.minimum_age, host_age = document.host_minimum_age,
					promotion_key = entry.promotion_key, promoted_game_key = entry.promoted_game_key, store_id = entry.store_id,
					creative_version_id = version, rendition = rendition, title = text.title, line = text.line,
					window = entry.window, tier = entry.tier, share = entry.share_percent, weight = entry.weight,
					placement_caps = placement.caps, caps = entry.caps, place_count_key = place_count_key, promo_count_key = promo_count_key }
				if not apply_caps or self.counters:allows(card, now, day) then cards[#cards + 1] = card end
			end
		end
	end
	return cards, now, day
end

function Selection:is_promotion_ready(store, key, context)
	local cards = self:candidates(store, key, context, true)
	local only_filler = #cards > 0
	for _, card in ipairs(cards) do
		if card.kind == "shelf" then return true end
		if card.tier ~= "filler" then
			if type(card.share) ~= "number" or card.share > 0 then return true end
			only_filler = false
		end
	end
	return only_filler
end

local function weighted(draw, group)
	local total = 0
	for _, card in ipairs(group) do total = total + card.weight end
	local slot = draw(total)
	for _, card in ipairs(group) do
		slot = slot - card.weight
		if slot <= 0 then return card end
	end
end

function Selection:promotion_lineup(store, key, context)
	local cards = self:candidates(store, key, context, true)
	if #cards == 0 or cards[1].kind == "shelf" then return cards end
	local slot, remaining, ordinary = self.draw(100), 100, false
	for _, tier in ipairs(TIERS) do
		local group = {}
		for _, card in ipairs(cards) do if card.tier == tier then group[#group + 1] = card end end
		if #group > 0 then
			ordinary = true
			local share = math.min(remaining, type(group[1].share) == "number" and group[1].share or remaining)
			if slot <= share then return {weighted(self.draw, group)} end
			slot, remaining = slot - share, remaining - share
		end
	end
	return ordinary and {} or {weighted(self.draw, cards)}
end

function Selection:can_play(card, context)
	if not card.demo or type(context) ~= "table" or context.presentation_allowed ~= true or context.child == true then return false end
	local age = context.age
	if age == nil then age = card.host_age end
	if type(age) ~= "number" or age % 1 ~= 0 or age < card.minimum_age then return false end
	local now = clock.unix_ms()
	-- The cached icon can stay offline for longer than Play.
	local tag, scope = self.lineup:shelf_identity(card.store, now, false)
	return tag == card.tag and scope == card.scope
		and M.in_window(card.window, now, os.date("%Y-%m-%dT%H:%M:%S", math.floor(now / 1000)))
end

function Selection:record(card, context, click)
	if type(card) ~= "table" then return nil end
	local eligible, now, day = self:candidates(card.store, card.placement_key, context, not click)
	for _, row in ipairs(eligible) do
		if row.scope == card.scope and row.tag == card.tag and row.promotion_key == card.promotion_key
			and row.creative_version_id == card.creative_version_id then
			local saved = self.counters:record(row, now, day, click)
			if click or saved then return row end
			return nil
		end
	end
end

return M
