local clock = require "shardpilot.clock"
local selection = require "shardpilot.promotions_selection"

local M = {}
local Shelf = {}
Shelf.__index = Shelf
local PNG_SIGNATURE = "\137PNG\13\10\26\10"

local function be16(bytes, offset)
	local a, b = bytes:byte(offset, offset + 1)
	return a * 256 + b
end

local function be32(bytes, offset)
	return be16(bytes, offset) * 65536 + be16(bytes, offset + 2)
end

local function jpeg_matches(bytes, width, height)
	if #bytes < 4 or bytes:sub(1, 2) ~= "\255\216" then return false end
	local offset, frame = 3, false
	while offset <= #bytes do
		if bytes:byte(offset) ~= 255 then return false end
		repeat offset = offset + 1 until bytes:byte(offset) ~= 255
		local marker = bytes:byte(offset)
		offset = offset + 1
		if not marker or marker <= 1 or (marker >= 208 and marker <= 217) or #bytes - offset < 1 then return false end
		local length = be16(bytes, offset)
		if length < 2 or length > #bytes - offset + 1 then return false end
		if marker == 218 then return frame and length >= 6 end
		if marker >= 192 and marker <= 207 and marker ~= 196 and marker ~= 200 and marker ~= 204 then
			if marker > 194 or frame or length < 8 then return false end
			local components = bytes:byte(offset + 7)
			if components == 0 or length ~= 8 + 3 * components
				or be16(bytes, offset + 3) ~= height or be16(bytes, offset + 5) ~= width then return false end
			frame = true
		end
		offset = offset + length
	end
	return false
end

function M.decode_icon(bytes, rendition, decode)
	if type(bytes) ~= "string" or type(rendition) ~= "table" or #bytes ~= rendition.bytes
		or type(decode) ~= "function" then return nil end
	local width, height = rendition.width_px, rendition.height_px
	if type(width) ~= "number" or width < 1 or width > 1024 or width % 1 ~= 0
		or type(height) ~= "number" or height < 1 or height > 1024 or height % 1 ~= 0 then return nil end
	local matches
	if rendition.content_type == "image/png" then
		matches = #bytes >= 33 and bytes:sub(1, 8) == PNG_SIGNATURE and be32(bytes, 9) == 13
			and bytes:sub(13, 16) == "IHDR" and be32(bytes, 17) == width and be32(bytes, 21) == height
	elseif rendition.content_type == "image/jpeg" then
		matches = jpeg_matches(bytes, width, height)
	end
	if not matches then return nil end
	local ok, decoded = pcall(decode, bytes)
	if ok and type(decoded) == "table" and decoded.width == width and decoded.height == height
		and type(decoded.buffer) == "string" then return decoded end
end

function M.new(selector, actions, renderer)
	return setmetatable({ selection = selector, actions = actions, renderer = renderer, visible = {} }, Shelf)
end

function Shelf:remove(slot)
	local item = self.visible[slot]
	if not item then return end
	self.visible[slot] = nil
	self.renderer:remove(item.node)
	self.actions:report_promotion_closed(item.handle)
end

function Shelf:dismiss()
	if not self.store then return false end
	self.store = nil
	for slot in pairs(self.visible) do self:remove(slot) end
	self.renderer:set_open(false)
	return true
end

function Shelf:show(store, placement, context)
	if self.store == store and self.placement == placement and self:update(context) then return true end
	self:dismiss()
	if not self.actions.live() or type(context) ~= "table" then return false end
	if context.child == true then self.selection:observe_child(true) end
	if context.presentation_allowed ~= true then return false end
	local cards = self.selection:promotion_lineup(store, placement, context)
	local first = cards[1]
	if not first or first.kind ~= "shelf" then return false end
	self.store, self.placement, self.tag, self.scope = store, placement, first.tag, first.scope
	self.age, self.child, self.language = context.age, context.child == true, context.language
	self.renderer:set_open(true)
	local slot = 1
	for _, card in ipairs(cards) do
		if slot > self.renderer.max_cards then break end
		local bytes = self.selection.lineup:cached_media(card.rendition)
		local icon = M.decode_icon(bytes, card.rendition, self.renderer.decode)
		local node = icon and self.renderer:add(slot, card.title, card.line, icon)
		if node then
			local handle = self.actions:bind(card, nil, true)
			if self.actions:report_promotion_shown(handle, context) then
				self.visible[slot] = { node = node, handle = handle, window = card.window }
				self:update_demo(self.visible[slot], context)
				slot = slot + 1
			else
				self.renderer:remove(node)
			end
		end
	end
	if slot == 1 then self:dismiss(); return false end
	return true
end

function Shelf:update_demo(item, context)
	if not self.renderer.set_demo then return end
	local available = self.actions:has_promotion_demo(item.handle, context)
	if available ~= item.play then
		item.play = available
		self.renderer:set_demo(item.node, available)
	end
end

function Shelf:update(context)
	if not self.store then return false end
	if self.actions.live() and type(context) == "table" and context.child == true and not self.child then
		self.selection:observe_child(true)
	end
	if not self.actions.live() or type(context) ~= "table" or context.presentation_allowed ~= true
		or context.age ~= self.age or (context.child == true) ~= self.child or context.language ~= self.language then
		self:dismiss()
		return false
	end
	local now = clock.unix_ms()
	local tag, scope = self.selection.lineup:shelf_identity(self.store, now, context.offline == true, self.tag)
	if tag ~= self.tag or scope ~= self.scope then self:dismiss(); return false end
	local local_now = os.date("%Y-%m-%dT%H:%M:%S", math.floor(now / 1000))
	for slot, item in pairs(self.visible) do
		if not selection.in_window(item.window, now, local_now) then self:remove(slot)
		else self:update_demo(item, context) end
	end
	if next(self.visible) == nil then self:dismiss(); return false end
	return true
end

function Shelf:play(slot, context)
	if not self:update(context) or not self.visible[slot] then return false end
	return self.actions:open_promotion_demo(self.visible[slot].handle, context)
end

function Shelf:click(slot, context)
	if not self:update(context) or not self.visible[slot] then return false end
	return self.actions:open_promotion_store(self.visible[slot].handle, context)
end

return M
