%%%-------------------------------------------------------------------
%%% @doc In-memory ring of recent log events for the dashboard Logs
%%% page. A logger handler mirrors events (level >= info) into an ETS
%%% ring buffer; the dashboard API reads the newest N with level
%%% filtering. File/stdout handlers are unaffected.
%%%
%%% Capacity 2000 lines, owner = this gen_server (restarted with the
%%% dashboard supervision tree). Ring index is a monotonic counter that
%%% resets at every boot. NOTE: a `?since=<idx>` cursor for live tailing
%%% is NOT implemented (recent/2 takes only N + level; /stats/logs
%%% accepts only ?limit=) — the dashboard puller re-reads the whole ring
%%% each poll and dedupes via ON CONFLICT + a per-node high-water mark.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_log_tail).

-behaviour(gen_server).

-export([start_link/0]).
-export([recent/2, tail_config/0, push/1]).
%% Worker relay (fleet log visibility): master fans out to each up
%% worker's ring and the dashboard ingests the pages as pseudo-nodes.
-export([node_page/1, relay_enabled/0, relay_pages/1]).
%% Exported for eunit: the RPC is injected so no distribution is needed.
-export([relay_fetch/4, relay_pages_over/4, short_node_name/1, boot_time/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, janus_log_tail).
-define(CAP, 2000).
-define(PT_RELAY, {janus_log_tail, relay_enabled}).
%% Ring boot time, written ONCE by the gen_server at init (its single
%% owner) and read lock-free wherever a page is assembled.
-define(PT_STARTED_AT, {janus_log_tail, started_at}).
%% Total fan-out budget. The dashboard puller allows ~3s per GET, so the
%% WHOLE fan-out must finish well under that even when every worker is
%% partitioned: the deadline is shared across workers, and each RPC gets
%% min(per-call cap, remaining budget). Budget exhausted => the remaining
%% workers are skipped for this cycle (absence, never an error).
-define(RELAY_TOTAL_BUDGET_MS, 1500).
-define(RELAY_RPC_TIMEOUT_MS, 1500).

-record(state, {next = 1 :: pos_integer()}).


%%%===================================================================
%%% API
%%%===================================================================

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% Newest-first list of at most N events at or above MinLevel (a
%% ?since= cursor is NOT implemented — see the module doc).
-spec recent(non_neg_integer(), atom() | undefined) -> {ok, [map()], pos_integer()}.
recent(N, MinLevel) when is_integer(N), N >= 0 ->
    try
        All = lists:reverse(ets:tab2list(?TAB)),
        Filtered = [E || {_, E} <- All, level_ge(maps:get(level, E), MinLevel)],
        {ok, lists:sublist(Filtered, N), ets:info(?TAB, size)}
    catch
        _:_ -> {ok, [], 0}
    end.

tail_config() ->
    #{capacity => ?CAP}.

%%===================================================================
%% Worker relay
%%===================================================================

%% This node's ring as one self-describing page. Safe on master AND
%% worker; `node` is the host part of the node name so the dashboard can
%% store it in gateway_log_events.node (workers have no gateway_nodes
%% row). `started_at` is 0 when the ring never started here: the
%% dashboard treats 0 as an unknown boot stamp and falls back to its
%% idx-based restart signal. There is deliberately no fallback to "now".
-spec node_page(non_neg_integer()) -> #{
    node => binary(),
    started_at => non_neg_integer(),
    events => [map()],
    total => non_neg_integer()
}.
node_page(Limit) when is_integer(Limit), Limit >= 0 ->
    {ok, Events, Total} = recent(Limit, undefined),
    #{
        node => short_node_name(node()),
        started_at => boot_time(),
        events => Events,
        total => Total
    }.

%% Boot time of the live ring, from its one owner. Defensive: a page
%% built where the ring is not running (not possible in production)
%% falls back to now rather than crashing the /stats/logs handler.
%% Boot time of the ring, read lock-free. The owner wrote it at init;
%% a miss means the ring never started here, which must not be papered
%% over with a drifting "now" (the puller would reset its mark every
%% cycle) — the page then carries 0 and the dashboard treats the boot
%% stamp as unknown.
-spec boot_time() -> non_neg_integer().
boot_time() ->
    try
        persistent_term:get(?PT_STARTED_AT)
    catch
        error:badarg -> 0
    end.

%% The dashboard stores this as gateway_log_events.node and the pool
%% rows key on it, so it must be UNIQUE PER MACHINE. Every fleet member
%% is named `janus@<host>`, so the distinguishing part is the HOST, not
%% the `janus` prefix (which would collapse every worker into one
%% pseudo-node). A name without `@` is already unique.
-spec short_node_name(node() | binary()) -> binary().
short_node_name(N) when is_atom(N) ->
    short_node_name(atom_to_binary(N, utf8));
short_node_name(Full) when is_binary(Full) ->
    case binary:split(Full, <<"@">>) of
        [_, Host] -> Host;
        [Only] -> Only
    end.

%% Boot-time env knob, read once into persistent_term (restart to
%% change — same contract as the scheduler knobs). Default OFF: knob-off
%% /stats/logs is byte-identical and no RPC is ever issued.
-spec relay_enabled() -> boolean().
relay_enabled() ->
    try
        persistent_term:get(?PT_RELAY)
    catch
        error:badarg ->
            Val = env_truthy(os:getenv("JANUS_WORKER_LOG_RELAY")),
            persistent_term:put(?PT_RELAY, Val),
            Val
    end.

env_truthy(false) ->
    false;
env_truthy("") ->
    false;
env_truthy(Val) when is_list(Val) ->
    lists:member(string:lowercase(Val), ["1", "true", "yes", "on"]);
env_truthy(_) ->
    false.

%% Master-side fan-out over the pool's up workers. Knob off or not the
%% master => [] without any RPC. A worker that is down, slow or on an
%% old beam is simply absent from the result: absence is the signal,
%% never an error entry on the wire.
-spec relay_pages(non_neg_integer()) -> [map()].
relay_pages(Limit) ->
    case relay_enabled() andalso is_master() of
        true ->
            Rows = maps:get(workers, safe_sched_stats(), []),
            relay_pages_over(up_worker_nodes(Rows), Limit, fun rpc_call/4, ?RELAY_TOTAL_BUDGET_MS);
        false ->
            []
    end.

%% Fan-out over `Nodes` sharing ONE deadline of `BudgetMs` total. Each
%% call is capped at an equal share of the remaining budget across the
%% workers still to be served, so a hung first worker cannot starve the
%% healthy ones behind it; once the budget is spent the rest are
%% skipped without being called. `RpcFun/4` receives that per-call
%% timeout so an injected fun can honour it (eunit simulates a slow
%% worker with it).
-spec relay_pages_over(
    [node()], non_neg_integer(), fun((node(), non_neg_integer(), module(), non_neg_integer()) -> term()), non_neg_integer()
) ->
    [map()].
relay_pages_over(Nodes, Limit, RpcFun, BudgetMs) ->
    Deadline = erlang:monotonic_time(millisecond) + BudgetMs,
    {Pages, _} =
        lists:foldl(
            fun(Node, {Acc, Remaining}) ->
                Now = erlang:monotonic_time(millisecond),
                case Now >= Deadline orelse Remaining =< 0 of
                    true ->
                        {Acc, 0};
                    false ->
                        %% Fair share: what is left, split across the
                        %% workers still unserved (this one included).
                        Timeout = max(1, (Deadline - Now) div Remaining),
                        case relay_fetch(Node, Limit, RpcFun, Timeout) of
                            {ok, Page} -> {[Page | Acc], Remaining - 1};
                            skip -> {Acc, Remaining - 1}
                        end
                end
            end,
            {[], length(Nodes)},
            Nodes
        ),
    lists:reverse(Pages).

-spec is_master() -> boolean().
is_master() ->
    try
        janus_role:get() =:= master
    catch
        _:_ -> false
    end.

-spec safe_sched_stats() -> map().
safe_sched_stats() ->
    try
        janus_worker_pool:sched_stats()
    catch
        _:_ -> #{}
    end.

-spec up_worker_nodes([map()]) -> [node()].
up_worker_nodes(Rows) ->
    [
        Node
    || R <- Rows,
        is_map(R),
        maps:get(status, R, undefined) =:= up,
        Node <- [to_node(maps:get(node, R, undefined))],
        Node =/= undefined
    ].

-spec to_node(term()) -> node() | undefined.
to_node(N) when is_atom(N) -> N;
to_node(B) when is_binary(B) ->
    try
        binary_to_atom(B, utf8)
    catch
        _:_ -> undefined
    end;
to_node(_) ->
    undefined.

-spec rpc_call(node(), non_neg_integer(), module(), non_neg_integer()) -> term().
rpc_call(Node, Limit, Mod, TimeoutMs) ->
    rpc:call(Node, Mod, node_page, [Limit], min(TimeoutMs, ?RELAY_RPC_TIMEOUT_MS)).

%% One worker fetch with the RPC injected (eunit needs no distribution).
%% badrpc / exit / a page without `events` => skip.
-spec relay_fetch(node(), non_neg_integer(), fun((node(), non_neg_integer(), module(), non_neg_integer()) -> term()), non_neg_integer()) ->
    {ok, map()} | skip.
relay_fetch(Node, Limit, RpcFun, TimeoutMs) ->
    try RpcFun(Node, Limit, ?MODULE, TimeoutMs) of
        #{events := Events} = Page when is_list(Events) ->
            {ok, Page};
        _ ->
            skip
    catch
        _:_ ->
            skip
    end.

%% Called from logger handler processes; serialized through the server so
%% the ordered_set index stays monotonic.
-spec push(map()) -> ok.
push(Event) ->
    gen_server:cast(?MODULE, {push, Event}).

%%%===================================================================
%%% gen_server
%%%===================================================================

init([]) ->
    _ = catch ets:delete(?TAB),
    _ = ets:new(?TAB, [named_table, ordered_set, public, {read_concurrency, true}]),
    %% Mirror events into the ring (silence our own handler removal).
    _ = logger:add_handler(janus_log_tail_h, janus_log_tail_h, #{
        level => info,
        config => #{}
    }),
    %% Publish the ring's boot time once (this gen_server is its only
    %% writer). Served as the page's `started_at` so the dashboard puller
    %% can detect a restart of THIS node: it must be fixed for the ring's
    %% life, never the current time — so there is deliberately NO
    %% "fallback to now" on a read miss.
    _ = persistent_term:put(?PT_STARTED_AT, erlang:system_time(second)),
    {ok, #state{}}.

%% Synchronous barrier for tests: a call is served only after every
%% cast queued before it (push/1 is a cast).
handle_call(barrier, _From, State) ->
    {reply, ok, State};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast({push, Event0}, #state{next = Idx} = State) ->
    try
        Event = Event0#{idx := Idx},
        ets:insert(?TAB, {Idx, Event}),
        Cap = ?CAP,
        case Idx > Cap of
            true -> ets:delete(?TAB, Idx - Cap);
            false -> ok
        end
    catch
        _:_ -> ok
    end,
    {noreply, State#state{next = Idx + 1}};
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    _ = logger:remove_handler(janus_log_tail_h),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%%===================================================================
%%% Handler module (log event -> flat map into the ring)
%%%===================================================================

level_ge(error, _) -> true;
level_ge(warning, undefined) -> true;
level_ge(warning, Min) -> Min =:= info orelse Min =:= warning;
level_ge(info, undefined) -> true;
level_ge(info, Min) -> Min =:= info;
level_ge(_, _) -> false.
