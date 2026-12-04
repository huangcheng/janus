%% /stats/logs gains an additive `workers` section so the dashboard can
%% see worker log rings (workers run no reachable admin port). The
%% contract is knob-off transparency: with the relay knob off the JSON
%% has EXACTLY today's keys, byte for byte — an old dashboard or a
%% dashboard that never asked for the knob must never see a new key.
%% With the knob on, the key is present even when empty, so a consumer
%% can tell "relay on, no workers" from "relay off".
-module(janus_logs_json_tests).

-include_lib("eunit/include/eunit.hrl").

-define(E1, #{idx => 1, level => <<"info">>, what => <<"a">>}).
-define(PAGE, #{node => <<"w1">>, started_at => 7, events => [], total => 0}).

knob_off_has_exactly_today_keys_test() ->
    J = janus_gateway_stats:logs_json([?E1], 1, false, []),
    ?assertEqual([events, total], lists:sort(maps:keys(J))),
    ?assertEqual([?E1], maps:get(events, J)),
    ?assertEqual(1, maps:get(total, J)).

knob_on_empty_workers_test() ->
    J = janus_gateway_stats:logs_json([?E1], 1, true, []),
    ?assertEqual([events, total, workers], lists:sort(maps:keys(J))),
    ?assertEqual([], maps:get(workers, J)).

knob_on_passes_pages_through_test() ->
    J = janus_gateway_stats:logs_json([], 0, true, [?PAGE]),
    ?assertEqual([?PAGE], maps:get(workers, J)),
    ?assertEqual([], maps:get(events, J)),
    ?assertEqual(0, maps:get(total, J)).
