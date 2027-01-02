-- Route actual sample touches through a small in-memory GUI.
local store, play, shown
local row
local gui = {
	get_node = function() return {} end, new_texture = function() return true end,
	new_box_node = function(pos) local n = {pos = pos}; row = row or n; return n end,
	new_text_node = function(pos, text)
		local n = {pos = pos}
		if text == "Open" or text == "View" then store = n elseif text == "Play" then play = n end
		return n
	end,
	set_parent = function(node, parent) node.parent = parent end,
	set_color = function(node, color) node.color = color end,
	set_enabled = function(node, value) node.enabled = value end,
	is_enabled = function(node) return node.enabled ~= false end,
	set_position = function(node, pos) node.pos = pos end,
	pick_node = function(node, target) return node == target or node == row end,
}
local function noop() end
local function vector(x, y, z, w) return {x=x, y=y, z=z, w=w} end
local env = {hash = function(s) return s end, gui = setmetatable(gui, {__index = function() return noop end}),
	vmath = {vector3=vector, vector4=vector}, msg = {post=noop}, image = {}, require = noop, pairs = pairs}
local chunk = assert(loadfile("shardpilot/samples/more-games/more_games.gui_script", "t", env))
if setfenv then setfenv(chunk, env) end
chunk()
local host = {shelf = {play = function() shown = "play" end, click = function() shown = "store" end}}
env.init(host)
local item = host.view:add(1, "Game", "Line", {})
local function tap(target, expected)
	shown = nil
	assert(env.on_input(host, "touch", {pressed=true, x=target}) and shown == expected, "tap should open " .. expected)
end
tap(row, "store")
host.view:set_demo(item, true)
tap(row, "play")
tap(play, "play")
tap(store.parent, "store")
assert(play.parent ~= row and play.parent.color and play.parent.pos.y > store.parent.pos.y)
host.view:set_demo(item, false)
tap(row, "store")
assert(not gui.is_enabled(play.parent))
print("More Games sample: card tap, primary Play and secondary Open passed")
