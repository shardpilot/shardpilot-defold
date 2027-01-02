-- Promotions lineup fetch client: GETs the compiled lineup document for a
-- (workspace, app, environment, store) scope using the publishable key only,
-- with strong ETag revalidation and strict schema validation. Requests carry
-- no player, device, language, age, cookie, or counter fields.
local clock = require "shardpilot.clock"
local media = require "shardpilot.promotions_media"
local retry_after = require "shardpilot.retry_after"
local sdk_header = require "shardpilot.sdk_header"
local sha256 = require "shardpilot.sha256"
local storage = require "shardpilot.storage"
local utf8 = require "shardpilot.utf8"
local M = { MAX_BODY_BYTES = 65536, MAX_AGE_SECONDS = 300 }
local function set(words) local out = {}; for w in words:gmatch("%S+") do out[w] = true end; return out end
local STORES, DELIVERIES = set("app_store google_play"), set("ready off holdout")
local PLACEMENT_KINDS, TIERS = set("shelf native interstitial"), set("campaign normal filler")
local VARIANT_KINDS, ORIENTATIONS = set("icon image"), set("any portrait landscape")
local CONTENT_TYPES = set("image/png image/jpeg")
local ERROR_CODES = set("invalid_request invalid_credential scope_not_found rate_limited lineup_unavailable")
local LINEUP_KEYS = set("schema_version lineup_version store compiled_at max_age_seconds offline_limit_seconds host_minimum_age delivery_bases delivery resume_at placements")
local PLACEMENT_KEYS, PLACEMENT_CAPS_KEYS = set("placement_key kind caps entries"), set("per_session per_day minimum_gap_minutes skip_first_session")
local ENTRY_KEYS = set("promotion_key promoted_game_key store_id tier share_percent weight window caps countries minimum_age default_language texts variants")
local WINDOW_KEYS, PROMO_CAPS_KEYS = set("basis start end"), set("per_day lifetime rest_after_click_days")
local TEXT_KEYS, VARIANT_KEYS = set("language title line"), set("creative_version_id kind language orientation renditions")
local RENDITION_KEYS = set("width_px height_px bytes content_type sha256")
local ROUTE_PREFIX, SCOPE_SEP = "/promotions/v1/", "\31"
local SMVER_PAT = "^smver_" .. string.rep("[0-9a-f]", 8) .. "%-" .. string.rep("[0-9a-f]", 4)
	.. "%-7" .. string.rep("[0-9a-f]", 3) .. "%-[89ab]" .. string.rep("[0-9a-f]", 3) .. "%-" .. string.rep("[0-9a-f]", 12) .. "$"
local function trim_slash(v) return (v:gsub("/+$", "")) end
local function esc(v) return (v:gsub("[^%w%-%._~]", function(c) return string.format("%%%02X", c:byte()) end)) end
local function has_ctl(v) return v:find("[%z\1-\31\127]") ~= nil or v:find("\194[\128-\159]") ~= nil end
local function utf8_ok(v, lo, hi, no_ctl, non_blank)
	if type(v) ~= "string" then return false end
	local rep, n = utf8.repair(v)
	return rep == v and n >= lo and n <= hi and (not no_ctl or not has_ctl(v)) and (not non_blank or v:find("%S") ~= nil)
end
local function valid_key(v) return utf8_ok(v, 1, 128, true, true) end
local function valid_scope_key(v) return valid_key(v) and v ~= "." and v ~= ".." end
local function valid_lang(v)
	if type(v) ~= "string" or #v < 2 or #v > 35 then return false end
	local head = v:match("^[A-Za-z]+")
	if not head or #head < 2 or #head > 8 then return false end
	local i = #head + 1
	while i <= #v do
		if v:sub(i, i) ~= "-" then return false end
		local sub = v:match("^[A-Za-z0-9]+", i + 1)
		if not sub or #sub < 1 or #sub > 8 then return false end
		i = i + 1 + #sub
	end
	return true
end
local function valid_ts(v, utc)
	if type(v) ~= "string" then return false end
	local y, mo, d, h, mi, s = v:match(utc and "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$" or "^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)$")
	if not y then return false end
	y, mo, d, h, mi, s = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(s)
	if mo < 1 or mo > 12 or h > 23 or mi > 59 or s > 59 then return false end
	local leap = y % 4 == 0 and (y % 100 ~= 0 or y % 400 == 0)
	local days = { 31, leap and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
	return d >= 1 and d <= days[mo]
end
local function valid_base(v)
	if type(v) ~= "string" or #v < 10 or #v > 512 or v:sub(1, 8) ~= "https://" or v:sub(-1) ~= "/" or has_ctl(v) then return false end
	local rest = v:sub(9)
	local slash = rest:find("/", 1, true)
	return slash ~= nil and slash > 1 and not rest:sub(1, slash - 1):find("[/?#@%s]") and not rest:sub(slash):find("[?#%s]")
end
local function etag_digest(v)
	if type(v) ~= "string" then return nil end
	local rev, hex = v:match('^"g(%d+)%-([a-f0-9]+)"$')
	if rev and not (#rev > 1 and rev:sub(1, 1) == "0") and #hex == 64 then return hex end
end
function M.valid_etag(v) return etag_digest(v) ~= nil end
-- Checked shardpilot.experiment_facts.object first; it omits array item nodes
-- needed to verify nullable fields and container kinds inside lineup arrays.
-- This bounded walk records both while delegating value decoding to json.decode.
local function parse_json_object(body)
	if type(body) ~= "string" or body == "" or #body > M.MAX_BODY_BYTES or not json or type(json.decode) ~= "function" then return nil end
	local ok, decoded = pcall(json.decode, body)
	if not ok or type(decoded) ~= "table" then return nil end
	local pos, len = 1, #body
	local function ws() local _, stop = body:find("^[ \t\r\n]*", pos); pos = stop + 1 end
	local function quoted()
		local first = pos; assert(body:sub(pos, pos) == '"'); pos = pos + 1
		while pos <= len do
			local ch = body:sub(pos, pos); pos = pos + 1
			if ch == '"' then return body:sub(first, pos - 1) end
			if ch == "\\" then assert(pos <= len); pos = pos + 1 end
		end
		error("unterminated")
	end
	local walk
	walk = function(depth)
		assert(depth <= 16); ws()
		local first, ch, node = pos, body:sub(pos, pos), {}
		if ch == "{" or ch == "[" then
			local is_obj, close = ch == "{", ch == "{" and "}" or "]"
			node.kind = is_obj and "object" or "array"
			if is_obj then node.fields = {} else node.items = {} end
			pos = pos + 1; ws()
			if body:sub(pos, pos) ~= close then
				while true do
					local k
					if is_obj then k = json.decode(quoted()); assert(type(k) == "string" and node.fields[k] == nil); ws(); assert(body:sub(pos, pos) == ":"); pos = pos + 1 end
					local child = walk(depth + 1)
					if is_obj then node.fields[k] = child else node.items[#node.items + 1] = child end
					ws(); ch = body:sub(pos, pos); if ch == close then break end
					assert(ch == ","); pos = pos + 1; ws()
				end
			end
			pos = pos + 1
		elseif ch == '"' then node.kind = "string"; quoted()
		else
			local tok = body:match("^[^,%]} \t\r\n]+", pos)
			assert(tok and tok ~= ""); pos = pos + #tok
			node.kind = tok == "null" and "null" or ((tok == "true" or tok == "false") and "boolean" or "number")
		end
		node.raw = body:sub(first, pos - 1); return node
	end
	local parsed, root = pcall(walk, 0)
	if not parsed or root.kind ~= "object" then return nil end
	ws(); if pos <= len then return nil end
	return decoded, root
end
local function required_keys(node, allowed)
	if type(node) ~= "table" or node.kind ~= "object" then return false end
	for k in pairs(allowed) do if node.fields[k] == nil then return false end end
	return true
end
local function int_ok(node, v, lo, hi, nullable)
	if node.kind == "null" then return nullable == true end
	return node.kind == "number" and type(v) == "number" and v % 1 == 0
		and node.raw:match("^%d+$") ~= nil and not (#node.raw > 1 and node.raw:sub(1, 1) == "0") and v >= lo and v <= hi
end
local function str_in(node, v, allowed) return node.kind == "string" and allowed[v] == true end
local function ts_ok(node, v, utc, nullable)
	if node.kind == "null" then return nullable == true end
	return node.kind == "string" and valid_ts(v, utc)
end
local function valid_demo(value)
	if type(value) ~= "table" or type(value.url) ~= "string" or #value.url > 128 then return false end
	local base, code = value.url:match("^(https://[^/?#@\\%s]+/)([23456789abcdefghijkmnopqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ]+)$")
	return base and valid_base(base) and #code == 16
end
local function check_entry(e, en, allow_link)
	if not required_keys(en, ENTRY_KEYS) or (en.fields.demo and not valid_demo(e.demo)) then return false end
	local f = en.fields
	if f.link then
		local code = type(e.link) == "table" and e.link.code
		if not allow_link or type(code) ~= "string" or #code ~= 22 or not code:match("^[A-Za-z0-9_-]+[AQgw]$") then return false end
	end
	if not (f.promotion_key.kind == "string" and valid_key(e.promotion_key) and f.promoted_game_key.kind == "string" and valid_key(e.promoted_game_key)
		and f.store_id.kind == "string" and utf8_ok(e.store_id, 1, 255, true, true) and str_in(f.tier, e.tier, TIERS)
		and int_ok(f.share_percent, e.share_percent, 0, 100, true) and (e.tier ~= "filler" or f.share_percent.kind == "null")
		and int_ok(f.weight, e.weight, 1, 10, false) and int_ok(f.minimum_age, e.minimum_age, 0, 18, false)
		and f.default_language.kind == "string" and valid_lang(e.default_language)) then return false end
	local w, wn = e.window, f.window
	if not required_keys(wn, WINDOW_KEYS) or wn.fields.basis.kind ~= "string" or (w.basis ~= "utc" and w.basis ~= "local") then return false end
	local is_utc = w.basis == "utc"
	if not ts_ok(wn.fields.start, w.start, is_utc, true) or not ts_ok(wn.fields["end"], w["end"], is_utc, true)
		or (wn.fields.start.kind == "string" and wn.fields["end"].kind == "string" and w.start >= w["end"]) then return false end
	local c, cn = e.caps, f.caps
	if not required_keys(cn, PROMO_CAPS_KEYS) or not int_ok(cn.fields.per_day, c.per_day, 1, 2147483647, true)
		or not int_ok(cn.fields.lifetime, c.lifetime, 1, 2147483647, true) or not int_ok(cn.fields.rest_after_click_days, c.rest_after_click_days, 0, 365, false) then return false end
	local co, con = e.countries, f.countries
	if con.kind == "string" then if co ~= "*" then return false end
	elseif con.kind == "array" and #con.items >= 1 and #con.items <= 249 then
		local seen = {}
		for i = 1, #con.items do
			local code = co[i]
			if con.items[i].kind ~= "string" or type(code) ~= "string" or not code:match("^[A-Z][A-Z]$") or seen[code] then return false end
			seen[code] = true
		end
	else return false end
	local tn, seen_l = f.texts, {}
	if tn.kind ~= "array" or #tn.items < 1 or #tn.items > 16 then return false end
	for i = 1, #tn.items do
		local t, tnode = e.texts[i], tn.items[i]
		if not required_keys(tnode, TEXT_KEYS) or tnode.fields.language.kind ~= "string" or not valid_lang(t.language)
			or tnode.fields.title.kind ~= "string" or not utf8_ok(t.title, 1, 128, false, false)
			or tnode.fields.line.kind ~= "string" or not utf8_ok(t.line, 1, 256, false, false) then return false end
		local lk = t.language:lower(); if seen_l[lk] then return false end; seen_l[lk] = true
	end
	local vn, seen_v = f.variants, {}
	if vn.kind ~= "array" or #vn.items < 1 or #vn.items > 48 then return false end
	for i = 1, #vn.items do
		local v, vnode = e.variants[i], vn.items[i]
		if not required_keys(vnode, VARIANT_KEYS) or vnode.fields.creative_version_id.kind ~= "string" or type(v.creative_version_id) ~= "string" or not v.creative_version_id:match(SMVER_PAT)
			or not str_in(vnode.fields.kind, v.kind, VARIANT_KINDS) or vnode.fields.language.kind ~= "string" or not valid_lang(v.language)
			or not str_in(vnode.fields.orientation, v.orientation, ORIENTATIONS) then return false end
		local vk = v.kind .. SCOPE_SEP .. v.language:lower() .. SCOPE_SEP .. v.orientation
		if seen_v[vk] then return false end; seen_v[vk] = true
		local rn = vnode.fields.renditions
		if rn.kind ~= "array" or #rn.items < 1 or #rn.items > 8 then return false end
		for j = 1, #rn.items do
			local r, rnode = v.renditions[j], rn.items[j]
			if not required_keys(rnode, RENDITION_KEYS) or not int_ok(rnode.fields.width_px, r.width_px, 1, 16384, false)
				or not int_ok(rnode.fields.height_px, r.height_px, 1, 16384, false) or not int_ok(rnode.fields.bytes, r.bytes, 1, 2097152, false)
				or not str_in(rnode.fields.content_type, r.content_type, CONTENT_TYPES)
				or rnode.fields.sha256.kind ~= "string" or type(r.sha256) ~= "string" or #r.sha256 ~= 64 or not r.sha256:match("^[a-f0-9]+$") then return false end
		end
	end
	return true
end
function M.parse_lineup(body)
	local doc, root = parse_json_object(body)
	if not doc or not required_keys(root, LINEUP_KEYS) then return nil end
	local f = root.fields
	if not (int_ok(f.schema_version, doc.schema_version, 1, 1, false) and int_ok(f.lineup_version, doc.lineup_version, 0, 9007199254740991, false)
		and str_in(f.store, doc.store, STORES) and int_ok(f.max_age_seconds, doc.max_age_seconds, M.MAX_AGE_SECONDS, M.MAX_AGE_SECONDS, false)
		and int_ok(f.offline_limit_seconds, doc.offline_limit_seconds, 3600, 86400, false) and doc.offline_limit_seconds % 3600 == 0
		and int_ok(f.host_minimum_age, doc.host_minimum_age, 0, 18, false) and str_in(f.delivery, doc.delivery, DELIVERIES)
		and ts_ok(f.compiled_at, doc.compiled_at, true, true) and ts_ok(f.resume_at, doc.resume_at, true, true)) then return nil end
	local bn, seen_b = f.delivery_bases, {}
	if bn.kind ~= "array" or #bn.items > 8 then return nil end
	for i = 1, #bn.items do
		local b = doc.delivery_bases[i]
		if bn.items[i].kind ~= "string" or not valid_base(b) or seen_b[b] then return nil end
		seen_b[b] = true
	end
	local pn = f.placements
	if pn.kind ~= "array" or #pn.items > 20 then return nil end
	if doc.delivery == "ready" then
		if doc.lineup_version < 1 or f.compiled_at.kind ~= "string" or f.resume_at.kind ~= "null" or #bn.items < 1 then return nil end
	elseif doc.lineup_version ~= 0 or f.compiled_at.kind ~= "null" or #bn.items ~= 0 or #pn.items ~= 0
		or (doc.delivery == "off" and f.resume_at.kind ~= "null") or (doc.delivery == "holdout" and f.resume_at.kind ~= "string") then return nil end
	local seen_p = {}
	for i = 1, #pn.items do
		local p, pnode = doc.placements[i], pn.items[i]
		if not required_keys(pnode, PLACEMENT_KEYS) or pnode.fields.placement_key.kind ~= "string" or not valid_key(p.placement_key)
			or seen_p[p.placement_key] or not str_in(pnode.fields.kind, p.kind, PLACEMENT_KINDS) then return nil end
		seen_p[p.placement_key] = true
		local pc, pcn = p.caps, pnode.fields.caps
		if not required_keys(pcn, PLACEMENT_CAPS_KEYS) or not int_ok(pcn.fields.per_session, pc.per_session, 1, 2147483647, true)
			or not int_ok(pcn.fields.per_day, pc.per_day, 1, 2147483647, true) or not int_ok(pcn.fields.minimum_gap_minutes, pc.minimum_gap_minutes, 0, 1440, false)
			or pcn.fields.skip_first_session.kind ~= "boolean" then return nil end
		local en, seen_pr, tier_sh = pnode.fields.entries, {}, {}
		if en.kind ~= "array" or #en.items > 16 then return nil end
		for j = 1, #en.items do
			local e, enode = p.entries[j], en.items[j]
			if not check_entry(e, enode, doc.store == "google_play" and p.kind == "shelf") or seen_pr[e.promotion_key] then return nil end
			seen_pr[e.promotion_key] = true
			local st = enode.fields.share_percent.kind == "null" and "null" or tostring(e.share_percent)
			if tier_sh[e.tier] ~= nil and tier_sh[e.tier] ~= st then return nil end
			tier_sh[e.tier] = st
		end
	end
	return doc
end
function M.parse_error(body)
	local doc, root = parse_json_object(body)
	if not doc or not root.fields.code or root.fields.code.kind ~= "string" then return nil end
	for k in pairs(root.fields) do if k ~= "code" then return nil end end
	return ERROR_CODES[doc.code] and doc.code or nil
end
function M.build_url(base_url, workspace_key, app_key, environment_key, store, app_version, placements)
	if type(base_url) ~= "string" or not valid_base(trim_slash(base_url) .. "/") then return nil, "invalid_base_url" end
	if not valid_scope_key(workspace_key) or not valid_scope_key(app_key) or not valid_scope_key(environment_key) then return nil, "invalid_scope" end
	if not STORES[store] then return nil, "invalid_store" end
	if not utf8_ok(app_version, 1, 128, true, true) then return nil, "invalid_app_version" end
	local plist = placements == nil and {} or placements
	if type(plist) ~= "table" then return nil, "invalid_placements" end
	local count, seen = 0, {}
	for k in pairs(plist) do if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return nil, "invalid_placements" end; count = count + 1 end
	if count > 20 or count ~= #plist then return nil, "invalid_placements" end
	local q = { "store=" .. esc(store), "app_version=" .. esc(app_version) }
	for i = 1, #plist do
		local p = plist[i]; if not valid_key(p) or seen[p] then return nil, "invalid_placements" end
		seen[p] = true; q[#q + 1] = "placement=" .. esc(p)
	end
	return trim_slash(base_url) .. ROUTE_PREFIX .. esc(workspace_key) .. "/" .. esc(app_key) .. "/" .. esc(environment_key) .. "/lineup?" .. table.concat(q, "&")
end
function M.build_scope(base_url, ws, app, env, store, key)
	return esc(ws or "") .. SCOPE_SEP .. esc(app or "") .. SCOPE_SEP .. esc(env or "") .. SCOPE_SEP .. esc(store or "") .. SCOPE_SEP .. trim_slash(base_url or "") .. SCOPE_SEP .. esc(key or "")
end
local function within_offline(cur, now_ms)
	if type(cur) ~= "table" or type(cur.lineup) ~= "table" then return false end
	local age = now_ms - (cur.fetched_at_ms or 0)
	return age >= 0 and age <= (cur.lineup.offline_limit_seconds or 0) * 1000
end
local function serve_cached(cur, err, now_ms, status)
	if within_offline(cur, now_ms) then return { ok = true, from_cache = true, error = err, status = status, lineup = cur.lineup, etag = cur.etag } end
	return { ok = false, from_cache = false, error = err, status = status }
end
function M.apply(current, response, now_ms, closed, expected_store)
	local status = type(response) == "table" and response.status or 0
	local body = type(response) == "table" and response.response or ""
	local headers = type(response) == "table" and type(response.headers) == "table" and response.headers or nil
	local raw_tag, servable = headers and (headers["etag"] or headers["ETag"]) or nil, not closed and current or nil
	if status == 200 then
		local digest = etag_digest(raw_tag)
		local lineup = digest and M.parse_lineup(body)
		if lineup and (expected_store == nil or lineup.store == expected_store) and sha256(body) == digest then
			return { ok = true, from_cache = false, status = 200, lineup = lineup, etag = raw_tag }, { lineup = lineup, body = body, etag = raw_tag, fetched_at_ms = now_ms }, true, false
		end
		return serve_cached(servable, "malformed_response", now_ms, 200), nil, false, false
	end
	if status == 304 then
		if closed or not M.valid_etag(raw_tag) or (body ~= nil and body ~= "") or type(current) ~= "table" or type(current.lineup) ~= "table"
			or current.etag ~= raw_tag or (expected_store ~= nil and current.lineup.store ~= expected_store) then
			return serve_cached(nil, "malformed_304", now_ms, 304), nil, false, false
		end
		return { ok = true, from_cache = true, status = 304, lineup = current.lineup, etag = raw_tag }, { lineup = current.lineup, body = current.body, etag = raw_tag, fetched_at_ms = now_ms }, true, false
	end
	local code = M.parse_error(body)
	if status == 401 or status == 403 then return { ok = false, from_cache = false, error = code or "invalid_credential", status = status }, nil, true, true end
	if status == 404 then return { ok = false, from_cache = false, error = code or "scope_not_found", status = 404 }, nil, true, true end
	if status == 400 or (status >= 300 and status < 429) or (status > 429 and status < 500) then
		return { ok = false, from_cache = false, error = code or ("http_" .. tostring(status)), status = status }, nil, true, true
	end
	local err = code or (status == 429 and "rate_limited") or (status == 503 and "lineup_unavailable") or ("http_" .. tostring(status))
	return serve_cached(servable, err, now_ms, status), nil, false, false
end
local Client = {}
Client.__index = Client
local function copy_lineup(value)
	if type(value) ~= "table" then return value end
	local out = {}
	for key, item in pairs(value) do out[key] = copy_lineup(item) end
	return out
end

local function scope_keys(cfg)
	return cfg.workspace_key or cfg.workspace_id, cfg.app_key or cfg.app_id, cfg.environment_key or cfg.environment_id
end

local function scope_for(cfg, store)
	local ws, app, env = scope_keys(cfg)
	if cfg.promotions_enabled ~= true or type(cfg.app_url) ~= "string" or type(cfg.publishable_key) ~= "string"
		or type(ws) ~= "string" or type(app) ~= "string" or type(env) ~= "string" or type(store) ~= "string" then return nil end
	return M.build_scope(cfg.app_url, ws, app, env, store, cfg.publishable_key)
end

local LINEUP_RECORD = "lineup"
local function restore_lineup(disk_scope, fingerprint, store)
	local record = storage.load_promotion_record(disk_scope, LINEUP_RECORD)
	if not record or next(record) == nil then return nil end
	if record.scope == fingerprint and type(record.fetched_at_ms) == "number"
		and record.fetched_at_ms >= 0 and record.fetched_at_ms < math.huge then
		local _, snap = M.apply(nil, {status = 200, response = record.body, headers = {etag = record.etag}}, record.fetched_at_ms, false, store)
		if snap then return snap end
	end
	storage.write_promotion_record(disk_scope, LINEUP_RECORD, false)
end

function M.new(config)
	local lineup = setmetatable({ config = config or {}, torn_down = false, fetch_seq = 0, settled_seq = 0,
		scope_epoch = 0, scope = nil, snapshot = nil, closed_scope = false, paced_until_ms = 0, paced_error = nil }, Client)
	clock.follow(lineup)
	return lineup
end
-- The device clock was set back (clock.follow).
function Client:shift_times(back) self.paced_until_ms = self.paced_until_ms - back end
function Client:close() self.torn_down, self.snapshot = true, nil end
function Client:reset_scope(discard)
	if discard and self.disk_scope then storage.write_promotion_record(self.disk_scope, LINEUP_RECORD, false) end
	self.scope_epoch = self.scope_epoch + 1
	self.scope, self.snapshot, self.closed_scope, self.paced_until_ms, self.paced_error = nil, nil, false, 0, nil
end
function Client:scope_is_live()
	if self.torn_down or not self.scope then return false end
	if self.scope == scope_for(self.config, self.store_override or self.config.store) then return true end
	self:reset_scope(true)
	return false
end
function Client:current(now_ms)
	if not self:scope_is_live() or self.closed_scope or not within_offline(self.snapshot, now_ms or clock.unix_ms()) then return nil end
	return copy_lineup(self.snapshot.lineup)
end
local function refresh_due(snap, now_ms, grace_ms)
	return now_ms - snap.fetched_at_ms >= M.MAX_AGE_SECONDS * 1000 + (grace_ms or 0)
		or (type(snap.lineup.resume_at) == "string" and clock.utc_second(clock.server_ms(now_ms)) >= snap.lineup.resume_at)
end
function Client:needs_refresh(now_ms)
	now_ms = now_ms or clock.unix_ms()
	return not self:scope_is_live() or not within_offline(self.snapshot, now_ms) or refresh_due(self.snapshot, now_ms)
end
local function selection_source(client, store, now_ms, offline, displayed_tag)
	if not client:scope_is_live() or client.closed_scope then return nil end
	now_ms = now_ms or clock.unix_ms()
	local snap = client.snapshot
	if within_offline(snap, now_ms) and snap.lineup.store == store
		-- Only an already displayed shelf may outlast the refresh boundary.
		and (offline or not refresh_due(snap, now_ms, displayed_tag and displayed_tag == snap.etag and 60000)) then return snap end
end
function Client:selection_snapshot(store, now_ms, offline)
	local snap = selection_source(self, store, now_ms, offline)
	if snap then return copy_lineup(snap.lineup), snap.etag, self.fingerprint end
end
function Client:shelf_identity(store, now_ms, offline, displayed_tag)
	local snap = selection_source(self, store, now_ms, offline, displayed_tag)
	if snap and snap.lineup.delivery == "ready" then return snap.etag, self.fingerprint end
end
function Client:counter_scope(include_disabled)
	local cfg = self.config
	local ws, app, env = scope_keys(cfg)
	if not self.torn_down and (include_disabled or cfg.promotions_enabled == true) and type(cfg.app_url) == "string"
		and valid_base(trim_slash(cfg.app_url) .. "/") and valid_scope_key(ws) and valid_scope_key(app) and valid_scope_key(env) then
		-- Caps follow the same host across its stores and credential rotations.
		return sha256(M.build_scope(cfg.app_url, ws, app, env)), { workspace_id = ws, app_id = app }
	end
end
local function authorized_file(snap, requested)
	if type(requested) ~= "table" or not within_offline(snap, clock.unix_ms()) or snap.lineup.delivery ~= "ready" then return nil end
	for _, placement in ipairs(snap.lineup.placements) do
		for _, entry in ipairs(placement.entries) do
			for _, variant in ipairs(entry.variants) do
				for _, file in ipairs(variant.renditions) do
					if file.sha256 == requested.sha256 and file.bytes == requested.bytes then return file end
				end
			end
		end
	end
end
function Client:cached_media(requested)
	local file = self:scope_is_live() and authorized_file(self.snapshot, requested)
	if file then return media.get(file) end
end
function Client:prefetch(requested, callback)
	local file = self:scope_is_live() and authorized_file(self.snapshot, requested)
	if not file or type(callback) ~= "function" then return false end
	local expected, epoch = self.snapshot, self.scope_epoch
	return media.fetch(expected.lineup.delivery_bases, file, self.config.http_timeout_seconds or 2, function()
		return self:scope_is_live() and self.scope_epoch == epoch and within_offline(self.snapshot, clock.unix_ms())
			and self.snapshot.body == expected.body
	end, callback)
end
function Client:fetch(options, callback)
	if self.torn_down then return false, "closed" end
	self:scope_is_live()
	if type(options) == "function" then callback, options = options, nil end
	options = options or {}
	local function finish(res)
		if not self.torn_down and type(callback) == "function" then
			res.lineup = copy_lineup(res.lineup)
			pcall(callback, res)
		end
	end
	local cfg = self.config
	if cfg.promotions_enabled ~= true then finish({ ok = false, from_cache = false, error = "promotions_disabled" }); return false, "promotions_disabled" end
	if type(cfg.publishable_key) ~= "string" or cfg.publishable_key == "" then finish({ ok = false, from_cache = false, error = "invalid_credential" }); return false, "invalid_credential" end
	local ws, app, env = scope_keys(cfg)
	local store, ver = options.store or cfg.store, options.app_version or cfg.app_version
	local url, url_err = M.build_url(cfg.app_url, ws, app, env, store, ver, options.placements ~= nil and options.placements or cfg.placements)
	if not url then finish({ ok = false, from_cache = false, error = url_err }); return false, url_err end
	local scope = scope_for(cfg, store)
	if self.scope ~= scope then
		self:reset_scope(self.scope ~= nil)
		self.scope, self.fingerprint = scope, sha256(scope)
		self.disk_scope = {workspace_id = ws, app_id = app}
		self.snapshot = restore_lineup(self.disk_scope, self.fingerprint, store)
	end
	self.store_override = options.store
	local now_ms = clock.unix_ms()
	if options.if_stale and not self:needs_refresh(now_ms) then
		finish(serve_cached(self.snapshot, nil, now_ms))
		return true
	end
	if self.paced_until_ms > now_ms then finish(serve_cached(not self.closed_scope and self.snapshot or nil, self.paced_error, now_ms)); return false, self.paced_error end
	if not http or not http.request then finish(serve_cached(not self.closed_scope and self.snapshot or nil, "http_unavailable", now_ms)); return false, "http_unavailable" end
	self.fetch_seq = self.fetch_seq + 1
	local seq, epoch, sent = self.fetch_seq, self.scope_epoch, self.snapshot
	local headers = { ["Authorization"] = "Bearer " .. cfg.publishable_key, [sdk_header.NAME] = sdk_header.VALUE }
	if sent and M.valid_etag(sent.etag) then headers["If-None-Match"] = sent.etag end
	http.request(url, "GET", function(_, _, response)
		if not self:scope_is_live() or self.scope ~= scope or self.scope_epoch ~= epoch or seq <= self.settled_seq then return end
		local t = clock.unix_ms()
		local live = self.snapshot
		if type(response) == "table" and response.status == 304 and (not sent or not live or live.etag ~= sent.etag or live.body ~= sent.body) then live = nil end
		local res, snap, auth, close_scope = M.apply(live, response, t, self.closed_scope, store)
		if not self:scope_is_live() or self.scope ~= scope or self.scope_epoch ~= epoch or seq <= self.settled_seq then return end
		if type(response) == "table" and (response.status == 429 or (response.status or 0) >= 500) then
			local sec = retry_after.seconds(response)
			if sec and sec > 0 and t + sec * 1000 > self.paced_until_ms then self.paced_until_ms, self.paced_error = t + sec * 1000, res.error end
		end
		if auth then
			self.settled_seq = seq
			self.closed_scope, self.snapshot = close_scope, snap
			local record = snap and {scope = self.fingerprint, etag = snap.etag, body = snap.body, fetched_at_ms = snap.fetched_at_ms}
			if not record or not storage.write_promotion_record(self.disk_scope, LINEUP_RECORD, record) then
				storage.write_promotion_record(self.disk_scope, LINEUP_RECORD, false)
			end
		end
		finish(res)
	end, headers, nil, { timeout = cfg.http_timeout_seconds or 2, ignore_cache = true })
	return true
end
return M
