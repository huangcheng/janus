%%%-------------------------------------------------------------------
%%% @doc Catalogue sync unions every key's `/models` answer: one key's
%%% view must never hide what another key can reach, and one bad key
%%% must never fail the provider.
%%%-------------------------------------------------------------------
-module(janus_model_sync_union_tests).

-include_lib("eunit/include/eunit.hrl").

union_keeps_each_keys_models_test() ->
    Results = [
        {1, {ok, [<<"a">>, <<"b">>]}},
        {2, {ok, [<<"b">>, <<"c">>]}}
    ],
    ?assertEqual(
        {ok, [<<"a">>, <<"b">>, <<"c">>]},
        janus_model_sync:merge_key_catalogues(Results)
    ).

one_good_key_is_enough_test() ->
    Results = [
        {1, {error, {http_status, 401}}},
        {2, {ok, [<<"x">>]}}
    ],
    ?assertEqual({ok, [<<"x">>]}, janus_model_sync:merge_key_catalogues(Results)).

all_failed_reports_every_key_test() ->
    Results = [
        {1, {error, {http_status, 401}}},
        {2, {error, {transport, timeout}}}
    ],
    ?assertEqual(
        {error, [
            {1, {http_status, 401}},
            {2, {transport, timeout}}
        ]},
        janus_model_sync:merge_key_catalogues(Results)
    ).

empty_input_is_an_error_test() ->
    ?assertEqual({error, []}, janus_model_sync:merge_key_catalogues([])).
