%%%-------------------------------------------------------------------
%%% @doc Characterization tests for the first-event gate
%%% (2026-11-20): a Responses-dialect upstream answers a request it
%%% cannot execute with HTTP 200 and `response.failed' as the FIRST SSE
%%% event. The gate turns that into a pre-commit retryable failure so
%%% key/provider failover can run; everything else must pass through
%%% unchanged.
%%%
%%% The load-bearing assertions: the classifier fires ONLY on a failed
%%% FIRST event (created/chunks/keepalives are not failures), split
%%% events stay incomplete instead of half-matching, and the class
%%% survives the worker relay (a generic worker_error would be TERMINAL
%%% in failover and bury the retry).
%%% @end
%%%-------------------------------------------------------------------
-module(janus_instream_failed_gate_tests).

-include_lib("eunit/include/eunit.hrl").

%%--------------------------------------------------------------------
%% first_sse_event/1 — event completeness
%%--------------------------------------------------------------------

complete_lf_event_test() ->
    %% The block is everything up to the blank line — event line AND
    %% its data line, both.
    {ok, <<"event:response.failed\ndata:{}">>} = janus_providers_http:first_sse_event(
        <<"event:response.failed\ndata:{}\n\nlater bytes">>
    ).

crlf_event_test() ->
    {ok, Ev} = janus_providers_http:first_sse_event(
        <<"event: response.created\r\ndata: x\r\n\r\nrest">>
    ),
    ?assertEqual(<<"event: response.created\r\ndata: x">>, Ev).

split_event_is_incomplete_test() ->
    %% The exact trap: a first chunk ending mid-event must NOT
    %% half-match — the gate keeps awaiting instead of classifying.
    ?assertEqual(incomplete, janus_providers_http:first_sse_event(
        <<"event:resp">>
    )),
    ?assertEqual(incomplete, janus_providers_http:first_sse_event(
        <<"data: {\"type\":\"response.fail">>
    )).

leading_blank_line_skipped_test() ->
    {ok, <<"event:x">>} = janus_providers_http:first_sse_event(
        <<"\n\nevent:x\n\n">>
    ).

empty_buffer_incomplete_test() ->
    ?assertEqual(incomplete, janus_providers_http:first_sse_event(<<>>)).

%%--------------------------------------------------------------------
%% first_event_failed/1 — only a failed FIRST event is a failure
%%--------------------------------------------------------------------

failed_via_event_line_test() ->
    ?assert(janus_providers_http:first_event_failed(
        <<"event:response.failed\ndata:{\"response\":{\"error\":{\"message\":\"No API-key provided.\"}}}">>
    )),
    ?assert(janus_providers_http:first_event_failed(
        <<"event: response.failed">>
    )).

failed_via_data_type_test() ->
    %% DashScope shape: no event line, the type lives in the data JSON
    %% (both spacing spellings).
    ?assert(janus_providers_http:first_event_failed(
        <<"data:{\"type\":\"response.failed\",\"response\":{}}">>
    )),
    ?assert(janus_providers_http:first_event_failed(
        <<"data: {\"type\": \"response.failed\"}">>
    )).

created_is_not_failed_test() ->
    ?assertNot(janus_providers_http:first_event_failed(
        <<"event:response.created\ndata:{\"type\":\"response.created\",\"response\":{\"model\":\"m\"}}">>
    )),
    ?assertNot(janus_providers_http:first_event_failed(
        <<"data:{\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}">>
    )).

keepalive_comment_is_not_failed_test() ->
    ?assertNot(janus_providers_http:first_event_failed(
        <<": keepalive">>
    )).

echoed_literal_is_not_failed_test() ->
    %% ocr medium false-positive: a HEALTHY created event whose echoed
    %% input carries the literal failed-type string must not trip the
    %% classifier — the type only counts on a `data:' line, `event:'
    %% only as a line's whole value.
    %% The echo arrives ESCAPED inside the JSON string (as it would on
    %% the wire); the top-level type is response.created, so a decoded
    %% check says not-failed even though the literal is present.
    ?assertNot(janus_providers_http:first_event_failed(
        <<"event:response.created\ndata:{\"type\":\"response.created\",\"instructions\":\"set \\\"type\\\":\\\"response.failed\\\" here\"}">>
    )),
    ?assertNot(janus_providers_http:first_event_failed(
        <<"event:response.failedx\ndata:{}">>
    )).

gate_decide_table_test() ->
    %% Decision core, every branch (ocr low: no automated coverage of
    %% the table when it lived inline in the gun loop).
    Failed = <<"event:response.failed\ndata:{\"error\":{\"message\":\"No API-key provided.\"}}\n\n">>,
    ?assertMatch({failed, <<"No API-key provided.">>},
        janus_providers_http:gate_decide(Failed, false, false)),
    %% fin + failed single frame (ocr high).
    ?assertMatch({failed, _},
        janus_providers_http:gate_decide(Failed, true, true)),
    %% Healthy first event, live stream and fin stream.
    ?assertMatch({pass, _},
        janus_providers_http:gate_decide(<<"event:response.created\ndata:{}\n\n">>, false, false)),
    ?assertMatch({ok_fin, _},
        janus_providers_http:gate_decide(<<"event:response.created\ndata:{}\n\n">>, true, true)),
    %% Split event on a live stream: await more; on fin: the
    %% line-aware tail check classifies it anyway.
    ?assertEqual(await_more,
        janus_providers_http:gate_decide(<<"event:response.fail">>, false, false)),
    ?assertMatch({failed, _},
        janus_providers_http:gate_decide(<<"event:response.failed">>, true, true)),
    ?assertMatch({ok_fin, _},
        janus_providers_http:gate_decide(<<"event:response.created">>, true, true)),
    %% Heartbeat comment before the real event: skip, not settle (ocr
    %% medium).
    ?assertMatch({skip, <<": ping\n\n">>, <<"event:response.created\ndata:{}">>},
        janus_providers_http:gate_decide(
            <<": ping\n\nevent:response.created\ndata:{}">>, false, false)),
    %% Cap hit with no complete event on a live stream: pass-through.
    ?assertMatch({pass, _},
        janus_providers_http:gate_decide(<<"data: partial">>, false, true)).

class_tables_round_trip_test() ->
    %% ocr high/medium: the new class must survive BOTH spellings of
    %% normalize_class and BOTH reason_class shapes — the two
    %% hand-maintained lists drift exactly here.
    ?assertEqual(instream_failed, janus_rate_view:normalize_class(instream_failed)),
    ?assertEqual(instream_failed, janus_rate_view:normalize_class(<<"instream_failed">>)),
    ?assert(janus_rate_view:counts_as_failure(instream_failed)),
    %% Cools (round-3 decision): the KEY-scoped producer note carries
    %% this class; a provider-scoped caller would still be key-granular
    %% because apply_attempt_cool keys the cooldown by the entity.
    ?assert(janus_rate_view:cools(instream_failed)),
    ?assertEqual(<<"instream_failed">>, janus_cool_view:reason_class({instream_failed, <<"x">>})),
    ?assertEqual(<<"instream_failed">>, janus_cool_view:reason_class(instream_failed)).

%%--------------------------------------------------------------------
%% Classification: retryable ONCE, then terminal
%%--------------------------------------------------------------------

instream_failed_is_retryable_once_test() ->
    erlang:erase(janus_instream_retried),
    %% First occurrence: retryable (the other key may work).
    ?assertEqual(
        {retryable, instream_failed, null},
        janus_http_proxy_failover:failover_classify(#{}, {error, {instream_failed, <<"x">>}})
    ),
    %% Second occurrence in the SAME request: terminal — a
    %% deterministic in-stream failure must not walk the whole
    %% key x tier cascade (unclassified-4xx precedent).
    ?assertEqual(
        terminal,
        janus_http_proxy_failover:failover_classify(#{}, {error, {instream_failed, <<"x">>}})
    ),
    erlang:erase(janus_instream_retried).

instream_failed_retryable_in_a_fresh_request_test() ->
    %% The once-flag is per request (pdict): a NEW request starts clean.
    erlang:erase(janus_instream_retried),
    ?assertEqual(
        {retryable, instream_failed, null},
        janus_http_proxy_failover:failover_classify(#{}, {error, {instream_failed, <<"y">>}})
    ),
    erlang:erase(janus_instream_retried).

worker_error_stays_terminal_test() ->
    %% The trap this guards: an instream failure mangled into a generic
    %% worker_error is terminal and would never retry.
    ?assertEqual(
        terminal,
        janus_http_proxy_failover:failover_classify(#{}, {error, {worker_error, instream_failed}})
    ).

map_gun_error_preserves_class_test() ->
    %% Worker side of the relay (ocr: this clause was written before
    %% the wire carried the code — pin the mapping so the class cannot
    %% silently degrade to the terminal worker_error family).
    ?assertEqual(
        {instream_failed, <<"No API-key provided.">>},
        janus_worker_session:map_gun_error({instream_failed, <<"No API-key provided.">>})
    ),
    %% And the wire codec accepts the code (emit_error would otherwise
    %% swallow it and the master would see a bare await-timeout) —
    %% proven through the exported error encoder, which VALIDATES on
    %% encode: a code outside ?ERROR_CODES fails the encode itself.
    {ok, {janus_error, _, #{code := instream_failed}}} =
        janus_worker_wire:error(<<"job">>, instream_failed, <<"x">>, #{}).

fin_frame_failure_is_classified_test() ->
    %% The entire failed event in ONE fin frame: still a failure, not a
    %% committed empty success (ocr high).
    Ev = <<"event:response.failed\ndata:{\"type\":\"response.failed\"}">>,
    ?assert(janus_providers_http:first_event_failed(Ev)).

message_extractor_test() ->
    %% Normal extraction keeps every byte including the last (ocr:
    %% mixed 9/10 arithmetic dropped it)...
    ?assertEqual(
        <<"No API-key provided.">>,
        janus_providers_http:instream_failed_text(
            <<"event:response.failed\ndata:{\"error\":{\"message\":\"No API-key provided.\"}}">>
        )
    ),
    %% ...and a match at the very tail must not crash binary:part with
    %% a negative length.
    ?assertEqual(
        <<>>,
        janus_providers_http:instream_failed_text(<<"x\"message\"">>)
    ),
    %% Multi-byte UTF-8 passes through undecoded.
    ?assertEqual(
        <<"密钥无效"/utf8>>,
        janus_providers_http:instream_failed_text(
            <<"data:{\"message\":\"", "密钥无效"/utf8, "\"}">>
        )
    ).

map_worker_error_preserves_class_test() ->
    ?assertEqual(
        {error, {instream_failed, <<"No API-key provided.">>}},
        janus_http_worker_client:map_worker_error(instream_failed, <<"No API-key provided.">>)
    ),
    ?assertEqual(
        {error, {worker_error, other}},
        janus_http_worker_client:map_worker_error(other, <<"x">>)
    ).

%%--------------------------------------------------------------------
%% Terminal rendering: 502, transient, client text
%%--------------------------------------------------------------------

rendering_test() ->
    ?assertEqual(502, janus_http_proxy:error_http_status({instream_failed, <<"x">>})),
    %% NOT transient (ocr r3): the retry path notes key-scoped; the
    %% terminal path must not bench the provider over one dead key.
    ?assertNot(janus_http_proxy:is_transient({instream_failed, <<"x">>})),
    %% The extracted provider sentence rides error_detail (bounded at
    %% the gate, rendered by drain_detail_text).
    ?assertEqual(
        <<"No API-key provided.">>,
        janus_http_proxy_stream:drain_detail_text(
            502, {instream_failed, <<"No API-key provided.">>}, <<"fallback">>
        )
    ).
