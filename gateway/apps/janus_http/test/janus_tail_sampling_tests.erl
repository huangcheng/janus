%%%-------------------------------------------------------------------
%%% @doc Tail-based sampling: the pure decisions. The ratio sampler runs
%%% at trace start; a 5xx terminal status or an explicit force (cap trip)
%%% keeps the trace at the terminal path; 4xx never do.
%%%-------------------------------------------------------------------
-module(janus_tail_sampling_tests).

-include_lib("eunit/include/eunit.hrl").

sampler_keeps_test() ->
    ?assert(janus_http_proxy_otel:keep_trace(true, undefined)).

forced_keeps_even_when_unsampled_test() ->
    ?assert(janus_http_proxy_otel:keep_trace(false, 502)),
    ?assert(janus_http_proxy_otel:keep_trace(false, tool_args_cap)).

unsampled_and_unforced_is_dropped_test() ->
    ?assertNot(janus_http_proxy_otel:keep_trace(false, undefined)).

five_hundred_forces_test() ->
    ?assert(janus_http_proxy_otel:force_status(500)),
    ?assert(janus_http_proxy_otel:force_status(502)),
    ?assert(janus_http_proxy_otel:force_status(599)).

four_hundred_does_not_force_test() ->
    %% worker_lost replies 502 and is covered by the 5xx rule; cap trips
    %% force themselves explicitly. The rest of the 4xx family is the
    %% bench-noise / client-bug traffic that must not flood the collector.
    ?assertNot(janus_http_proxy_otel:force_status(400)),
    ?assertNot(janus_http_proxy_otel:force_status(404)),
    ?assertNot(janus_http_proxy_otel:force_status(429)),
    ?assertNot(janus_http_proxy_otel:force_status(undefined)).

worker_side_rules_test() ->
    ?assert(janus_worker_session:force_job(503)),
    ?assertNot(janus_worker_session:force_job(200)),
    ?assertNot(janus_worker_session:force_job(404)),
    ?assertNot(janus_worker_session:force_job(undefined)),
    %% No trace context on the wire: there is no trace to join, so
    %% nothing is kept — not even a 5xx (the span was never opened).
    ?assertNot(janus_worker_session:keep_job_span(undefined, 500)),
    ?assertNot(janus_worker_session:keep_job_span(undefined, 200)),
    ?assertNot(janus_worker_session:keep_job_span(undefined, undefined)).
