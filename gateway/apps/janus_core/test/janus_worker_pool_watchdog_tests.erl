%% Pure watchdog restart decision — consecutive available probe
%% failures trip a restart; knob-off and backoff never do.
-module(janus_worker_pool_watchdog_tests).

-include_lib("eunit/include/eunit.hrl").

knob_off_clears_and_skips_test() ->
    ?assertEqual({ok, 0}, janus_worker_pool_watchdog:decide(false, 99, 3, 1000, 0)).

under_threshold_counts_test() ->
    ?assertEqual({ok, 1}, janus_worker_pool_watchdog:decide(true, 0, 3, 1000, 0)),
    ?assertEqual({ok, 2}, janus_worker_pool_watchdog:decide(true, 1, 3, 1000, 0)).

hits_threshold_restarts_test() ->
    ?assertEqual({restart, 0}, janus_worker_pool_watchdog:decide(true, 2, 3, 1000, 0)).

backoff_holds_fails_test() ->
    %% Still inside backoff window — do not advance toward restart.
    ?assertEqual({ok, 2}, janus_worker_pool_watchdog:decide(true, 2, 3, 1000, 5000)).
