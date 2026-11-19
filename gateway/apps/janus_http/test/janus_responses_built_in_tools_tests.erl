%%%-------------------------------------------------------------------
%%% @doc Characterization tests for the Responses built-in tool shape
%%% completion and its routing gates (2026-11-19 qwen-code fix).
%%%
%%% The load-bearing rule: the /v1 surface is OpenAI-shaped, so the
%%% OpenAI-legal bare declaration `{type:"web_search"}` MUST be
%%% accepted. It is completed to the dialect form
%%% `{type:"web_search", web_search:{}}` at the door — never rejected,
%%% never silently altered for tools that are already well-formed.
%%%
%%% The routing rules: a request carrying a built-in tool prefers a
%%% responses-native route (stream or not), and a cross-protocol hop is
%%% refused locally with a distinct 400 naming the type — not forwarded
%%% for the upstream validator to reject in its own dialect.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_responses_built_in_tools_tests).

-include_lib("eunit/include/eunit.hrl").

%%--------------------------------------------------------------------
%% Shape completion
%%--------------------------------------------------------------------

bare_built_in_gets_empty_config_test() ->
    %% This is byte-for-byte what qwen-code's webSearch sends.
    {repaired, #{
        <<"tools">> := [#{<<"type">> := <<"web_search">>, <<"web_search">> := #{}}]
    }} = janus_protocol_translate:normalize_responses_built_in_tools(#{
        <<"tools">> => [#{<<"type">> => <<"web_search">>}]
    }).

qwen_default_pair_both_completed_test() ->
    %% qwen-code with webExtractor on sends both, bare.
    {repaired, #{
        <<"tools">> := [
            #{<<"type">> := <<"web_search">>, <<"web_search">> := #{}},
            #{<<"type">> := <<"web_extractor">>, <<"web_extractor">> := #{}}
        ]
    }} = janus_protocol_translate:normalize_responses_built_in_tools(#{
        <<"tools">> => [#{<<"type">> => <<"web_search">>}, #{<<"type">> => <<"web_extractor">>}]
    }).

existing_config_preserved_verbatim_test() ->
    %% A non-empty config object is never rewritten — `{}` is only for
    %% the ABSENT case, so an operator's search_strategy survives.
    {ok, Map} = janus_protocol_translate:normalize_responses_built_in_tools(#{
        <<"tools">> => [
            #{<<"type">> => <<"web_search">>, <<"web_search">> => #{<<"enable">> => true}}
        ]
    }),
    ?assertEqual(
        [#{<<"type">> => <<"web_search">>, <<"web_search">> => #{<<"enable">> => true}}],
        maps:get(<<"tools">>, Map)
    ).

empty_existing_config_left_alone_test() ->
    %% Already the completed form: byte-identical, {ok}, not {repaired}.
    %% Identity, not just the tag — a reorderer that still returns {ok}
    %% must fail here (ocr: the docstring claims byte-identical).
    Input = #{<<"tools">> => [#{<<"type">> => <<"web_search">>, <<"web_search">> => #{}}]},
    {ok, Map} = janus_protocol_translate:normalize_responses_built_in_tools(Input),
    ?assertEqual(Input, Map).

function_tool_never_completed_test() ->
    %% A flat function tool is legal Responses shape; adding a sibling
    %% `function` key could flip a strict upstream into chat-wrapped
    %% parsing with an empty name. Must stay untouched.
    {ok, Map} = janus_protocol_translate:normalize_responses_built_in_tools(#{
        <<"tools">> => [
            #{
                <<"type">> => <<"function">>,
                <<"name">> => <<"get_weather">>,
                <<"parameters">> => #{}
            }
        ]
    }),
    ?assertEqual(
        [#{<<"type">> => <<"function">>, <<"name">> => <<"get_weather">>, <<"parameters">> => #{}}],
        maps:get(<<"tools">>, Map)
    ).

flat_and_evidence_gated_types_untouched_test() ->
    %% Two reasons a listed-shape tool stays untouched: OpenAI's own
    %% built-ins arrive FLAT with sibling config (an empty nested object
    %% injected beside them would be an unknown property), and the
    %% completion list is EVIDENCE-GATED — web_search_preview and
    %% file_search are not in it because no upstream proof exists that
    %% their empty-object form is accepted defaults (file_search needs
    %% vector_store_ids; a strict flat dialect rejects nested siblings).
    Tools = [
        #{<<"type">> => <<"web_search_preview">>,
          <<"search_context_size">> => <<"low">>},
        #{<<"type">> => <<"file_search">>, <<"vector_store_ids">> => [<<"vs_1">>]},
        #{<<"type">> => <<"code_interpreter">>}
    ],
    Input = #{<<"tools">> => Tools},
    {ok, Map} = janus_protocol_translate:normalize_responses_built_in_tools(Input),
    ?assertEqual(Input, Map),
    ?assertEqual([<<"web_extractor">>, <<"web_search">>],
        lists:sort(janus_protocol_translate:responses_built_in_tools())).

unknown_custom_type_not_completed_test() ->
    %% The gateway does not judge: an unknown tool type may be a private
    %% upstream extension that accepts the bare form — inventing a
    %% config object would be the dialect adapter the repo forbids.
    {ok, Map} = janus_protocol_translate:normalize_responses_built_in_tools(#{
        <<"tools">> => [#{<<"type">> => <<"acme_private_tool">>}]
    }),
    ?assertEqual([#{<<"type">> => <<"acme_private_tool">>}], maps:get(<<"tools">>, Map)).

mixed_list_only_built_ins_completed_test() ->
    %% Order and neighbors survive; only the bare built-ins change.
    {repaired, #{
        <<"tools">> := [T1, T2, T3]
    }} = janus_protocol_translate:normalize_responses_built_in_tools(#{
        <<"tools">> => [
            #{<<"type">> => <<"function">>, <<"name">> => <<"f">>},
            #{<<"type">> => <<"web_search">>},
            #{<<"type">> => <<"web_search">>, <<"web_search">> => #{<<"enable">> => true}}
        ]
    }),
    ?assertEqual(#{<<"type">> => <<"function">>, <<"name">> => <<"f">>}, T1),
    ?assertEqual(#{<<"type">> => <<"web_search">>, <<"web_search">> => #{}}, T2),
    ?assertEqual(
        #{<<"type">> => <<"web_search">>, <<"web_search">> => #{<<"enable">> => true}}, T3
    ).

total_on_odd_shapes_test() ->
    %% Absent tools, non-list tools, non-map entries: never a crash,
    %% never a repair.
    ?assertMatch({ok, _}, janus_protocol_translate:normalize_responses_built_in_tools(#{})),
    ?assertMatch(
        {ok, _},
        janus_protocol_translate:normalize_responses_built_in_tools(#{<<"tools">> => <<"nope">>})
    ),
    ?assertMatch(
        {ok, _},
        janus_protocol_translate:normalize_responses_built_in_tools(#{<<"tools">> => [1, <<"x">>, #{}]})
    ),
    ?assertMatch(
        {ok, _}, janus_protocol_translate:normalize_responses_built_in_tools(not_a_map)
    ).

all_closed_list_types_completed_test() ->
    %% Every type in the closed list gets the same treatment — the list
    %% is the contract, and a future addition must not silently miss
    %% completion.
    Types = janus_protocol_translate:responses_built_in_tools(),
    ?assert(lists:member(<<"web_search">>, Types)),
    {repaired, #{<<"tools">> := Tools}} =
        janus_protocol_translate:normalize_responses_built_in_tools(#{
            <<"tools">> => [#{<<"type">> => T} || T <- Types]
        }),
    [
        ?assertEqual(#{<<"type">> => T, T => #{}}, Tool)
     || {T, Tool} <- lists:zip(Types, Tools)
    ].

%%--------------------------------------------------------------------
%% Dispatch gate (knob-gated, exported like stream_pick_opts/2)
%%--------------------------------------------------------------------

-define(TRANSLATE_CFG, {janus, translate_cfg}).

with_translate_cfg(Cfg, Fun) ->
    Old = persistent_term:get(?TRANSLATE_CFG, undefined),
    case Cfg of
        undefined -> persistent_term:erase(?TRANSLATE_CFG);
        _ -> persistent_term:put(?TRANSLATE_CFG, Cfg)
    end,
    try
        Fun()
    after
        case Old of
            undefined -> persistent_term:erase(?TRANSLATE_CFG);
            _ -> persistent_term:put(?TRANSLATE_CFG, Old)
        end
    end.

built_in_tool_reject_test() ->
    Map = #{<<"tools">> => [#{<<"type">> => <<"web_search">>}]},
    %% Knob ON: cross-protocol responses hop is refused, naming the type.
    with_translate_cfg(#{<<"built_in_tools_require_native">> => true}, fun() ->
        ?assertEqual(
            {ok, <<"web_search">>},
            janus_http_proxy:built_in_tool_reject(openai_responses, openai_chat, Map)
        ),
        %% Same-protocol: no reject.
        ?assertEqual(
            false, janus_http_proxy:built_in_tool_reject(openai_responses, openai_responses, Map)
        ),
        %% Other faces: never.
        ?assertEqual(
            false, janus_http_proxy:built_in_tool_reject(openai_chat, anthropic_messages, Map)
        )
    end),
    %% Knob OFF (and unset): legacy path — the hop proceeds.
    with_translate_cfg(undefined, fun() ->
        ?assertEqual(
            false, janus_http_proxy:built_in_tool_reject(openai_responses, openai_chat, Map)
        )
    end),
    with_translate_cfg(#{}, fun() ->
        ?assertEqual(
            false, janus_http_proxy:built_in_tool_reject(openai_responses, openai_chat, Map)
        )
    end).

%%--------------------------------------------------------------------
%% Failover/tier-walk filter (same knob as the gate)
%%--------------------------------------------------------------------

built_in_unservable_test() ->
    Map = #{<<"tools">> => [#{<<"type">> => <<"web_extractor">>}]},
    with_translate_cfg(#{<<"built_in_tools_require_native">> => true}, fun() ->
        %% Cross-protocol route for a built-in request: retry must skip.
        ?assert(janus_http_proxy_failover:built_in_unservable(
            openai_responses, Map, {ok, openai_chat}
        )),
        ?assert(janus_http_proxy_failover:built_in_unservable(
            openai_responses, Map, {ok, anthropic_messages}
        )),
        %% Native route: fine.
        ?assertNot(janus_http_proxy_failover:built_in_unservable(
            openai_responses, Map, {ok, openai_responses}
        )),
        %% Other faces and unknown protocols: never.
        ?assertNot(janus_http_proxy_failover:built_in_unservable(
            openai_chat, Map, {ok, anthropic_messages}
        )),
        ?assertNot(janus_http_proxy_failover:built_in_unservable(
            openai_responses, Map, {error, unknown_protocol}
        ))
    end),
    %% Knob OFF: inert — a chat dialect that accepts the declaration
    %% stays retryable (legacy reachability, retries included).
    with_translate_cfg(undefined, fun() ->
        ?assertNot(janus_http_proxy_failover:built_in_unservable(
            openai_responses, Map, {ok, openai_chat}
        ))
    end).

%%--------------------------------------------------------------------
%% Routing gates
%%--------------------------------------------------------------------

has_built_in_tool_test() ->
    ?assert(janus_protocol_translate:has_responses_built_in_tool(#{
        <<"tools">> => [#{<<"type">> => <<"web_search">>}]
    })),
    ?assert(janus_protocol_translate:has_responses_built_in_tool(#{
        <<"tools">> => [
            #{<<"type">> => <<"function">>, <<"name">> => <<"f">>},
            #{<<"type">> => <<"web_extractor">>}
        ]
    })),
    ?assertNot(janus_protocol_translate:has_responses_built_in_tool(#{
        <<"tools">> => [#{<<"type">> => <<"function">>, <<"name">> => <<"f">>}]
    })),
    ?assertNot(janus_protocol_translate:has_responses_built_in_tool(#{})),
    ?assertNot(janus_protocol_translate:has_responses_built_in_tool(#{<<"tools">> => <<"nope">>})),
    %% Non-map entries must not crash the routing-path predicate (it
    %% runs before any body validation; a crash would be a 500).
    ?assertNot(janus_protocol_translate:has_responses_built_in_tool(
        #{<<"tools">> => [1, <<"x">>, #{}]}
    )),
    ?assertNot(janus_protocol_translate:has_responses_built_in_tool(not_a_map)),
    ?assertEqual(
        {ok, <<"web_search">>},
        janus_protocol_translate:first_built_in_tool(#{
            <<"tools">> => [
                #{<<"type">> => <<"function">>, <<"name">> => <<"f">>},
                #{<<"type">> => <<"web_search">>}
            ]
        })
    ),
    ?assertEqual(
        none, janus_protocol_translate:first_built_in_tool(#{<<"tools">> => <<"nope">>})
    ).

pick_opts_bias_for_built_in_tools_test() ->
    %% A NON-streaming responses request with a built-in tool gets the
    %% same-protocol bias — the exact case that used to land on a chat
    %% route and die at the upstream's validator.
    Opts = janus_http_proxy:stream_pick_opts(
        openai_responses,
        #{<<"stream">> => false, <<"tools">> => [#{<<"type">> => <<"web_search">>}]}
    ),
    ?assertEqual(<<"openai_responses">>, maps:get(prefer_proto, Opts)).

pick_opts_stream_bias_unchanged_test() ->
    %% Streaming keeps its bias with or without built-in tools; plain
    %% non-streaming requests still carry none.
    ?assertEqual(
        <<"openai_responses">>,
        maps:get(
            prefer_proto,
            janus_http_proxy:stream_pick_opts(openai_responses, #{<<"stream">> => true})
        )
    ),
    ?assertEqual(
        undefined,
        maps:get(
            prefer_proto,
            janus_http_proxy:stream_pick_opts(openai_responses, #{<<"stream">> => false}),
            undefined
        )
    ),
    %% A chat request with a (hypothetical) built-in tool spelling gets
    %% no responses bias — the gate is responses-face only.
    ?assertEqual(
        undefined,
        maps:get(
            prefer_proto,
            janus_http_proxy:stream_pick_opts(
                openai_chat, #{<<"tools">> => [#{<<"type">> => <<"web_search">>}]}
            ),
            undefined
        )
    ).
