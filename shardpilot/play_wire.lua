-- Keep the raw Play response out of the retry record. Only the ShardPilot
-- token, coarse state, the names of known keys and ordered Play server
-- timestamps leave this module.
local facts = require "shardpilot.experiment_facts"
local utf8 = require "shardpilot.utf8"
local clock = require "shardpilot.clock"

local M = {}

function M.reference(s)
	return type(s) == "string" and #s <= 128 and s:match("^[A-Za-z0-9][A-Za-z0-9._%-]*$") ~= nil
end

function M.label(s)
	if type(s) ~= "string" or #s > 128 or s:find("^%s") or s:find("%s$")
		or s:find("[%z\r\n]") or utf8.repair(s) ~= s then return "" end
	return s
end

function M.uuid(s)
	return type(s) == "string" and #s == 36 and s:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x+$")
		and s ~= "00000000-0000-0000-0000-000000000000"
end

local function exact(body, count)
	if type(body) ~= "string" or #body > 8192 then return end
	local v, fields = facts.object(body)
	if not v then return end
	for _ in pairs(fields) do count = count - 1 end
	if count == 0 then return v, fields end
end

function M.disabled(body)
	local v = exact(body, 1)
	return v and v.error == "attribution_not_enabled"
end

function M.accepted(body, first)
	local v = exact(body, 2)
	return v and v.accepted == true and v.first_open_id == first
end

-- Preserve 64-bit counters exactly even with double-only Lua numbers.
function M.receipt(body, granted)
	local v, fields = exact(body, granted and 5 or 6)
	if not v or v.decision ~= (granted and "granted" or "denied")
		or not M.uuid(v.authorization_id) or type(v.replayed) ~= "boolean"
		or (not granted and v.purge_status ~= "completed") then return end
	local seq = facts.integer(fields.decision_seq, 1)
	local graph = facts.integer(fields.graph_version, 0)
	if not seq or not graph then return end
	return '{"authorization_id":' .. json.encode(v.authorization_id)
		.. ',"decision_seq":' .. seq .. ',"graph_version":' .. graph .. '}', v.replayed
end

local initial = '{"authorization_id":"","decision_seq":0,"graph_version":0}'

function M.decision(actor, granted, choice, policy, evidence, prior)
	local body = '{"purpose":"cross_source_attribution","actor_kind":"anon","actor_identifier":'
		.. json.encode(actor) .. ',"decision":"' .. (granted and "granted" or "denied")
		.. '","idempotency_key":' .. json.encode(choice)
	if granted then
		body = body .. ',"policy_version":' .. json.encode(policy) .. ',"evidence_ref":' .. json.encode(evidence)
			.. ',"expected":' .. (prior ~= "" and prior or initial)
	end
	return body .. "}"
end

local function decode(s)
	if s:gsub("%%%x%x", ""):find("%%") then return nil end
	s = s:gsub("%+", " "):gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end)
	if utf8.repair(s) == s then return s end
end

local function nonblank(s)
	return type(s) == "string" and s:find("%S") ~= nil
end

local function partner(s)
	local v, fields = facts.object(s)
	if not v then return false end
	if fields.source and fields.source.fields then v = v.source end
	return nonblank(v.data) and nonblank(v.nonce)
end

-- The only names a report may use, in its order. Any other key is "other":
-- its own name is text of the link, like a value. sp_token is never named.
local listed = { "gclid", "gbraid", "wbraid", "gad_source", "gad_campaignid",
	"utm_source", "utm_medium", "utm_campaign", "utm_content", "utm_term", "other" }
local known = {}
for _, key in ipairs(listed) do known[key] = true end

local function classify(status, query, click, install)
	if status == "unsupported" then return "not_supported" end
	if status == "malformed" then return "malformed" end
	if status ~= "ok" or type(query) ~= "string" then return "read_failed" end
	if query == "" then return "empty" end
	if #query > 8192 then return "malformed" end
	local token, google, hint
	local had = {}
	for field in (query .. "&"):gmatch("([^&]*)&") do
		local at = field:find("=", 1, true)
		local name = decode(at and field:sub(1, at - 1) or field)
		local value = decode(at and field:sub(at + 1) or "")
		if not name or not value then return "malformed" end
		if field ~= "" and name ~= "sp_token" then had[known[name] and name or "other"] = true end
		if name == "sp_token" then
			if token or #value > 2048 or not value:match("^[A-Za-z0-9._~%-]+$") then return "malformed" end
			token = value
		elseif name == "gclid" and nonblank(value) then google = true
		elseif name == "utm_content" and partner(value) then hint = true end
	end
	if token and install and click and click > install then return "malformed" end
	local keys = {}
	for _, key in ipairs(listed) do
		if had[key] then keys[#keys + 1] = key end
	end
	if token then return "token", keys, token end
	if google then return "google_click", keys end
	return hint and "partner_data" or "label", keys
end

local function seconds(n)
	if type(n) == "number" and n > 0 and n < 2^53 and n == math.floor(n) then return n end
end

function M.capture(status, query, click, install)
	click, install = seconds(click), seconds(install)
	local state, keys, token = classify(status, query, click, install)
	local body = '{"referrer_state":"' .. state .. '"'
	if token then body = body .. ',"sp_token":' .. json.encode(token) end
	if keys and keys[1] then body = body .. ',"referrer_keys":["' .. table.concat(keys, '","') .. '"]' end
	if click and install and click <= install then
		body = body .. ',"referrer_click_timestamp_server_seconds":' .. string.format("%.0f", click)
	end
	if install then body = body .. ',"install_begin_timestamp_server_seconds":' .. string.format("%.0f", install) end
	return body .. "}"
end

function M.signal(actor, r)
	local body = '{"actor_identifier":' .. json.encode(actor)
	if r.version ~= "" then body = body .. ',"app_version":' .. json.encode(r.version) end
	if r.build ~= "" then body = body .. ',"app_build":' .. json.encode(r.build) end
	local stamp = clock.iso_utc(r.at):sub(1, -2) .. string.format(".%03dZ", r.at % 1000)
	return body .. ',"first_open_id":' .. json.encode(r.first) .. ',"first_open_at":' .. json.encode(stamp)
		.. ',"grant":' .. r.witness .. ',"play":' .. r.play .. "}"
end

return M
