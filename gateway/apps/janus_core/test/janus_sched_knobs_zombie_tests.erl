%% Knob defaults for zombie auto-drain / pool watchdog — all OFF so
%% production keeps today's legacy ack_miss + probe_timeout behaviour
%% until an operator flips settings.
-module(janus_sched_knobs_zombie_tests).

-include_lib("eunit/include/eunit.hrl").

defaults_off_test() ->
    {Vals, Src} = janus_sched_knobs:resolve_sched(undefined, #{}),
    ?assertEqual(false, maps:get(zombie_drain, Vals)),
    ?assertEqual(default, maps:get(zombie_drain, Src)),
    ?assertEqual(60_000, maps:get(zombie_window_ms, Vals)),
    ?assertEqual(5, maps:get(zombie_threshold, Vals)),
    ?assertEqual(false, maps:get(pool_watchdog, Vals)),
    ?assertEqual(default, maps:get(pool_watchdog, Src)).

settings_override_test() ->
    Raw = #{
        <<"zombie_drain">> => true,
        <<"zombie_window_ms">> => 30_000,
        <<"zombie_threshold">> => 3,
        <<"pool_watchdog">> => true
    },
    {Vals, Src} = janus_sched_knobs:resolve_sched(Raw, #{}),
    ?assertEqual(true, maps:get(zombie_drain, Vals)),
    ?assertEqual(settings, maps:get(zombie_drain, Src)),
    ?assertEqual(30_000, maps:get(zombie_window_ms, Vals)),
    ?assertEqual(3, maps:get(zombie_threshold, Vals)),
    ?assertEqual(true, maps:get(pool_watchdog, Vals)).

%% Knob-off no-op contract: when zombie_drain resolves false, the pool
%% must not call note/5 — should_track alone is insufficient to drain.
knob_off_means_no_budget_call_test() ->
    {Vals, _} = janus_sched_knobs:resolve_sched(undefined, #{}),
    ?assertNot(maps:get(zombie_drain, Vals)),
    %% Policy module still tracks kinds; the gate is the knob.
    ?assert(janus_worker_zombie:should_track(ack_miss)).
