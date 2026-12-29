local M = {}

local map = {
	android = "android", ios = "ios", iphone = "ios", ipad = "ios", ipados = "ios", ["iphone os"] = "ios",
	windows = "windows", win32 = "windows", win64 = "windows",
	macos = "macos", mac = "macos", macosx = "macos", darwin = "macos", osx = "macos",
	linux = "linux", html5 = "web", web = "web",
}

local version_prefixes = {
	android = { "android os ", "android " },
	ios = { "iphone os ", "ipados ", "ios ", "version " },
	macos = { "mac os x ", "macos ", "version " },
	windows = { "windows " },
}

local function trim_ascii(value)
	if type(value) ~= "string" then return nil end
	local trimmed = value:match("^[ \t\n\v\f\r]*(.-)[ \t\n\v\f\r]*$")
	return trimmed ~= "" and trimmed or nil
end

local function clean_model_part(value)
	local trimmed = trim_ascii(value)
	if not trimmed or trimmed:lower() == "unknown" then return nil end
	for i = 1, #trimmed do
		local b = trimmed:byte(i)
		if b < 0x20 or b == 0x7F then return nil end
	end
	return trimmed
end

function M.normalize_os_name(raw)
	local trimmed = trim_ascii(raw)
	return trimmed and map[trimmed:lower()] or nil
end

function M.normalize_os_version(os_name, raw)
	local prefixes = version_prefixes[os_name]
	local text = prefixes and trim_ascii(raw) or nil
	if not text then return nil end
	local lower = text:lower()
	for i = 1, #prefixes do
		local p = prefixes[i]
		if lower:sub(1, #p) == p then
			text = trim_ascii(text:sub(#p + 1))
			break
		end
	end
	local major = text and text:match("^(%d+)")
	if not major then return nil end
	local parts, pos = { major }, #major + 1
	for _ = 1, (os_name == "windows" and 1 or 2) do
		local seg = text:match("^%.(%d+)", pos)
		if not seg then break end
		parts[#parts + 1], pos = seg, pos + 1 + #seg
	end
	local tail = text:sub(pos)
	if tail ~= "" then
		local win_build = os_name == "windows" and (tail:match("^%.%d+$") or tail:match("^%.%d+[ \t\n\v\f\r/(,;]")
			or tail:match("^%.%d+%.%d+$") or tail:match("^%.%d+%.%d+[ \t\n\v\f\r/(,;]"))
		if not win_build and not tail:sub(1, 1):match("^[ \t\n\v\f\r/(,;]$") then return nil end
	end
	return table.concat(parts, ".")
end

function M.normalize_device_model(os_name, manufacturer, model)
	if os_name ~= "android" and os_name ~= "ios" then return nil end
	local dev = clean_model_part(model)
	if not dev then return nil end
	local combined = dev
	if os_name == "android" then
		local maker = clean_model_part(manufacturer)
		if maker then
			local dl, ml = dev:lower(), maker:lower()
			local same = dl:sub(1, #ml) == ml and (#dl == #ml or dl:sub(#ml + 1, #ml + 1):match("^[ \t]$") ~= nil)
			if not same then combined = maker .. " " .. dev end
		end
	end
	if #combined <= 64 then return combined end
	local cut = 64
	while cut > 0 do
		local b = combined:byte(cut + 1)
		if not b or b < 128 or b >= 192 then break end
		cut = cut - 1
	end
	return trim_ascii(combined:sub(1, cut))
end

-- The runtime's platform, one of the twelve the services accept. The table maps
-- the engine's documented system names; a runtime it does not know, or no sys
-- info at all, is "other", never nil or empty.
function M.detect()
	if not sys or not sys.get_sys_info then return "other" end
	local ok, info = pcall(sys.get_sys_info, { ignore_secure = true })
	if not ok or type(info) ~= "table" then return "other" end
	return map[tostring(info.system_name or info.system or ""):lower()] or "other"
end

function M.device_details()
	if not sys or not sys.get_sys_info then return nil end
	local ok, info = pcall(sys.get_sys_info, { ignore_secure = true })
	if not ok or type(info) ~= "table" then return nil end
	local os_name = M.normalize_os_name(info.system_name or info.system)
	if not os_name then return nil end
	return {
		os_name = os_name,
		os_version = M.normalize_os_version(os_name, info.system_version),
		device_model = M.normalize_device_model(os_name, info.manufacturer, info.device_model),
	}
end

return M
