%%%-------------------------------------------------------------------
%%% @doc Cursor-drainable ring of per-pick routing events for the
%%% dashboard's Flow page (auto-router resolution + fleet node
%%% selection).
%%%
%%% One event per upstream attempt: the calling token (its key row id),
%%% the request's tier verdict, the binding the LB picked (model /
%%% provider / upstream model) and the node the scheduler chose
%%% (`dispatched` to a worker, or `local` on the master). `note/2` runs
%%% in the REQUEST process at the single point where all of them are
%%% known — the worker pick in `janus_http_worker_client`.
%%%
%%% KNOB, DEFAULT OFF. Resolve order: settings row `flow_tail`
%%% `{"enabled": bool}` (hot — janus_config distributes it) → boot env
%%% `JANUS_FLOW_TAIL` → off. While off, `note/2` is one persistent_term
%%% read, nothing is stored, `/stats` is byte-identical and
%%% `/stats/flow` answers 404.
%%%
%%% Same cursor contract as `janus_ops_tail` — `(boot_id, idx)`
%%% identity, `reset`, `gap`, `overflow_count` — but a different
%%% workload: fixed-shape, per-request events. It is its own ring so a
%%% busy gateway's picks can never evict the cool/task events the ops
%%% puller reconciles.
%%%
%%% Failure modes guarded:
%%%   * Hot path: `note/2` never raises and never blocks. The event is
%%%     assembled under catch, behind the knob read; the push is a cast
%%%     that tolerates a missing server.
%%%   * Privacy: an event carries names and ids only — no prompt, no
%%%     body, no key material.
%%%   * Memory: ?CAP events, oldest evicted, evictions counted.
%%%   * Restart: a new boot_id turns the reader's cursor into `reset`.
%%%   * Stale reads after the knob is turned back on: every event keeps
%%%     its own `ts_ms`, so a reader ages old events out instead of
%%%     trusting ring order.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_flow_tail).

-behaviour(gen_server).

-export([start_link/0]).
-export([enabled/0, note/2, recent_after/3, meta/0, capacity/0]).
-export([init/1, handle_call/3, handle_cast/2, handle_info/2, terminate/2, code_change/3]).

-define(TAB, janus_flow_tail).
-define(CAP, 4000).
%% Settings view written by janus_config:distribute_settings/1. Absent
%% key = no row = fall through to the boot env.
-define(PT_CFG, {janus, flow_tail_cfg}).
%% Boot env read once into PT (restart to change — same contract as
%% JANUS_WORKER_LOG_RELAY): os:getenv/1 on every request would be a
%% syscall in the hot path for a value that never changes.
-define(PT_ENV, {janus_flow_tail, env_enabled}).
-define(ENV_KEY, "JANUS_FLOW_TAIL").

-record(state, {
    boot_id :: binary(),
    next = 1 :: pos_integer(),
    overflow = 0 :: non_neg_integer()
}).

%%%===================================================================
%%% API
%%%===================================================================

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?MODULE}, ?MODULE, [], []).

%% @doc The knob: settings row → boot env → off. Pure persistent_term
%% reads with defaults, so it is cheap enough to call once per request.
-spec enabled() -> boolean().
enabled() ->
    case persistent_term:get(?PT_CFG, undefined) of
        #{<<"enabled">> := Flag} when is_boolean(Flag) -> Flag;
        undefined -> env_enabled();
        _ -> false
    end.

%% @doc Record one pick. `Route` is the LB's route map, `Pick` the
%% scheduler's answer (`{ok, Node}` | `empty`). Runs in the request
%% process: the tier verdict and the attempt number live in THAT
%% process's dictionary. Never raises, never blocks.
-spec note(map(), term()) -> ok.
note(Route, Pick) ->
    try
        case enabled() of
            true -> gen_server:cast(?MODULE, {push, event(Route, Pick)});
            false -> ok
        end
    catch
        _:_ -> ok
    end.

%% @doc Events with idx > AfterIdx (oldest first, at most Limit).
%% See the module doc for `reset` / `gap` semantics.
-spec recent_after(binary(), non_neg_integer(), pos_integer()) ->
    {ok, map()} | {error, unavailable}.
recent_after(BootId, AfterIdx, Limit) when
    is_binary(BootId), is_integer(AfterIdx), AfterIdx >= 0, is_integer(Limit), Limit >= 1
->
    try
        gen_server:call(?MODULE, {recent_after, BootId, AfterIdx, min(Limit, ?CAP)})
    catch
        exit:_ -> {error, unavailable}
    end;
recent_after(_BootId, _AfterIdx, _Limit) ->
    {error, unavailable}.

%% @doc Ring meta for `/stats` (`flow` block): identity + cursor bounds,
%% no events.
-spec meta() -> {ok, map()} | {error, unavailable}.
meta() ->
    try
        gen_server:call(?MODULE, meta)
    catch
        exit:_ -> {error, unavailable}
    end.

capacity() -> ?CAP.

%%%===================================================================
%%% gen_server
%%%===================================================================

init([]) ->
    _ = catch ets:delete(?TAB),
    _ = ets:new(?TAB, [named_table, ordered_set, protected]),
    {ok, #state{boot_id = mint_boot_id()}}.

handle_call({recent_after, BootId, AfterIdx, Limit}, _From, State) ->
    {reply, {ok, read(BootId, AfterIdx, Limit, State)}, State};
handle_call(meta, _From, State) ->
    {reply, {ok, ring_meta(State)}, State};
%% Test seam: a call serializes after every cast queued so far, so a
%% test reads the ring without racing its own pushes (no fixed sleep).
handle_call(barrier, _From, State) ->
    {reply, ok, State};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast({push, Event}, #state{boot_id = BootId, next = Idx, overflow = Ov0} = State) when
    is_map(Event)
->
    try
        Stamped = Event#{boot_id => BootId, idx => Idx, ts_ms => erlang:system_time(millisecond)},
        true = ets:insert(?TAB, {Idx, Stamped}),
        Ov =
            case Idx > ?CAP of
                true ->
                    _ = ets:delete(?TAB, Idx - ?CAP),
                    Ov0 + 1;
                false ->
                    Ov0
            end,
        {noreply, State#state{next = Idx + 1, overflow = Ov}}
    catch
        _:_ -> {noreply, State}
    end;
handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, _State) ->
    _ = catch ets:delete(?TAB),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%%===================================================================
%%% Internal
%%%===================================================================

%% Assembled in the request process. Every value is JSON-ready: thoas
%% encodes the atoms as strings and `null` as JSON null.
event(Route, Pick) ->
    #{
        requested => pd_bin(janus_requested_model),
        %% The calling token, as its key row id — set by
        %% janus_http_auth for every authenticated request. Null for a
        %% pick made without one.
        key_id => id_bin(pd(janus_agent_key_id, undefined)),
        tier => pd_bin(janus_auto_tier),
        decided => zone(pd(janus_auto_decided, undefined)),
        attempt => pd_pos_int(janus_failover_attempt),
        model_id => id_bin(maps:get(model_id, Route, undefined)),
        provider_id => id_bin(maps:get(provider_id, Route, undefined)),
        %% The route's explicit upstream_model_id — the third part of a
        %% model_routes row's identity, which is how the dashboard keys a
        %% binding. Null for the common route that sends the public name.
        upstream => bin(maps:get(upstream_model_id, Route, undefined)),
        outcome =>
            case Pick of
                {ok, Node} when is_atom(Node) -> dispatched;
                _ -> local
            end,
        node =>
            case Pick of
                {ok, Node} when is_atom(Node) -> atom_to_binary(Node, utf8);
                _ -> null
            end
    }.

pd_bin(Key) ->
    bin(get(Key)).

%% erlang:get/1 answers `undefined` for a missing key — there is no
%% defaulted get/2, so the default is applied here.
pd(Key, Default) ->
    case get(Key) of
        undefined -> Default;
        V -> V
    end.

bin(undefined) -> null;
bin(null) -> null;
bin(B) when is_binary(B) -> B;
bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
bin(_) -> null.

%% `decided` names the zone or rule that settled the tier: an atom, or a
%% `{Rule, Origin, From, To}` tuple when a constraint (the capacity
%% floor) overrode the verdict — the tuple's tag is that rule.
zone(undefined) -> null;
zone(A) when is_atom(A) -> atom_to_binary(A, utf8);
zone({Tag, _, _, _}) when is_atom(Tag) -> atom_to_binary(Tag, utf8);
zone(_) -> null.

%% Same default as the usage row (`attempt => pd(janus_failover_attempt, 1)`).
pd_pos_int(Key) ->
    case pd(Key, 1) of
        N when is_integer(N), N >= 1 -> N;
        _ -> 1
    end.

%% Catalog ids reach the route map as binaries or integers depending on
%% the DB backend; the ring stores one shape.
id_bin(undefined) -> null;
id_bin(null) -> null;
id_bin(B) when is_binary(B) -> B;
id_bin(I) when is_integer(I) -> integer_to_binary(I);
id_bin(A) when is_atom(A) -> atom_to_binary(A, utf8);
id_bin(_) -> <<"unknown">>.

env_enabled() ->
    try
        persistent_term:get(?PT_ENV)
    catch
        error:badarg ->
            Val = env_truthy(os:getenv(?ENV_KEY)),
            persistent_term:put(?PT_ENV, Val),
            Val
    end.

env_truthy(false) -> false;
env_truthy("") -> false;
env_truthy(Val) when is_list(Val) ->
    lists:member(string:lowercase(Val), ["1", "true", "yes", "on"]);
env_truthy(_) -> false.

ring_meta(#state{boot_id = Mine, next = Next, overflow = Ov}) ->
    #{
        boot_id => Mine,
        capacity => ?CAP,
        next_idx => Next,
        oldest_idx => oldest(Next),
        overflow_count => Ov
    }.

oldest(Next) ->
    case ets:first(?TAB) of
        '$end_of_table' -> Next;
        I -> I
    end.

read(BootId, AfterIdx0, Limit, #state{boot_id = Mine, next = Next, overflow = Ov}) ->
    Reset = BootId =/= Mine,
    AfterIdx =
        case Reset of
            true -> 0;
            false -> AfterIdx0
        end,
    Oldest = oldest(Next),
    Gap = (not Reset) andalso (AfterIdx + 1 < Oldest),
    Events =
        case
            ets:select(
                ?TAB,
                [{{'$1', '$2'}, [{'>', '$1', AfterIdx}], ['$2']}],
                Limit
            )
        of
            {Matches, _Cont} -> Matches;
            '$end_of_table' -> []
        end,
    #{
        boot_id => Mine,
        events => Events,
        oldest_idx => Oldest,
        next_idx => Next,
        overflow_count => Ov,
        reset => Reset,
        gap => Gap
    }.

%% RFC 4122 v4 UUID (lowercase hex) — identity of this boot.
mint_boot_id() ->
    <<A:32, B:16, C0:16, D0:16, E:48>> = crypto:strong_rand_bytes(16),
    C = (C0 band 16#0FFF) bor 16#4000,
    D = (D0 band 16#3FFF) bor 16#8000,
    iolist_to_binary(
        io_lib:format("~8.16.0b-~4.16.0b-~4.16.0b-~4.16.0b-~12.16.0b", [A, B, C, D, E])
    ).
