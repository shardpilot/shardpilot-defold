package.path = "./?.lua;./?/init.lua;" .. package.path
local sdk = require "shardpilot.sdk"
local storage = require("test.inspect_client").storage()
local now = 1700000000
socket = { gettime = function() return now end }
sys = { get_sys_info = function() return { system_name = "Linux" } end }
local requests = 0
http = { request = function(_, _, reply)
	requests = requests + 1
	reply(nil, nil, { status = 202, response = "{}" })
end }
json = { encode = function() return "{}" end, decode = function() return {} end }

local function config(send)
	return {
		workspace_key = "studio", app_key = "sample", environment_key = "develop",
		ingest_url = "https://example.test", app_version = "1", app_build = "1",
		publishable_key = "sp_ingest_publishable_key", feedback_sender = send,
	}
end
assert(sdk.supports("feedback"), "categorical feedback is missing")
local labels = { theme_label = "other" }
local function refused(reason, ok, err)
	assert(ok == false and err == reason, tostring(err))
end
refused("not_initialized", sdk.submit_feedback(labels))
local invalid, reason = sdk.new(config(true))
assert(not invalid and reason == "invalid_feedback_sender")
local disabled = assert(sdk.new(config()))
refused("disabled", disabled:submit_feedback(labels))
disabled:shutdown()
storage.reset()
local sent, replies = {}, {}
local function send(item, done)
	sent[#sent+1], replies[#replies+1] = item, done
end
local c = assert(sdk.new(config(send)))
refused("consent_required", c:submit_feedback(labels))
assert(c:set_consent(true))
local before = requests
for _, item in ipairs({
	{}, {theme_label="Other"}, {theme_label=" billing"}, {theme_label="content", detail="text"},
	{theme_label="other", operation_id="override"}, {theme_label="other", user_id="player"},
	{theme_label="performance", sentiment_label="good"}, {theme_label="billing", severity_label=false},
	{theme_label="content", [1]="other"}, {theme_label={"billing"}},
	setmetatable({}, {__index=labels}), setmetatable({theme_label="other"}, {__pairs=function() error() end}),
}) do
	refused("invalid_feedback", c:submit_feedback(item))
end
local input = {theme_label="reliability", severity_label="critical", sentiment_label="mixed"}
local ok, op = c:submit_feedback(input)
assert(ok and #op==36 and op:sub(15,15)=="7" and op:sub(20,20):match("[89ab]"))
input.theme_label="other"
c:update(0)
assert(#sent==1 and sent[1].operation_id==op and sent[1].theme_label=="reliability")
assert(sent[1].sentiment_label=="mixed" and sent[1].severity_label=="critical")
local keys=0
for _ in pairs(sent[1]) do keys=keys+1 end
assert(keys==4 and requests==before)
sent[1].theme_label="mutated"
now = now + 2 -- A slow answer outlasts the initial one-second delay.
replies[1](false)
c:update(0)
assert(#sent == 1, "slow refusal retried immediately")
now = now + 0.5
c:update(0)
assert(#sent == 1, "first delay ended too early")
now = now + 0.5
c:update(0)
assert(#sent==2 and sent[2].theme_label=="reliability" and sent[2].operation_id==op)
replies[1](true)
now=now+120
c:update(0)
c:update(0)
assert(#sent == 2, "timeout retried immediately")
now = now + 1
c:update(0)
assert(#sent == 2, "timeout did not double the delay")
now = now + 1
c:update(0)
assert(#sent==3 and sent[3].operation_id==op)
replies[2](true)
replies[3](true)
for _,theme in ipairs({"billing","other","accessibility","performance","content","reliability","usability","other"}) do
	assert(c:submit_feedback({theme_label=theme}))
end
refused("queue_full",c:submit_feedback(labels))
c:update(0)
assert(sent[4].theme_label=="billing" and sent[4].operation_id~=op)
replies[4]("discard")
c:update(0)
assert(sent[5].theme_label=="other")
assert(c:set_consent(false))
refused("consent_required",c:submit_feedback(labels))
assert(c:set_consent(true))
replies[5](false)
now=now+120
c:update(0)
assert(#sent==5)
assert(c:submit_feedback(labels))
assert(c:identify("player"))
c:update(0)
assert(#sent==5)
assert(c:submit_feedback(labels))
assert(c:set_anonymous_id("replacement"))
c:update(0)
assert(#sent==5)
assert(c:submit_feedback(labels))
c:shutdown()
c:update(0)
assert(#sent==5)
refused("not_initialized",c:submit_feedback(labels))

storage.reset()
local prior
assert(sdk.init(config(function(item,done)
	if not prior then prior=item.operation_id; error("offline") end
	assert(prior==item.operation_id)
	send(item,done)
	done(true)
end)))
assert(sdk.set_consent(true))
assert(sdk.submit_feedback(labels))
sdk.update(0)
now=now+2
sdk.update(0)
assert(#sent==6 and prior==sent[6].operation_id)
assert(sdk.set_consent("denied_forced_minor"))
refused("consent_required",sdk.submit_feedback(labels))
sdk.shutdown()

-- The sender may withdraw consent before it answers. Even a later grant
-- cannot revive its queued siblings or let that answer settle new work.
storage.reset()
local client, stale, withdrawn
local delivered = {}
client = assert(sdk.new(config(function(item, done)
	delivered[#delivered + 1] = item.operation_id
	if #delivered == 1 then
		stale = done
		withdrawn = client:set_consent(false)
	else
		stale(true)
		done(#delivered == 3)
	end
end)))
assert(client:set_consent(true))
assert(client:submit_feedback(labels))
assert(client:submit_feedback(labels))
client:update(0)
assert(withdrawn and #delivered == 1)
assert(client:set_consent(true))
local queued, fresh = client:submit_feedback(labels)
assert(queued and fresh ~= delivered[1])
client:update(0)
now = now + 2
client:update(0)
now = now + 120
client:update(0)
assert(#delivered == 3 and delivered[2] == fresh and delivered[3] == fresh)
client:shutdown()

-- A device clock that is set back lengthens neither the delay after a refusal
-- nor the time an unanswered attempt may take.
storage.reset()
local attempts, answers = 0, {}
client = assert(sdk.new(config(function(_, done)
	attempts = attempts + 1
	answers[attempts] = done
end)))
assert(client:set_consent(true))
assert(client:submit_feedback(labels))
client:update(0)
answers[1](false)
now = now - 86400
client:update(0)
now = now + 1
client:update(0)
assert(attempts == 2, "the delay grew with the clock")
now = now - 86400
client:update(0)
now = now + 120
client:update(0)
now = now + 2
client:update(0)
assert(attempts == 3, "the unanswered attempt was held with the clock")
client:shutdown()
print("feedback categories, consent, retry, capacity and lifecycle passed")
