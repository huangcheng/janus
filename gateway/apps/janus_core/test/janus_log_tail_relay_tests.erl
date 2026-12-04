%%%-------------------------------------------------------------------
%%% @doc EUnit for janus_log_tail: the existing `recent/2` seam
%%% (characterization) plus the worker relay seams `node_page/1`,
%%% `relay_enabled/0` and `relay_fetch/3` (fleet log visibility plan).
%%% @end
%%%-------------------------------------------------------------------
-module(janus_log_tail_relay_tests).

-export([setup/0, cleanup/1]).
-include_lib("eunit/include/eunit.hrl").

-define(PT_RELAY, {janus_log_tail, relay_enabled}).
-define(PT_STARTED_AT, {janus_log_tail, started_at}).

%% Fresh ring per test: the server is linked under a setup fixture so a
%% failing assertion cannot leak a registered name into the next test.
ring_test_() ->
    {setup, fun setup/0, fun cleanup/1,
        {inorder, [
            fun recent_characterization/0,
            fun node_page/0
        ]}}.

setup() ->
    {ok, Pid} = janus_log_tail:start_link(),
    Pid.

cleanup(Pid) ->
    catch gen_server:stop(Pid),
    catch persistent_term:erase(?PT_RELAY),
    catch persistent_term:erase(?PT_STARTED_AT),
    ok.

%% Push three events and wait until they are IN the ring. `push/1` is a
%% cast, so reading the ETS table right after would race the server; the
%% call is a synchronous barrier (no fixed sleep to flake on a loaded box).
push_events() ->
    %% push/1 uses the := update operator, so a pushed map must carry an
    %% `idx` placeholder exactly as the logger handler does.
    ok = janus_log_tail:push(#{idx => 0, level => info, what => first}),
    ok = janus_log_tail:push(#{idx => 0, level => warning, what => second}),
    ok = janus_log_tail:push(#{idx => 0, level => error, what => third}),
    %% The barrier: a call serializes after every cast queued so far.
    ok = gen_server:call(janus_log_tail, barrier),
    ok.

%% The ring's boot time, published once by its owner at init. Must stay
%% fixed even when the server is too busy to answer a call within the
%% call timeout (a busy ring must read as "same boot", never as "now").
boot_time() ->
    janus_log_tail:boot_time().

%% Step 1 — pins today's contract before the module is extended. The
%% ring also mirrors every other info+ event of the VM (other suites'
%% reports), so the assertions are about OUR events, not exact totals.
recent_characterization() ->
    push_events(),
    {ok, Events, Total} = janus_log_tail:recent(2000, undefined),
    ?assert(Total >= 3),
    Ours = [maps:get(what, E) || E <- Events, maps:is_key(what, E), lists:member(maps:get(what, E), [first, second, third])],
    %% Newest-first: third, then second, then first.
    ?assertEqual([third, second, first], Ours),
    %% `N` caps the page length.
    ?assertEqual(2, length(element(2, janus_log_tail:recent(2, undefined)))),
    ok.

%% Step 2 — node_page/1: local read, short node name, boot stamp.
node_page() ->
    push_events(),
    %% One page, then assert on ITS contents (not against separately
    %% taken recent/2 snapshots: the ring mirrors every VM info+ event,
    %% so a background log line between reads would make them differ).
    Page = janus_log_tail:node_page(2000),
    Events = maps:get(events, Page),
    ?assertEqual(length(Events), maps:get(total, Page)),
    %% This test runs after recent_characterization pushed its own round,
    %% so the ring holds two rounds: the newest three of ours are in
    %% order at the front.
    Ours = [maps:get(what, E) || E <- Events, maps:is_key(what, E), lists:member(maps:get(what, E), [first, second, third])],
    ?assertEqual([third, second, first], lists:sublist(Ours, 3)),
    ?assertEqual(length(Ours), 6),
    Node = maps:get(node, Page),
    ?assert(is_binary(Node)),
    ?assertEqual(nomatch, binary:match(Node, <<"@">>)),
    %% Every fleet member is `janus@<host>`; the unique key is the HOST
    %% part, so a node named `janus@w1` must page as `w1`, never `janus`.
    ?assertEqual(<<"w1">>, janus_log_tail:short_node_name('janus@w1')),
    ?assertEqual(<<"w1">>, janus_log_tail:short_node_name(<<"janus@w1">>)),
    ?assertEqual(<<"solo">>, janus_log_tail:short_node_name(<<"solo">>)),
    StartedAt = maps:get(started_at, Page),
    ?assert(is_integer(StartedAt)),
    ?assert(StartedAt > 0),
    %% The puller's restart detector keys on started_at: it must be the
    %% BOOT time, fixed for the ring's life, never the current time.
    %% Sleep past the second boundary so a recomputed "now" would differ.
    timer:sleep(1100),
    ?assertEqual(StartedAt, maps:get(started_at, janus_log_tail:node_page(1))),
    %% And it IS the gen_server's boot time (its one owner).
    ?assertEqual(boot_time(), StartedAt),
    ok.

%% Step 2 — knob off (default) => no fan-out at all.
relay_knob_off_test() ->
    %% try/after: a failing assertion must not leave the knob "1" in the
    %% env or `true` cached in persistent_term for every later suite —
    %% and the prior value (whatever CI exported) is restored, not "".
    Prior = os:getenv("JANUS_WORKER_LOG_RELAY"),
    try
        catch persistent_term:erase(?PT_RELAY),
        os:putenv("JANUS_WORKER_LOG_RELAY", ""),
        ?assertEqual(false, janus_log_tail:relay_enabled()),
        ?assertEqual([], janus_log_tail:relay_pages(100)),
        os:putenv("JANUS_WORKER_LOG_RELAY", "1"),
        catch persistent_term:erase(?PT_RELAY),
        ?assertEqual(true, janus_log_tail:relay_enabled()),
        ?assertEqual([], janus_log_tail:relay_pages(100))
    after
        case Prior of
            false -> os:putenv("JANUS_WORKER_LOG_RELAY", "");
            _ -> os:putenv("JANUS_WORKER_LOG_RELAY", Prior)
        end,
        catch persistent_term:erase(?PT_RELAY)
    end,
    ok.

%% OCR finding: per-call cap == total budget lets the FIRST slow worker
%% eat the whole budget and starve every other worker. Each remaining
%% worker gets an equal share of what is left, so a healthy worker
%% behind a dead one is still served.
relay_fair_share_test() ->
    Me = self(),
    Slow = fun(_Node, _Limit, _Mod, TimeoutMs) ->
        receive after TimeoutMs -> ok end,
        {badrpc, timeout}
    end,
    Fast = fun(Node, _Limit, _Mod, _TimeoutMs) ->
        Me ! {served, Node},
        #{node => <<"x">>, started_at => 1, events => [], total => 0}
    end,
    %% Both hang for their slice: the result is empty and the TOTAL
    %% stays inside the budget (two full per-call timeouts would be 2x).
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual([], janus_log_tail:relay_pages_over(['janus@w1', 'janus@w2'], 10, Slow, 1000)),
    ?assert(erlang:monotonic_time(millisecond) - T0 < 1500),
    %% w1 hangs for its full slice; w2 answers instantly and is served.
    %% Exactly one page: w1 is skipped (hung), w2 is served.
    ?assertMatch(
        [_],
        janus_log_tail:relay_pages_over(
            ['janus@w1', 'janus@w2'],
            10,
            fun(Node, L, M, T) -> case Node of 'janus@w1' -> Slow(Node, L, M, T); _ -> Fast(Node, L, M, T) end end,
            1000
        )
    ),
    receive
        {served, 'janus@w2'} -> ok
    after 0 -> error(worker_w2_starved)
    end,
    ok.

%% Review finding: once the budget is exhausted the remaining workers
%% take the "deadline passed" branch, which zeroes Remaining; a later
%% iteration must never divide by it. Pin the degenerate shapes.
relay_degenerate_shapes_test() ->
    Never = fun(_N, _L, _M, _T) -> {badrpc, timeout} end,
    ?assertEqual([], janus_log_tail:relay_pages_over([], 10, Never, 1000)),
    ?assertEqual([], janus_log_tail:relay_pages_over(['janus@w1'], 10, Never, 0)),
    %% Budget 0 with several workers: every one is past the deadline.
    ?assertEqual(
        [], janus_log_tail:relay_pages_over(['janus@w1', 'janus@w2', 'janus@w3'], 10, Never, 0)
    ),
    ok.

%% OCR finding: with N workers each allowed RELAY_RPC_TIMEOUT_MS, a
%% partitioned fleet would stall /stats/logs for N * timeout. The total
%% fan-out must be bounded by a deadline, not by the worker count.
relay_total_budget_test() ->
    %% Honours the per-call timeout the way rpc:call would.
    Slow = fun(_Node, _Limit, _Mod, TimeoutMs) ->
        receive after TimeoutMs -> ok end,
        {badrpc, timeout}
    end,
    Nodes = ['janus@w1', 'janus@w2', 'janus@w3', 'janus@w4'],
    T0 = erlang:monotonic_time(millisecond),
    ?assertEqual([], janus_log_tail:relay_pages_over(Nodes, 100, Slow, 500)),
    Elapsed = erlang:monotonic_time(millisecond) - T0,
    %% Budget 500ms over 4 hanging workers: four ~125ms fair shares, so
    %% every worker is tried and the TOTAL stays inside the budget
    %% (without the shared deadline: 4 x full per-call timeout).
    ?assert(Elapsed < 900),
    ok.

%% Step 2 — relay_fetch/3 with an injected RPC fun: badrpc => skip.
relay_fetch_badrpc_test() ->
    ?assertEqual(
        skip,
        janus_log_tail:relay_fetch('w1@h', 100, fun(_, _, _, _) -> {badrpc, nodedown} end, 1000)
    ),
    ?assertEqual(
        skip,
        janus_log_tail:relay_fetch('w1@h', 100, fun(_, _, _, _) -> exit(killed) end, 1000)
    ),
    ok.

%% Step 2 — a page missing `events` is malformed => skip.
relay_fetch_bad_page_test() ->
    Bad = #{node => <<"w1">>, started_at => 1, total => 0},
    ?assertEqual(
        skip,
        janus_log_tail:relay_fetch('w1@h', 100, fun(_, _, _, _) -> Bad end, 1000)
    ),
    Good = #{node => <<"w1">>, started_at => 1, total => 0, events => []},
    ?assertEqual(
        {ok, Good},
        janus_log_tail:relay_fetch('w1@h', 100, fun(_, _, _, _) -> Good end, 1000)
    ),
    ok.
