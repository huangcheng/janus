%% Zombie failure-budget policy (auto-drain when ack_miss /
%% probe_ack_timeout pile up inside a wall-clock window).
-module(janus_worker_zombie_tests).

-include_lib("eunit/include/eunit.hrl").

-define(NODE, 'worker@host').
-define(OTHER, 'other@host').

%%%-------------------------------------------------------------------
%%% should_track
%%%-------------------------------------------------------------------

tracks_ack_and_probe_only_test() ->
    ?assert(janus_worker_zombie:should_track(ack_miss)),
    ?assert(janus_worker_zombie:should_track(probe_ack_timeout)),
    ?assertNot(janus_worker_zombie:should_track(send_fail)),
    ?assertNot(janus_worker_zombie:should_track(worker_rejected)).

%%%-------------------------------------------------------------------
%%% note / threshold / window
%%%-------------------------------------------------------------------

under_threshold_continues_test() ->
    B0 = janus_worker_zombie:new(),
    {continue, B1, 1} = janus_worker_zombie:note(B0, ?NODE, 1000, 60_000, 5),
    {continue, B2, 2} = janus_worker_zombie:note(B1, ?NODE, 2000, 60_000, 5),
    {continue, _B3, 3} = janus_worker_zombie:note(B2, ?NODE, 3000, 60_000, 5),
    ok.

hits_threshold_drains_and_clears_test() ->
    B0 = janus_worker_zombie:new(),
    {continue, B1, 1} = janus_worker_zombie:note(B0, ?NODE, 1000, 60_000, 3),
    {continue, B2, 2} = janus_worker_zombie:note(B1, ?NODE, 2000, 60_000, 3),
    {drain, B3, 3} = janus_worker_zombie:note(B2, ?NODE, 3000, 60_000, 3),
    %% Cleared so the next failure starts a fresh window.
    ?assertEqual(#{}, B3),
    {continue, _, 1} = janus_worker_zombie:note(B3, ?NODE, 4000, 60_000, 3),
    ok.

window_expiry_drops_old_failures_test() ->
    B0 = janus_worker_zombie:new(),
    {continue, B1, 1} = janus_worker_zombie:note(B0, ?NODE, 1000, 10_000, 3),
    {continue, B2, 2} = janus_worker_zombie:note(B1, ?NODE, 2000, 10_000, 3),
    %% 12 s later: both prior samples fall outside the 10 s window.
    {continue, _B3, 1} = janus_worker_zombie:note(B2, ?NODE, 14_000, 10_000, 3),
    ok.

per_node_isolation_test() ->
    B0 = janus_worker_zombie:new(),
    {continue, B1, 1} = janus_worker_zombie:note(B0, ?NODE, 1000, 60_000, 2),
    {continue, B2, 1} = janus_worker_zombie:note(B1, ?OTHER, 1100, 60_000, 2),
    {drain, B3, 2} = janus_worker_zombie:note(B2, ?NODE, 1200, 60_000, 2),
    %% Other node still has its single failure.
    ?assertEqual([1100], maps:get(?OTHER, B3)),
    ?assertEqual(false, maps:is_key(?NODE, B3)),
    ok.
