%% The entitlement-refused WARNING is emitted on every refused dispatch.
%% In production that flooded the master's log ring (~3600 near-identical
%% lines a day for two models), drowning everything else. The pure seam
%% decides, per {provider, model} key, whether THIS refusal may log: the
%% first one always, then at most one per window. Counters and the
%% refusal itself are untouched — only the log line is throttled.
-module(janus_lb_refusal_throttle_tests).

-include_lib("eunit/include/eunit.hrl").
-include_lib("kernel/include/logger.hrl").

-export([log/2]).

-define(WINDOW, 60_000).

first_occurrence_logs_test() ->
    {Allowed, Last} = janus_lb:refusal_log_allowed(k, 1000, #{}),
    ?assert(Allowed),
    ?assertEqual(#{k => 1000}, Last).

same_key_inside_window_is_suppressed_test() ->
    {Allowed, Last} = janus_lb:refusal_log_allowed(k, 1000 + ?WINDOW - 1, #{k => 1000}),
    ?assertNot(Allowed),
    ?assertEqual(#{k => 1000}, Last).

same_key_at_window_edge_logs_test() ->
    {Allowed, Last} = janus_lb:refusal_log_allowed(k, 1000 + ?WINDOW, #{k => 1000}),
    ?assert(Allowed),
    ?assertEqual(#{k => 1000 + ?WINDOW}, Last).

different_key_logs_immediately_test() ->
    {Allowed, Last} = janus_lb:refusal_log_allowed(k2, 1000 + 1, #{k => 1000}),
    ?assert(Allowed),
    ?assertEqual(#{k => 1000, k2 => 1001}, Last).

empty_map_must_not_match_everything_test() ->
    %% `#{}` matches EVERY map: a naive `Last of #{} -> ...` branch would
    %% treat a non-empty map as empty. A non-empty map with ANOTHER key
    %% must still take the normal path for the key under test.
    {Allowed, _} = janus_lb:refusal_log_allowed(k, 5, #{other => 1}),
    ?assert(Allowed).

%%% Stateful wrapper: ETS-backed last-log times, bounded key count.

wrapper_test_() ->
    {setup, fun wrapper_setup/0, fun wrapper_cleanup/1,
        {inorder, [
            fun wrapper_table_is_heir_owned_like_its_siblings/0,
            fun wrapper_logs_once_per_key_per_window/0,
            fun wrapper_never_touches_the_counter/0,
            fun wrapper_table_is_bounded/0
        ]}}.

wrapper_setup() ->
    %% Start the real gen_server: the throttle table must live and die
    %% with the LB exactly like its six sibling tables (heir'd), never
    %% be created lazily by whichever caller gets there first.
    {ok, Lb} = janus_lb:start_link(),
    catch ets:delete_all_objects(janus_lb_refusal_log),
    Lb.

wrapper_cleanup(Lb) ->
    logger:set_primary_config(level, debug),
    catch gen_server:stop(Lb),
    ok.

%% The table exists BEFORE any refusal is logged, and is owned by the
%% LB (or its heir), not by the first caller.
wrapper_table_is_heir_owned_like_its_siblings() ->
    ?assertNotEqual(undefined, ets:whereis(janus_lb_refusal_log)),
    ?assertEqual(0, ets:info(janus_lb_refusal_log, size)),
    Owner = ets:info(janus_lb_refusal_log, owner),
    Heir = ets:info(janus_lb_refusal_log, heir),
    ?assert(Owner =/= self()),
    ?assert(Owner =/= undefined orelse Heir =/= undefined).

%% Capture the warning this process would emit.
capture_warnings(Fun) ->
    logger:set_primary_config(level, debug),
    %% The handler callback runs in the HANDLER's process, so `self()`
    %% there is not this test: pass our pid through the handler config.
    ok = logger:add_handler(?MODULE, ?MODULE, #{level => warning, test_pid => self()}),
    Fun(),
    %% remove_handler is synchronous (flushes pending events for it).
    logger:remove_handler(?MODULE),
    receive
        {log, Event} -> Event
    after 500 -> none
    end.

log(#{level := warning} = Event, #{test_pid := Pid}) -> Pid ! {log, Event};
log(_Event, _Config) -> ok.

wrapper_logs_once_per_key_per_window() ->
    %% First call logs.
    ?assertMatch(#{msg := {report, #{what := janus_entitlement_refused}}}, capture_warnings(fun() -> janus_lb:log_entitlement_refused(1, <<"m">>, 2) end)),
    %% Second call, same key, same window: suppressed.
    ?assertEqual(none, capture_warnings(fun() -> janus_lb:log_entitlement_refused(1, <<"m">>, 2) end)),
    %% Different key: logs.
    ?assertMatch(#{msg := {report, #{what := janus_entitlement_refused}}}, capture_warnings(fun() -> janus_lb:log_entitlement_refused(1, <<"other">>, 1) end)).

wrapper_never_touches_the_counter() ->
    %% The wrapper bumps NOTHING: the call sites keep their own
    %% bump_stat(entitlement_refused), so counting cannot be throttled
    %% by construction. Three calls => counter still absent/zero.
    janus_lb:log_entitlement_refused(7, <<"c">>, 1),
    janus_lb:log_entitlement_refused(7, <<"c">>, 1),
    janus_lb:log_entitlement_refused(7, <<"c">>, 1),
    ?assertEqual(0, maps:get(entitlement_refused, janus_lb:stats(), 0)),
    %% And the real counter, bumped the way the call sites do, counts
    %% every refusal regardless of the wrapper's throttle state.
    janus_lb:bump_stat(entitlement_refused),
    janus_lb:bump_stat(entitlement_refused),
    janus_lb:bump_stat(entitlement_refused),
    ?assertEqual(3, maps:get(entitlement_refused, janus_lb:stats())).

wrapper_table_is_bounded() ->
    [janus_lb:log_entitlement_refused(1, integer_to_binary(K), 1) || K <- lists:seq(1, 1050)],
    ?assert(ets:info(janus_lb_refusal_log, size) =< 1000).
