%% Characterization of the sticky-persistence peel seam
%% (`janus_worker_pool_sticky`): pure row/name/SQL helpers that used to
%% live at the bottom of `janus_worker_pool`. Pins parse bounds and
%% Postgres `?` → `$N` rewrite before any further sticky/zombie work.
-module(janus_worker_pool_sticky_tests).

-include_lib("eunit/include/eunit.hrl").

%%%-------------------------------------------------------------------
%%% parse_node_name / row_node
%%%-------------------------------------------------------------------

parse_accepts_long_name_test() ->
    ?assertEqual(
        {ok, 'worker@host.example'},
        janus_worker_pool_sticky:parse_node_name(<<"worker@host.example">>)
    ).

parse_rejects_empty_test() ->
    ?assertEqual({error, <<>>}, janus_worker_pool_sticky:parse_node_name(<<>>)).

parse_rejects_no_at_test() ->
    ?assertEqual(
        {error, <<"workerhost">>},
        janus_worker_pool_sticky:parse_node_name(<<"workerhost">>)
    ).

parse_rejects_oversized_test() ->
    Big = list_to_binary(["n@" | lists:duplicate(255, $x)]),
    ?assert(byte_size(Big) > 255),
    ?assertEqual({error, Big}, janus_worker_pool_sticky:parse_node_name(Big)).

row_node_unwraps_list_and_tuple_test() ->
    ?assertEqual({ok, 'a@b'}, janus_worker_pool_sticky:row_node([<<"a@b">>])),
    ?assertEqual({ok, 'a@b'}, janus_worker_pool_sticky:row_node({<<"a@b">>})),
    ?assertEqual({ok, 'a@b'}, janus_worker_pool_sticky:row_node('a@b')).

row_node_rejects_garbage_test() ->
    ?assertEqual({error, 42}, janus_worker_pool_sticky:row_node(42)).

node_name_bin_roundtrip_test() ->
    ?assertEqual(<<"w@h">>, janus_worker_pool_sticky:node_name_bin('w@h')).

%%%-------------------------------------------------------------------
%%% rewrite_pg
%%%-------------------------------------------------------------------

rewrite_pg_no_placeholders_test() ->
    Sql = <<"SELECT node_name FROM worker_sticky_drained">>,
    ?assertEqual(Sql, janus_worker_pool_sticky:rewrite_pg(Sql)).

rewrite_pg_numbered_placeholders_test() ->
    ?assertEqual(
        <<"INSERT INTO t (a) VALUES ($1) ON CONFLICT (a) DO NOTHING">>,
        janus_worker_pool_sticky:rewrite_pg(
            <<"INSERT INTO t (a) VALUES (?) ON CONFLICT (a) DO NOTHING">>
        )
    ),
    ?assertEqual(
        <<"DELETE FROM t WHERE a = $1 AND b = $2">>,
        janus_worker_pool_sticky:rewrite_pg(<<"DELETE FROM t WHERE a = ? AND b = ?">>)
    ).
