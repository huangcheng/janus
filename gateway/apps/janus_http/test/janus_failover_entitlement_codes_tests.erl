%%%-------------------------------------------------------------------
%%% @doc Retry-time entitlement classification: the shared (`provider =
%%% ''`) rules must fire for every provider, exactly as they do in the
%%% dashboard classifier — otherwise a global "product is not activated"
%%% rule never fires in the gateway.
%%%-------------------------------------------------------------------
-module(janus_failover_entitlement_codes_tests).

-include_lib("eunit/include/eunit.hrl").

codes() ->
    #{
        <<"dashscope">> => [
            #{
                match_status => <<"exact">>,
                code_keyword => <<"ProductNotActivated">>,
                outcome => <<"deny">>
            }
        ],
        <<"">> => [
            #{
                match_status => <<"regex">>,
                code_keyword => <<"not activated">>,
                outcome => <<"deny">>
            }
        ]
    }.

shared_rule_fires_for_a_named_provider_test() ->
    Rows = janus_http_proxy_failover:entitlement_rows_for(<<"dashscope">>, codes()),
    ?assertEqual(2, length(Rows)),
    ?assertEqual(
        deny,
        janus_http_proxy_failover:classify_with_rows(
            Rows,
            <<"invalid_parameter_error">>,
            <<"The product is not activated, please confirm that you have activated it">>
        )
    ).

unnamed_provider_is_the_shared_set_not_shared_twice_test() ->
    ?assertEqual(1, length(janus_http_proxy_failover:entitlement_rows_for(<<>>, codes()))).

unmatched_body_stays_unclassified_test() ->
    Rows = janus_http_proxy_failover:entitlement_rows_for(<<"other">>, codes()),
    ?assertEqual(
        unclassified,
        janus_http_proxy_failover:classify_with_rows(Rows, <<"some_code">>, <<"unrelated">>)
    ).

shared_rule_is_case_insensitive_like_the_dashboard_test() ->
    %% Same rule, same answer in both classifiers: the dashboard compiles
    %% keywords with IGNORECASE, so the gateway must not be case-sensitive.
    Rows = janus_http_proxy_failover:entitlement_rows_for(<<"dashscope">>, codes()),
    ?assertEqual(
        deny,
        janus_http_proxy_failover:classify_with_rows(
            Rows,
            <<"InvalidParameter">>,
            <<"The Product Is Not Activated">>
        )
    ).

strict_refusal_is_a_503_that_the_walk_can_advance_past_test() ->
    %% routing.entitlement_strict refuses a route whose every key is
    %% freshly denied. It is a server-side capability gap (503), and the
    %% same-tier/next-name walk must keep going: a sibling route may have
    %% an entitled key.
    Reason = {entitlement_unavailable, 1, <<"some-listing">>},
    ?assertEqual(503, janus_http_proxy_failover:pick_error_status(Reason)),
    ?assertEqual(true, janus_http_proxy_failover:is_advanceable_pick_error(Reason)).
