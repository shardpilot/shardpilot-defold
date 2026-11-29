local sha256 = require "shardpilot.sha256"
local storage = require "shardpilot.storage"

local M = {}
local Counters = {}
Counters.__index = Counters
local RECORD, MAX_ROWS = "counters", 1024
local ROW_FIELDS = { day = true, today = true, total = true, shown = true, clicked = true }

function M.new(scope, disk_scope)
	return setmetatable({ scope = scope, disk_scope = disk_scope, memory = {}, session = {}, interstitials = 0 }, Counters)
end

function Counters:purge()
	if self.purge_owed then self.purge_owed = not storage.write_promotion_record(self.disk_scope, RECORD, false) end
end

function Counters:set_consent(granted, child)
	self.child = child
	if not granted or child then
		self.rows, self.granted, self.returning, self.purge_owed = nil, false, false, true
	else
		self.granted = true
	end
	self:purge()
end

function Counters:observe_child(child)
	if child and not self.child then self:set_consent(false, true) else self:purge() end
	self.child = child
end

function Counters:start_session()
	self.returned_in_memory = self.returned_in_memory or self.visited
	self.visited, self.memory, self.session, self.interstitials = false, {}, {}, 0
end

local function valid_row(row)
	if type(row) ~= "table" then return false end
	for field in pairs(row) do if not ROW_FIELDS[field] then return false end end
	for field in pairs(ROW_FIELDS) do
		local value = row[field]
		if type(value) ~= "number" or value < 0 or value > 9007199254740991 or value % 1 ~= 0 then return false end
	end
	return row.today <= row.total
end

function Counters:persist()
	return storage.write_promotion_record(self.disk_scope, RECORD, { scope = self.scope, rows = self.rows })
end

function Counters:begin()
	if not self.granted then return true end
	if self.purge_owed then return false end
	if self.rows then return true end
	local record = storage.load_promotion_record(self.disk_scope, RECORD)
	if not record then return false end
	if next(record) == nil or (type(record.scope) == "string" and record.scope ~= self.scope) then
		self.rows, self.returning = {}, false
		if self:persist() then return true end
		self.rows = nil
		return false
	end
	if record.scope ~= self.scope or type(record.rows) ~= "table" then return false end
	local count = 0
	for key, row in pairs(record.rows) do
		count = count + 1
		if count > MAX_ROWS or type(key) ~= "string" or #key ~= 64
			or not key:match("^[a-f0-9]+$") or not valid_row(row) then return false end
	end
	self.rows, self.returning = record.rows, true
	return true
end

local function count_today(row, day)
	return day <= row.day and row.today or 0
end

local function blank_row()
	return { day = 0, today = 0, total = 0, shown = 0, clicked = 0 }
end

function Counters:lookup(key, day)
	-- Pre-grant history still limits the running session after a grant.
	-- Only the separate granted rows are ever passed to storage.
	local saved = (self.rows and self.rows[key]) or blank_row()
	local memory = self.memory[key] or blank_row()
	return { today = count_today(saved, day) + count_today(memory, day), total = saved.total + memory.total,
		shown = math.max(saved.shown, memory.shown), clicked = math.max(saved.clicked, memory.clicked) }
end

local function below(value, cap) return type(cap) ~= "number" or value < cap end
local function elapsed(now, previous, interval) return previous == 0 or interval == 0 or now - previous >= interval end

function Counters:allows(card, now, day)
	if card.kind == "shelf" then return true end
	self.visited = true
	if not self:begin() or (not self.granted and card.kind == "interstitial" and self.interstitials > 0) then return false end
	local place = self:lookup(card.place_count_key, day)
	local promo = self:lookup(card.promo_count_key, day)
	local placement_caps, caps = card.placement_caps, card.caps
	return (not placement_caps.skip_first_session or self.returning or self.returned_in_memory)
		and below(self.session[card.place_count_key] or 0, placement_caps.per_session)
		and below(place.today, placement_caps.per_day) and below(promo.today, caps.per_day)
		and below(promo.total, caps.lifetime)
		and elapsed(now, place.shown, placement_caps.minimum_gap_minutes * 60000)
		and elapsed(now, promo.clicked, caps.rest_after_click_days * 86400000)
end

function Counters:record(card, now, day, click)
	if card.kind == "shelf" then return true end
	if click then
		if not self:begin() then return false end
	elseif not self:allows(card, now, day) then return false end
	local rows = self.granted and self.rows or self.memory
	local place, promo = card.place_count_key, card.promo_count_key
	if not rows[promo] or (not click and not rows[place]) then
		local needed = (rows[promo] and 0 or 1) + ((click or rows[place]) and 0 or 1)
		for _ in pairs(rows) do needed = needed + 1 end
		if needed > MAX_ROWS then return false end
	end
	rows[promo] = rows[promo] or blank_row()
	if click then
		rows[promo].clicked = math.max(rows[promo].clicked, now)
	else
		rows[place] = rows[place] or blank_row()
		for _, row in ipairs({rows[place], rows[promo]}) do
			row.today, row.day = count_today(row, day) + 1, math.max(row.day, day)
			row.total, row.shown = row.total + 1, math.max(row.shown, now)
		end
		self.session[place] = (self.session[place] or 0) + 1
		if card.kind == "interstitial" then self.interstitials = self.interstitials + 1 end
	end
	return not self.granted or self:persist()
end

function M.keys(placement, promotion)
	return sha256("place\31" .. placement), sha256("promo\31" .. promotion)
end

return M
