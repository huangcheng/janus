%%%-------------------------------------------------------------------
%%% @doc Sticky drain persistence for `janus_worker_pool`.
%%%
%%% Owns the `worker_sticky_drained` table I/O: boot-time load (fail
%%% closed) and best-effort insert/delete. Insert/delete run OFF the
%%% pool gen_server mailbox so a slow Postgres write cannot wedge
%%% `available` / pick / drain handling — the pool updates in-memory
%%% sticky membership first; the table is eventual.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_worker_pool_sticky).

-export([
    load/0,
    insert_async/1,
    delete_async/1,
    %% Sync variants kept for boot / tests; production pool uses async.
    insert/1,
    delete/1,
    %% Pure seams (characterization eunit).
    node_name_bin/1,
    row_node/1,
    parse_node_name/1,
    rewrite_pg/1
]).

%%%===================================================================
%%% Public API
%%%===================================================================

%% @doc Boot-time sticky set. Empty-on-failure would re-admit drained
%% workers — refuse and let the supervisor retry.
-spec load() -> [node()].
load() ->
    case q(<<"SELECT node_name FROM worker_sticky_drained">>, []) of
        {ok, Rows} ->
            lists:filtermap(
                fun(R) ->
                    case row_node(R) of
                        {ok, Node} ->
                            {true, Node};
                        {error, Bad} ->
                            logger:error(#{
                                what => janus_worker_pool_sticky_bad_row,
                                row => Bad
                            }),
                            false
                    end
                end,
                Rows
            );
        {error, Reason} ->
            logger:error(#{what => janus_worker_pool_sticky_load_failed, reason => Reason}),
            error({sticky_load_failed, Reason})
    end.

%% @doc Fire-and-forget sticky INSERT. Caller has already updated
%% in-memory sticky membership; DB failure is logged, never raised.
-spec insert_async(node()) -> ok.
insert_async(Node) when is_atom(Node) ->
    _ = spawn(fun() -> insert(Node) end),
    ok.

%% @doc Fire-and-forget sticky DELETE. Same contract as insert_async/1.
-spec delete_async(node()) -> ok.
delete_async(Node) when is_atom(Node) ->
    _ = spawn(fun() -> delete(Node) end),
    ok.

-spec insert(node()) -> ok.
insert(Node) when is_atom(Node) ->
    Name = node_name_bin(Node),
    case
        q(
            <<
                "INSERT INTO worker_sticky_drained (node_name) VALUES (?) "
                "ON CONFLICT (node_name) DO NOTHING"
            >>,
            [Name]
        )
    of
        {ok, _} ->
            ok;
        {error, Reason} ->
            logger:warning(#{
                what => janus_worker_pool_sticky_insert_failed,
                node => Node,
                reason => Reason
            }),
            ok
    end.

-spec delete(node()) -> ok.
delete(Node) when is_atom(Node) ->
    Name = node_name_bin(Node),
    case q(<<"DELETE FROM worker_sticky_drained WHERE node_name = ?">>, [Name]) of
        {ok, _} ->
            ok;
        {error, Reason} ->
            logger:warning(#{
                what => janus_worker_pool_sticky_delete_failed,
                node => Node,
                reason => Reason
            }),
            ok
    end.

%%%===================================================================
%%% Pure seams (eunit)
%%%===================================================================

-spec node_name_bin(node()) -> binary().
node_name_bin(Node) when is_atom(Node) ->
    atom_to_binary(Node, utf8).

-spec row_node(term()) -> {ok, node()} | {error, term()}.
row_node([Name]) ->
    row_node(Name);
row_node({Name}) ->
    row_node(Name);
row_node(Name) when is_atom(Name) ->
    {ok, Name};
row_node(Name) when is_binary(Name) ->
    parse_node_name(Name);
row_node(Name) when is_list(Name) ->
    parse_node_name(list_to_binary(Name));
row_node(Other) ->
    {error, Other}.

%% Bound atom creation: Erlang long names look like name@host; reject
%% empty / oversized / @-less TEXT before binary_to_atom.
-spec parse_node_name(binary()) -> {ok, node()} | {error, binary()}.
parse_node_name(Bin) when is_binary(Bin) ->
    Size = byte_size(Bin),
    case Size > 0 andalso Size =< 255 andalso binary:match(Bin, <<"@">>) =/= nomatch of
        true ->
            {ok, binary_to_atom(Bin, utf8)};
        false ->
            {error, Bin}
    end.

-spec rewrite_pg(binary()) -> binary().
rewrite_pg(Sql) ->
    rewrite_pg(Sql, 1).

%%%===================================================================
%%% Internals
%%%===================================================================

q(Sql, Params) ->
    try
        case janus_db_conn:backend() of
            postgres -> janus_db_conn:query(rewrite_pg(Sql), Params);
            _ -> janus_db_conn:query(Sql, Params)
        end
    catch
        Class:Reason -> {error, {Class, Reason}}
    end.

rewrite_pg(<<"?", Rest/binary>>, N) ->
    <<"$", (integer_to_binary(N))/binary, (rewrite_pg(Rest, N + 1))/binary>>;
rewrite_pg(<<C, Rest/binary>>, N) ->
    <<C, (rewrite_pg(Rest, N))/binary>>;
rewrite_pg(<<>>, _N) ->
    <<>>.
