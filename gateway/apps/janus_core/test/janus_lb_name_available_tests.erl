%% models.hide_unentitled: a public name is available while at least one
%% enabled key on one of its routes or listings is eligible — one key is
%% enough however many siblings are denied, and a name with no candidate
%% at all is never hidden. Boots the REAL janus_lb gen_server and
%% publishes a REAL bundle through janus_catalog:build/1 — no DB.
-module(janus_lb_name_available_tests).

-include_lib("eunit/include/eunit.hrl").

-define(GEN, 999_994).

name_available_test_() ->
    {setup, fun setup/0, fun cleanup/1,
        {inorder, [
            fun every_key_denied_hides/0,
            fun one_entitled_key_keeps_the_name/0,
            fun provider_without_keys_cannot_serve/0,
            fun no_candidate_is_never_hidden/0,
            fun listing_needs_an_entitled_key_too/0,
            fun unknown_name_is_kept/0
        ]}}.

setup() ->
    janus_catalog:publish(?GEN, janus_catalog:build(rows())),
    {ok, Lb} = janus_lb:start_link(),
    Lb.

cleanup(Lb) ->
    stop(Lb),
    janus_catalog:publish(?GEN, janus_catalog:build(#{})),
    ok.

stop(Lb) ->
    catch gen_server:stop(Lb),
    ok.

rows() ->
    #{
        models => [
            #{id => 1, name => <<"both-denied">>, enabled => 1},
            #{id => 2, name => <<"one-ok">>, enabled => 1},
            #{id => 3, name => <<"no-keys">>, enabled => 1},
            #{id => 4, name => <<"no-candidates">>, enabled => 1}
        ],
        model_routes => [route(1, 10, <<"l-deny">>), route(2, 10, <<"l-mixed">>), route(3, 11, <<"l-nokeys">>)],
        providers => [provider(10), provider(11)],
        provider_keys => [key(100, 10), key(101, 10)],
        provider_models => [
            #{
                provider_id => 10,
                name => <<"l-listing">>,
                enabled => 1,
                meta => #{},
                modality => <<"text">>
            }
        ],
        key_entitlements => [
            #{provider_key_id => 100, provider_id => 10, model_name => <<"l-deny">>, status => <<"deny">>},
            #{provider_key_id => 101, provider_id => 10, model_name => <<"l-deny">>, status => <<"deny">>},
            #{provider_key_id => 100, provider_id => 10, model_name => <<"l-mixed">>, status => <<"deny">>},
            #{provider_key_id => 100, provider_id => 10, model_name => <<"l-listing">>, status => <<"deny">>},
            #{provider_key_id => 101, provider_id => 10, model_name => <<"l-listing">>, status => <<"balance">>}
        ],
        api_keys => [],
        api_key_models => []
    }.

route(ModelId, ProviderId, Upstream) ->
    #{
        model_id => ModelId,
        provider_id => ProviderId,
        upstream_model_id => Upstream,
        weight => 1,
        priority => 0,
        enabled => 1
    }.

provider(Id) ->
    #{
        id => Id,
        name => <<"prov-", (integer_to_binary(Id))/binary>>,
        base_url => <<"https://provider.test/v1">>,
        protocol => <<"openai_chat">>,
        enabled => 1
    }.

key(Id, ProviderId) ->
    #{
        id => Id,
        provider_id => ProviderId,
        secret_ciphertext => <<"ciphertext">>,
        key_id => <<"kid-", (integer_to_binary(Id))/binary>>,
        weight => 1,
        enabled => 1
    }.

every_key_denied_hides() ->
    ?assertEqual(false, janus_lb:name_available(<<"both-denied">>)).

one_entitled_key_keeps_the_name() ->
    ?assertEqual(true, janus_lb:name_available(<<"one-ok">>)).

provider_without_keys_cannot_serve() ->
    ?assertEqual(false, janus_lb:name_available(<<"no-keys">>)).

no_candidate_is_never_hidden() ->
    ?assertEqual(true, janus_lb:name_available(<<"no-candidates">>)).

listing_needs_an_entitled_key_too() ->
    ?assertEqual(false, janus_lb:name_available(<<"l-listing">>)).

unknown_name_is_kept() ->
    ?assertEqual(true, janus_lb:name_available(<<"janus-auto">>)).

%% routing.entitlement_strict at pick level: the denied route is dropped
%% BEFORE the weighted pick, so an entitled sibling still serves; only a
%% model whose every route is denied refuses.
-define(GEN_STRICT, 999_993).

strict_pick_test_() ->
    {setup, fun setup_strict/0, fun cleanup_strict/1,
        {inorder, [
            fun entitled_sibling_route_is_picked/0,
            fun all_denied_refuses/0,
            fun repeated_refusal_counts_every_time/0
        ]}}.

setup_strict() ->
    persistent_term:put({janus, entitlement_cfg}, #{<<"strict">> => true}),
    janus_catalog:publish(?GEN_STRICT, janus_catalog:build(strict_rows())),
    {ok, Lb} = janus_lb:start_link(),
    Lb.

cleanup_strict(Lb) ->
    stop(Lb),
    persistent_term:erase({janus, entitlement_cfg}),
    janus_catalog:publish(?GEN_STRICT, janus_catalog:build(#{})),
    ok.

strict_rows() ->
    #{
        models => [
            #{id => 5, name => <<"mixed">>, enabled => 1},
            #{id => 6, name => <<"all-denied">>, enabled => 1},
            #{id => 7, name => <<"preferred-denied">>, enabled => 1}
        ],
        model_routes => [
            route(5, 10, <<"l-deny">>),
            route(5, 10, <<"l-ok">>),
            route(6, 10, <<"l-deny">>),
            route(7, 10, <<"l-deny">>),
            route(7, 11, <<"l-deny">>)
        ],
        providers => [provider(10), provider_proto(11, <<"openai_responses">>)],
        provider_keys => [key(100, 10), key(101, 10), key(110, 11)],
        key_entitlements => [
            #{provider_key_id => 100, provider_id => 10, model_name => <<"l-deny">>, status => <<"deny">>},
            #{provider_key_id => 101, provider_id => 10, model_name => <<"l-deny">>, status => <<"deny">>},
            #{provider_key_id => 100, provider_id => 10, model_name => <<"l-ok">>, status => <<"deny">>}
        ],
        api_keys => [],
        api_key_models => []
    }.

entitled_sibling_route_is_picked() ->
    %% `l-deny` is fully denied, `l-ok` still has key 101: the pick must
    %% return the entitled route, not a 503-shaped pick error.
    ?assertMatch({ok, #{upstream_model_id := <<"l-ok">>}}, janus_lb:pick_route(5, #{})).

all_denied_refuses() ->
    ?assertMatch(
        {error, {entitlement_unavailable, 10, <<"l-deny">>}},
        janus_lb:pick_route(6, #{})
    ).

%% The refusal WARNING is throttled per key (one per minute), but the
%% refusal itself and its counter must be exact on EVERY call: the
%% second refusal of the same key is already log-suppressed, and still
%% returns the same error and still counts.
repeated_refusal_counts_every_time() ->
    Before = maps:get(entitlement_refused, janus_lb:stats(), 0),
    [?assertMatch(
        {error, {entitlement_unavailable, 10, <<"l-deny">>}},
        janus_lb:pick_route(6, #{})
    ) || _ <- [1, 2, 3]],
    ?assertEqual(Before + 3, maps:get(entitlement_refused, janus_lb:stats(), 0)).

%% The settings group rejects non-boolean values instead of coercing them.
validate_entitlement_test() ->
    ?assertEqual(
        {ok, #{<<"hide_unentitled">> => false, <<"strict">> => false}},
        janus_config:validate_entitlement(#{})
    ),
    ?assertEqual(
        {ok, #{<<"hide_unentitled">> => true, <<"strict">> => false}},
        janus_config:validate_entitlement(#{<<"hide_unentitled">> => true, <<"other">> => 1})
    ),
    ?assertEqual(
        {error, {not_a_boolean, <<"strict">>}},
        janus_config:validate_entitlement(#{<<"strict">> => <<"yes">>})
    ).


%% A streaming chat client prefers its own protocol, but entitlement is a
%% HARD filter applied first: when the preferred chat route is fully
%% denied, the entitled responses route must still serve (translated),
%% not a 503.
preferred_denied_falls_back_to_the_entitled_route_test() ->
    persistent_term:put({janus, entitlement_cfg}, #{<<"strict">> => true}),
    janus_catalog:publish(?GEN_STRICT, janus_catalog:build(strict_rows())),
    {ok, Lb} = janus_lb:start_link(),
    try
        ?assertMatch(
            {ok, #{provider_id := 11}},
            janus_lb:pick_route(7, #{prefer_proto => <<"openai_chat">>})
        )
    after
        stop(Lb)
    end.

provider_proto(Id, Proto) ->
    Base = provider(Id),
    Base#{protocol => Proto}.
