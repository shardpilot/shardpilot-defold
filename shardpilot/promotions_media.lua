local sha256 = require "shardpilot.sha256"
local storage = require "shardpilot.storage"

local M = {}
local INDEX = "media-index"
local MEDIA_BYTES = 30000000 - 65536 -- Reserve space for the lineup body.
local MAX_FILES, MAX_FILE_BYTES, CHUNK_BYTES = 256, 2097152, 262144

local function valid_file(file)
	return type(file) == "table" and type(file.sha256) == "string" and #file.sha256 == 64
		and file.sha256:match("^[0-9a-f]+$") ~= nil and type(file.bytes) == "number"
		and file.bytes >= 1 and file.bytes <= MAX_FILE_BYTES and file.bytes % 1 == 0
end

local function verified(file, body)
	return type(body) == "string" and #body == file.bytes and sha256(body) == file.sha256
end

local function load_index()
	local record = storage.load_promotion_record(nil, INDEX)
	if not record then return nil end
	if next(record) == nil then return {}, 0 end
	local files, seen, total = record.files, {}, 0
	if type(files) ~= "table" or #files > MAX_FILES then return nil end
	for i, file in pairs(files) do
		if type(i) ~= "number" or i % 1 ~= 0 or i < 1 or i > #files or not valid_file(file)
			or seen[file.sha256] or (file.pending ~= nil and type(file.pending) ~= "boolean") then return nil end
		seen[file.sha256] = true
		total = total + file.bytes
	end
	for i = 1, #files do if files[i] == nil then return nil end end
	if total <= MEDIA_BYTES then return files, total end
end

local function chunk_name(file, part)
	return file.sha256 .. "-" .. part
end

local function save_index(files)
	return storage.write_promotion_record(nil, INDEX, { files = files })
end

local function remove_file(files, i)
	local file = files[i]
	for part = 1, math.ceil(file.bytes / CHUNK_BYTES) do
		if not storage.write_promotion_record(nil, chunk_name(file, part), false) then return false end
	end
	table.remove(files, i)
	return true
end

function M.get(file)
	if not valid_file(file) then return nil end
	local files = load_index() or {}
	for i, entry in ipairs(files) do
		if entry.sha256 == file.sha256 and entry.bytes == file.bytes and not entry.pending then
			local pieces = {}
			for part = 1, math.ceil(file.bytes / CHUNK_BYTES) do
				local record = storage.load_promotion_record(nil, chunk_name(file, part))
				local expected = math.min(CHUNK_BYTES, file.bytes - (part - 1) * CHUNK_BYTES)
				if not record or type(record.body) ~= "string" or #record.body ~= expected then return nil end
				pieces[part] = record.body
			end
			local body = table.concat(pieces)
			if not verified(file, body) then return nil end
			if i ~= #files then
				table.insert(files, table.remove(files, i))
				save_index(files)
			end
			return body
		end
	end
end

local function store(file, body)
	local files, total = load_index()
	if not files then return end
	for i = #files, 1, -1 do
		local entry = files[i]
		if entry.pending or entry.sha256 == file.sha256 then
			if not remove_file(files, i) then return end
			total = total - entry.bytes
		end
	end
	while total + file.bytes > MEDIA_BYTES or #files >= MAX_FILES do
		local bytes = files[1].bytes
		if not remove_file(files, 1) then return end
		total = total - bytes
	end
	-- Reserve the bytes before writing any chunks. A restart can reclaim an
	-- unfinished reservation without ever making those chunks readable.
	local entry = { sha256 = file.sha256, bytes = file.bytes, pending = true }
	files[#files + 1] = entry
	if not save_index(files) then return end
	for part = 1, math.ceil(file.bytes / CHUNK_BYTES) do
		local offset = (part - 1) * CHUNK_BYTES
		local record = { body = body:sub(offset + 1, offset + CHUNK_BYTES) }
		if not storage.write_promotion_record(nil, chunk_name(file, part), record) then return end
	end
	entry.pending = nil
	save_index(files)
end

-- The lineup client supplies bases from its current authenticated document.
function M.fetch(bases, file, timeout, live, callback)
	if not valid_file(file) or not live() then return false end
	local cached = M.get(file)
	if cached then pcall(callback, cached); return true end
	-- Browser HTTP follows redirects before Lua can enforce the base list.
	if html5 or not http or type(http.request) ~= "function" then return false end
	local function try_base(i)
		if not live() then return end
		local base = bases[i]
		if not base then pcall(callback, nil); return end
		local settled = false
		local function finish(_, _, response)
			if settled or not live() then return end
			settled = true
			if type(response) == "table" and response.status == 200 and verified(file, response.response) then
				store(file, response.response)
				pcall(callback, response.response)
			else
				try_base(i + 1)
			end
		end
		if not pcall(http.request, base .. file.sha256, "GET", finish, {}, nil, { timeout = timeout, ignore_cache = true }) then finish() end
	end
	try_base(1)
	return true
end

return M
