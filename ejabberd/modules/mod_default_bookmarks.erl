%%% mod_default_bookmarks: give every new account the channel list, so the
%%% default channels show up (and auto-join) in any client on first login.
%%% The ejabberd counterpart of Prosody's community mod_default_bookmarks.
%%%
%%% When an account is created (through an invite or by an admin), the rooms
%%% are written to the account's private XML bookmarks (XEP-0048) and then
%%% copied to PEP, where current clients look for them. The bookmarks carry no
%%% nickname, so each client joins with the user's own nickname (in the web
%%% client: the profile nickname, else the username).
%%%
%%%   mod_default_bookmarks:
%%%     rooms:
%%%       - jid: general@groups.localhost
%%%         name: general
%%%       - jid: news@groups.localhost
%%%         name: news
%%%         autojoin: false      # default true

-module(mod_default_bookmarks).
-behaviour(gen_mod).

-export([start/2, stop/1, reload/3, depends/2, mod_opt_type/1, mod_options/1, mod_doc/0]).
-export([register_user/2]).

-include("logger.hrl").
-include_lib("xmpp/include/xmpp.hrl").

start(Host, _Opts) ->
    ejabberd_hooks:add(register_user, Host, ?MODULE, register_user, 50).

stop(Host) ->
    ejabberd_hooks:delete(register_user, Host, ?MODULE, register_user, 50).

reload(_Host, _NewOpts, _OldOpts) -> ok.

depends(_Host, _Opts) -> [{mod_private, hard}, {mod_pubsub, soft}].

mod_opt_type(rooms) ->
    econf:list(
      econf:options(#{jid => econf:jid(),
                      name => econf:binary(),
                      autojoin => econf:bool()},
                    [{required, [jid]}])).

mod_options(_Host) -> [{rooms, []}].

mod_doc() -> #{desc => ["Bookmark a fixed list of rooms for every new account."]}.

register_user(User, Server) ->
    Rooms = gen_mod:get_module_opt(Server, ?MODULE, rooms),
    Conferences = [#bookmark_conference{
                      jid = proplists:get_value(jid, R),
                      name = proplists:get_value(name, R, <<>>),
                      autojoin = proplists:get_value(autojoin, R, true)}
                   || R <- Rooms],
    Storage = xmpp:encode(#bookmark_storage{conference = Conferences}),
    JID = jid:make(User, Server),
    case mod_private:set_data(JID, [{?NS_STORAGE_BOOKMARKS, Storage}]) of
        ok ->
            %% Copy to PEP; harmless if mod_pubsub's PEP isn't enabled.
            catch mod_private:bookmarks_to_pep(User, Server),
            ?INFO_MSG("Added ~B default bookmark(s) for ~ts",
                      [length(Conferences), jid:encode(JID)]);
        Err ->
            ?WARNING_MSG("Could not add default bookmarks for ~ts: ~p",
                         [jid:encode(JID), Err])
    end.
