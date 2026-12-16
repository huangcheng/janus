%%%-------------------------------------------------------------------
%%% @doc Disaster self-heal for a wedged `janus_worker_pool`.
%%%
%%% Master-only gen_server: periodically probes `available/0` with a
%%% bounded timeout. After consecutive failures (live-but-stuck pool —
%%% `one_for_one` will not restart it), terminates and restarts the
%%% pool child under `janus_core_sup`. Gated by `sched.pool_watchdog`
%%% (default off). Respects supervisor intensity via restart backoff.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_worker_pool_watchdog).
-behaviour(gen_server).

-export([start_link/0]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).
%% Pure decision seam (eunit).
-export([decide/5]).

-define(SERVER, ?MODULE).
-define(INTERVAL_MS, 5_000).
-define(PROBE_TIMEOUT_MS, 2_000).
-define(FAIL_THRESHOLD, 3).
%% After a restart, wait before counting failures again (supervisor
%% intensity is 5/10s — stay well under that storm rate).
-define(BACKOFF_MS, 30_000).

-record(state, {
    fails = 0 :: non_neg_integer(),
    backoff_until = 0 :: integer(),
    tref :: reference() | undefined
}).

%%%===================================================================
%%% API
%%%===================================================================

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

%%%===================================================================
%%% Pure decision (eunit)
%%%===================================================================

%% @doc `{ok, NewFails}` continue; `{restart, NewFails}` restart pool.
%% Knob-off and backoff windows always continue with fails cleared.
-spec decide(boolean(), non_neg_integer(), pos_integer(), integer(), integer()) ->
    {ok | restart, non_neg_integer()}.
decide(false, _Fails, _Threshold, _Now, _BackoffUntil) ->
    {ok, 0};
decide(true, Fails, Threshold, Now, BackoffUntil) when Now < BackoffUntil ->
    {ok, Fails};
decide(true, Fails, Threshold, _Now, _BackoffUntil) ->
    Next = Fails + 1,
    case Next >= Threshold of
        true -> {restart, 0};
        false -> {ok, Next}
    end.

%%%===================================================================
%%% gen_server
%%%===================================================================

init([]) ->
    {ok, arm(#state{})}.

handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

handle_info(tick, State0) ->
    State = forget_timer(State0),
    Enabled = janus_sched_knobs:pool_watchdog_enabled(),
    Now = erlang:monotonic_time(millisecond),
    ProbeOk =
        case Enabled of
            false ->
                true;
            true when Now < State#state.backoff_until ->
                true;
            true ->
                probe_available()
        end,
    {Action, Fails} =
        case ProbeOk of
            true ->
                {ok, 0};
            false ->
                decide(true, State#state.fails, ?FAIL_THRESHOLD, Now, State#state.backoff_until)
        end,
    State1 =
        case Action of
            ok ->
                State#state{fails = Fails};
            restart ->
                ok = restart_pool(),
                State#state{
                    fails = 0,
                    backoff_until = Now + ?BACKOFF_MS
                }
        end,
    {noreply, arm(State1)};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, State) ->
    _ = cancel_timer(State),
    ok.

code_change(_Old, State, _Extra) ->
    {ok, State}.

%%%===================================================================
%%% Internals
%%%===================================================================

%% Direct gen_server call — NOT janus_worker_pool:available/0, which
%% degrades to ETS on timeout and would hide a wedged mailbox.
probe_available() ->
    case whereis(janus_worker_pool) of
        undefined ->
            false;
        _Pid ->
            try
                _ = gen_server:call(janus_worker_pool, available, ?PROBE_TIMEOUT_MS),
                true
            catch
                _:_ -> false
            end
    end.

restart_pool() ->
    logger:error(#{what => janus_worker_pool_watchdog_restart}),
    case supervisor:terminate_child(janus_core_sup, janus_worker_pool) of
        ok ->
            case supervisor:restart_child(janus_core_sup, janus_worker_pool) of
                {ok, _} -> ok;
                {ok, _, _} -> ok;
                {error, running} -> ok;
                {error, Reason} ->
                    logger:error(#{
                        what => janus_worker_pool_watchdog_restart_failed,
                        reason => Reason
                    }),
                    ok
            end;
        {error, not_found} ->
            ok;
        {error, Reason} ->
            logger:error(#{
                what => janus_worker_pool_watchdog_terminate_failed,
                reason => Reason
            }),
            ok
    end.

arm(#state{tref = undefined} = State) ->
    TRef = erlang:send_after(?INTERVAL_MS, self(), tick),
    State#state{tref = TRef};
arm(State) ->
    arm(forget_timer(State)).

forget_timer(#state{tref = undefined} = State) ->
    State;
forget_timer(#state{tref = TRef} = State) ->
    _ = erlang:cancel_timer(TRef),
    State#state{tref = undefined}.

cancel_timer(State) ->
    forget_timer(State).
