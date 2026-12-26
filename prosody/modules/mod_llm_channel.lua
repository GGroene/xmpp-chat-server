-- mod_llm_channel: chat with a local LLM in a channel.
--
-- Load on the MUC component. Messages in an enabled channel go to an
-- OpenAI-compatible server (llama-server, ...), and the reply is posted in the
-- channel under the assistant's nickname.
--
-- Settings come from three places, the later ones winning:
--   1. the defaults in "settings" below, and llm_model in prosody.cfg.lua
--   2. llm_channels in prosody.cfg.lua
--   3. the channel's configuration form, which its owners can edit in a client.
--      Only values that differ from 1 and 2 are stored (in the room's data), so
--      the rest keeps following the config file.
--
-- The assistant is not a real occupant: it has no account and isn't in the
-- member list, but nobody else can take its nickname.
--
-- The conversation the model sees is kept in memory only. It starts empty
-- after a restart, and "!reset" in the channel clears it.

local http = require "prosody.net.http";
local json = require "prosody.util.json";
local st = require "prosody.util.stanza";
local new_id = require "prosody.util.id".medium;
local throttle = require "prosody.util.throttle";
local cache = require "prosody.util.cache";
local jid_resource = require "prosody.util.jid".resource;
local encodings = require "prosody.util.encodings";
local resourceprep = encodings.stringprep.resourceprep;
local valid_utf8 = encodings.utf8.valid;

local get_room = module:depends("muc").get_room_from_jid;

local api_url = module:get_option_string("llm_api_url", "http://127.0.0.1:8080/v1"):gsub("/+$", "");
local timeout = module:get_option_number("llm_timeout", 600); -- seconds
local rate_limit = module:get_option_number("llm_rate_limit", 10); -- messages per user per minute
local max_context_chars = module:get_option_number("llm_max_context_chars", 60000);
local channels = module:get_option("llm_channels", {});

local MAX_HISTORY = 200;

local xmlns_chatstates = "http://jabber.org/protocol/chatstates";
local xmlns_correct = "urn:xmpp:message-correct:0";
local xmlns_hints = "urn:xmpp:hints";
local xmlns_retract = "urn:xmpp:message-retract:1";
local xmlns_stanza_id = "urn:xmpp:sid:0";

-- Settings ------------------------------------------------------------------

local function number_between(min, max)
	return function (value)
		local n = tonumber(value);
		if n and n >= min and n <= max then return n; end
	end
end

local function integer_between(min, max)
	return function (value)
		local n = math.tointeger(tonumber(value));
		if n and n >= min and n <= max then return n; end
	end
end

local function nickname(value)
	local nick = resourceprep(value);
	if nick and nick:find("%S") and not nick:find("%c") then return nick; end
end

-- In the order the form shows them. "parse" returns nil for invalid values.
local settings = {
	{ name = "enabled"; type = "boolean"; default = false;
		label = "Let the LLM assistant answer in this channel" };
	{ name = "mention_only"; type = "boolean"; default = false;
		label = "Only answer messages that mention the assistant's nickname" };
	{ name = "nick"; type = "text-single"; default = "assistant"; parse = nickname;
		label = "Assistant nickname" };
	{ name = "system_prompt"; type = "text-multi";
		default = "You are a helpful assistant in a group chat. Keep your answers short and to the point.";
		label = "System prompt" };
	{ name = "model"; type = "text-single"; default = module:get_option_string("llm_model", "");
		label = "Model name" };
	{ name = "temperature"; type = "text-single"; default = 0.7; parse = number_between(0, 2);
		label = "Temperature (0 to 2)" };
	{ name = "top_p"; type = "text-single"; default = 0.95; parse = number_between(0, 1);
		label = "Top P (0 to 1)" };
	{ name = "max_tokens"; type = "text-single"; default = 1000; parse = integer_between(1, 100000);
		label = "Maximum reply length in tokens (includes thinking)" };
	{ name = "history"; type = "text-single"; default = 20; parse = integer_between(1, MAX_HISTORY);
		label = "Number of recent messages the assistant sees (1 to " .. MAX_HISTORY .. ")" };
	{ name = "thinking"; type = "boolean"; default = false;
		label = "Let the model think before answering (slower, needs a higher maximum length)" };
};

local settings_by_name = {};
for _, setting in ipairs(settings) do settings_by_name[setting.name] = setting; end

-- Check llm_channels once, so a typo shows up in the log at startup.
local configured = {};
for name, options in pairs(channels) do
	local values = { enabled = true };
	for key, value in pairs(options) do
		local setting = settings_by_name[key];
		if not setting then
			module:log("error", "llm_channels: unknown setting '%s' for channel '%s'", key, name);
		else
			if setting.parse then value = setting.parse(value); end
			if type(value) ~= type(setting.default) then
				module:log("error", "llm_channels: invalid value for '%s' of channel '%s'", key, name);
			else
				values[key] = value;
			end
		end
	end
	configured[name .. "@" .. module.host] = values;
end

-- The value without the form's override.
local function base_setting(room, name)
	local values = configured[room.jid];
	if values and values[name] ~= nil then return values[name]; end
	return settings_by_name[name].default;
end

local function get_setting(room, name)
	local overrides = room._data.llm_channel;
	if overrides and overrides[name] ~= nil then return overrides[name]; end
	return base_setting(room, name);
end

local function set_override(room, name, value)
	local overrides = room._data.llm_channel or {};
	overrides[name] = value;
	room._data.llm_channel = next(overrides) ~= nil and overrides or nil;
end

-- Data forms drop blank lines from multi-line fields, so a prompt that comes
-- back without them hasn't been changed.
local function same_text(a, b)
	local function squash(s) return (s:gsub("[\r\n]+", "\n"):gsub("^\n", ""):gsub("\n$", "")); end
	return squash(a) == squash(b);
end

local function field_name(setting)
	return "x-llm_" .. setting.name;
end

module:hook("muc-config-form", function (event)
	table.insert(event.form, {
		type = "fixed";
		value = "LLM assistant (empty a field to go back to the server's default)";
	});
	for _, setting in ipairs(settings) do
		local value = get_setting(event.room, setting.name);
		if type(value) == "number" then value = tostring(value); end
		table.insert(event.form, {
			name = field_name(setting);
			type = setting.type;
			label = setting.label;
			value = value;
		});
	end
end, 50);

for _, setting in ipairs(settings) do
	module:hook("muc-config-submitted/" .. field_name(setting), function (event)
		local room, value = event.room, event.value;
		local name, current = setting.name, get_setting(event.room, setting.name);

		if setting.type == "boolean" then
			if value == nil then return; end
		elseif value == nil or not value:find("%S") then
			value = base_setting(room, name);
		elseif setting.parse then
			value = setting.parse(value);
			if value == nil then
				module:log("warn", "%s: ignoring invalid value for '%s'", room.jid, name);
				return;
			end
		end

		if value == current or setting.type == "text-multi" and same_text(value, current) then return; end
		if name == "nick" and room:get_occupant_by_nick(room.jid .. "/" .. value) then
			module:log("warn", "%s: nickname for the assistant is in use, keeping the old one", room.jid);
			return;
		end
		if name == "enabled" and value then
			-- The same form may set a new nickname, before or after this.
			local nick = nickname(event.fields["x-llm_nick"] or "") or get_setting(room, "nick");
			if room:get_occupant_by_nick(room.jid .. "/" .. nick) then
				module:log("warn", "%s: not turning on the assistant: its nickname is in use", room.jid);
				return;
			end
		end

		if value == base_setting(room, name) then value = nil; end
		set_override(room, name, value);
		event.status_codes["104"] = true; -- "the configuration has changed"
	end);
end

-- The assistant's nickname is reserved -----------------------------------------

local function refuse_nick(event)
	local occupant = event.dest_occupant or event.occupant;
	local room = event.room;
	if not occupant or not get_setting(room, "enabled") then return; end
	-- Someone who had the nickname before the assistant came keeps it.
	if event.orig_occupant and event.orig_occupant.nick == occupant.nick then return; end
	local nick = jid_resource(occupant.nick);
	if nick and nick:lower() == get_setting(room, "nick"):lower() then
		event.origin.send(st.error_reply(event.stanza, "cancel", "conflict", "This nickname belongs to the assistant", room.jid));
		return true;
	end
end
module:hook("muc-occupant-pre-join", refuse_nick, 10);
module:hook("muc-occupant-pre-change", refuse_nick, 10);

-- Posting as the assistant -------------------------------------------------------

local function assistant_message(room, body)
	local message = st.message({
		type = "groupchat";
		id = new_id();
		from = room.jid .. "/" .. get_setting(room, "nick");
	});
	if body then message:text_tag("body", body); end
	return message;
end

local function send_chat_state(room, state)
	-- Straight to the occupants: not part of the channel's history.
	room:broadcast(assistant_message(room):tag(state, { xmlns = xmlns_chatstates }):up());
end

-- True while we broadcast, so that our own hook ignores the message even if an
-- occupant has the same nickname.
local broadcasting = false;

local function broadcast(room, message)
	broadcasting = true;
	local ok, err = pcall(room.broadcast_message, room, message);
	broadcasting = false;
	if not ok then module:log("error", "%s: could not post: %s", room.jid, err); end
end

-- The ID the channel gave a message. Others may be in there too: the sender
-- can add any that don't claim to be from the channel.
local function get_stanza_id(room, stanza)
	for tag in stanza:childtags("stanza-id", xmlns_stanza_id) do
		if tag.attr.by == room.jid then return tag.attr.id; end
	end
end

-- Something about the assistant rather than from the model. Not archived.
local function notice(room, body, occupant)
	local message = assistant_message(room, body)
		:tag("active", { xmlns = xmlns_chatstates }):up()
		:tag("no-store", { xmlns = xmlns_hints }):up();
	if occupant then
		room:route_to_occupant(occupant, message);
	else
		broadcast(room, message);
	end
end

-- Conversations -----------------------------------------------------------------

-- Per room JID:
--   log      { { role, nick, body, id, stanza_id }, ... }, oldest first
--   job      the request being answered, if any
--   pending  a message to answer arrived while the job was running
local conversations = {};

local function get_conversation(room)
	local conversation = conversations[room.jid];
	if not conversation then
		conversation = { log = {} };
		conversations[room.jid] = conversation;
	end
	return conversation;
end

local function truncate(text, max)
	if #text <= max then return text; end
	return text:sub(1, utf8.offset(text, 0, max + 1) - 1);
end

local function build_messages(room, log)
	-- Pick the most recent messages that fit.
	local first, chars = #log + 1, 0;
	for i = #log, math.max(1, #log - get_setting(room, "history") + 1), -1 do
		chars = chars + #log[i].body;
		if chars > max_context_chars and i < #log then break; end
		first = i;
	end

	local nick = get_setting(room, "nick");
	local system = "This is a group chat. Each message starts with the nickname of whoever sent it. "
		.. "Your own nickname is " .. nick .. ". Don't start your replies with a nickname.";
	local prompt = get_setting(room, "system_prompt");
	if prompt:find("%S") then system = prompt .. "\n\n" .. system; end

	-- Many chat templates insist on user and assistant taking turns, starting
	-- with the user, so join messages that follow each other.
	local messages = { { role = "system"; content = system } };
	for i = first, #log do
		local entry, last = log[i], messages[#messages];
		local content = truncate(entry.body, max_context_chars);
		if entry.role == "user" then content = entry.nick .. ": " .. content; end
		if last.role == entry.role then
			last.content = last.content .. "\n" .. content;
		elseif not (entry.role == "assistant" and last.role == "system") then
			messages[#messages + 1] = { role = entry.role; content = content };
		end
	end
	return messages;
end

-- Make the model's text safe to put in a stanza.
local function clean_reply(text, nick, log)
	if type(text) ~= "string" or not valid_utf8(text) then return nil; end
	text = text:gsub("\r\n?", "\n"):gsub("[\0-\8\11-\31\127]", ""):gsub("\239\191[\190\191]", "");
	text = text:gsub("^%s+", ""):gsub("%s+$", "");
	-- Models sometimes copy the "nickname: " format of the other messages,
	-- with their own nickname or that of the person they're answering. It can
	-- also come after an opening like "*sighs*".
	local opening = text:match("^%*[^*\n]+%*%s*") or "";
	local rest = text:sub(#opening + 1);
	local nicks = { nick };
	for _, entry in ipairs(log) do nicks[#nicks + 1] = entry.nick; end
	for _, name in ipairs(nicks) do
		if rest:sub(1, #name + 1):lower() == name:lower() .. ":" then
			text = opening .. rest:sub(#name + 2):gsub("^%s+", "");
			break;
		end
	end
	if text ~= "" then return text; end
end

local start_job;

local function finish_job(room_jid, job, body, code)
	local conversation = conversations[room_jid];
	if not conversation or conversation.job ~= job then return; end -- reset meanwhile
	conversation.job = nil;
	job.timer:stop();

	local room = get_room(room_jid);
	if not room or not get_setting(room, "enabled") then return; end

	local response = code ~= 0 and json.decode(body or "") or nil;
	local choice = code == 200 and type(response) == "table" and type(response.choices) == "table" and response.choices[1];
	if not choice or type(choice.message) ~= "table" then
		module:log("error", "%s: request to %s failed: %s %s", room_jid, api_url, code, truncate(tostring(body), 500));
		if code ~= 0 then
			notice(room, "Sorry, the language model returned an error.");
		elseif body == "timeout" then
			notice(room, "Sorry, the language model took too long to answer.");
		else
			notice(room, "Sorry, I can't reach the language model right now.");
		end
	else
		local text = clean_reply(choice.message.content, get_setting(room, "nick"), conversation.log);
		if not text then
			notice(room, choice.finish_reason == "length"
				and "Sorry, I ran out of space before I got to an answer. (The maximum reply length may be too low.)"
				or "Sorry, the language model returned an empty answer.");
		else
			local message = assistant_message(room, text):tag("active", { xmlns = xmlns_chatstates }):up();
			broadcast(room, message);
			-- After the last message the model saw: newer ones are still unanswered.
			local log, position = conversation.log, 1;
			for i = #log, 1, -1 do
				if log[i] == job.last then position = i + 1; break; end
			end
			table.insert(log, position, {
				role = "assistant";
				body = text;
				stanza_id = get_stanza_id(room, message);
			});
		end
	end

	-- The message we were still to answer may have been deleted meanwhile.
	local newest = conversation.log[#conversation.log];
	if conversation.pending and newest and newest.role == "user" and newest ~= job.last then
		start_job(room, conversation);
	else
		conversation.pending = nil;
	end
end

function start_job(room, conversation)
	conversation.pending = nil;
	local log = conversation.log;
	if #log == 0 then return; end

	local room_jid = room.jid;
	local model = get_setting(room, "model");
	local job = { last = log[#log] };
	conversation.job = job;
	send_chat_state(room, "composing");

	job.timer = module:add_timer(timeout, function ()
		if job.request and job.request.cancel then
			job.request:cancel("timeout"); -- calls the callback below
		else
			finish_job(room_jid, job, "timeout", 0);
		end
	end);
	job.request = http.request(api_url .. "/chat/completions", {
		method = "POST";
		headers = { ["Content-Type"] = "application/json" };
		body = json.encode({
			model = model ~= "" and model or nil;
			messages = build_messages(room, log);
			temperature = get_setting(room, "temperature");
			top_p = get_setting(room, "top_p");
			max_tokens = get_setting(room, "max_tokens");
			stream = false;
			chat_template_kwargs = { enable_thinking = get_setting(room, "thinking") };
		});
	}, function (body, code)
		finish_job(room_jid, job, body, code);
	end);
end

local function cancel_job(conversation)
	local job = conversation.job;
	conversation.job, conversation.pending = nil, nil;
	if not job then return; end
	job.timer:stop();
	-- Closing the connection makes the server stop generating.
	if job.request and job.request.cancel then job.request:cancel(); end
end

local function mentions(body, nick)
	body, nick = body:lower(), nick:lower();
	local from = 1;
	while true do
		local s, e = body:find(nick, from, true);
		if not s then return false; end
		if not body:sub(s - 1, s - 1):find("^[%w_]") and not body:sub(e + 1, e + 1):find("^[%w_]") then
			return true;
		end
		from = e + 1;
	end
end

-- Per user: { throttle, warned }
local limits = cache.new(1000);

local function within_limit(room, occupant)
	local limit = limits:get(occupant.bare_jid);
	if not limit then
		limit = { throttle = throttle.create(rate_limit, 60) };
		limits:set(occupant.bare_jid, limit);
	end
	if limit.throttle:poll(1) then
		limit.warned = nil;
		return true;
	end
	if not limit.warned then
		limit.warned = true;
		notice(room, "You're sending messages faster than I can answer. Try again in a minute.", occupant);
	end
	return false;
end

local function forget_message(conversation, stanza_id, nick)
	for i, entry in ipairs(conversation.log) do
		if entry.stanza_id == stanza_id and (not nick or entry.nick == nick) then
			table.remove(conversation.log, i);
			return;
		end
	end
end

-- After the message has been checked, archived and given its stanza-id (all at
-- higher priorities), but before the occupants get it. So anything we send in
-- response has to wait for the next tick.
module:hook("muc-broadcast-message", function (event)
	local room, stanza = event.room, event.stanza;
	if broadcasting or not get_setting(room, "enabled") then return; end

	local conversation = get_conversation(room);
	local from = stanza.attr.from;

	-- Deleted messages leave the conversation too. Moderators' deletions come
	-- from the room itself; users can only delete their own messages.
	local retract = stanza:get_child("retract", xmlns_retract);
	if retract then
		forget_message(conversation, retract.attr.id, from ~= room.jid and jid_resource(from) or nil);
		return;
	end

	local occupant = room:get_occupant_by_nick(from);
	local body = stanza:get_child_text("body");
	if not occupant or not body or not body:find("%S") then return; end
	if stanza:get_child("encryption", "urn:xmpp:eme:0") then return; end -- the body is only a placeholder
	local nick = jid_resource(from);

	local replace = stanza:get_child("replace", xmlns_correct);
	if replace then
		for _, entry in ipairs(conversation.log) do
			if entry.id == replace.attr.id and entry.nick == nick then entry.body = body; end
		end
		return;
	end

	if body:match("^%s*(.-)%s*$") == "!reset" then
		cancel_job(conversation);
		conversation.log = {};
		module:add_timer(0, function ()
			notice(room, "Starting over: I've forgotten the conversation so far.");
		end);
		return;
	end

	local log = conversation.log;
	log[#log + 1] = {
		role = "user";
		nick = nick;
		body = body;
		id = stanza.attr.id;
		stanza_id = get_stanza_id(room, stanza);
	};
	while #log > MAX_HISTORY do table.remove(log, 1); end

	if get_setting(room, "mention_only") and not mentions(body, get_setting(room, "nick")) then return; end

	module:add_timer(0, function ()
		if not within_limit(room, occupant) then return; end
		if conversation.job then
			conversation.pending = true; -- one request at a time; answer it after this one
		else
			start_job(room, conversation);
		end
	end);
end, -10);

module:hook("muc-room-destroyed", function (event)
	local conversation = conversations[event.room.jid];
	if conversation then
		cancel_job(conversation);
		conversations[event.room.jid] = nil;
	end
end);

function module.unload()
	for _, conversation in pairs(conversations) do cancel_job(conversation); end
end
