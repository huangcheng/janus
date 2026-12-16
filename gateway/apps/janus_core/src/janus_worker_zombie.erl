%%%-------------------------------------------------------------------
%%% @doc Zombie-worker failure budget for `janus_worker_pool`.
%%%
%%% Owns the sliding-window policy that turns repeated job ack misses
%%% and probe ack timeouts into an auto-drain decision. Pure: the pool
%%% gen_server holds the per-node timestamp map and applies drain via
%%% the existing `{janus_worker_drain, Node}` path. Knob-off is a
%%% caller no-op (legacy behaviour).
%%% @end
%%%-------------------------------------------------------------------
-module(janus_worker_zombie).

-export([
    new/0,
    note/5,
    should_track/1
]).

-export_type([budget/0]).

-type budget() :: #{node() => [integer()]}.

%%%===================================================================
%%% Public API
%%%===================================================================

-spec new() -> budget().
new() ->
    #{}.

%% @doc Record one failure at `NowMs`. Returns `{continue, Budget, Count}`
%% while under threshold, or `{drain, Budget, Count}` when `Count >=
%% Threshold` inside the window (budget for that node is cleared so a
%% single storm does not re-fire forever before undrain).
-spec note(budget(), node(), integer(), pos_integer(), pos_integer()) ->
    {continue | drain, budget(), non_neg_integer()}.
note(Budget, Node, NowMs, WindowMs, Threshold) when
    is_map(Budget),
    is_atom(Node),
    is_integer(NowMs),
    is_integer(WindowMs),
    WindowMs > 0,
    is_integer(Threshold),
    Threshold > 0
->
    Cutoff = NowMs - WindowMs,
    Prev = [T || T <- maps:get(Node, Budget, []), is_integer(T), T > Cutoff],
    Next = [NowMs | Prev],
    Count = length(Next),
    case Count >= Threshold of
        true ->
            {drain, maps:remove(Node, Budget), Count};
        false ->
            {continue, Budget#{Node => Next}, Count}
    end.

%% @doc Failure kinds that feed the budget (job ack_miss + probe timeout).
-spec should_track(atom()) -> boolean().
should_track(ack_miss) -> true;
should_track(probe_ack_timeout) -> true;
should_track(_) -> false.
