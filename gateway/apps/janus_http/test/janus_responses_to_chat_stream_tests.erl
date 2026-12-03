%% Responses-provider streaming -> Chat client: the last empty cell of
%% the protocol matrix (2026-12-03). A chat client can now stream a model
%% that is only served on the Responses face; tool calls are emitted once
%% at .done and a name that never arrives fails closed.
-module(janus_responses_to_chat_stream_tests).

-include_lib("eunit/include/eunit.hrl").
-include("janus_protocol_translate.hrl").

fold(Events) ->
    fold(Events, {<<>>, janus_protocol_translate:new_sse_st(0)}).

fold([], Acc) ->
    Acc;
fold(_Events, {_, {error, _, _}} = Err) ->
    %% A fail-closed event ends the fold: nothing after it may emit.
    Err;
fold([E | Rest], {Acc, St}) ->
    case janus_protocol_translate:translate_sse(openai_chat, openai_responses, E, St) of
        {ok, Frames, St2} -> fold(Rest, {iolist_to_binary([Acc, Frames]), St2});
        {error, Reason, St2} -> {Acc, {error, Reason, St2}}
    end.

%% Every `data:` payload in wire order; [DONE] becomes the atom done.
frames(Bin) ->
    [frame(P) || P <- binary:split(Bin, <<"\n\n">>, [global, trim_all])].

frame(<<"data: ", Payload/binary>>) ->
    case Payload of
        <<"[DONE]">> -> done;
        _ -> element(2, thoas:decode(Payload))
    end.

created() ->
    #{
        type => <<"response.created">>,
        data => #{<<"response">> => #{<<"id">> => <<"resp_1">>, <<"model">> => <<"m">>}}
    }.

text(Delta) -> #{type => <<"response.output_text.delta">>, data => #{<<"delta">> => Delta}}.
thinking(Delta) -> #{type => <<"response.reasoning_summary_text.delta">>, data => #{<<"delta">> => Delta}}.

completed(In, Out) ->
    #{
        type => <<"response.completed">>,
        data => #{<<"response">> => #{<<"usage">> => #{
            <<"input_tokens">> => In, <<"output_tokens">> => Out
        }}}
    }.

item_added(Name, CallId) ->
    #{
        type => <<"response.output_item.added">>,
        data => #{
            <<"output_index">> => 0,
            <<"item">> => #{
                <<"type">> => <<"function_call">>,
                <<"name">> => Name,
                <<"call_id">> => CallId
            }
        }
    }.

args_delta(Frag) ->
    #{
        type => <<"response.function_call_arguments.delta">>,
        data => #{<<"output_index">> => 0, <<"item_id">> => <<"item_1">>, <<"delta">> => Frag}
    }.

args_done(Name, Args) ->
    #{
        type => <<"response.function_call_arguments.done">>,
        data => #{
            <<"output_index">> => 0,
            <<"item_id">> => <<"item_1">>,
            <<"name">> => Name,
            <<"arguments">> => Args
        }
    }.

text_stream_test() ->
    {Wire, St} = fold([created(), text(<<"Hel">>), text(<<"lo">>), completed(3, 2)]),
    ?assertEqual(false, is_tuple(St) andalso element(1, St) =:= error),
    [Role, D1, D2, Finish, Usage, DONE] = frames(Wire),
    ?assertEqual(<<"assistant">>, maps:get(<<"role">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, Role))))),
    ?assertEqual(<<"Hel">>, maps:get(<<"content">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, D1))))),
    ?assertEqual(<<"lo">>, maps:get(<<"content">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, D2))))),
    ?assertEqual(<<"stop">>, maps:get(<<"finish_reason">>, hd(maps:get(<<"choices">>, Finish)))),
    ?assertEqual(3, maps:get(<<"prompt_tokens">>, maps:get(<<"usage">>, Usage))),
    ?assertEqual(2, maps:get(<<"completion_tokens">>, maps:get(<<"usage">>, Usage))),
    ?assertEqual(done, DONE).

reasoning_then_text_test() ->
    {Wire, _} = fold([created(), thinking(<<"hmm">>), text(<<"answer">>), completed(1, 2)]),
    [_, Think, Text | _] = frames(Wire),
    ?assertEqual(
        <<"hmm">>,
        maps:get(<<"reasoning_content">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, Think))))
    ),
    ?assertEqual(
        <<"answer">>,
        maps:get(<<"content">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, Text))))
    ).

standard_tool_call_test() ->
    Events = [
        created(),
        item_added(<<"get_weather">>, <<"call_1">>),
        args_delta(<<"{\"city\":">>),
        args_delta(<<"\"Paris\"}">>),
        args_done(<<"get_weather">>, <<"{\"city\":\"Paris\"}">>),
        completed(5, 4)
    ],
    {Wire, _} = fold(Events),
    [_, Tool, Finish | _] = frames(Wire),
    [Call] = maps:get(<<"tool_calls">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, Tool)))),
    ?assertEqual(0, maps:get(<<"index">>, Call)),
    ?assertEqual(<<"call_1">>, maps:get(<<"id">>, Call)),
    ?assertEqual(
        <<"get_weather">>,
        maps:get(<<"name">>, maps:get(<<"function">>, Call))
    ),
    ?assertEqual(
        <<"{\"city\":\"Paris\"}">>,
        maps:get(<<"arguments">>, maps:get(<<"function">>, Call))
    ),
    ?assertEqual(<<"tool_calls">>, maps:get(<<"finish_reason">>, hd(maps:get(<<"choices">>, Finish)))).

%% DashScope dialect: no name on the way in; the .done frame carries it.
late_name_tool_call_test() ->
    Events = [
        created(),
        args_delta(<<"{\"a\":1}">>),
        args_done(<<"late_name">>, <<"{\"a\":1}">>),
        completed(2, 2)
    ],
    {Wire, _} = fold(Events),
    [_, Tool | _] = frames(Wire),
    [Call] = maps:get(<<"tool_calls">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, Tool)))),
    ?assertEqual(
        <<"late_name">>,
        maps:get(<<"name">>, maps:get(<<"function">>, Call))
    ).

%% A name that never arrives must not become a nameless tool_call.
missing_name_fails_closed_test() ->
    Events = [created(), args_delta(<<"{\"a\":1}">>), args_done(undefined, <<"{\"a\":1}">>), completed(2, 2)],
    {_, Result} = fold(Events),
    ?assertMatch({error, translate_unsupported, _}, Result).

%% The provider terminated with buffered arguments and no .done: no
%% half call ever reaches the client.
half_call_fails_closed_test() ->
    Events = [created(), args_delta(<<"{\"a\":">>), completed(2, 2)],
    {_, Result} = fold(Events),
    ?assertMatch({error, translate_unsupported, _}, Result).

incomplete_max_tokens_is_length_test() ->
    Events = [
        created(),
        text(<<"partial">>),
        #{
            type => <<"response.incomplete">>,
            data => #{
                <<"response">> => #{
                    <<"incomplete_details">> => #{<<"reason">> => <<"max_output_tokens">>},
                    <<"usage">> => #{<<"input_tokens">> => 1, <<"output_tokens">> => 9}
                }
            }
        }
    ],
    {Wire, _} = fold(Events),
    [_, _, Finish | _] = frames(Wire),
    ?assertEqual(<<"length">>, maps:get(<<"finish_reason">>, hd(maps:get(<<"choices">>, Finish)))).

%% Event-line-less dialect: sse_events/2 labels the frame "chunk" and the
%% inner type carries the real event name.
chunk_labelled_dialect_test() ->
    Inner = #{<<"type">> => <<"response.output_text.delta">>, <<"delta">> => <<"hi">>},
    {Wire, _} = fold([created(), #{type => <<"chunk">>, data => Inner}, completed(1, 1)]),
    [_, D | _] = frames(Wire),
    ?assertEqual(<<"hi">>, maps:get(<<"content">>, maps:get(<<"delta">>, hd(maps:get(<<"choices">>, D))))).

every_client_face_can_stream_a_responses_provider_test() ->
    ?assertEqual(false, janus_protocol_translate:stream_pair_untranslatable(openai_chat, openai_responses)),
    ?assertEqual(false, janus_protocol_translate:stream_pair_untranslatable(anthropic_messages, openai_responses)),
    ?assertEqual(false, janus_protocol_translate:stream_pair_untranslatable(openai_responses, openai_responses)).

%% A clean EOF without response.completed still terminates once.
finalize_at_eof_test() ->
    {Wire, St} = fold([created(), text(<<"partial">>)]),
    {ok, Tail, St1} = janus_protocol_translate:finalize_sse(openai_chat, normal, St),
    Frames = frames(<<Wire/binary, (iolist_to_binary(Tail))/binary>>),
    ?assertEqual(done, lists:last(Frames)),
    ?assertEqual(true, lists:any(
        fun(F) when is_map(F) -> maps:get(<<"choices">>, F, []) =/= [] andalso
            maps:get(<<"finish_reason">>, hd(maps:get(<<"choices">>, F)), null) =/= null
        end, Frames)),
    ?assertEqual(true, St1#sse_st.terminal_sent).

%% EOF inside an unemitted tool call: an error frame replaces the
%% finish chunk — a half call must never look complete.
finalize_refuses_half_call_test() ->
    {_, St} = fold([created(), args_delta(<<"{\"a\":">>)]),
    {ok, Tail, St1} = janus_protocol_translate:finalize_sse(openai_chat, normal, St),
    Frames = frames(iolist_to_binary(Tail)),
    ?assertEqual(true, lists:any(fun is_error_frame/1, Frames)),
    ?assertEqual(false, lists:any(fun is_finish_frame/1, Frames)),
    ?assertEqual(true, St1#sse_st.terminal_sent).

%% Reduced dialect: the whole message arrives at output_item.done with
%% no deltas — the text must still reach the client, exactly once.
done_only_message_text_test() ->
    Item = #{
        <<"type">> => <<"message">>,
        <<"content">> => [#{<<"type">> => <<"output_text">>, <<"text">> => <<"whole answer">>}]
    },
    Done = #{type => <<"response.output_item.done">>, data => #{<<"output_index">> => 0, <<"item">> => Item}},
    {Wire, _} = fold([created(), Done, Done, completed(1, 2)]),
    Contents = [
        C
     || F <- frames(Wire),
        is_map(F),
        #{<<"delta">> := #{<<"content">> := C}} <- choices(F)
    ],
    ?assertEqual([<<"whole answer">>], Contents).

done_only_reasoning_text_test() ->
    Item = #{
        <<"type">> => <<"reasoning">>,
        <<"content">> => [#{<<"type">> => <<"reasoning_text">>, <<"text">> => <<"thought">>}]
    },
    Events = [
        created(),
        #{type => <<"response.output_item.done">>, data => #{<<"output_index">> => 0, <<"item">> => Item}},
        completed(1, 1)
    ],
    {Wire, _} = fold(Events),
    ?assertEqual(true, lists:any(
        fun(F) when is_map(F) ->
            Delta = maps:get(<<"delta">>, hd(maps:get(<<"choices">>, F, [#{}]))),
            maps:get(<<"reasoning_content">>, Delta, undefined) =:= <<"thought">>
        end, frames(Wire))).

is_error_frame(F) when is_map(F) -> maps:is_key(<<"error">>, F);
is_error_frame(_) -> false.

is_finish_frame(F) when is_map(F) ->
    lists:any(
        fun(#{<<"finish_reason">> := FR}) -> FR =/= null end,
        choices(F)
    );
is_finish_frame(_) ->
    false.

choices(F) when is_map(F) ->
    case maps:get(<<"choices">>, F, []) of
        L when is_list(L) -> L;
        _ -> []
    end.

%% A dialect without response.created: the role chunk synthesizes the
%% id/created, and every later chunk must reuse them (one stream, one id).
no_created_keeps_one_id_test() ->
    Events = [text(<<"a">>), text(<<"b">>), completed(1, 1)],
    {Wire, _} = fold(Events),
    Ids = [maps:get(<<"id">>, F) || F <- frames(Wire), is_map(F), maps:is_key(<<"id">>, F)],
    ?assertEqual(1, length(lists:usort(Ids))).

%% EOF after a complete tool call but without response.completed: the
%% synthesized finish must say tool_calls, not stop.
finalize_after_a_tool_call_is_tool_calls_test() ->
    Events = [created(), item_added(<<"f">>, <<"call_1">>), args_delta(<<"{}">>), args_done(<<"f">>, <<"{}">>)],
    {_, St} = fold(Events),
    {ok, Tail, _} = janus_protocol_translate:finalize_sse(openai_chat, normal, St),
    FRs = [maps:get(<<"finish_reason">>, hd(choices(F))) || F <- frames(iolist_to_binary(Tail)), is_map(F), choices(F) =/= []],
    ?assertEqual([<<"tool_calls">>], FRs).
