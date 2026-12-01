%%%-------------------------------------------------------------------
%%% @doc Video-input leg gate (v0.4): the pure decisions — the request
%%% detector, the LB leg filter, the catalog's per-binding flag and the
%%% name-level gate. The catalog itself is not started here; the gate's
%%% catalog lookup is exercised by the e2e.
%%%-------------------------------------------------------------------
-module(janus_video_gate_tests).

-include_lib("eunit/include/eunit.hrl").

video_map(U) ->
    #{
        <<"model">> => <<"m">>,
        <<"messages">> => [
            #{
                <<"role">> => <<"user">>,
                <<"content">> => [
                    #{<<"type">> => <<"text">>, <<"text">> => <<"describe">>},
                    #{<<"type">> => <<"video_url">>, <<"video_url">> => #{<<"url">> => U}}
                ]
            }
        ]
    }.

detector_test_() ->
    [
        ?_assert(janus_http_proxy_vision:request_has_video(video_map(<<"https://x/v.mp4">>))),
        %% A null/empty url is not a video part (echoed tool results).
        ?_assertNot(janus_http_proxy_vision:request_has_video(video_map(<<>>))),
        ?_assertNot(janus_http_proxy_vision:request_has_video(video_map(null))),
        %% Text-only bodies, other faces, non-maps.
        ?_assertNot(
            janus_http_proxy_vision:request_has_video(#{
                <<"messages">> => [#{<<"content">> => [#{<<"type">> => <<"text">>}]}]
            })
        ),
        ?_assertNot(janus_http_proxy_vision:request_has_video(#{<<"input">> => [#{<<"type">> => <<"input_video">>}]})),
        ?_assertNot(janus_http_proxy_vision:request_has_video(not_a_map)),
        %% A tool_result echoing a video_url-shaped field is not a video
        %% part: the type must be video_url.
        ?_assertNot(
            janus_http_proxy_vision:request_has_video(#{
                <<"messages">> => [
                    #{
                        <<"role">> => <<"tool">>,
                        <<"content">> => [
                            #{<<"type">> => <<"tool_result">>, <<"video_url">> => #{<<"url">> => <<"x">>}}
                        ]
                    }
                ]
            })
        )
    ].

route(Flagged) ->
    #{provider_id => 1, video_input => Flagged, enabled => true}.

filter_test_() ->
    Flagged = route(true),
    Plain = route(false),
    Unflagged = maps:remove(video_input, route(true)),
    [
        ?_assertEqual({ok, [Flagged]}, janus_lb:video_filter([Flagged, Plain], #{require_video => true})),
        %% A route with NO flag is not video-capable (fail closed: the
        %% column defaults to 0 and an absent key means the same).
        ?_assertEqual({ok, [Flagged]}, janus_lb:video_filter([Flagged, Unflagged], #{require_video => true})),
        %% Routes exist, none flagged: a distinct error, never no_route.
        ?_assertEqual({error, no_video_route}, janus_lb:video_filter([Plain], #{require_video => true})),
        ?_assertEqual({error, no_video_route}, janus_lb:video_filter([Unflagged], #{require_video => true})),
        ?_assertEqual({error, no_video_route}, janus_lb:video_filter([], #{require_video => true})),
        %% Without the constraint the filter is a no-op.
        ?_assertEqual({ok, [Plain, Flagged]}, janus_lb:video_filter([Plain, Flagged], #{}))
    ].

catalog_flag_test_() ->
    [
        ?_assert(janus_catalog:route_video_capable(#{video_input => true})),
        ?_assertNot(janus_catalog:route_video_capable(#{video_input => false})),
        ?_assertNot(janus_catalog:route_video_capable(#{}))
    ].

gate_without_constraint_is_ok_test() ->
    %% No `video` in the constraint: the gate never consults the catalog.
    ?assertEqual(ok, janus_http_proxy_failover:video_gate(<<"any">>, #{})),
    ?assertEqual(ok, janus_http_proxy_failover:video_gate(<<"any">>, #{video => false})).
