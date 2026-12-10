%% Characterization tests for /v1/models OpenAI + Anthropic parity:
%% auth accepts Anthropic's `x-api-key` header (while keeping Bearer
%% preferred), the list envelope carries both OpenAI (`object: "list"`)
%% and Anthropic pagination (`has_more`, `first_id`, `last_id`) fields,
%% and model entries expose Anthropic fields without duplicate JSON keys.
-module(janus_http_models_tests).

-include_lib("eunit/include/eunit.hrl").

req_with_headers(Headers) ->
    #{headers => Headers}.

auth_accepts_x_api_key_test() ->
    Opts = janus_http_models:auth_opts(),
    ?assertEqual(#{allow_x_api_key => true}, Opts),
    ?assertEqual(
        {ok, <<"sk-ant-test">>},
        janus_http_auth:agent_token(
            req_with_headers(#{<<"x-api-key">> => <<"sk-ant-test">>}),
            Opts
        )
    ),
    %% Bearer stays preferred when both headers are present.
    ?assertEqual(
        {ok, <<"sk-bearer">>},
        janus_http_auth:agent_token(
            req_with_headers(#{
                <<"authorization">> => <<"Bearer sk-bearer">>,
                <<"x-api-key">> => <<"sk-ant-test">>
            }),
            Opts
        )
    ),
    %% Missing both headers still fails closed.
    ?assertEqual(
        error,
        janus_http_auth:agent_token(req_with_headers(#{}), Opts)
    ).

list_envelope_empty_test() ->
    Env = janus_http_models:list_envelope([]),
    ?assertEqual(<<"list">>, maps:get(object, Env)),
    ?assertEqual([], maps:get(data, Env)),
    ?assertEqual(false, maps:get(has_more, Env)),
    ?assertEqual(null, maps:get(first_id, Env)),
    ?assertEqual(null, maps:get(last_id, Env)).

list_envelope_nonempty_test() ->
    A = janus_http_models:model_entry(<<"alpha">>, #{}),
    B = janus_http_models:model_entry(<<"beta">>, #{}),
    Env = janus_http_models:list_envelope([A, B]),
    ?assertEqual(<<"list">>, maps:get(object, Env)),
    ?assertEqual(false, maps:get(has_more, Env)),
    ?assertEqual(<<"alpha">>, maps:get(first_id, Env)),
    ?assertEqual(<<"beta">>, maps:get(last_id, Env)),
    ?assertEqual(2, length(maps:get(data, Env))).

model_entry_anthropic_parity_no_duplicate_keys_test() ->
    Meta = #{
        <<"id">> => <<"upstream-id">>,
        <<"object">> => <<"upstream-obj">>,
        <<"type">> => <<"upstream-type">>,
        <<"display_name">> => <<"Claude Sonnet">>,
        <<"owned_by">> => <<"upstream">>,
        <<"created">> => 1700000000,
        <<"created_at">> => <<"2025-01-01T00:00:00Z">>,
        <<"context_length">> => 200000,
        <<"max_output_tokens">> => 8192
    },
    Entry = janus_http_models:model_entry(<<"claude-sonnet">>, Meta),
    ?assertEqual(<<"claude-sonnet">>, maps:get(id, Entry)),
    ?assertEqual(<<"model">>, maps:get(object, Entry)),
    ?assertEqual(<<"model">>, maps:get(type, Entry)),
    ?assertEqual(<<"Claude Sonnet">>, maps:get(display_name, Entry)),
    ?assertEqual(<<"janus">>, maps:get(owned_by, Entry)),
    ?assertEqual(1700000000, maps:get(created, Entry)),
    ?assertEqual(<<"2025-01-01T00:00:00Z">>, maps:get(created_at, Entry)),
    ?assertEqual(<<"active">>, maps:get(lifecycle, Entry)),
    ?assertEqual(200000, maps:get(<<"max_input_tokens">>, Entry)),
    ?assertEqual(8192, maps:get(<<"max_tokens">>, Entry)),
    %% Ensure no duplicate binary + atom spellings remain in the map.
    ?assertNot(maps:is_key(<<"type">>, Entry)),
    ?assertNot(maps:is_key(<<"display_name">>, Entry)),
    ?assertNot(maps:is_key(<<"id">>, Entry)),
    ?assertNot(maps:is_key(<<"object">>, Entry)),
    ?assertNot(maps:is_key(<<"owned_by">>, Entry)),
    ?assertNot(maps:is_key(<<"created">>, Entry)),
    ?assertNot(maps:is_key(<<"created_at">>, Entry)),
    ?assertNot(maps:is_key(<<"lifecycle">>, Entry)),
    %% Round-trips cleanly through JSON encoding.
    Json = thoas:encode(Entry),
    {ok, Decoded} = thoas:decode(Json),
    ?assertEqual(<<"claude-sonnet">>, maps:get(<<"id">>, Decoded)),
    ?assertEqual(<<"model">>, maps:get(<<"type">>, Decoded)),
    ?assertEqual(<<"Claude Sonnet">>, maps:get(<<"display_name">>, Decoded)),
    ?assertEqual(<<"2025-01-01T00:00:00Z">>, maps:get(<<"created_at">>, Decoded)),
    ?assertEqual(<<"active">>, maps:get(<<"lifecycle">>, Decoded)).
