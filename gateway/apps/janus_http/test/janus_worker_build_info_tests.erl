%%%-------------------------------------------------------------------
%%% @doc worker_build_info rows: one series per pool member that
%%% reported a sha; members without one are omitted, never "unknown".
%%%-------------------------------------------------------------------
-module(janus_worker_build_info_tests).

-include_lib("eunit/include/eunit.hrl").

workers_with_shas_test() ->
    Workers = [
        #{node => 'janus@a', git_sha => <<"1111111">>},
        #{node => 'janus@b', git_sha => <<"2222222">>}
    ],
    ?assertEqual(
        [
            {worker_build_info, 1, #{<<"node">> => <<"janus@a">>, <<"commit">> => <<"1111111">>}},
            {worker_build_info, 1, #{<<"node">> => <<"janus@b">>, <<"commit">> => <<"2222222">>}}
        ],
        janus_http_metrics:worker_build_rows(Workers)
    ).

members_without_a_sha_are_omitted_test() ->
    Workers = [
        #{node => 'janus@a', git_sha => <<"unknown">>},
        #{node => 'janus@b', git_sha => <<>>},
        #{node => 'janus@c'},
        #{node => 'janus@d', git_sha => <<"deadbeef">>}
    ],
    ?assertEqual(
        [{worker_build_info, 1, #{<<"node">> => <<"janus@d">>, <<"commit">> => <<"deadbeef">>}}],
        janus_http_metrics:worker_build_rows(Workers)
    ).

empty_pool_test() ->
    ?assertEqual([], janus_http_metrics:worker_build_rows([])).
