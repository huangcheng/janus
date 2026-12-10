%% Usage-synthesis unit (2026-10-24): provider dialects that report no
%% usable input token count (observed live: an anthropic-compatible
%% upstream zeroes message_start usage, surfacing verbatim as
%% prompt_tokens:0 on the chat face) get the request-side estimate in the
%% client's terminal usage, marked <<"janus_estimated">> => true. Real
%% upstream numbers always win and carry no flag.
-module(janus_translate_usage_est_tests).

-include_lib("eunit/include/eunit.hrl").
-include("janus_protocol_translate.hrl").

%% upstream gave real numbers -> passthrough, no flag
chat_usage_real_wins_test() ->
    St = (janus_protocol_translate:new_sse_st(1200))
        #sse_st{in_tokens = 16, out_tokens = 90},
    {[Frame], _} = janus_protocol_translate:chat_pending_usage(St),
    {ok, Chunk} = parse_frame(Frame),
    Usage = maps:get(<<"usage">>, Chunk),
    ?assertEqual(16, maps:get(<<"prompt_tokens">>, Usage)),
    ?assertEqual(90, maps:get(<<"completion_tokens">>, Usage)),
    ?assertNot(maps:is_key(<<"janus_estimated">>, Usage)).

%% the observed dialect: message_start carried input_tokens=0 -> estimate
chat_usage_zero_input_uses_est_test() ->
    St = (janus_protocol_translate:new_sse_st(1200))
        #sse_st{in_tokens = 0, out_tokens = 42},
    {[Frame], _} = janus_protocol_translate:chat_pending_usage(St),
    {ok, Chunk} = parse_frame(Frame),
    Usage = maps:get(<<"usage">>, Chunk),
    ?assertEqual(1200, maps:get(<<"prompt_tokens">>, Usage)),
    ?assertEqual(42, maps:get(<<"completion_tokens">>, Usage)),
    ?assertEqual(true, maps:get(<<"janus_estimated">>, Usage)).

%% nothing at all from upstream and no estimate configured -> chunk omitted
chat_usage_all_unknown_omitted_test() ->
    ?assertMatch({[], _}, janus_protocol_translate:chat_pending_usage(#sse_st{})).

%% estimate alone (upstream sent only output) still emits with the flag
chat_usage_est_only_input_test() ->
    St = (janus_protocol_translate:new_sse_st(64))#sse_st{out_tokens = 7},
    {[Frame], _} = janus_protocol_translate:chat_pending_usage(St),
    {ok, Chunk} = parse_frame(Frame),
    Usage = maps:get(<<"usage">>, Chunk),
    ?assertEqual(64, maps:get(<<"prompt_tokens">>, Usage)),
    ?assertEqual(true, maps:get(<<"janus_estimated">>, Usage)).

%% anthropic face: message_start input fills from the estimate when the
%% upstream has not spoken yet (chat providers report usage only at end)
anthropic_start_estimated_test() ->
    St = janus_protocol_translate:new_sse_st(300),
    {[Frame], _} = janus_protocol_translate:anthropic_ensure_start(#{}, St),
    {ok, Ev, Data} = parse_anthropic_frame(Frame),
    ?assertEqual(<<"message_start">>, Ev),
    Usage = maps:get(<<"usage">>, maps:get(<<"message">>, Data)),
    ?assertEqual(300, maps:get(<<"input_tokens">>, Usage)),
    ?assertEqual(true, maps:get(<<"janus_estimated">>, Usage)),
    ?assertEqual(null, maps:get(<<"stop_sequence">>, maps:get(<<"message">>, Data))).

%% Every Anthropic SSE frame must carry `"type": "<event>"` inside its JSON
%% `data:` payload so strict tagged-enum parsers (e.g. Rust serde / Delta) accept
%% `content_block_start`, `content_block_delta`, `content_block_stop`, etc.
anthropic_sse_frames_include_type_tag_test() ->
    St0 = janus_protocol_translate:new_sse_st(10),
    Chunk1 = #{
        type => <<"chunk">>,
        data => #{
            <<"id">> => <<"chatcmpl-1">>,
            <<"model">> => <<"m">>,
            <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{<<"content">> => <<"hi">>}}]
        }
    },
    Chunk2 = #{
        type => <<"chunk">>,
        data => #{
            <<"id">> => <<"chatcmpl-1">>,
            <<"model">> => <<"m">>,
            <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{}, <<"finish_reason">> => <<"stop">>}]
        }
    },
    {ok, F1, St1} = janus_protocol_translate:translate_sse(
        anthropic_messages, openai_chat, Chunk1, St0
    ),
    {ok, F2, St2} = janus_protocol_translate:translate_sse(
        anthropic_messages, openai_chat, Chunk2, St1
    ),
    {ok, F3, _St3} = janus_protocol_translate:translate_sse(
        anthropic_messages, openai_chat, #{type => <<"done">>}, St2
    ),
    Frames = F1 ++ F2 ++ F3,
    Events = [
        begin
            {ok, Ev, Json} = parse_anthropic_frame(F),
            ?assertEqual(Ev, maps:get(<<"type">>, Json, missing)),
            Ev
        end
     || F <- Frames
    ],
    ?assert(lists:member(<<"message_start">>, Events)),
    ?assert(lists:member(<<"content_block_start">>, Events)),
    ?assert(lists:member(<<"content_block_delta">>, Events)),
    ?assert(lists:member(<<"content_block_stop">>, Events)),
    ?assert(lists:member(<<"message_delta">>, Events)),
    ?assert(lists:member(<<"message_stop">>, Events)).

%% Thinking blocks on both streaming and non-streaming Anthropic responses must
%% include a string `signature`, and `message_delta` must always include an
%% integer `usage.output_tokens` even when upstream omits usage.
anthropic_thinking_signature_and_delta_usage_test() ->
    %% Non-streaming chat -> anthropic with reasoning_content
    ChatResp = #{
        <<"id">> => <<"chatcmpl-t1">>,
        <<"model">> => <<"m">>,
        <<"choices">> => [
            #{
                <<"index">> => 0,
                <<"finish_reason">> => <<"stop">>,
                <<"message">> => #{
                    <<"role">> => <<"assistant">>,
                    <<"reasoning_content">> => <<"step 1">>,
                    <<"content">> => <<"answer">>
                }
            }
        ],
        <<"usage">> => #{<<"prompt_tokens">> => 5, <<"completion_tokens">> => 3}
    },
    {ok, AnthroResp} = janus_protocol_translate:translate_response(
        anthropic_messages, openai_chat, ChatResp
    ),
    [ThinkBlk, TextBlk] = maps:get(<<"content">>, AnthroResp),
    ?assertEqual(<<"thinking">>, maps:get(<<"type">>, ThinkBlk)),
    ?assertEqual(<<"step 1">>, maps:get(<<"thinking">>, ThinkBlk)),
    ?assertEqual(<<>>, maps:get(<<"signature">>, ThinkBlk)),
    ?assertEqual(<<"text">>, maps:get(<<"type">>, TextBlk)),
    %% Streaming chat -> anthropic with reasoning_content and NO upstream usage
    St0 = janus_protocol_translate:new_sse_st(0),
    Chunk1 = #{
        type => <<"chunk">>,
        data => #{
            <<"id">> => <<"chatcmpl-t2">>,
            <<"model">> => <<"m">>,
            <<"choices">> => [
                #{<<"index">> => 0, <<"delta">> => #{<<"reasoning_content">> => <<"hmm">>}}
            ]
        }
    },
    Chunk2 = #{
        type => <<"chunk">>,
        data => #{
            <<"id">> => <<"chatcmpl-t2">>,
            <<"model">> => <<"m">>,
            <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{}, <<"finish_reason">> => <<"stop">>}]
        }
    },
    {ok, F1, St1} = janus_protocol_translate:translate_sse(
        anthropic_messages, openai_chat, Chunk1, St0
    ),
    {ok, F2, St2} = janus_protocol_translate:translate_sse(
        anthropic_messages, openai_chat, Chunk2, St1
    ),
    {ok, F3, _} = janus_protocol_translate:translate_sse(
        anthropic_messages, openai_chat, #{type => <<"done">>}, St2
    ),
    Parsed = [parse_anthropic_frame(F) || F <- F1 ++ F2 ++ F3],
    [{ok, <<"content_block_start">>, StartData}] = [
        P
     || {ok, <<"content_block_start">>, _} = P <- Parsed
    ],
    ?assertEqual(<<>>, maps:get(<<"signature">>, maps:get(<<"content_block">>, StartData))),
    [{ok, <<"message_delta">>, DeltaData}] = [
        P
     || {ok, <<"message_delta">>, _} = P <- Parsed
    ],
    ?assertEqual(0, maps:get(<<"output_tokens">>, maps:get(<<"usage">>, DeltaData))).

%% Claude Code CLI may include `role: "system"` entries inside `messages`.
anthropic_system_role_in_messages_test() ->
    Req = #{
        <<"model">> => <<"m">>,
        <<"max_tokens">> => 16,
        <<"messages">> => [
            #{<<"role">> => <<"system">>, <<"content">> => <<"be brief">>},
            #{<<"role">> => <<"user">>, <<"content">> => <<"hi">>}
        ]
    },
    {ok, Out} = janus_protocol_translate:translate_request(
        anthropic_messages, openai_chat, Req
    ),
    [SysMsg, UserMsg] = maps:get(<<"messages">>, Out),
    ?assertEqual(<<"system">>, maps:get(<<"role">>, SysMsg)),
    ?assertEqual(<<"be brief">>, maps:get(<<"content">>, SysMsg)),
    ?assertEqual(<<"user">>, maps:get(<<"role">>, UserMsg)).

%% estimator: ASCII /4 + non-ASCII *3/4 over text content only
est_ascii_test() ->
    Map = #{<<"messages">> => [#{<<"role">> => <<"user">>,
                                 <<"content">> => binary:copy(<<"ab">>, 100)}]},
    ?assertEqual(50, janus_protocol_translate:est_prompt_tokens(openai_chat, Map)).

est_cjk_test() ->
    %% 12 non-ASCII bytes -> (12*3) div 4 = 9 tokens. The binary is built
    %% from explicit codepoints so the test never depends on this file's
    %% own encoding.
    Cjk = unicode:characters_to_binary([20320, 22909, 19990, 30028], utf8),
    ?assertEqual(12, byte_size(Cjk)),
    Map = #{<<"messages">> => [#{<<"content">> => Cjk}]},
    ?assertEqual(9, janus_protocol_translate:est_prompt_tokens(openai_chat, Map)).

est_responses_input_test() ->
    ?assertEqual(
        25,
        janus_protocol_translate:est_prompt_tokens(
            openai_responses, #{<<"input">> => binary:copy(<<"x">>, 100)}
        )
    ).

est_structured_content_test() ->
    Map = #{<<"messages">> => [
        #{<<"content">> => [
            #{<<"type">> => <<"text">>, <<"text">> => binary:copy(<<"y">>, 40)}
        ]}
    ]},
    ?assertEqual(10, janus_protocol_translate:est_prompt_tokens(anthropic_messages, Map)).

parse_frame(Frame) ->
    Data = iolist_to_binary(Frame),
    [<<"data: ", Json0/binary>> | _] = binary:split(Data, <<"\n">>),
    [Clean | _] = binary:split(Json0, <<"\r">>),
    thoas:decode(Clean).

parse_anthropic_frame(Frame) ->
    Data = iolist_to_binary(Frame),
    {match, [EvS, Json0]} = re:run(
        Data, <<"event: ([a-z_]+)\\ndata: (.*)\\n\\n">>, [{capture, all_but_first, binary}]
    ),
    {ok, Json} = thoas:decode(Json0),
    {ok, EvS, Json}.
