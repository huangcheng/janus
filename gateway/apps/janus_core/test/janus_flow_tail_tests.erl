%%%-------------------------------------------------------------------
%%% @doc EUnit for janus_flow_tail: the knob resolve (settings row →
%%% boot env → off), the no-op while off, the event `note/2` assembles
%%% from the request process's dictionary, and the cursor contract
%%% (`reset`, `gap`, overflow).
%%% @end
%%%-------------------------------------------------------------------
-module(janus_flow_tail_tests).

-export([setup/0, cleanup/1]).
-include_lib("eunit/include/eunit.hrl").

-define(PT_CFG, {janus, flow_tail_cfg}).
-define(PT_ENV, {janus_flow_tail, env_enabled}).
-define(ENV_KEY, "JANUS_FLOW_TAIL").

-define(ROUTE, #{
    model_id => 7,
    provider_id => <<"3">>,
    upstream_model_id => <<"upstream-1">>
}).

%% A fresh ring per test: the server is linked under a setup fixture so
%% a failing assertion cannot leak a registered name into the next test,
%% and no test counts events pushed by another.
flow_tail_test_() ->
    {inorder, [
        ring(fun knob_off_is_a_noop/0),
        ring(fun settings_row_wins_over_env/0),
        ring(fun event_shape/0),
        ring(fun cursor/0),
        ring(fun reset_on_boot_change/0),
        ring(fun gap_after_overflow/0)
    ]}.

ring(Fun) ->
    {setup, fun setup/0, fun cleanup/1, Fun}.

setup() ->
    erase_knobs(),
    {ok, Pid} = janus_flow_tail:start_link(),
    Pid.

cleanup(Pid) ->
    catch gen_server:stop(Pid),
    erase_knobs(),
    ok.

erase_knobs() ->
    catch persistent_term:erase(?PT_CFG),
    catch persistent_term:erase(?PT_ENV),
    os:unsetenv(?ENV_KEY),
    [erase(K) || K <- [janus_requested_model, janus_auto_tier, janus_auto_decided, janus_failover_attempt]],
    ok.

%% `note/2` is a cast, so reading the ring right after would race the
%% server; the call is a synchronous barrier (no fixed sleep to flake on
%% a loaded box).
barrier() ->
    ok = gen_server:call(janus_flow_tail, barrier),
    ok.

push(N) ->
    [ok = janus_flow_tail:note(?ROUTE, empty) || _ <- lists:seq(1, N)],
    barrier().

idxes(Page) ->
    [maps:get(idx, E) || E <- maps:get(events, Page)].

%% Step 1 — the shipped default: no settings row, no env => off, and a
%% pick records nothing.
knob_off_is_a_noop() ->
    ?assertEqual(false, janus_flow_tail:enabled()),
    ok = janus_flow_tail:note(?ROUTE, {ok, 'janus@w1'}),
    barrier(),
    {ok, Meta} = janus_flow_tail:meta(),
    ?assertEqual(1, maps:get(next_idx, Meta)),
    ?assertEqual(0, maps:get(overflow_count, Meta)),
    ok.

%% Step 2 — resolve order: the boot env turns it on, and a settings row
%% wins over the env in both directions.
settings_row_wins_over_env() ->
    os:putenv(?ENV_KEY, "1"),
    ?assertEqual(true, janus_flow_tail:enabled()),
    persistent_term:put(?PT_CFG, #{<<"enabled">> => false}),
    ?assertEqual(false, janus_flow_tail:enabled()),
    persistent_term:put(?PT_CFG, #{<<"enabled">> => true}),
    ?assertEqual(true, janus_flow_tail:enabled()),
    ok.

%% Step 3 — the event is assembled from THIS process's dictionary (the
%% request's), the route map and the pick's answer.
event_shape() ->
    persistent_term:put(?PT_CFG, #{<<"enabled">> => true}),
    %% An auto-routed second attempt, dispatched to a worker.
    put(janus_agent_key_id, 42),
    put(janus_requested_model, <<"janus-auto">>),
    put(janus_auto_tier, fast),
    put(janus_auto_decided, cache),
    put(janus_failover_attempt, 2),
    ok = janus_flow_tail:note(?ROUTE, {ok, 'janus@w1'}),
    %% A first attempt the capacity floor raised: the rule tuple keeps
    %% only its tag; an empty pick means the master executes locally.
    put(janus_auto_decided, {floor, cache, fast, flagship}),
    erase(janus_failover_attempt),
    ok = janus_flow_tail:note(
        #{model_id => 7, provider_id => 3, upstream_model_id => <<"upstream-1">>}, empty
    ),
    %% A direct call to an unbound listing: no tier, no model row, and a
    %% pick with no calling token behind it.
    erase(janus_agent_key_id),
    erase(janus_auto_tier),
    erase(janus_auto_decided),
    ok = janus_flow_tail:note(
        #{provider_id => 3, upstream_model_id => <<"listing-x">>}, empty
    ),
    barrier(),
    {ok, Page} = janus_flow_tail:recent_after(<<"unknown-boot">>, 0, 10),
    ?assertEqual(true, maps:get(reset, Page)),
    [A, B, C] = maps:get(events, Page),
    ?assertEqual(
        #{
            requested => <<"janus-auto">>,
            key_id => <<"42">>,
            tier => <<"fast">>,
            decided => <<"cache">>,
            attempt => 2,
            model_id => <<"7">>,
            provider_id => <<"3">>,
            upstream => <<"upstream-1">>,
            outcome => dispatched,
            node => <<"janus@w1">>
        },
        maps:without([boot_id, idx, ts_ms], A)
    ),
    ?assertEqual(<<"floor">>, maps:get(decided, B)),
    ?assertEqual(1, maps:get(attempt, B)),
    ?assertEqual(local, maps:get(outcome, B)),
    ?assertEqual(null, maps:get(node, B)),
    ?assertEqual(null, maps:get(tier, C)),
    ?assertEqual(null, maps:get(key_id, C)),
    ?assertEqual(<<"42">>, maps:get(key_id, B)),
    ?assertEqual(null, maps:get(decided, C)),
    ?assertEqual(null, maps:get(model_id, C)),
    ?assertEqual(<<"listing-x">>, maps:get(upstream, C)),
    %% Ring identity rides along: dense idx, one boot, a wall-clock ms.
    ?assertEqual([1, 2, 3], idxes(Page)),
    ?assertEqual(maps:get(boot_id, A), maps:get(boot_id, C)),
    ?assertEqual(36, byte_size(maps:get(boot_id, A))),
    ?assert(is_integer(maps:get(ts_ms, A))),
    ok.

%% Step 4 — the cursor: oldest first, Limit caps the page, a reader at
%% the head gets an empty page (never an error, never a gap).
cursor() ->
    persistent_term:put(?PT_CFG, #{<<"enabled">> => true}),
    push(3),
    {ok, #{boot_id := Boot}} = janus_flow_tail:recent_after(<<"nope">>, 0, 10),
    {ok, Page1} = janus_flow_tail:recent_after(Boot, 0, 2),
    ?assertEqual(false, maps:get(reset, Page1)),
    ?assertEqual(false, maps:get(gap, Page1)),
    ?assertEqual([1, 2], idxes(Page1)),
    {ok, Page2} = janus_flow_tail:recent_after(Boot, 2, 2),
    ?assertEqual([3], idxes(Page2)),
    {ok, Page3} = janus_flow_tail:recent_after(Boot, 3, 2),
    ?assertEqual([], maps:get(events, Page3)),
    ?assertEqual(false, maps:get(gap, Page3)),
    ok.

%% Step 5 — a reader from a previous boot is served from idx 0 on ours
%% and told to reseed.
reset_on_boot_change() ->
    persistent_term:put(?PT_CFG, #{<<"enabled">> => true}),
    push(2),
    {ok, Meta} = janus_flow_tail:meta(),
    Boot = maps:get(boot_id, Meta),
    {ok, Page} = janus_flow_tail:recent_after(<<"stale-boot">>, 999, 10),
    ?assertEqual(true, maps:get(reset, Page)),
    ?assertEqual(Boot, maps:get(boot_id, Page)),
    ?assertEqual([1, 2], idxes(Page)),
    ok.

%% Step 6 — the ring is bounded: the oldest are evicted and counted, and
%% a reader parked before the evictions is told it lost events.
gap_after_overflow() ->
    persistent_term:put(?PT_CFG, #{<<"enabled">> => true}),
    Cap = janus_flow_tail:capacity(),
    push(Cap + 2),
    {ok, Meta} = janus_flow_tail:meta(),
    ?assertEqual(2, maps:get(overflow_count, Meta)),
    ?assertEqual(3, maps:get(oldest_idx, Meta)),
    {ok, Page} = janus_flow_tail:recent_after(maps:get(boot_id, Meta), 0, 10),
    ?assertEqual(true, maps:get(gap, Page)),
    ?assertEqual(3, hd(idxes(Page))),
    %% A reader that already consumed the evicted events sees no gap.
    {ok, Caught} = janus_flow_tail:recent_after(maps:get(boot_id, Meta), Cap + 1, 10),
    ?assertEqual(false, maps:get(gap, Caught)),
    ok.
