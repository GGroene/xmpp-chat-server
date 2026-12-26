%%% mod_llm_channel: chat with a local LLM in a channel.
%%% The ejabberd counterpart of ../../prosody/modules/mod_llm_channel.lua.
%%%
%%% The assistant is a member of each channel it's enabled in. It has no
%%% account: this module serves the address <channel>@llm.<domain> itself (the
%%% "host" option), like mod_muc serves groups.<domain>, and joins from there.
%%% Messages go to an OpenAI-compatible server (llama-server, ...), and the
%%% reply is posted in the channel.
%%%
%%% Settings come from three places, the later ones winning:
%%%   1. the defaults in settings/0 below, and the "model" option
%%%   2. the "channels" option in ejabberd.yml
%%%   3. the channel's configuration form, which its owners can edit in a
%%%      client. Only values that differ from 1 and 2 are stored (in the Mnesia
%%%      table llm_channel), so the rest keeps following the config file.
%%%
%%% The conversation the model sees is kept in memory only. It starts empty
%%% after a restart, and "!reset" in the channel clears it.
%%%
%%%   mod_llm_channel:
%%%     api_url: http://host.docker.internal:9931/v1
%%%     model: some-model
%%%     channels:
%%%       llm:
%%%         system_prompt: You are a helpful assistant.

-module(mod_llm_channel).
-behaviour(gen_mod).
-behaviour(gen_server).

-export([start/2, stop/1, reload/3, depends/2, mod_opt_type/1, mod_options/1, mod_doc/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).
-export([route/1, start_room/3, remove_room/3, get_room_config/4, muc_process_iq/2,
         muc_filter_presence/3]).

-include("logger.hrl").
-include("translate.hrl").
-include_lib("xmpp/include/xmpp.hrl").
-include("mod_muc_room.hrl").

-define(MAX_HISTORY, 200).
-define(FIELD_PREFIX, "x-llm_").
-define(NS_CORRECT, <<"urn:xmpp:message-correct:0">>).
-define(NS_EME, <<"urn:xmpp:eme:0">>).

%% Mnesia: settings changed in the configuration form.
-record(llm_channel, {room      :: {binary(), binary()} | '_',
                      overrides :: map() | '_'}).

%% A channel the assistant is in (or is trying to join).
-record(channel, {nick            :: binary() | undefined, % undefined: not joined
                  log = []        :: [map()],  % oldest first; see add_message/3
                  job             :: undefined | {reference(), LastRef :: reference()},
                  pending = false :: boolean()}). % a message to answer came in during the job

-record(srv, {server_host    :: binary(),
              channels = #{} :: #{{binary(), binary()} => #channel{}},
              %% Per user: {Balance, Time of last update, Warned}
              limits = #{}   :: map()}).

%%--------------------------------------------------------------------
%% gen_mod
%%--------------------------------------------------------------------

start(Host, Opts) -> gen_mod:start_child(?MODULE, Host, Opts).

stop(Host) -> gen_mod:stop_child(?MODULE, Host).

reload(Host, _NewOpts, _OldOpts) -> gen_server:cast(proc(Host), sync_all).

depends(_Host, _Opts) -> [{mod_muc, hard}].

mod_opt_type(host) -> econf:host();
mod_opt_type(api_url) -> econf:url();
mod_opt_type(model) -> econf:binary();
mod_opt_type(timeout) -> econf:timeout(second);
mod_opt_type(rate_limit) -> econf:pos_int();
mod_opt_type(max_context_chars) -> econf:pos_int();
mod_opt_type(channels) ->
    econf:map(
      econf:binary(),
      econf:options(#{enabled => econf:bool(),
                      mention_only => econf:bool(),
                      nick => econf:non_empty(econf:binary()),
                      system_prompt => econf:binary(),
                      model => econf:binary(),
                      temperature => econf:number(0),
                      top_p => econf:number(0),
                      max_tokens => econf:pos_int(),
                      history => econf:int(1, ?MAX_HISTORY),
                      thinking => econf:bool()},
                    [unique, {return, map}]),
      [unique, {return, map}]).

mod_options(Host) ->
    [{host, <<"llm.", Host/binary>>},
     {api_url, <<"http://127.0.0.1:8080/v1">>},
     {model, <<"">>},
     {timeout, timer:minutes(10)},
     {rate_limit, 10}, % messages per user per minute
     {max_context_chars, 60000},
     {channels, #{}}].

mod_doc() -> #{desc => ["Chat with a local LLM in a channel."]}.

proc(Host) -> gen_mod:get_module_proc(Host, ?MODULE).

opt(Host, Name) -> gen_mod:get_module_opt(Host, ?MODULE, Name).

%%--------------------------------------------------------------------
%% Settings
%%--------------------------------------------------------------------

%% {Name, Form field type, Default, Label}, in the order the form shows them.
settings() ->
    [{enabled, boolean, false, <<"Let the LLM assistant answer in this channel">>},
     {mention_only, boolean, false,
      <<"Only answer messages that mention the assistant's nickname">>},
     {nick, 'text-single', <<"assistant">>, <<"Assistant nickname">>},
     {system_prompt, 'text-multi',
      <<"You are a helpful assistant in a group chat. Keep your answers short and to the point.">>,
      <<"System prompt">>},
     {model, 'text-single', <<"">>, <<"Model name">>},
     {temperature, 'text-single', 0.7, <<"Temperature (0 to 2)">>},
     {top_p, 'text-single', 0.95, <<"Top P (0 to 1)">>},
     {max_tokens, 'text-single', 1000,
      <<"Maximum reply length in tokens (includes thinking)">>},
     {history, 'text-single', 20,
      <<"Number of recent messages the assistant sees (1 to 200)">>},
     {thinking, boolean, false,
      <<"Let the model think before answering (slower, needs a higher maximum length)">>}].

%% A value from the form. Returns error if it isn't valid.
parse(nick, V) ->
    case jid:resourceprep(string:trim(V)) of
        error -> error;
        <<"">> -> error;
        Nick -> Nick
    end;
parse(temperature, V) -> parse_number(V, 0, 2);
parse(top_p, V) -> parse_number(V, 0, 1);
parse(max_tokens, V) -> parse_integer(V, 1, 100000);
parse(history, V) -> parse_integer(V, 1, ?MAX_HISTORY);
parse(model, V) -> string:trim(V);
parse(system_prompt, V) -> V.

parse_integer(V, Min, Max) ->
    try binary_to_integer(string:trim(V)) of
        N when N >= Min, N =< Max -> N;
        _ -> error
    catch _:_ -> error
    end.

parse_number(V, Min, Max) ->
    try binary_to_float(string:trim(V)) of
        N when N >= Min, N =< Max -> N;
        _ -> error
    catch _:_ -> parse_integer(V, Min, Max)
    end.

overrides(Key) ->
    case mnesia:dirty_read(llm_channel, Key) of
        [#llm_channel{overrides = Overrides}] -> Overrides;
        [] -> #{}
    end.

configured(ServerHost, {Room, _MucHost}) ->
    case maps:find(Room, opt(ServerHost, channels)) of
        {ok, Values} -> maps:merge(#{enabled => true}, Values);
        error -> #{}
    end.

%% The settings without the form's overrides.
base_settings(ServerHost, Key) ->
    Defaults = maps:from_list([{Name, Default} || {Name, _, Default, _} <- settings()]),
    maps:merge(Defaults#{model => opt(ServerHost, model)}, configured(ServerHost, Key)).

get_settings(ServerHost, Key) ->
    maps:merge(base_settings(ServerHost, Key), overrides(Key)).

%% Clients can drop blank lines from multi-line fields, so a prompt that comes
%% back without them hasn't been changed.
same_value(system_prompt, A, B) -> squash(A) == squash(B);
same_value(_, A, B) -> A == B. % ==, so that 1 equals 1.0

squash(Text) ->
    [Line || Line <- string:lexemes(Text, [$\n, $\r, "\r\n"])].

%%--------------------------------------------------------------------
%% Hooks, run by the channels' own processes. They may not wait for this
%% module's process, only send it messages.
%%--------------------------------------------------------------------

start_room(ServerHost, Room, MucHost) ->
    gen_server:cast(proc(ServerHost), {room_started, {Room, MucHost}}).

%% The channel is being destroyed, or only made non-persistent.
remove_room(ServerHost, Room, MucHost) ->
    gen_server:cast(proc(ServerHost), {room_removed, {Room, MucHost}}).

%% Add our fields to the channel's configuration form.
get_room_config(Fields, #state{room = Room, host = MucHost, server_host = ServerHost}, _From, _Lang) ->
    Settings = get_settings(ServerHost, {Room, MucHost}),
    Header = #xdata_field{
                type = fixed,
                values = [<<"LLM assistant (empty a field to go back to the server's default)">>]},
    Fields ++ [Header | [#xdata_field{var = field_name(Name),
                                      type = Type,
                                      label = Label,
                                      values = field_values(Type, maps:get(Name, Settings))}
                         || {Name, Type, _, Label} <- settings()]].

field_name(Name) -> <<?FIELD_PREFIX, (atom_to_binary(Name))/binary>>.

field_values(boolean, true) -> [<<"1">>];
field_values(boolean, false) -> [<<"0">>];
field_values('text-multi', V) -> binary:split(string:trim(V, trailing, "\n"), <<"\n">>, [global]);
field_values(_, V) when is_integer(V) -> [integer_to_binary(V)];
field_values(_, V) when is_float(V) -> [float_to_binary(V, [short])];
field_values(_, V) -> [V].

%% Take our fields out of a submitted form: mod_muc_room refuses fields it
%% doesn't know.
muc_process_iq(#iq{type = set, from = From,
                   sub_els = [#muc_owner{config = #xdata{type = submit, fields = Fields} = Form} = Owner]} = IQ,
               #state{server_host = ServerHost, room = Room, host = MucHost} = StateData) ->
    case lists:partition(fun is_our_field/1, Fields) of
        {[], _} -> IQ;
        {Ours, Rest} ->
            %% If they aren't an owner, mod_muc_room refuses the rest.
            case mod_muc_room:get_affiliation(From, StateData) of
                owner ->
                    save_form({Room, MucHost}, Ours, StateData),
                    gen_server:cast(proc(ServerHost), {sync, {Room, MucHost}});
                _ -> ok
            end,
            IQ#iq{sub_els = [Owner#muc_owner{config = Form#xdata{fields = Rest}}]}
    end;
muc_process_iq(IQ, _StateData) ->
    IQ.

is_our_field(#xdata_field{var = <<?FIELD_PREFIX, _/binary>>}) -> true;
is_our_field(_) -> false.

save_form(Key, Fields, #state{server_host = ServerHost, nicks = Nicks}) ->
    Base = base_settings(ServerHost, Key),
    Old = overrides(Key),
    New = lists:foldl(
            fun({Name, Type, _, _}, Acc) ->
                    case lists:keyfind(field_name(Name), #xdata_field.var, Fields) of
                        #xdata_field{values = Values} ->
                            Current = maps:get(Name, maps:merge(Base, Acc)),
                            Default = maps:get(Name, Base),
                            case form_value(Name, Type, Values, Default) of
                                error ->
                                    ?WARNING_MSG("~ts: ignoring invalid value for '~ts'",
                                                 [room_name(Key), Name]),
                                    Acc;
                                Value ->
                                    InUse = Name == nick andalso maps:is_key(Value, Nicks),
                                    case same_value(Name, Value, Current) of
                                        true -> Acc;
                                        false when InUse ->
                                            ?WARNING_MSG("~ts: nickname for the assistant is in use, "
                                                         "keeping the old one", [room_name(Key)]),
                                            Acc;
                                        false ->
                                            case same_value(Name, Value, Default) of
                                                true -> maps:remove(Name, Acc);
                                                false -> Acc#{Name => Value}
                                            end
                                    end
                            end;
                        false -> Acc
                    end
            end, Old, settings()),
    if New == Old -> ok;
       New == #{} -> mnesia:dirty_delete(llm_channel, Key);
       true -> mnesia:dirty_write(#llm_channel{room = Key, overrides = New})
    end.

form_value(_, boolean, [V], _) when V == <<"1">>; V == <<"true">> -> true;
form_value(_, boolean, [V], _) when V == <<"0">>; V == <<"false">> -> false;
form_value(_, boolean, _, _) -> error;
form_value(Name, _, Values, Default) ->
    Text = iolist_to_binary(lists:join(<<"\n">>, Values)),
    case string:trim(Text) of
        <<"">> -> Default;
        _ -> parse(Name, Text)
    end.

%% ejabberd stops others from using the assistant's exact nickname. This also
%% covers the same name in different case, and the time before it has joined.
muc_filter_presence(#presence{from = From, type = available, lang = Lang} = Presence,
                    #state{server_host = ServerHost, room = Room, host = MucHost, nicks = Nicks}, Nick) ->
    #{enabled := Enabled, nick := Reserved} = get_settings(ServerHost, {Room, MucHost}),
    %% Someone who had the nickname before the assistant came keeps it.
    HasIt = lists:member(jid:tolower(From), maps:get(Nick, Nicks, [])),
    case Enabled andalso not HasIt andalso From#jid.lserver /= opt(ServerHost, host)
        andalso string:equal(Nick, Reserved, true) of
        true ->
            Err = xmpp:err_conflict(?T("That nickname is already in use by another occupant"), Lang),
            ejabberd_router:route_error(Presence, Err),
            drop;
        false -> Presence
    end;
muc_filter_presence(Presence, _StateData, _Nick) ->
    Presence.

%% Everything sent to the assistant's address.
route(#iq{type = T} = IQ) when T == get; T == set ->
    ejabberd_router:route_error(IQ, xmpp:err_service_unavailable());
route(#iq{}) ->
    ok;
route(Packet) ->
    #jid{lserver = Host} = xmpp:get_to(Packet),
    gen_server:cast(proc(ejabberd_router:host_of_route(Host)), {packet, Packet}).

%%--------------------------------------------------------------------
%% gen_server
%%--------------------------------------------------------------------

init([ServerHost, _Opts]) ->
    process_flag(trap_exit, true),
    {ok, _} = application:ensure_all_started(inets),
    ejabberd_mnesia:create(?MODULE, llm_channel,
                           [{disc_copies, [node()]},
                            {local_content, true},
                            {attributes, record_info(fields, llm_channel)}]),
    hooks(add, ServerHost),
    ejabberd_router:register_route(opt(ServerHost, host), ServerHost, {apply, ?MODULE, route}),
    erlang:send_after(1000, self(), sync_all),
    {ok, #srv{server_host = ServerHost}}.

terminate(_Reason, #srv{server_host = ServerHost, channels = Channels} = Srv) ->
    hooks(delete, ServerHost),
    maps:foreach(fun(Key, Channel) -> leave(Key, Channel, Srv) end, Channels),
    ejabberd_router:unregister_route(opt(ServerHost, host)).

hooks(Action, ServerHost) ->
    [ejabberd_hooks:Action(Hook, ServerHost, ?MODULE, Hook, 50)
     || Hook <- [start_room, remove_room, get_room_config, muc_process_iq, muc_filter_presence]].

code_change(_OldVsn, Srv, _Extra) -> {ok, Srv}.

handle_call(_Request, _From, Srv) -> {reply, {error, badarg}, Srv}.

handle_cast({packet, Packet}, Srv) ->
    #jid{luser = Room, lserver = MucHost, resource = Nick} = xmpp:get_from(Packet),
    Key = {Room, MucHost},
    case Srv#srv.channels of
        #{Key := Channel} -> {noreply, handle_packet(Packet, Nick, Key, Channel, Srv)};
        _ -> {noreply, Srv}
    end;
handle_cast({room_started, Key}, Srv) ->
    %% The hook runs before mod_muc can deliver to the new room, so wait a bit.
    erlang:send_after(1000, self(), {sync, Key}),
    {noreply, set_channel(Key, undefined, Srv)};
handle_cast({room_removed, Key}, Srv) ->
    %% If it's being destroyed, it's gone in a moment.
    erlang:send_after(1000, self(), {forget_if_gone, Key}),
    {noreply, Srv};
handle_cast({sync, Key}, Srv) ->
    {noreply, sync(Key, Srv)};
handle_cast(sync_all, Srv) ->
    {noreply, sync_all(Srv)}.

handle_info({sync, Key}, Srv) ->
    {noreply, sync(Key, Srv)};
handle_info(sync_all, Srv) ->
    {noreply, sync_all(Srv)};
handle_info({forget_if_gone, {Room, MucHost} = Key}, Srv) ->
    case mod_muc:find_online_room(Room, MucHost) of
        {ok, _} -> {noreply, Srv};
        error ->
            mnesia:dirty_delete(llm_channel, Key),
            {noreply, set_channel(Key, undefined, Srv)}
    end;
handle_info({http, {RequestId, Result}}, Srv) ->
    %% Not found: cancelled in the meantime.
    Found = [{Key, Channel} || {Key, #channel{job = {Id, _}} = Channel} <- maps:to_list(Srv#srv.channels),
                               Id == RequestId],
    case Found of
        [{Key, Channel}] -> {noreply, finish_job(Result, Key, Channel, Srv)};
        [] -> {noreply, Srv}
    end;
handle_info(_Info, Srv) ->
    {noreply, Srv}.

%% Store a channel, or forget it (undefined).
set_channel(Key, undefined, #srv{channels = Channels} = Srv) ->
    case Channels of
        #{Key := Channel} -> cancel_job(Channel);
        _ -> ok
    end,
    Srv#srv{channels = maps:remove(Key, Channels)};
set_channel(Key, Channel, #srv{channels = Channels} = Srv) ->
    Srv#srv{channels = Channels#{Key => Channel}}.

%%--------------------------------------------------------------------
%% Joining and leaving
%%--------------------------------------------------------------------

sync_all(#srv{server_host = ServerHost, channels = Channels} = Srv) ->
    MucHosts = gen_mod:get_module_opt_hosts(ServerHost, mod_muc),
    Keys = [{Room, MucHost} || Room <- maps:keys(opt(ServerHost, channels)), MucHost <- MucHosts]
        ++ [Key || {_, MucHost} = Key <- mnesia:dirty_all_keys(llm_channel),
                   lists:member(MucHost, MucHosts)]
        ++ maps:keys(Channels),
    lists:foldl(fun sync/2, Srv, lists:usort(Keys)).

%% Join, leave or change nickname, to match the settings.
sync({Room, MucHost} = Key, #srv{server_host = ServerHost, channels = Channels} = Srv) ->
    Channel = maps:get(Key, Channels, #channel{}),
    case get_settings(ServerHost, Key) of
        #{enabled := false} ->
            leave(Key, Channel, Srv),
            set_channel(Key, undefined, Srv);
        #{nick := Nick} when Nick == Channel#channel.nick ->
            Srv;
        #{nick := Nick} ->
            case mod_muc:find_online_room(Room, MucHost) of
                {ok, Pid} ->
                    %% Members can also speak in channels where newcomers can't.
                    Me = my_jid(Key, Srv),
                    mod_muc_room:change_item_async(
                      Pid, jid:remove_resource(Me), affiliation, member, <<"">>),
                    ejabberd_router:route(
                      #presence{from = Me, to = jid:make(Room, MucHost, Nick),
                                sub_els = [#muc{history = #muc_history{maxstanzas = 0},
                                                password = room_password(Pid)}]}),
                    set_channel(Key, Channel, Srv);
                error ->
                    Srv % start_room tells us when it exists
            end
    end.

room_password(Pid) ->
    case mod_muc_room:get_config(Pid) of
        {ok, #config{password_protected = true, password = Password}} -> Password;
        _ -> undefined
    end.

leave({Room, MucHost} = Key, #channel{nick = Nick}, Srv) when Nick /= undefined ->
    ejabberd_router:route(#presence{type = unavailable, from = my_jid(Key, Srv),
                                    to = jid:make(Room, MucHost, Nick)});
leave(_, _, _) ->
    ok.

my_jid({Room, _MucHost}, #srv{server_host = ServerHost}) ->
    jid:make(Room, opt(ServerHost, host), <<"llm">>).

room_name({Room, MucHost}) -> <<Room/binary, "@", MucHost/binary>>.

handle_packet(#presence{type = error} = Presence, _Nick, Key, Channel, Srv) ->
    ?WARNING_MSG("~ts: the assistant could not join: ~ts. Trying again in a minute",
                 [room_name(Key), xmpp:format_stanza_error(xmpp:get_error(Presence))]),
    erlang:send_after(60000, self(), {sync, Key}),
    set_channel(Key, Channel, Srv);
handle_packet(#presence{type = Type} = Presence, Nick, Key, Channel, Srv) ->
    Codes = case xmpp:get_subtag(Presence, #muc_user{}) of
                #muc_user{status_codes = C} -> C;
                _ -> []
            end,
    Self = lists:member(110, Codes),
    Renamed = lists:member(303, Codes),
    case Type of
        available when Self ->
            set_channel(Key, Channel#channel{nick = Nick}, Srv);
        unavailable when Nick == Channel#channel.nick, not Renamed ->
            ?INFO_MSG("~ts: the assistant was removed from the channel", [room_name(Key)]),
            set_channel(Key, undefined, Srv);
        _ -> Srv
    end;
handle_packet(#message{type = error} = Msg, _Nick, Key, _Channel, Srv) ->
    ?WARNING_MSG("~ts: a message from the assistant was refused: ~ts",
                 [room_name(Key), xmpp:format_stanza_error(xmpp:get_error(Msg))]),
    Srv;
handle_packet(#message{type = groupchat} = Msg, Nick, Key, Channel, Srv) ->
    case xmpp:has_subtag(Msg, #delay{stamp = {0, 0, 0}}) of
        true -> Srv;
        false -> handle_message(Msg, Nick, Key, Channel, Srv)
    end;
handle_packet(_, _, _, _, Srv) ->
    Srv.

%%--------------------------------------------------------------------
%% Messages in the channel
%%--------------------------------------------------------------------

handle_message(Msg, Nick, Key, #channel{log = Log} = Channel, Srv) ->
    Body = xmpp:get_text(Msg#message.body),
    Blank = string:trim(Body) == <<"">>,
    Encrypted = find_el(Msg, <<"encryption">>, ?NS_EME) /= false, % the body is only a placeholder
    Mine = Nick == Channel#channel.nick,
    %% The ID the channel gave it. Others may be in there too: the sender can
    %% add any that don't claim to be from the channel.
    StanzaId = case [I || #stanza_id{by = #jid{luser = U, lserver = S}, id = I}
                              <- xmpp:get_subtags(Msg, #stanza_id{by = #jid{}}),
                          {U, S} == Key] of
                   [I | _] -> I;
                   [] -> undefined
               end,
    case {xmpp:get_subtag(Msg, #message_retract{}), find_el(Msg, <<"replace">>, ?NS_CORRECT)} of
        {#message_retract{id = Id}, _} ->
            %% Deleted messages leave the conversation too. Moderators'
            %% deletions come from the channel itself; users can only delete
            %% their own messages.
            Log1 = [E || E <- Log,
                         not (maps:get(stanza_id, E) == Id andalso
                              (Nick == <<"">> orelse maps:get(nick, E) == Nick))],
            set_channel(Key, Channel#channel{log = Log1}, Srv);
        _ when Mine ->
            %% Our own message coming back, now with the ID to delete it by.
            Log1 = [case E of
                        #{id := Id} when Id == Msg#message.id -> E#{stanza_id := StanzaId};
                        _ -> E
                    end || E <- Log],
            set_channel(Key, Channel#channel{log = Log1}, Srv);
        _ when Nick == <<"">>; Blank; Encrypted ->
            Srv;
        {_, #xmlel{} = Replace} ->
            Target = fxml:get_tag_attr_s(<<"id">>, Replace),
            Log1 = [case E of
                        #{id := Target, nick := Nick} -> E#{body := Body};
                        _ -> E
                    end || E <- Log],
            set_channel(Key, Channel#channel{log = Log1}, Srv);
        _ ->
            case string:trim(Body) of
                <<"!reset">> ->
                    cancel_job(Channel),
                    notice(<<"Starting over: I've forgotten the conversation so far.">>, Key, Srv),
                    set_channel(Key, Channel#channel{log = [], job = undefined, pending = false}, Srv);
                _ ->
                    Entry = #{ref => make_ref(), role => user, nick => Nick, body => Body,
                              id => Msg#message.id, stanza_id => StanzaId},
                    Channel1 = Channel#channel{log = last(?MAX_HISTORY, Log ++ [Entry])},
                    maybe_answer(Msg, Body, Key, Channel1, Srv)
            end
    end.

find_el(Msg, Name, NS) ->
    Matches = [El || #xmlel{name = N} = El <- xmpp:get_els(Msg),
                     N == Name, fxml:get_tag_attr_s(<<"xmlns">>, El) == NS],
    case Matches of
        [El | _] -> El;
        [] -> false
    end.

last(N, List) -> lists:nthtail(max(0, length(List) - N), List).

maybe_answer(Msg, Body, Key, Channel, #srv{server_host = ServerHost} = Srv) ->
    #{mention_only := MentionOnly} = get_settings(ServerHost, Key),
    case not MentionOnly orelse mentions(Body, Channel#channel.nick) of
        false -> set_channel(Key, Channel, Srv);
        true ->
            case within_limit(Msg, Srv) of
                {false, Srv1} -> set_channel(Key, Channel, Srv1);
                {true, Srv1} when Channel#channel.job /= undefined ->
                    %% One request at a time; answer it after this one.
                    set_channel(Key, Channel#channel{pending = true}, Srv1);
                {true, Srv1} -> start_job(Key, Channel, Srv1)
            end
    end.

mentions(Body, Nick) ->
    Regex = [<<"(?<!\\w)\\Q">>, Nick, <<"\\E(?!\\w)">>],
    try re:run(Body, Regex, [unicode, ucp, caseless, {capture, none}]) == match
    catch _:_ -> false
    end.

%% A token bucket per user: rate_limit messages, refilled over a minute.
within_limit(Msg, #srv{server_host = ServerHost, limits = Limits} = Srv) ->
    Max = opt(ServerHost, rate_limit),
    Now = erlang:monotonic_time(millisecond),
    %% mod_muc_room adds the sender's real address for local use.
    Sender = xmpp:get_meta(Msg, muc_sender_real_jid, xmpp:get_from(Msg)),
    User = jid:remove_resource(jid:tolower(Sender)),
    {Balance, Time, Warned} = maps:get(User, Limits, {Max, Now, false}),
    Balance1 = min(Max, Balance + (Now - Time) * Max / 60000),
    %% Users who have been quiet for a minute are back at the maximum.
    Limits1 = maps:filter(fun(_, {_, T, _}) -> Now - T < 60000 end, Limits),
    if Balance1 >= 1 ->
            {true, Srv#srv{limits = Limits1#{User => {Balance1 - 1, Now, false}}}};
       true ->
            Warned orelse
                ejabberd_router:route(
                  #message{type = groupchat, id = p1_rand:get_string(),
                           from = jid:make(
                                    (xmpp:get_from(Msg))#jid.luser, (xmpp:get_from(Msg))#jid.lserver,
                                    maps:get(nick, get_settings(ServerHost, room_key(Msg)))),
                           to = Sender,
                           body = xmpp:mk_text(<<"You're sending messages faster than I can answer. "
                                                 "Try again in a minute.">>)}),
            {false, Srv#srv{limits = Limits1#{User => {Balance1, Now, true}}}}
    end.

room_key(Msg) ->
    #jid{luser = Room, lserver = MucHost} = xmpp:get_from(Msg),
    {Room, MucHost}.

%%--------------------------------------------------------------------
%% Asking the model
%%--------------------------------------------------------------------

start_job(Key, #channel{log = Log, nick = Nick} = Channel, #srv{server_host = ServerHost} = Srv) ->
    #{model := Model, temperature := Temperature, top_p := TopP, max_tokens := MaxTokens,
      thinking := Thinking} = Settings = get_settings(ServerHost, Key),
    Request = #{messages => build_messages(Log, Nick, Settings, opt(ServerHost, max_context_chars)),
                temperature => Temperature,
                top_p => TopP,
                max_tokens => MaxTokens,
                stream => false,
                chat_template_kwargs => #{enable_thinking => Thinking}},
    Request1 = case Model of
                   <<"">> -> Request;
                   _ -> Request#{model => Model}
               end,
    say(#message{sub_els = [#chatstate{type = composing}]}, Key, Srv),
    {ok, RequestId} =
        httpc:request(post,
                      {api_url(ServerHost), [{"connection", "close"}], "application/json",
                       misc:json_encode(Request1)},
                      [{timeout, opt(ServerHost, timeout)}, {connect_timeout, 10000}],
                      [{sync, false}, {body_format, binary}]),
    #{ref := LastRef} = lists:last(Log),
    set_channel(Key, Channel#channel{job = {RequestId, LastRef}, pending = false}, Srv).

api_url(ServerHost) ->
    binary_to_list(string:trim(opt(ServerHost, api_url), trailing, "/")) ++ "/chat/completions".

%% Closing the connection makes the server stop generating.
cancel_job(#channel{job = {RequestId, _}}) -> httpc:cancel_request(RequestId);
cancel_job(_) -> ok.

build_messages(Log, Nick, #{system_prompt := Prompt, history := History}, MaxChars) ->
    System = <<"This is a group chat. Each message starts with the nickname of whoever sent it. "
               "Your own nickname is ", Nick/binary, ". Don't start your replies with a nickname.">>,
    System1 = case string:trim(Prompt) of
                  <<"">> -> System;
                  P -> <<P/binary, "\n\n", System/binary>>
              end,
    Recent = fit(lists:reverse(last(History, Log)), MaxChars, []),
    %% Many chat templates insist on user and assistant taking turns, starting
    %% with the user, so join messages that follow each other.
    Turns = lists:foldl(
              fun(#{role := Role, content := Content}, [#{role := Role, content := Before} = T | Ts]) ->
                      [T#{content := <<Before/binary, "\n", Content/binary>>} | Ts];
                 (#{role := assistant}, []) -> [];
                 (Turn, Ts) -> [Turn | Ts]
              end, [], [turn(E, MaxChars) || E <- Recent]),
    [#{role => system, content => System1} | lists:reverse(Turns)].

%% The most recent messages that fit, but always the last one.
fit([#{body := Body} = E | Es], Left, Acc) when Acc == []; byte_size(Body) =< Left ->
    fit(Es, Left - byte_size(Body), [E | Acc]);
fit(_, _, Acc) ->
    Acc.

turn(#{role := Role, nick := Nick, body := Body}, MaxChars) ->
    Text = if byte_size(Body) > MaxChars -> string:slice(Body, 0, MaxChars);
              true -> Body
           end,
    case Role of
        user -> #{role => user, content => <<Nick/binary, ": ", Text/binary>>};
        assistant -> #{role => assistant, content => Text}
    end.

finish_job(Result, Key, #channel{job = {_, LastRef}, log = Log, nick = Nick} = Channel, Srv) ->
    Log1 = case parse_result(Result) of
               {ok, Content, FinishReason} ->
                   case clean_reply(Content, [Nick | [N || #{nick := N} <- Log]]) of
                       <<"">> when FinishReason == <<"length">> ->
                           notice(<<"Sorry, I ran out of space before I got to an answer. "
                                    "(The maximum reply length may be too low.)">>, Key, Srv),
                           Log;
                       <<"">> ->
                           notice(<<"Sorry, the language model returned an empty answer.">>, Key, Srv),
                           Log;
                       Text ->
                           Id = p1_rand:get_string(),
                           say(#message{id = Id, body = xmpp:mk_text(Text),
                                        sub_els = [#chatstate{type = active}]}, Key, Srv),
                           Entry = #{ref => make_ref(), role => assistant, nick => Nick, body => Text,
                                     id => Id, stanza_id => undefined},
                           insert_after(LastRef, Entry, Log)
                   end;
               {error, Notice, Reason} ->
                   %% ~p, because the server's response may not be valid UTF-8.
                   ?ERROR_MSG("~ts: request to the LLM server failed: ~p",
                              [room_name(Key), binary:part(Reason, 0, min(500, byte_size(Reason)))]),
                   notice(Notice, Key, Srv),
                   Log
           end,
    Channel1 = Channel#channel{job = undefined, log = Log1},
    %% The message we were still to answer may have been deleted meanwhile.
    case last(1, Log1) of
        [#{role := user, ref := Ref}] when Ref /= LastRef, Channel#channel.pending ->
            start_job(Key, Channel1, Srv);
        _ ->
            set_channel(Key, Channel1#channel{pending = false}, Srv)
    end.

%% The reply goes after the last message the model saw: newer ones are still
%% unanswered. (If that one has been deleted, it goes first.)
insert_after(Ref, Entry, Log) ->
    {After, Before} = lists:splitwith(fun(#{ref := R}) -> R /= Ref end, lists:reverse(Log)),
    lists:reverse(Before) ++ [Entry | lists:reverse(After)].

parse_result({{_, 200, _}, _Headers, Body}) ->
    try misc:json_decode(Body) of
        #{<<"choices">> := [#{<<"message">> := Message} = Choice | _]} ->
            Content = case Message of
                          #{<<"content">> := C} when is_binary(C) -> C;
                          _ -> <<"">>
                      end,
            {ok, Content, maps:get(<<"finish_reason">>, Choice, undefined)};
        _ -> http_error(Body)
    catch _:_ -> http_error(Body)
    end;
parse_result({{_, Code, _}, _Headers, Body}) ->
    http_error(<<(integer_to_binary(Code))/binary, " ", Body/binary>>);
parse_result({error, timeout}) ->
    {error, <<"Sorry, the language model took too long to answer.">>, <<"timeout">>};
parse_result({error, Reason}) ->
    {error, <<"Sorry, I can't reach the language model right now.">>,
     iolist_to_binary(io_lib:format("~0p", [Reason]))}.

http_error(Body) ->
    {error, <<"Sorry, the language model returned an error.">>, Body}.

%% Make the model's text safe to send, and remove a "nickname: " at the start:
%% models sometimes copy that from the other messages, with their own nickname
%% or that of the person they're answering. It can also come after an opening
%% like "*sighs*".
clean_reply(Text, Nicks) ->
    Text1 = string:trim(<< <<C/utf8>> || <<C/utf8>> <= Text,
                                         C >= 32 orelse C == $\n orelse C == $\t,
                                         C /= 127, C /= 16#FFFE, C /= 16#FFFF >>),
    OpeningSize = case re:run(Text1, <<"^\\*[^*\\n]+\\*\\s*">>, [{capture, first, index}]) of
                      {match, [{0, Size}]} -> Size;
                      nomatch -> 0
                  end,
    <<Opening:OpeningSize/binary, Rest/binary>> = Text1,
    Lower = string:lowercase(Rest),
    case [N || N <- Nicks, string:prefix(Lower, <<(string:lowercase(N))/binary, ":">>) /= nomatch] of
        [N | _] ->
            Rest1 = string:trim(string:slice(Rest, string:length(N) + 1)),
            <<Opening/binary, Rest1/binary>>;
        [] -> Text1
    end.

%%--------------------------------------------------------------------
%% Posting as the assistant
%%--------------------------------------------------------------------

say(Msg, {Room, MucHost} = Key, Srv) ->
    ejabberd_router:route(Msg#message{type = groupchat, from = my_jid(Key, Srv),
                                      to = jid:make(Room, MucHost)}).

%% Something about the assistant rather than from the model. Not archived.
notice(Text, Key, Srv) ->
    say(#message{id = p1_rand:get_string(), body = xmpp:mk_text(Text),
                 sub_els = [#chatstate{type = active}, #hint{type = 'no-store'}]}, Key, Srv).
