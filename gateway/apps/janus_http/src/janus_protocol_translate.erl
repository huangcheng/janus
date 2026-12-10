%%%-------------------------------------------------------------------
%%% @doc Pure request/response translation between OpenAI chat,
%%% OpenAI responses, and Anthropic messages. Fail-closed.
%%% Streaming (SSE) translate: sse_events/2 parser, translate_sse/4
%%% event mapper, finalize_sse/3 terminator — also pure; the handler
%%% (janus_http_proxy) owns gun/cowboy side effects.
%%%
%%% Phase 1 adds streaming tool-call translation both ways between
%%% chat and anthropic (C5: four index/id spaces kept apart, argument
%%% fragments streamed, content_block_stop / finish only after the ONE
%%% decode-at-close completeness check, deferred interleaved text,
%%% per-stream accumulator caps) and request-side vision translation
%%% on the chat<->anthropic pair.
%%%
%%% Phase 2 adds the ->responses STREAM face (plan 2026-10-06): both
%%% chat and anthropic upstreams render the responses event grammar
%%% (response.created lazily, output_item.added/delta/output_item.done
%%% per item, exactly one terminal response.completed /
%%% response.incomplete / response.failed with usage on the response
%%% object). The dispatch unblock lives in janus_http_proxy under the
%%% `translate' settings knob key <<"responses">>;
%%% stream_translate_blocked/2 itself keeps its conservative view (the
%%% LB bias / janus-auto / repick consumers are unchanged).
%%%
%%% Provider-Responses -> Anthropic streaming (2026-11-21): the
%%% reverse direction rides responses_to_anthropic/2 — lazy Anthropic
%%% blocks, tool calls buffered until arguments.done, reasoning mapped
%%% to thinking blocks, usage from the terminal response object.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_protocol_translate).

-include("janus_protocol_translate.hrl").

-export([
    normalize_protocol/1,
    wants_stream/1,
    translate_request/3,
    translate_response/3,
    default_max_tokens/0,
    %% Streaming translate (Slice A)
    new_sse_st/0,
    new_sse_st/1,
    est_prompt_tokens/2,
    %% Anthropic Messages CountTokens: full-input estimate (system,
    %% messages incl. tool/image blocks, tool schemas).
    count_input_tokens/1,
    %% Exported for eunit (usage-synthesis unit 2026-10-24).
    chat_pending_usage/1,
    anthropic_ensure_start/2,
    sse_events/2,
    translate_sse/4,
    finalize_sse/3,
    stream_translate_blocked/2,
    %% Tools are the ONLY translate blocker (no vision/n>1): the
    %% proxy's translate.tools knob can unblock this stream.
    stream_translate_tools_only/2,
    %% Phase-2 dispatch gate eligibility (the knob lives in the proxy)
    responses_stream_gatable/1,
    take_upstream_stream_error/0,
    upstream_error_text/1,
    trunc_200/1,
    trim_partial_utf8/1,
    %% Dangling tool-call repair (2026-10-28): the proxy entry hook
    %% (native AND translate paths share it).
    repair_dangling_tools/2,
    %% Shape capture for tool-adjacency rejects (2026-10-28): the proxy
    %% logs the STRUCTURE of the upstream-bound messages (roles + call
    %% id pairing, never content) when a strict upstream rejects with
    %% an adjacency phrase — the failing client shape becomes
    %% diagnosable from the log ring alone.
    message_shape/1,
    %% Provider-protocol streaming eligibility: every client face has a
    %% responses->client SSE mapper (chat and anthropic), so no pair is
    %% pre-flight 400 any more. Shared by the dispatch guard and route
    %% selection.
    stream_pair_untranslatable/2,
    %% Tools/tool_choice shape translation (audit Q4).
    responses_tool_choice_to_chat/1,
    chat_tool_choice_to_responses/1,
    chat_tool_to_responses/1,
    responses_tool_to_chat/1,
    responses_tools_to_chat/1,
    %% OpenAI-style bare built-in tool declarations (web_search and
    %% siblings) on the responses face: shape-completion at the door and
    %% the closed type list both live here (2026-11-19 qwen-code fix).
    responses_built_in_tools/0,
    has_responses_built_in_tool/1,
    first_built_in_tool/1,
    normalize_responses_built_in_tools/1
]).
%% Tool-accumulator caps. Resolved from the `translate` settings key on every
%% call (persistent_term read, no I/O) so an operator can raise them without a
%% release: a long agent task legitimately streams many calls with large
%% arguments, and the shipped constants were sized for a short exchange.
%%
%% `content_cap/0` (the whole-stream text+args budget on the ->responses face)
%% lives in the same row for the same reason. Keep the two in mind together: a
%% generous tool_args_total_cap is unreachable if the content budget is smaller,
%% which is exactly the trap the previous hardcoded 4MiB created.
%%
%% Absent / malformed entry => the shipped default. The defaults stay the
%% conservative values, so an unconfigured gateway behaves exactly as before.
-export([tool_cap/1, content_cap/0, cap_info/2, cap_error_text/2]).

-spec tool_cap(per_call | calls | total) -> pos_integer().
tool_cap(Kind) ->
    Default =
        case Kind of
            per_call -> ?TOOL_ARGS_PER_CALL_CAP;
            calls -> ?TOOL_CALLS_PER_STREAM_CAP;
            total -> ?TOOL_ARGS_TOTAL_CAP
        end,
    Key =
        case Kind of
            per_call -> <<"tool_args_per_call_cap">>;
            calls -> <<"tool_calls_per_stream_cap">>;
            total -> <<"tool_args_total_cap">>
        end,
    case persistent_term:get({janus, translate_cfg}, undefined) of
        Cfg when is_map(Cfg) ->
            case maps:get(Key, Cfg, undefined) of
                N when is_integer(N), N > 0 -> N;
                _ -> Default
            end;
        _ ->
            Default
    end.


%% Human/operator-facing text for a tripped ceiling. Names the SETTING so the
%% reader can act, quotes the limit in force (which may differ from the shipped
%% default — the cap is hot-tunable), and reports what was observed.
%%
%% The rendering is derived from `cap` ALONE, not from the caller's kind
%% argument. Those two could disagree (both constructors and this function are
%% exported, so a future call site can pair them wrongly); keying on one field
%% removes the possibility of a `case_clause` here, which would surface as a
%% generic 502 on the very path that exists to explain limits.
-spec cap_error_text(tool_args_cap | content_budget, cap_info()) -> binary().
cap_error_text(_Kind, #{cap := content, limit := Limit, used := Used}) ->
    iolist_to_binary(
        io_lib:format(
            "stream_content_cap exceeded: ~b bytes total for text plus tool "
            "arguments across one stream; reached ~b. Raise it or split the "
            "work across turns",
            [Limit, Used]
        )
    );
cap_error_text(_Kind, #{cap := Cap, limit := Limit, used := Used}) ->
    Setting =
        case Cap of
            per_call -> <<"tool_args_per_call_cap">>;
            calls -> <<"tool_calls_per_stream_cap">>;
            total -> <<"tool_args_total_cap">>
        end,
    Unit =
        case Cap of
            calls -> <<"tool calls">>;
            _ -> <<"argument bytes">>
        end,
    iolist_to_binary(
        io_lib:format(
            "tool call accumulator cap exceeded: ~s allows ~b ~s, this stream "
            "reached ~b; raise that setting if the workload is legitimate",
            [Setting, Limit, Unit, Used]
        )
    ).

%% Which args ceiling tripped? Per-call wins the tie: it is the one an operator
%% can act on by splitting the call, and naming it when both crossed is more
%% useful than reporting the aggregate.
args_cap_info(PerCall, Total) ->
    %% tool_cap/1 is not guard-safe (it reads persistent_term), so this has to
    %% be a body comparison.
    case PerCall > tool_cap(per_call) of
        true -> cap_info(per_call, PerCall);
        false -> cap_info(total, Total)
    end.

%% Constructors: one per ceiling, so each site reports the value that actually
%% crossed it rather than a shared "cap" with no numbers.
cap_info(per_call, Used) -> #{cap => per_call, limit => tool_cap(per_call), used => Used};
cap_info(calls, Used) -> #{cap => calls, limit => tool_cap(calls), used => Used};
cap_info(total, Used) -> #{cap => total, limit => tool_cap(total), used => Used};
cap_info(content, Used) -> #{cap => content, limit => content_cap(), used => Used}.

%% The whole-stream content budget (text + tool arguments) on the ->responses
%% face. Resolved from the `translate` settings row like tool_cap/1, because a
%% hardcoded 4MiB was a silent ceiling: the dashboard lets an operator raise
%% `tool_args_total_cap` to 256MB, and on this face that raise did nothing —
%% resp_budget/2 stopped the stream at 4MiB regardless, with no log. Sizing the
%% two independently is what made "I raised the cap and it still fails"
%% possible.
-spec content_cap() -> pos_integer().
content_cap() ->
    case persistent_term:get({janus, translate_cfg}, undefined) of
        Cfg when is_map(Cfg) ->
            case maps:get(<<"stream_content_cap">>, Cfg, undefined) of
                N when is_integer(N), N > 0 -> N;
                _ -> ?STREAM_CONTENT_CAP
            end;
        _ ->
            ?STREAM_CONTENT_CAP
    end.

%% Pass-through guard for an inner fold's error result. The mapper returns error
%% tuples of TWO shapes — {error, translate_unsupported, St} (3) and
%% {error, Kind, CapInfo, St} (4) — so pattern-matching a fixed arity here made
%% a tripped ceiling a function_clause instead of being forwarded to the caller
%% that knows how to report it.
-define(IS_ERR(E), (is_tuple(E) andalso tuple_size(E) >= 2 andalso element(1, E) =:= error)).

-define(DEFAULT_MAX_TOKENS, 4096).

%% CountTokens image placeholder (documented Anthropic image ceiling
%% for a 1568x1568 input) and PDF page estimate. Anthropic bills a PDF
%% per page; without a PDF parser, assume ~80KiB of decoded payload per
%% page and the low end of the documented per-page range (150–3000).
%% Capped at Anthropic's 100-page document limit.
-define(COUNT_IMAGE_TOKENS, 1600).
-define(COUNT_DOCUMENT_PAGE_TOKENS, 1500).
%% Parenthesized: macros expand by token, and `div`/`*` share
%% precedence — without the parens the divisor becomes 80 then *1024.
-define(COUNT_DOCUMENT_PAGE_BYTES, (80 * 1024)).
-define(COUNT_DOCUMENT_MAX_PAGES, 100).

-type proto() :: openai_chat | openai_responses | anthropic_messages | openai_decisions.

%% A tripped accumulator ceiling: which one, the limit in force, and the value
%% that crossed it. Carried on the error tuple so the client-visible message can
%% name the setting to raise instead of saying "a cap" — the whole reason a
%% 1MiB total-args cap was previously indistinguishable from a stalled upstream.
-type cap_info() :: #{
    cap := per_call | calls | total | content,
    limit := pos_integer(),
    used := non_neg_integer()
}.

%% openai_decisions (spec 2026-10-07 D2) is normalize-ONLY: it never
%% appears in any translate_request/translate_response pair (D4 — the
%% Decisions face is native passthrough). The trailing catch-all is
%% what makes OLD beams (deployed without the openai_decisions clause)
%% skip rows of the new protocol instead of crashing: unknown binary
%% -> {error, unknown_protocol} -> fail closed (TF-D.12).
-spec normalize_protocol(term()) -> {ok, proto()} | {error, unknown_protocol}.
normalize_protocol(<<"openai_chat">>) -> {ok, openai_chat};
normalize_protocol(<<"openai_responses">>) -> {ok, openai_responses};
normalize_protocol(<<"anthropic_messages">>) -> {ok, anthropic_messages};
normalize_protocol(<<"openai_decisions">>) -> {ok, openai_decisions};
normalize_protocol(openai_chat) -> {ok, openai_chat};
normalize_protocol(openai_responses) -> {ok, openai_responses};
normalize_protocol(anthropic_messages) -> {ok, anthropic_messages};
normalize_protocol(openai_decisions) -> {ok, openai_decisions};
normalize_protocol(undefined) -> {ok, openai_chat};
normalize_protocol(null) -> {ok, openai_chat};
normalize_protocol(_) -> {error, unknown_protocol}.

-spec wants_stream(map()) -> boolean().
wants_stream(Map) when is_map(Map) ->
    case maps:get(<<"stream">>, Map, false) of
        true -> true;
        <<"true">> -> true;
        _ -> false
    end.

-spec default_max_tokens() -> pos_integer().
default_max_tokens() ->
    case os:getenv("JANUS_ANTHROPIC_DEFAULT_MAX_TOKENS") of
        false ->
            ?DEFAULT_MAX_TOKENS;
        "" ->
            ?DEFAULT_MAX_TOKENS;
        Val ->
            try
                N = list_to_integer(Val),
                case N > 0 of
                    true -> N;
                    false -> ?DEFAULT_MAX_TOKENS
                end
            catch
                _:_ -> ?DEFAULT_MAX_TOKENS
            end
    end.

chat_max_tokens(Map) ->
    case maps:get(<<"max_completion_tokens">>, Map, undefined) of
        N when is_integer(N), N > 0 -> N;
        _ -> maps:get(<<"max_tokens">>, Map, default_max_tokens())
    end.

%%--------------------------------------------------------------------
%% Request translation
%%--------------------------------------------------------------------

-spec translate_request(proto(), proto(), map()) ->
    {ok, map()} | {error, {translate_unsupported, binary()}}.
translate_request(P, P, Map) ->
    {ok, Map};
translate_request(Client, Provider, Map) ->
    %% 1.6 structured output: response_format/json_schema only rides
    %% same-protocol routes; cross-protocol strips + records the drop.
    Map1 =
        case {Client =:= Provider, maps:with([<<"response_format">>, <<"json_schema">>], Map)} of
            {false, Dropped} when map_size(Dropped) > 0 ->
                _ = logger:info(#{
                    what => janus_structured_output_dropped,
                    keys => maps:keys(Dropped)
                }),
                maps:remove(<<"response_format">>, maps:remove(<<"json_schema">>, Map));
            _ ->
                Map
        end,
    case reject_unsupported_request(Client, Provider, Map1) of
        ok ->
            case do_translate_request(Client, Provider, Map1) of
                {ok, _} = Ok -> Ok;
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

do_translate_request(openai_chat, anthropic_messages, Map) ->
    chat_to_messages(Map);
do_translate_request(anthropic_messages, openai_chat, Map) ->
    messages_to_chat(Map);
do_translate_request(openai_chat, openai_responses, Map) ->
    chat_to_responses(Map);
do_translate_request(openai_responses, openai_chat, Map) ->
    responses_to_chat(Map);
do_translate_request(anthropic_messages, openai_responses, Map) ->
    case messages_to_chat(Map) of
        {ok, Chat} -> chat_to_responses(Chat);
        {error, _} = Err -> Err
    end;
do_translate_request(openai_responses, anthropic_messages, Map) ->
    case responses_to_chat(Map) of
        {ok, Chat} -> chat_to_messages(Chat);
        {error, _} = Err -> Err
    end;
do_translate_request(_, _, _) ->
    {error, {translate_unsupported, <<"unsupported protocol pair">>}}.

reject_unsupported_request(openai_responses, Provider, Map) ->
    Prev = maps:get(<<"previous_response_id">>, Map, undefined),
    case Prev =/= undefined andalso Prev =/= null of
        true ->
            {error, {translate_unsupported, <<"previous_response_id not supported">>}};
        false ->
            case maps:get(<<"background">>, Map, false) of
                true ->
                    {error, {translate_unsupported, <<"background responses not supported">>}};
                _ ->
                    %% Responses→chat/anthropic: images ride the request
                    %% mapper (input_image → chat image_url). Other
                    %% providers still fail closed on multimodal.
                    case maybe_reject_vision(openai_responses, Provider, Map) of
                        ok -> maybe_reject_video(openai_responses, Provider, Map);
                        Err -> Err
                    end
            end
    end;
reject_unsupported_request(Client, Provider, Map) ->
    case maps:get(<<"n">>, Map, 1) of
        N when N =:= 1; N =:= undefined; N =:= null ->
            case maybe_reject_vision(Client, Provider, Map) of
                ok -> maybe_reject_video(Client, Provider, Map);
                Err -> Err
            end;
        _ ->
            {error, {translate_unsupported, <<"n>1 not supported">>}}
    end.

%% Video input rides the gateway ONLY as the OpenAI-Chat `video_url`
%% part, chat face -> chat-protocol provider, byte-identical (v0.4). Every
%% other pair fails closed here with a precise message — never a dialect
%% mapping to a provider's private video form, and never a silent drop.
%% Responses / Anthropic clients have no native video item; their
%% `input_video` / `video` part types reach this reject as "video" so the
%% message can name the standard workaround (frames as image parts).
-spec maybe_reject_video(atom(), atom(), map()) -> ok | {error, term()}.
maybe_reject_video(openai_chat, openai_chat, _Map) ->
    ok;
maybe_reject_video(_Client, _Provider, Map) ->
    case
        janus_http_proxy_vision:request_has_video(Map) orelse
            content_has_video_part(Map)
    of
        true ->
            {error,
                {translate_unsupported,
                    <<"video input (video_url) is passed through only from the chat face to chat-protocol providers; send extracted frames as image parts for this face/provider">>}};
        false ->
            ok
    end.

%% `input_video` / `video` part types anywhere in messages/input/content
%% (the Responses/Anthropic spellings of a video part).
content_has_video_part(Map) when is_map(Map) ->
    lists:any(
        fun(Key) -> part_list_has_video(maps:get(Key, Map, undefined)) end,
        [<<"messages">>, <<"input">>, <<"content">>]
    );
content_has_video_part(_) ->
    false.

part_list_has_video(L) when is_list(L) ->
    lists:any(fun part_is_video/1, L);
part_list_has_video(_) ->
    false.

part_is_video(#{<<"type">> := T}) when T =:= <<"input_video">>; T =:= <<"video">> -> true;
part_is_video(#{<<"content">> := C}) -> part_list_has_video(C);
part_is_video(_) -> false.

%% Images translate on chat↔anthropic (Phase 1) and on Responses→
%% chat/anthropic (request mapper + stream emitters already cover the
%% text reply path). Provider-Responses STREAMING translates to the
%% Anthropic client face (responses_to_anthropic); chat clients keep
%% the pre-flight 400. The Responses CLIENT streaming unblock is
%% responses_stream_gatable + translate.responses.
maybe_reject_vision(Client, Provider, Map) ->
    case vision_translatable(Client, Provider) of
        true -> ok;
        false -> reject_vision(Map)
    end.

vision_translatable(openai_chat, anthropic_messages) -> true;
vision_translatable(anthropic_messages, openai_chat) -> true;
vision_translatable(openai_responses, openai_chat) -> true;
vision_translatable(openai_responses, anthropic_messages) -> true;
vision_translatable(_, _) -> false.

reject_vision(Map) ->
    case has_non_text_content(Map) of
        true ->
            {error, {translate_unsupported, <<"vision/multimodal content not supported">>}};
        false ->
            ok
    end.

has_non_text_content(Map) ->
    lists:any(
        fun(Key) ->
            case maps:get(Key, Map, undefined) of
                undefined -> false;
                null -> false;
                V -> content_has_non_text(V)
            end
        end,
        [<<"messages">>, <<"input">>, <<"content">>]
    ).

content_has_non_text(Bin) when is_binary(Bin) ->
    false;
content_has_non_text(List) when is_list(List) ->
    lists:any(fun part_non_text/1, List);
content_has_non_text(_) ->
    false.

part_non_text(#{<<"type">> := <<"text">>}) ->
    false;
part_non_text(#{<<"type">> := <<"input_text">>}) ->
    false;
part_non_text(#{<<"type">> := <<"output_text">>}) ->
    false;
part_non_text(#{<<"type">> := <<"tool_use">>}) ->
    false;
part_non_text(#{<<"type">> := <<"tool_result">>}) ->
    false;
part_non_text(#{<<"type">> := <<"function">>}) ->
    false;
%% Responses tool-loop history items (audit A-1): these are TEXT-class
%% — falling through to the type catch-all rejected the whole loop
%% with a misleading "vision" error.
part_non_text(#{<<"type">> := <<"function_call">>}) ->
    false;
part_non_text(#{<<"type">> := <<"function_call_output">>}) ->
    false;
%% Responses `reasoning` history items are text-class echoes of the
%% assistant's own chain — the input mapper skips them (audit R2).
part_non_text(#{<<"type">> := <<"reasoning">>}) ->
    false;
part_non_text(#{<<"role">> := _, <<"content">> := C}) ->
    content_has_non_text(C);
part_non_text(#{<<"type">> := <<"message">>, <<"content">> := C}) ->
    content_has_non_text(C);
%% Unknown types are NOT vision (audit R2): the input mappers reject
%% them with honest "unsupported …" errors. Only genuinely multimodal
%% part types take the vision reject.
part_non_text(#{<<"type">> := T}) when is_binary(T) ->
    lists:member(T, [
        <<"input_image">>, <<"image_url">>, <<"image">>,
        <<"input_audio">>, <<"audio">>,
        <<"input_video">>, <<"video">>,
        <<"input_file">>, <<"file">>, <<"document">>
    ]);
part_non_text(M) when is_map(M) ->
    false;
part_non_text(_) ->
    false.

%%--------------------------------------------------------------------
%% chat -> messages
%%--------------------------------------------------------------------

chat_to_messages(Map) ->
    Msgs0 = maps:get(<<"messages">>, Map, []),
    case is_list(Msgs0) of
        false ->
            {error, {translate_unsupported, <<"messages must be a list">>}};
        true ->
            case split_system(Msgs0) of
                {error, _} = Err ->
                    Err;
                {System, Msgs} ->
                    case convert_chat_messages(Msgs) of
                        {ok, AMsgs} ->
                            Model = maps:get(<<"model">>, Map),
                            MaxTok = chat_max_tokens(Map),
                            Out0 = #{
                                <<"model">> => Model,
                                <<"messages">> => AMsgs,
                                <<"max_tokens">> => MaxTok,
                                <<"stream">> => false
                            },
                            Out1 =
                                case System of
                                    undefined -> Out0;
                                    S -> Out0#{<<"system">> => S}
                                end,
                            Out2 = copy_if(Map, Out1, <<"temperature">>),
                            Out3 = copy_if(Map, Out2, <<"top_p">>),
                            Out4 =
                                case maps:get(<<"stop">>, Map, undefined) of
                                    undefined -> Out3;
                                    null -> Out3;
                                    Stop when is_binary(Stop) -> Out3#{<<"stop_sequences">> => [Stop]};
                                    Stop when is_list(Stop) -> Out3#{<<"stop_sequences">> => Stop};
                                    _ -> Out3
                                end,
                            case maps:get(<<"tools">>, Map, undefined) of
                                undefined ->
                                    {ok, maybe_tool_choice(Map, Out4)};
                                null ->
                                    {ok, maybe_tool_choice(Map, Out4)};
                                Tools when is_list(Tools) ->
                                    case convert_openai_tools(Tools) of
                                        {ok, ATools} ->
                                            {ok, maybe_tool_choice(Map, Out4#{<<"tools">> => ATools})};
                                        {error, _} = Err ->
                                            Err
                                    end;
                                _ ->
                                    {error, {translate_unsupported, <<"invalid tools">>}}
                            end;
                        {error, _} = Err ->
                            Err
                    end
            end
    end.

split_system(Msgs) ->
    {Sys, Rest} = lists:partition(
        fun
            (#{<<"role">> := <<"system">>}) -> true;
            (#{<<"role">> := <<"developer">>}) -> true;
            (_) -> false
        end,
        Msgs
    ),
    case Sys of
        [] ->
            {undefined, Rest};
        _ ->
            Texts = [msg_text(M) || M <- Sys],
            case lists:any(fun(E) -> E =:= error end, Texts) of
                true ->
                    {error, {translate_unsupported, <<"system content must be text">>}};
                false ->
                    {iolist_to_binary(lists:join(<<"\n\n">>, Texts)), Rest}
            end
    end.

msg_text(#{<<"content">> := C}) when is_binary(C) ->
    C;
msg_text(#{<<"content">> := null}) ->
    <<>>;
msg_text(#{<<"content">> := List}) when is_list(List) ->
    case flatten_text_parts(List) of
        {ok, T} -> T;
        error -> error
    end;
msg_text(_) ->
    error.

flatten_text_parts(Parts) ->
    try
        Bin = iolist_to_binary([
            case P of
                #{<<"type">> := <<"text">>, <<"text">> := T} when is_binary(T) -> T;
                B when is_binary(B) -> B;
                _ -> throw(bad)
            end
         || P <- Parts
        ]),
        {ok, Bin}
    catch
        _:_ -> error
    end.

convert_chat_messages(Msgs) ->
    convert_chat_messages(Msgs, []).

convert_chat_messages([], Acc) ->
    {ok, lists:reverse(Acc)};
convert_chat_messages([#{<<"role">> := <<"tool">>} = M | Rest], Acc) ->
    case tool_result_block(M) of
        {ok, Block} ->
            %% Anthropic: tool_result lives in a user message.
            case Acc of
                [#{<<"role">> := <<"user">>, <<"content">> := C} = U | AccRest] when is_list(C) ->
                    convert_chat_messages(Rest, [U#{<<"content">> => C ++ [Block]} | AccRest]);
                _ ->
                    convert_chat_messages(Rest, [
                        #{<<"role">> => <<"user">>, <<"content">> => [Block]} | Acc
                    ])
            end;
        {error, _} = Err ->
            Err
    end;
convert_chat_messages([#{<<"role">> := <<"assistant">>} = M | Rest], Acc) ->
    case assistant_to_anthropic(M) of
        {ok, AMsg} -> convert_chat_messages(Rest, [AMsg | Acc]);
        {error, _} = Err -> Err
    end;
convert_chat_messages([#{<<"role">> := <<"user">>} = M | Rest], Acc) ->
    case user_to_anthropic(M) of
        {ok, AMsg} -> convert_chat_messages(Rest, [AMsg | Acc]);
        {error, _} = Err -> Err
    end;
convert_chat_messages([#{<<"role">> := Role} | _], _) ->
    {error, {translate_unsupported, <<"unsupported role: ", Role/binary>>}};
convert_chat_messages([_ | _], _) ->
    {error, {translate_unsupported, <<"invalid message">>}}.

user_to_anthropic(#{<<"content">> := C}) when is_binary(C) ->
    {ok, #{<<"role">> => <<"user">>, <<"content">> => C}};
user_to_anthropic(#{<<"content">> := List}) when is_list(List) ->
    case user_parts_to_blocks(List) of
        {ok, Blocks} ->
            %% Text-only lists keep the flattened-binary shape; images
            %% force the block-list form (anthropic native).
            Content = case blocks_text_only(Blocks) of
                {ok, Bin} -> Bin;
                mixed -> Blocks
            end,
            {ok, #{<<"role">> => <<"user">>, <<"content">> => Content}};
        error ->
            {error, {translate_unsupported, <<"invalid user content part">>}}
    end;
user_to_anthropic(_) ->
    {error, {translate_unsupported, <<"invalid user message">>}}.

user_parts_to_blocks(List) ->
    user_parts_to_blocks(List, []).

user_parts_to_blocks([], Acc) ->
    {ok, lists:reverse(Acc)};
user_parts_to_blocks([#{<<"type">> := <<"text">>, <<"text">> := T} | Rest], Acc) when
    is_binary(T)
->
    user_parts_to_blocks(Rest, [#{<<"type">> => <<"text">>, <<"text">> => T} | Acc]);
user_parts_to_blocks([B | Rest], Acc) when is_binary(B) ->
    user_parts_to_blocks(Rest, [#{<<"type">> => <<"text">>, <<"text">> => B} | Acc]);
user_parts_to_blocks([#{<<"type">> := <<"image_url">>} = P | Rest], Acc) ->
    case image_url_part_to_block(P) of
        {ok, Block} -> user_parts_to_blocks(Rest, [Block | Acc]);
        error -> error
    end;
user_parts_to_blocks(_, _) ->
    error.

blocks_text_only(Blocks) ->
    Texts = [T || #{<<"type">> := <<"text">>, <<"text">> := T} <- Blocks],
    case length(Texts) =:= length(Blocks) of
        true -> {ok, iolist_to_binary(Texts)};
        false -> mixed
    end.

%% chat image_url part -> anthropic image block. The URL must be a
%% base64 data URL (-> base64 media source) or a plain URL (-> url
%% source); both round-trip. Anything else fails closed.
image_url_part_to_block(#{<<"image_url">> := IU}) ->
    Url =
        case IU of
            #{<<"url">> := U} when is_binary(U) -> U;
            U when is_binary(U) -> U;
            _ -> error
        end,
    case Url of
        <<"data:", Rest/binary>> ->
            case binary:split(Rest, <<";base64,">>) of
                [MT, Data] when MT =/= <<>>, Data =/= <<>> ->
                    {ok, #{
                        <<"type">> => <<"image">>,
                        <<"source">> => #{
                            <<"type">> => <<"base64">>,
                            <<"media_type">> => MT,
                            <<"data">> => Data
                        }
                    }};
                _ ->
                    error
            end;
        Plain when is_binary(Plain), Plain =/= <<>> ->
            {ok, #{<<"type">> => <<"image">>, <<"source">> => #{<<"type">> => <<"url">>, <<"url">> => Plain}}};
        _ ->
            %% Covers the Url = error atom (malformed image_url) —
            %% fail closed instead of serializing "error" upstream.
            error
    end;
image_url_part_to_block(_) ->
    error.

assistant_to_anthropic(M) ->
    Content0 =
        case maps:get(<<"content">>, M, null) of
            null -> [];
            undefined -> [];
            <<>> -> [];
            C when is_binary(C) -> [#{<<"type">> => <<"text">>, <<"text">> => C}];
            List when is_list(List) ->
                case flatten_text_parts(List) of
                    {ok, T} when T =/= <<>> -> [#{<<"type">> => <<"text">>, <<"text">> => T}];
                    {ok, <<>>} -> [];
                    error -> bad
                end;
            _ ->
                bad
        end,
    case Content0 of
        bad ->
            {error, {translate_unsupported, <<"assistant content must be text">>}};
        TextParts ->
            case maps:get(<<"tool_calls">>, M, undefined) of
                undefined ->
                    {ok, #{<<"role">> => <<"assistant">>, <<"content">> => TextParts}};
                null ->
                    {ok, #{<<"role">> => <<"assistant">>, <<"content">> => TextParts}};
                ToolCalls when is_list(ToolCalls) ->
                    case openai_tool_calls_to_blocks(ToolCalls) of
                        {ok, Blocks} ->
                            {ok, #{<<"role">> => <<"assistant">>, <<"content">> => TextParts ++ Blocks}};
                        {error, _} = Err ->
                            Err
                    end;
                _ ->
                    {error, {translate_unsupported, <<"invalid tool_calls">>}}
            end
    end.

openai_tool_calls_to_blocks(Calls) ->
    openai_tool_calls_to_blocks(Calls, []).

openai_tool_calls_to_blocks([], Acc) ->
    {ok, lists:reverse(Acc)};
openai_tool_calls_to_blocks(
    [
        #{
            <<"id">> := Id,
            <<"function">> := #{<<"name">> := Name, <<"arguments">> := Args}
        }
        | Rest
    ],
    Acc
) when is_binary(Id), is_binary(Name), is_binary(Args) ->
    case thoas:decode(Args) of
        {ok, Input} when is_map(Input) ->
            Block = #{
                <<"type">> => <<"tool_use">>,
                <<"id">> => Id,
                <<"name">> => Name,
                <<"input">> => Input
            },
            openai_tool_calls_to_blocks(Rest, [Block | Acc]);
        {ok, _} ->
            {error, {translate_unsupported, <<"tool arguments must be a JSON object">>}};
        {error, _} ->
            {error, {translate_unsupported, <<"malformed tool arguments JSON">>}}
    end;
openai_tool_calls_to_blocks(_, _) ->
    {error, {translate_unsupported, <<"invalid tool_call shape">>}}.

tool_result_block(#{<<"tool_call_id">> := Id, <<"content">> := C}) when is_binary(Id) ->
    Content =
        case C of
            B when is_binary(B) -> B;
            null -> <<>>;
            List when is_list(List) ->
                case flatten_text_parts(List) of
                    {ok, T} -> T;
                    error -> bad
                end;
            _ ->
                bad
        end,
    case Content of
        bad ->
            {error, {translate_unsupported, <<"tool result content must be text">>}};
        Text ->
            {ok, #{
                <<"type">> => <<"tool_result">>,
                <<"tool_use_id">> => Id,
                <<"content">> => Text
            }}
    end;
tool_result_block(_) ->
    {error, {translate_unsupported, <<"invalid tool message">>}}.

convert_openai_tools(Tools) ->
    convert_openai_tools(Tools, []).

convert_openai_tools([], Acc) ->
    {ok, lists:reverse(Acc)};
convert_openai_tools(
    [#{<<"type">> := <<"function">>, <<"function">> := #{<<"name">> := Name} = Fn} | Rest],
    Acc
) when is_binary(Name) ->
    Tool = #{
        <<"name">> => Name,
        <<"description">> => maps:get(<<"description">>, Fn, <<>>),
        <<"input_schema">> => maps:get(<<"parameters">>, Fn, #{
            <<"type">> => <<"object">>, <<"properties">> => #{}
        })
    },
    convert_openai_tools(Rest, [Tool | Acc]);
convert_openai_tools(_, _) ->
    {error, {translate_unsupported, <<"unsupported tool definition">>}}.

maybe_tool_choice(Map, Out) ->
    case maps:get(<<"tool_choice">>, Map, undefined) of
        undefined -> Out;
        null -> Out;
        <<"auto">> -> Out#{<<"tool_choice">> => #{<<"type">> => <<"auto">>}};
        <<"none">> -> Out#{<<"tool_choice">> => #{<<"type">> => <<"none">>}};
        <<"required">> -> Out#{<<"tool_choice">> => #{<<"type">> => <<"any">>}};
        #{<<"type">> := <<"function">>, <<"function">> := #{<<"name">> := N}} when is_binary(N) ->
            Out#{<<"tool_choice">> => #{<<"type">> => <<"tool">>, <<"name">> => N}};
        _ ->
            Out
    end.

%%--------------------------------------------------------------------
%% messages -> chat
%%--------------------------------------------------------------------

messages_to_chat(Map) ->
    case maps:get(<<"messages">>, Map, undefined) of
        Msgs when is_list(Msgs) ->
            case convert_anthropic_messages(Msgs) of
                {ok, ChatMsgs0} ->
                    ChatMsgs =
                        case maps:get(<<"system">>, Map, undefined) of
                            undefined -> ChatMsgs0;
                            null -> ChatMsgs0;
                            Sys when is_binary(Sys) ->
                                [#{<<"role">> => <<"system">>, <<"content">> => Sys} | ChatMsgs0];
                            Sys when is_list(Sys) ->
                                case flatten_text_parts(Sys) of
                                    {ok, T} ->
                                        [#{<<"role">> => <<"system">>, <<"content">> => T} | ChatMsgs0];
                                    error ->
                                        ChatMsgs0
                                end;
                            _ ->
                                ChatMsgs0
                        end,
                    Out0 = #{
                        <<"model">> => maps:get(<<"model">>, Map),
                        <<"messages">> => ChatMsgs,
                        <<"stream">> => false
                    },
                    Out1 = copy_if(Map, Out0, <<"temperature">>),
                    Out2 = copy_if(Map, Out1, <<"top_p">>),
                    Out3 =
                        case maps:get(<<"max_tokens">>, Map, undefined) of
                            undefined -> Out2;
                            null -> Out2;
                            MT -> Out2#{<<"max_tokens">> => MT}
                        end,
                    Out4 =
                        case maps:get(<<"stop_sequences">>, Map, undefined) of
                            undefined -> Out3;
                            null -> Out3;
                            Stop -> Out3#{<<"stop">> => Stop}
                        end,
                    case maps:get(<<"tools">>, Map, undefined) of
                        undefined ->
                            {ok, maybe_openai_tool_choice(Map, Out4)};
                        null ->
                            {ok, maybe_openai_tool_choice(Map, Out4)};
                        Tools when is_list(Tools) ->
                            case convert_anthropic_tools(Tools) of
                                {ok, OTools} ->
                                    {ok, maybe_openai_tool_choice(Map, Out4#{<<"tools">> => OTools})};
                                {error, _} = Err ->
                                    Err
                            end;
                        _ ->
                            {error, {translate_unsupported, <<"invalid tools">>}}
                    end;
                {error, _} = Err ->
                    Err
            end;
        _ ->
            {error, {translate_unsupported, <<"messages must be a list">>}}
    end.

convert_anthropic_messages(Msgs) ->
    convert_anthropic_messages(Msgs, []).

convert_anthropic_messages([], Acc) ->
    {ok, lists:reverse(Acc)};
convert_anthropic_messages([#{<<"role">> := <<"system">>, <<"content">> := C} | Rest], Acc) ->
    case content_as_text(C) of
        {ok, T} ->
            convert_anthropic_messages(Rest, [#{<<"role">> => <<"system">>, <<"content">> => T} | Acc]);
        error ->
            {error, {translate_unsupported, <<"invalid system content">>}}
    end;
convert_anthropic_messages([#{<<"role">> := <<"user">>, <<"content">> := C} | Rest], Acc) ->
    case expand_user_content(C, Acc) of
        {ok, Acc2} -> convert_anthropic_messages(Rest, Acc2);
        {error, _} = Err -> Err
    end;
convert_anthropic_messages([#{<<"role">> := <<"assistant">>, <<"content">> := C} | Rest], Acc) ->
    case assistant_from_anthropic(C) of
        {ok, Msg} -> convert_anthropic_messages(Rest, [Msg | Acc]);
        {error, _} = Err -> Err
    end;
convert_anthropic_messages([#{<<"role">> := Role} | _], _) ->
    {error, {translate_unsupported, <<"unsupported role: ", Role/binary>>}};
convert_anthropic_messages(_, _) ->
    {error, {translate_unsupported, <<"invalid message">>}}.

expand_user_content(C, Acc) when is_binary(C) ->
    {ok, [#{<<"role">> => <<"user">>, <<"content">> => C} | Acc]};
expand_user_content(List, Acc) when is_list(List) ->
    expand_user_parts(List, Acc, []);
expand_user_content(_, _) ->
    {error, {translate_unsupported, <<"invalid user content">>}}.

%% Pending non-tool parts between tool_results: reversed [{Kind, Bin}],
%% flushed as one user message — flattened binary when text-only
%% (unchanged shape), an ordered parts list once images appear.
expand_user_parts([], Acc, Pending) ->
    {ok, flush_pending_user(Pending, Acc)};
expand_user_parts([#{<<"type">> := <<"text">>, <<"text">> := T} | Rest], Acc, Pending) when
    is_binary(T)
->
    expand_user_parts(Rest, Acc, [{text, T} | Pending]);
expand_user_parts([#{<<"type">> := <<"image">>} = B | Rest], Acc, Pending) ->
    case image_block_to_chat_part(B) of
        {ok, Part} -> expand_user_parts(Rest, Acc, [{image, Part} | Pending]);
        error -> {error, {translate_unsupported, <<"invalid image block">>}}
    end;
expand_user_parts(
    [#{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := Id, <<"content">> := C} | Rest],
    Acc,
    Pending
) ->
    Acc1 = flush_pending_user(Pending, Acc),
    Content =
        case C of
            B when is_binary(B) -> B;
            L when is_list(L) ->
                case flatten_text_parts(L) of
                    {ok, T} -> T;
                    error -> <<>>
                end;
            _ ->
                <<>>
        end,
    ToolMsg = #{
        <<"role">> => <<"tool">>,
        <<"tool_call_id">> => Id,
        <<"content">> => Content
    },
    expand_user_parts(Rest, [ToolMsg | Acc1], []);
expand_user_parts([#{<<"type">> := _} | _], _, _) ->
    {error, {translate_unsupported, <<"vision/multimodal content not supported">>}};
expand_user_parts(_, _, _) ->
    {error, {translate_unsupported, <<"invalid content part">>}}.

flush_pending_user([], Acc) ->
    Acc;
flush_pending_user(Pending, Acc) ->
    Rev = lists:reverse(Pending),
    HasImage = lists:any(fun({image, _}) -> true; (_) -> false end, Rev),
    Content =
        case HasImage of
            false ->
                iolist_to_binary([T || {text, T} <- Rev]);
            true ->
                [
                    case P of
                        {text, T} -> #{<<"type">> => <<"text">>, <<"text">> => T};
                        {image, ImagePart} -> ImagePart
                    end
                 || P <- Rev
                ]
        end,
    [#{<<"role">> => <<"user">>, <<"content">> => Content} | Acc].

%% anthropic image block -> chat image_url part; base64 sources become
%% data URLs again so the pair round-trips (Phase 1 request side).
image_block_to_chat_part(#{
    <<"source">> := #{
        <<"type">> := <<"base64">>,
        <<"media_type">> := MT,
        <<"data">> := Data
    }
}) when is_binary(MT), MT =/= <<>>, is_binary(Data), Data =/= <<>> ->
    {ok, #{
        <<"type">> => <<"image_url">>,
        <<"image_url">> => #{<<"url">> => <<"data:", MT/binary, ";base64,", Data/binary>>}
    }};
image_block_to_chat_part(#{<<"source">> := #{<<"type">> := <<"url">>, <<"url">> := U}}) when
    is_binary(U), U =/= <<>>
->
    {ok, #{<<"type">> => <<"image_url">>, <<"image_url">> => #{<<"url">> => U}}};
image_block_to_chat_part(_) ->
    error.

%% Anthropic Messages schema: response content is object[]. Some
%% providers (MiniMax max_tokens truncation) emit JSON null instead —
%% treat as empty block list so chat clients get content:"" + finish_reason
%% length, not translate_unsupported 502. Mirrors request-side msg_text null.
assistant_from_anthropic(null) ->
    {ok, #{<<"role">> => <<"assistant">>, <<"content">> => <<>>}};
assistant_from_anthropic(C) when is_binary(C) ->
    {ok, #{<<"role">> => <<"assistant">>, <<"content">> => C}};
assistant_from_anthropic(List) when is_list(List) ->
    %% The try must wrap the FOLD itself: the throw(bad_*) clauses fire
    %% inside lists:foldl, so a catch around the post-fold construction
    %% never sees them (a thinking block used to crash the proxy here).
    try
        {Texts, Reasons, ToolCalls} = lists:foldl(
            fun
                (#{<<"type">> := <<"text">>, <<"text">> := T}, {Ts, Rs, Cs}) when is_binary(T) ->
                    {[T | Ts], Rs, Cs};
                %% Thinking models (Kimi, MiniMax, …): surface the text
                %% reasoning as the OpenAI-style reasoning_content field
                %% (same shape DeepSeek/StepFun emit natively). Encrypted
                %% or non-text thinking payloads are skipped.
                (#{<<"type">> := <<"thinking">>, <<"thinking">> := R}, {Ts, Rs, Cs}) when
                    is_binary(R)
                ->
                    {Ts, [R | Rs], Cs};
                (#{<<"type">> := <<"thinking">>}, Acc) ->
                    Acc;
                (
                    #{<<"type">> := <<"tool_use">>, <<"id">> := Id, <<"name">> := Name, <<"input">> := Input},
                    {Ts, Rs, Cs}
                ) when is_binary(Id), is_binary(Name), is_map(Input) ->
                    Args = iolist_to_binary(thoas:encode(Input)),
                    Call = #{
                        <<"id">> => Id,
                        <<"type">> => <<"function">>,
                        <<"function">> => #{<<"name">> => Name, <<"arguments">> => Args}
                    },
                    {Ts, Rs, [Call | Cs]};
                (#{<<"type">> := <<"tool_use">>}, _) ->
                    throw(bad_tool);
                (#{<<"type">> := _}, _) ->
                    throw(bad_part);
                (_, Acc) ->
                    Acc
            end,
            {[], [], []},
            List
        ),
        Msg0 = #{<<"role">> => <<"assistant">>, <<"content">> => iolist_to_binary(lists:reverse(Texts))},
        Msg1 =
            case Reasons of
                [] -> Msg0;
                _ -> Msg0#{<<"reasoning_content">> => iolist_to_binary(lists:reverse(Reasons))}
            end,
        case lists:reverse(ToolCalls) of
            [] -> {ok, Msg1};
            Calls -> {ok, Msg1#{<<"tool_calls">> => Calls}}
        end
    catch
        throw:bad_tool -> {error, {translate_unsupported, <<"invalid tool_use">>}};
        throw:bad_part -> {error, {translate_unsupported, <<"vision/multimodal content not supported">>}}
    end;
assistant_from_anthropic(_) ->
    {error, {translate_unsupported, <<"invalid assistant content">>}}.

convert_anthropic_tools(Tools) ->
    convert_anthropic_tools(Tools, []).

convert_anthropic_tools([], Acc) ->
    {ok, lists:reverse(Acc)};
convert_anthropic_tools([#{<<"name">> := Name} = T | Rest], Acc) when is_binary(Name) ->
    Fn = #{
        <<"name">> => Name,
        <<"description">> => maps:get(<<"description">>, T, <<>>),
        <<"parameters">> => maps:get(<<"input_schema">>, T, #{
            <<"type">> => <<"object">>, <<"properties">> => #{}
        })
    },
    convert_anthropic_tools(Rest, [
        #{<<"type">> => <<"function">>, <<"function">> => Fn} | Acc
    ]);
convert_anthropic_tools(_, _) ->
    {error, {translate_unsupported, <<"unsupported tool definition">>}}.

maybe_openai_tool_choice(Map, Out) ->
    case maps:get(<<"tool_choice">>, Map, undefined) of
        undefined -> Out;
        null -> Out;
        #{<<"type">> := <<"auto">>} -> Out#{<<"tool_choice">> => <<"auto">>};
        #{<<"type">> := <<"none">>} -> Out#{<<"tool_choice">> => <<"none">>};
        #{<<"type">> := <<"any">>} -> Out#{<<"tool_choice">> => <<"required">>};
        #{<<"type">> := <<"tool">>, <<"name">> := N} when is_binary(N) ->
            Out#{
                <<"tool_choice">> => #{
                    <<"type">> => <<"function">>,
                    <<"function">> => #{<<"name">> => N}
                }
            };
        _ ->
            Out
    end.

%%--------------------------------------------------------------------
%% chat <-> responses
%%--------------------------------------------------------------------

chat_to_responses(Map) ->
    Msgs = maps:get(<<"messages">>, Map, []),
    case is_list(Msgs) of
        false ->
            {error, {translate_unsupported, <<"messages must be a list">>}};
        true ->
            {Instructions, InputMsgs} = split_system_for_responses(Msgs),
            case chat_msgs_to_input(InputMsgs) of
                {ok, Input} ->
                    Out0 = #{
                        <<"model">> => maps:get(<<"model">>, Map),
                        <<"input">> => Input,
                        <<"stream">> => false,
                        <<"store">> => false
                    },
                    Out1 =
                        case Instructions of
                            undefined -> Out0;
                            I -> Out0#{<<"instructions">> => I}
                        end,
                    Out2 =
                        case maps:get(<<"max_tokens">>, Map, undefined) of
                            undefined -> Out1;
                            null -> Out1;
                            MT -> Out1#{<<"max_output_tokens">> => MT}
                        end,
                    Out3 = copy_if(Map, Out2, <<"temperature">>),
                    Out4 = copy_if(Map, Out3, <<"top_p">>),
                    case maps:get(<<"tools">>, Map, undefined) of
                        undefined ->
                            {ok, Out4};
                        null ->
                            {ok, Out4};
                        Tools when is_list(Tools) ->
                            case chat_tools_to_responses(Tools) of
                                {ok, RespTools} ->
                                    OutT = Out4#{<<"tools">> => RespTools},
                                    case chat_tool_choice_to_responses(maps:get(<<"tool_choice">>, Map, undefined)) of
                                        undefined -> {ok, OutT};
                                        TC -> {ok, OutT#{<<"tool_choice">> => TC}}
                                    end;
                                {error, _} = TErr ->
                                    TErr
                            end;
                        _ ->
                            {error, {translate_unsupported, <<"invalid tools">>}}
                    end;
                {error, _} = Err ->
                    Err
            end
    end.

split_system_for_responses(Msgs) ->
    {Sys, Rest} = lists:partition(
        fun
            (#{<<"role">> := <<"system">>}) -> true;
            (#{<<"role">> := <<"developer">>}) -> true;
            (_) -> false
        end,
        Msgs
    ),
    case Sys of
        [] ->
            {undefined, Rest};
        _ ->
            Texts = [msg_text(M) || M <- Sys],
            case lists:any(fun(E) -> E =:= error end, Texts) of
                true -> {undefined, Rest};
                false -> {iolist_to_binary(lists:join(<<"\n\n">>, Texts)), Rest}
            end
    end.

chat_msgs_to_input(Msgs) ->
    chat_msgs_to_input(Msgs, []).

chat_msgs_to_input([], Acc) ->
    {ok, lists:reverse(Acc)};
chat_msgs_to_input([#{<<"role">> := <<"tool">>} = M | Rest], Acc) ->
    Id = maps:get(<<"tool_call_id">>, M, <<>>),
    Content = maps:get(<<"content">>, M, <<>>),
    Item = #{
        <<"type">> => <<"function_call_output">>,
        <<"call_id">> => Id,
        <<"output">> =>
            case Content of
                B when is_binary(B) -> B;
                _ -> <<>>
            end
    },
    chat_msgs_to_input(Rest, [Item | Acc]);
chat_msgs_to_input([#{<<"role">> := Role, <<"content">> := C} = M | Rest], Acc) when
    Role =:= <<"user">>; Role =:= <<"assistant">>
->
    case maps:get(<<"tool_calls">>, M, undefined) of
        ToolCalls when is_list(ToolCalls), ToolCalls =/= [] ->
            case openai_tool_calls_to_response_items(ToolCalls, C) of
                {ok, Items} -> chat_msgs_to_input(Rest, lists:reverse(Items) ++ Acc);
                {error, _} = Err -> Err
            end;
        _ ->
            case content_as_text(C) of
                {ok, OkText} ->
                    Item = #{
                        <<"type">> => <<"message">>,
                        <<"role">> => Role,
                        <<"content">> => [#{<<"type">> => <<"input_text">>, <<"text">> => OkText}]
                    },
                    chat_msgs_to_input(Rest, [Item | Acc]);
                error ->
                    {error, {translate_unsupported, <<"message content must be text">>}}
            end
    end;
chat_msgs_to_input(_, _) ->
    {error, {translate_unsupported, <<"unsupported chat message for responses">>}}.

openai_tool_calls_to_response_items(Calls, Content) ->
    Text =
        case Content of
            B when is_binary(B) -> B;
            null -> <<>>;
            _ -> <<>>
        end,
    Items0 =
        case Text of
            <<>> -> [];
            T ->
                [
                    #{
                        <<"type">> => <<"message">>,
                        <<"role">> => <<"assistant">>,
                        <<"content">> => [#{<<"type">> => <<"output_text">>, <<"text">> => T}]
                    }
                ]
        end,
    try
        Items1 = Items0 ++ [
            begin
                #{
                    <<"id">> := Id,
                    <<"function">> := #{<<"name">> := Name, <<"arguments">> := Args}
                } = Call,
                #{
                    <<"type">> => <<"function_call">>,
                    <<"call_id">> => Id,
                    <<"name">> => Name,
                    <<"arguments">> => Args
                }
            end
         || Call <- Calls
        ],
        {ok, Items1}
    catch
        _:_ -> {error, {translate_unsupported, <<"invalid tool_calls for responses">>}}
    end.

responses_to_chat(Map) ->
    case maps:is_key(<<"previous_response_id">>, Map) andalso
        maps:get(<<"previous_response_id">>, Map, undefined) =/= undefined andalso
        maps:get(<<"previous_response_id">>, Map, undefined) =/= null
    of
        true ->
            {error, {translate_unsupported, <<"previous_response_id not supported">>}};
        false ->
            case maps:get(<<"background">>, Map, false) of
                true ->
                    {error, {translate_unsupported, <<"background responses not supported">>}};
                _ ->
                    Input = maps:get(<<"input">>, Map, []),
                    case input_to_chat_messages(Input) of
                        {ok, Msgs0} ->
                            Msgs =
                                case maps:get(<<"instructions">>, Map, undefined) of
                                    undefined -> Msgs0;
                                    null -> Msgs0;
                                    Inst when is_binary(Inst) ->
                                        [#{<<"role">> => <<"system">>, <<"content">> => Inst} | Msgs0];
                                    _ ->
                                        Msgs0
                                end,
                            Out0 = #{
                                <<"model">> => maps:get(<<"model">>, Map),
                                <<"messages">> => Msgs,
                                <<"stream">> => false
                            },
                            Out1 =
                                case maps:get(<<"max_output_tokens">>, Map, undefined) of
                                    undefined -> Out0;
                                    null -> Out0;
                                    MT -> Out0#{<<"max_tokens">> => MT}
                                end,
                            Out2 = copy_if(Map, Out1, <<"temperature">>),
                            Out3 = copy_if(Map, Out2, <<"top_p">>),
                            case maps:get(<<"tools">>, Map, undefined) of
                                undefined -> {ok, Out3};
                                null -> {ok, Out3};
                                Tools when is_list(Tools) ->
                                    case responses_tools_to_chat(Tools) of
                                        {ok, ChatTools} ->
                                            OutT = Out3#{<<"tools">> => ChatTools},
                                            case responses_tool_choice_to_chat(maps:get(<<"tool_choice">>, Map, undefined)) of
                                                undefined -> {ok, OutT};
                                                TC -> {ok, OutT#{<<"tool_choice">> => TC}}
                                            end;
                                        {error, _} = TErr ->
                                            TErr
                                    end;
                                _ -> {error, {translate_unsupported, <<"invalid tools">>}}
                            end;
                        {error, _} = Err ->
                            Err
                    end
            end
    end.

input_to_chat_messages(Bin) when is_binary(Bin) ->
    {ok, [#{<<"role">> => <<"user">>, <<"content">> => Bin}]};
input_to_chat_messages(List) when is_list(List) ->
    input_items_to_chat(List, []);
input_to_chat_messages(_) ->
    {error, {translate_unsupported, <<"invalid responses input">>}}.

input_items_to_chat(Items, Acc) ->
    %% Pending carries image-bearing user messages synthesized from
    %% tool outputs; they are flushed ONLY after the consecutive tool
    %% run ends — inserting one BETWEEN tool messages breaks the
    %% assistant(tool_calls) → tool* adjacency strict upstreams require
    %% (live 2026-10-28: parallel calls with an image-bearing output,
    %% dashscope "insufficient tool messages following tool_calls").
    input_items_to_chat(Items, Acc, []).

input_items_to_chat([], Acc, Pending) ->
    {ok, lists:reverse(Acc, Pending)};
input_items_to_chat(
    [#{<<"type">> := <<"message">>, <<"role">> := Role, <<"content">> := C} | Rest], Acc, Pending
) ->
    case response_message_content_to_chat(C) of
        {ok, Content} ->
            push_chat_message(chat_role(Role), Content, Rest, Acc, Pending);
        {error, _} = Err ->
            Err
    end;
input_items_to_chat(
    [#{<<"type">> := <<"function_call">>, <<"call_id">> := Id, <<"name">> := Name, <<"arguments">> := Args} | Rest],
    Acc,
    Pending
) ->
    %% A call ends the run only when the trailing run is CLOSED. While
    %% calls are still unanswered the call being attached belongs to the
    %% SAME run: flushing here put a deferred message BETWEEN two calls
    %% (call A, text, call B, outputs) and produced assistant(A) -> text
    %% -> assistant(B) -> tool(A) -> tool(B) — the exact non-adjacent
    %% shape this change exists to remove. Pending therefore rides
    %% through the merge untouched.
    %% A flush CONSUMES Pending: the deferred messages are now in Acc, so
    %% carrying the old list forward would emit them a second time at the
    %% tail (or inside a later message). Only the open-run path keeps it.
    Open = run_open(Acc),
    {Acc1, Pending1} =
        case Open of
            true -> {Acc, Pending};
            false -> {flush_pending(Acc, Pending), []}
        end,
    %% Attach as assistant tool_calls; merge with previous assistant if present.
    Call = #{
        <<"id">> => Id,
        <<"type">> => <<"function">>,
        <<"function">> => #{<<"name">> => Name, <<"arguments">> => Args}
    },
    %% Attach to the assistant message that OWNS the run. On an open run
    %% that message can be buried under tool messages already emitted for
    %% its siblings (fc c1, fc c2, out c1, fc c3): merging only into the
    %% head would start a second assistant turn and split the run, which
    %% is the very shape this change removes. A closed run still merges
    %% only into an assistant head, so consecutive closed runs stay
    %% separate turns.
    input_items_to_chat(Rest, attach_call(Acc1, Call, Open), Pending1);
input_items_to_chat(
    [#{<<"type">> := <<"function_call_output">>, <<"call_id">> := Id, <<"output">> := Out} | Rest],
    Acc,
    Pending
) ->
    case tool_output_to_chat(Out, Id) of
        {ok, Msgs} ->
            %% [ToolMsg] or [ToolMsg, ImgUserMsg]: the tool message
            %% lands in the run; the image carrier WAITS in Pending
            %% (flushed after the run — adjacency note above). Pending
            %% holds CREATION order (see flush_pending/2), so deferred
            %% messages append — several of them must not reverse.
            {Acc1, Pending1} =
                case Msgs of
                    [ToolMsg] ->
                        {[ToolMsg | Acc], Pending};
                    [ToolMsg, UserMsg] ->
                        {[ToolMsg | Acc], Pending ++ [UserMsg]}
                end,
            input_items_to_chat(Rest, Acc1, Pending1);
        {error, _} = Err ->
            Err
    end;
input_items_to_chat([#{<<"type">> := <<"reasoning">>} | Rest], Acc, Pending) ->
    %% Echo of the assistant's own reasoning — providers don't need it
    %% back; skip so the standard Responses agent loop rides (audit R2).
    %% Transparent inside a tool run: Pending passes through.
    input_items_to_chat(Rest, Acc, Pending);
input_items_to_chat([#{<<"role">> := Role, <<"content">> := C} | Rest], Acc, Pending) when
    is_binary(Role)
->
    case response_message_content_to_chat(C) of
        {ok, Content} ->
            push_chat_message(chat_role(Role), Content, Rest, Acc, Pending);
        {error, _} ->
            {error, {translate_unsupported, <<"invalid input item">>}}
    end;
input_items_to_chat([#{<<"type">> := _} | _], _, _) ->
    {error, {translate_unsupported, <<"unsupported responses input item">>}};
input_items_to_chat(_, _, _) ->
    {error, {translate_unsupported, <<"invalid responses input">>}}.

%% A message arriving INSIDE a tool run cannot become a standalone chat
%% message: strict upstreams require assistant(tool_calls) to be
%% followed IMMEDIATELY by its tool messages, so anything emitted in
%% between 400s the whole request. Responses ordering is FREE (the
%% spec pairs results by call_id), so clients legally send assistant
%% text between a function_call and its function_call_output (live
%% 2026-10-29: dashscope "tool_calls must be followed by tool
%% messages", minimax "(2013) tool call result does not follow tool
%% call"; the dangling repair misses it because the call IS answered —
%% just not adjacently). Such messages WAIT in Pending and land after
%% the run, exactly like the image carriers.
%%
%% A message with no run open is a real boundary: flush Pending and
%% emit in place. Openness is "some call in the trailing tool run is
%% still unanswered", NOT "the previous message was a tool message" —
%% the run is closed the moment every call has its result.
push_chat_message(Role, Content, Rest, Acc, Pending) ->
    case run_open(Acc) of
        true ->
            Msg = #{<<"role">> => Role, <<"content">> => Content},
            input_items_to_chat(Rest, Acc, Pending ++ [Msg]);
        false ->
            Acc1 = flush_pending(Acc, Pending),
            input_items_to_chat(Rest, [#{<<"role">> => Role, <<"content">> => Content} | Acc1], [])
    end.

%% True when Acc's trailing run (assistant tool_calls + the tool
%% messages already emitted for it) still has an unanswered call.
run_open(Acc) ->
    {Answered, Rest} = leading_tool_ids(Acc, []),
    case Rest of
        [#{<<"role">> := <<"assistant">>, <<"tool_calls">> := TCs} | _] when
            is_list(TCs), TCs =/= []
        ->
            Required = [Id || #{<<"id">> := Id} <- TCs, is_binary(Id)],
            not lists:all(fun(I) -> lists:member(I, Answered) end, Required);
        _ ->
            false
    end.

leading_tool_ids([#{<<"role">> := <<"tool">>, <<"tool_call_id">> := Id} | Rest], Acc) when is_binary(Id) ->
    leading_tool_ids(Rest, [Id | Acc]);
leading_tool_ids(Rest, Acc) ->
    {Acc, Rest}.

%% Attach a call to the assistant message that owns the run.
%%
%% Open run: the owner may sit below tool messages already emitted for
%% its siblings, so walk past them and prepend the call there. Tool
%% messages are in reverse order in Acc, so the walk rebuilds as it goes.
%%
%% Closed run: merge only into an assistant HEAD. Falling through to a
%% new message is what keeps consecutive closed runs as separate turns.
attach_call([#{<<"role">> := <<"tool">>} = T | Rest], Call, true) ->
    [T | attach_call(Rest, Call, true)];
attach_call([#{<<"role">> := <<"assistant">>} = A | AccRest], Call, _Open) ->
    Calls = maps:get(<<"tool_calls">>, A, []) ++ [Call],
    [A#{<<"tool_calls">> => Calls} | AccRest];
attach_call(Acc, Call, _Open) ->
    [#{<<"role">> => <<"assistant">>, <<"content">> => <<>>, <<"tool_calls">> => [Call]} | Acc].

%% Acc is the reversed accumulator, Pending is in CREATION order:
%% reverse(flush_pending(Acc, Pending)) = reverse(Acc) ++ Pending, so
%% the deferred messages land AFTER the tool run in their original
%% order. Appending (never prepending) is what keeps that order.
flush_pending(Acc, []) ->
    Acc;
flush_pending(Acc, Pending) ->
    lists:reverse(Pending, Acc).

%% The Responses API's system-facing role is `developer` (OpenAI's
%% successor of `system`); chat-family upstreams outside OpenAI reject
%% it outright (live 2026-10-27: dashscope "developer is not one of
%% ['system','assistant','user','tool','function']"). Normalize ONLY on
%% the translate path — a same-protocol Responses route keeps the
%% original body. Position is preserved (rename in place, never hoist);
%% every other role passes through untouched, garbage included.
chat_role(<<"developer">>) -> <<"system">>;
chat_role(Role) -> Role.

%% Responses message content → chat content. Text-only collapses to a
%% binary (legacy shape); any input_image keeps an OpenAI chat parts
%% array so vision survives Responses→chat / →anthropic.
response_message_content_to_chat(Bin) when is_binary(Bin) ->
    {ok, Bin};
response_message_content_to_chat(null) ->
    %% Assistant echo items with content:null ride as empty (same
    %% shape the tool_calls synthesis uses).
    {ok, <<>>};
response_message_content_to_chat(List) when is_list(List) ->
    case response_parts_to_chat_parts(List, []) of
        {ok, Parts} ->
            case chat_parts_collapse_text(Parts) of
                {ok, Text} -> {ok, Text};
                mixed -> {ok, Parts}
            end;
        {error, _} = Err ->
            Err
    end;
response_message_content_to_chat(_) ->
    {error, {translate_unsupported, <<"invalid content">>}}.

response_parts_to_chat_parts([], Acc) ->
    {ok, lists:reverse(Acc)};
response_parts_to_chat_parts([#{<<"type">> := <<"input_text">>, <<"text">> := T} | Rest], Acc) when
    is_binary(T)
->
    response_parts_to_chat_parts(Rest, [#{<<"type">> => <<"text">>, <<"text">> => T} | Acc]);
response_parts_to_chat_parts([#{<<"type">> := <<"output_text">>, <<"text">> := T} | Rest], Acc) when
    is_binary(T)
->
    response_parts_to_chat_parts(Rest, [#{<<"type">> => <<"text">>, <<"text">> => T} | Acc]);
response_parts_to_chat_parts([#{<<"type">> := <<"text">>, <<"text">> := T} | Rest], Acc) when
    is_binary(T)
->
    response_parts_to_chat_parts(Rest, [#{<<"type">> => <<"text">>, <<"text">> => T} | Acc]);
response_parts_to_chat_parts([B | Rest], Acc) when is_binary(B) ->
    response_parts_to_chat_parts(Rest, [#{<<"type">> => <<"text">>, <<"text">> => B} | Acc]);
response_parts_to_chat_parts([#{<<"type">> := <<"input_image">>} = P | Rest], Acc) ->
    case input_image_to_chat_part(P) of
        {ok, ChatPart} ->
            response_parts_to_chat_parts(Rest, [ChatPart | Acc]);
        error ->
            {error, {translate_unsupported, <<"invalid input_image">>}}
    end;
response_parts_to_chat_parts([#{<<"type">> := <<"image_url">>} = P | Rest], Acc) ->
    %% Already chat-shaped (e.g. after Files materialize on a mixed body).
    case image_url_part_normalized(P) of
        {ok, ChatPart} ->
            response_parts_to_chat_parts(Rest, [ChatPart | Acc]);
        error ->
            {error, {translate_unsupported, <<"invalid image_url">>}}
    end;
response_parts_to_chat_parts([#{<<"type">> := T} | _], _) when
    T =:= <<"input_audio">>;
    T =:= <<"audio">>;
    T =:= <<"input_video">>;
    T =:= <<"video">>;
    T =:= <<"input_file">>;
    T =:= <<"file">>;
    T =:= <<"document">>
->
    {error, {translate_unsupported, <<"audio/video/file content not supported on translate">>}};
response_parts_to_chat_parts(_, _) ->
    {error, {translate_unsupported, <<"unsupported responses content part">>}}.

input_image_to_chat_part(#{<<"image_url">> := U}) when is_binary(U), U =/= <<>> ->
    {ok, #{<<"type">> => <<"image_url">>, <<"image_url">> => #{<<"url">> => U}}};
input_image_to_chat_part(#{<<"image_url">> := #{<<"url">> := U}}) when is_binary(U), U =/= <<>> ->
    {ok, #{<<"type">> => <<"image_url">>, <<"image_url">> => #{<<"url">> => U}}};
input_image_to_chat_part(_) ->
    error.

image_url_part_normalized(#{<<"type">> := <<"image_url">>, <<"image_url">> := IU} = P) ->
    case IU of
        #{<<"url">> := U} when is_binary(U), U =/= <<>> ->
            {ok, P#{<<"image_url">> => #{<<"url">> => U}}};
        U when is_binary(U), U =/= <<>> ->
            {ok, #{<<"type">> => <<"image_url">>, <<"image_url">> => #{<<"url">> => U}}};
        _ ->
            error
    end;
image_url_part_normalized(_) ->
    error.

chat_parts_collapse_text(Parts) ->
    try
        Texts =
            [
                begin
                    case P of
                        #{<<"type">> := <<"text">>, <<"text">> := T} when is_binary(T) -> T;
                        _ -> throw(mixed)
                    end
                end
             || P <- Parts
            ],
        {ok, iolist_to_binary(Texts)}
    catch
        mixed -> mixed
    end.

%%%-------------------------------------------------------------------
%%% Dangling tool-call repair (2026-10-28)
%%%
%%% An agent harness that lost a tool call mid-flight (worker loss,
%%% disconnect, client abort) keeps the CALL in its conversation
%%% history without a RESULT. Lenient upstreams accept it (volcengine);
%%% strict ones 400 the whole request (dashscope "must be followed by
%%% tool messages", minimax "(2013) tool call result does not follow
%%% tool call") — and the auto-tier walk then fans the SAME poisoned
%%% history to every same-tier member. The repair (OpenRouter/LiteLLM
%%% style) synthesizes a placeholder RESULT for each unanswered call so
%%% the model keeps its memory of having called:
%%%
%%%   [tool call interrupted - no result]
%%%
%%% Applied per client format at the proxy entry (native AND translate
%%% paths — the dangling state is in the CLIENT's history): chat gets
%%% role:tool messages, anthropic gets tool_result blocks in the
%%% immediately-following user message, responses gets a
%%% function_call_output item after the call. Valid histories return
%%% {ok, Map} UNCHANGED — the caller keeps the original bytes
%%% byte-identical; only an actually-repaired body is re-encoded.
%%%-------------------------------------------------------------------

-define(TOOL_GAP_TEXT, <<"[tool call interrupted - no result]">>).

-spec repair_dangling_tools(proto(), map()) -> {ok, map()} | {repaired, map()}.
repair_dangling_tools(openai_chat, #{<<"messages">> := Msgs} = Map) when is_list(Msgs) ->
    AllCalls = lists:append([chat_tool_call_ids(M) || M <- Msgs]),
    Kept = [
        M
     || M <- Msgs,
        case M of
            #{<<"role">> := <<"tool">>, <<"tool_call_id">> := Id} when is_binary(Id) ->
                lists:member(Id, AllCalls);
            _ ->
                true
        end
    ],
    case repair_chat_msgs(Kept, [], same) of
        {Msgs1, changed} -> {repaired, Map#{<<"messages">> => Msgs1}};
        {Kept, same} when Kept =/= Msgs -> {repaired, Map#{<<"messages">> => Kept}};
        {_, same} -> {ok, Map}
    end;
repair_dangling_tools(anthropic_messages, #{<<"messages">> := Msgs} = Map) when is_list(Msgs) ->
    AllUses = lists:append([anthropic_tool_use_ids(M) || M <- Msgs]),
    Kept0 = [
        case M of
            #{<<"content">> := Blocks} = U when is_list(Blocks), map_size(U) > 0 ->
                case U of
                    #{<<"role">> := <<"user">>} ->
                        KeptBlocks = [
                            B
                         || B <- Blocks,
                            case B of
                                #{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := Id} when is_binary(Id) ->
                                    lists:member(Id, AllUses);
                                _ ->
                                    true
                            end
                        ],
                        case KeptBlocks =:= Blocks of
                            true -> U;
                            false -> U#{<<"content">> => KeptBlocks}
                        end;
                    _ ->
                        M
                end;
            _ ->
                M
        end
     || M <- Msgs
    ],
    case repair_anthropic_msgs(Kept0, [], same) of
        {Msgs1, changed} -> {repaired, Map#{<<"messages">> => Msgs1}};
        {Kept0, same} when Kept0 =/= Msgs -> {repaired, Map#{<<"messages">> => Kept0}};
        {_, same} -> {ok, Map}
    end;
repair_dangling_tools(openai_responses, #{<<"input">> := Items} = Map) when is_list(Items) ->
    %% Two hazard classes: a CALL without its output gets a synthesized
    %% result; an OUTPUT whose call_id matches no call at all (orphan —
    %% live 2026-10-28: dashscope "The tool_call_id in the response
    %% message does not match the tool_call_id in the tool_call") can
    %% never legally ride and is DROPPED.
    AllCalls = [
        Id
     || #{<<"type">> := <<"function_call">>, <<"call_id">> := Id} <- Items,
        is_binary(Id)
    ],
    Kept = [
        I
     || I <- Items,
        case I of
            #{<<"type">> := <<"function_call_output">>, <<"call_id">> := Id} when is_binary(Id) ->
                lists:member(Id, AllCalls);
            _ ->
                true
        end
    ],
    case repair_responses_items(Kept, [], same) of
        {Items1, changed} -> {repaired, Map#{<<"input">> => Items1}};
        {Items, same} when Kept =/= Items -> {repaired, Map#{<<"input">> => Kept}};
        {_, same} -> {ok, Map}
    end;
repair_dangling_tools(_, Map) ->
    {ok, Map}.

%% ---- openai_chat -------------------------------------------------

repair_chat_msgs([], Acc, St) ->
    {lists:reverse(Acc), St};
repair_chat_msgs([M | Rest], Acc, St) ->
    case chat_tool_call_ids(M) of
        [] ->
            repair_chat_msgs(Rest, [M | Acc], St);
        Ids ->
            Answered = consecutive_chat_tool_ids(Rest),
            Missing = [I || I <- Ids, not lists:member(I, Answered)],
            case Missing of
                [] ->
                    repair_chat_msgs(Rest, [M | Acc], St);
                _ ->
                    Synth = [
                        #{
                            <<"role">> => <<"tool">>,
                            <<"tool_call_id">> => I,
                            <<"content">> => ?TOOL_GAP_TEXT
                        }
                     || I <- Missing
                    ],
                    repair_chat_msgs(Rest, Synth ++ [M | Acc], changed)
            end
    end.

chat_tool_call_ids(#{<<"role">> := <<"assistant">>, <<"tool_calls">> := Calls}) when is_list(Calls) ->
    [Id || #{<<"id">> := Id} <- Calls, is_binary(Id)];
chat_tool_call_ids(_) ->
    [].

%% tool_call_ids of the CONSECUTIVE role:tool run right after the
%% assistant message — what a strict upstream requires.
consecutive_chat_tool_ids(Msgs) ->
    consecutive_chat_tool_ids(Msgs, []).
consecutive_chat_tool_ids([#{<<"role">> := <<"tool">>, <<"tool_call_id">> := Id} | Rest], Acc) when
    is_binary(Id)
->
    consecutive_chat_tool_ids(Rest, [Id | Acc]);
consecutive_chat_tool_ids(_, Acc) ->
    Acc.

%% ---- anthropic_messages ------------------------------------------
%%
%% tool_result blocks ride the message IMMEDIATELY after the
%% tool_use-bearing assistant message; a dangling tool_use gets its
%% synthesized block injected there (into the existing user message's
%% content when one follows, else a fresh user message is inserted).

repair_anthropic_msgs([], Acc, St) ->
    {lists:reverse(Acc), St};
repair_anthropic_msgs([M | Rest], Acc, St) ->
    case anthropic_tool_use_ids(M) of
        [] ->
            repair_anthropic_msgs(Rest, [M | Acc], St);
        Ids ->
            {Answered, Rest1} = anthropic_consume_tool_results(Rest),
            Missing = [I || I <- Ids, not lists:member(I, Answered)],
            case Missing of
                [] ->
                    repair_anthropic_msgs(Rest, [M | Acc], St);
                _ ->
                    Blocks = [tool_gap_result(I) || I <- Missing],
                    {Rest2, St2} = anthropic_inject_results(Rest1, Blocks, St),
                    repair_anthropic_msgs(Rest2, [M | Acc], St2)
            end
    end.

anthropic_tool_use_ids(#{<<"role">> := <<"assistant">>, <<"content">> := Blocks}) when
    is_list(Blocks)
->
    [Id || #{<<"type">> := <<"tool_use">>, <<"id">> := Id} <- Blocks, is_binary(Id)];
anthropic_tool_use_ids(_) ->
    [].

tool_gap_result(Id) ->
    #{
        <<"type">> => <<"tool_result">>,
        <<"tool_use_id">> => Id,
        <<"content">> => ?TOOL_GAP_TEXT
    }.

%% tool_result ids of the message right after the tool_use-bearing
%% assistant. The message itself stays in place — injection below
%% decides whether to extend it or insert a new one.
anthropic_consume_tool_results(Rest) ->
    case Rest of
        [#{<<"role">> := <<"user">>} = U | _] ->
            {user_tool_result_ids(U), Rest};
        _ ->
            {[], Rest}
    end.

user_tool_result_ids(#{<<"content">> := Blocks}) when is_list(Blocks) ->
    [Id || #{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := Id} <- Blocks, is_binary(Id)];
user_tool_result_ids(_) ->
    [].

%% Inject the synthesized blocks: into the leading user message's
%% content (a binary content becomes a text block first), or as a
%% fresh user message when the next message is not user / history
%% ended.
anthropic_inject_results([#{<<"role">> := <<"user">>} = U | Rest], Blocks, _St) ->
    Content =
        case U of
            #{<<"content">> := C} when is_list(C) -> Blocks ++ C;
            #{<<"content">> := C} when is_binary(C), C =/= <<>> ->
                Blocks ++ [#{<<"type">> => <<"text">>, <<"text">> => C}];
            _ -> Blocks
        end,
    {[U#{<<"content">> => Content} | Rest], changed};
anthropic_inject_results(Rest, Blocks, _St) ->
    {[#{<<"role">> => <<"user">>, <<"content">> => Blocks} | Rest], changed}.

%% ---- openai_responses --------------------------------------------

repair_responses_items([], Acc, St) ->
    {lists:reverse(Acc), St};
repair_responses_items([#{<<"type">> := <<"function_call">>, <<"call_id">> := Id} = I | Rest], Acc, St) when
    is_binary(Id)
->
    Answered = responses_answered_ids(Rest),
    case lists:member(Id, Answered) of
        true ->
            repair_responses_items(Rest, [I | Acc], St);
        false ->
            Out = #{
                <<"type">> => <<"function_call_output">>,
                <<"call_id">> => Id,
                <<"output">> => ?TOOL_GAP_TEXT
            },
            repair_responses_items(Rest, [Out, I | Acc], changed)
    end;
repair_responses_items([I | Rest], Acc, St) ->
    repair_responses_items(Rest, [I | Acc], St).

%% Structural fingerprint of an upstream-bound request for
%% adjacency-reject diagnosis: roles and call-id PAIRING only —
%% content is never included. Handles the chat shape (role +
%% tool_calls/tool_call_id) and the anthropic shape (role +
%% tool_use/tool_result block ids) by structure sniffing.
-spec message_shape(map() | list()) -> list().
message_shape(#{<<"messages">> := Msgs}) when is_list(Msgs) ->
    [msg_shape(M) || M <- Msgs];
message_shape(Msgs) when is_list(Msgs) ->
    [msg_shape(M) || M <- Msgs];
message_shape(_) ->
    [].

msg_shape(M) when is_map(M) ->
    Role = maps:get(<<"role">>, M, <<>>),
    case maps:get(<<"tool_calls">>, M, undefined) of
        Calls when is_list(Calls) ->
            #{
                role => Role,
                tool_calls => [maps:get(<<"id">>, C, <<>>) || C <- Calls, is_map(C)]
            };
        _ ->
            case maps:get(<<"tool_call_id">>, M, undefined) of
                Id when is_binary(Id) ->
                    #{role => Role, tool_result => Id};
                _ ->
                    case maps:get(<<"content">>, M, undefined) of
                        Blocks when is_list(Blocks) ->
                            #{
                                role => Role,
                                blocks => [block_kind(B) || B <- Blocks, is_map(B)]
                            };
                        _ ->
                            #{role => Role}
                    end
            end
    end;
msg_shape(Other) ->
    Other.

block_kind(#{<<"type">> := <<"tool_use">>, <<"id">> := Id}) ->
    {tool_use, Id};
block_kind(#{<<"type">> := <<"tool_result">>, <<"tool_use_id">> := Id}) ->
    {tool_result, Id};
block_kind(#{<<"type">> := T}) ->
    T;
block_kind(_) ->
    other.

responses_answered_ids(Items) ->
    [
        Id
     || #{<<"type">> := <<"function_call_output">>, <<"call_id">> := Id} <- Items,
        is_binary(Id)
    ].

%% Text-only flatten (tool outputs, assistant echoes). Multimodal
%% Responses→chat uses response_message_content_to_chat/1 instead.
flatten_response_content(Bin) when is_binary(Bin) ->
    {ok, Bin};
flatten_response_content(List) when is_list(List) ->
    try
        {ok,
            iolist_to_binary([
                case P of
                    #{<<"type">> := <<"input_text">>, <<"text">> := T} when is_binary(T) -> T;
                    #{<<"type">> := <<"output_text">>, <<"text">> := T} when is_binary(T) -> T;
                    #{<<"type">> := <<"text">>, <<"text">> := T} when is_binary(T) -> T;
                    B when is_binary(B) -> B;
                    _ -> throw(bad)
                end
             || P <- List
            ])}
    catch
        _:_ -> {error, {translate_unsupported, <<"vision/multimodal content not supported">>}}
    end;
flatten_response_content(_) ->
    {error, {translate_unsupported, <<"invalid content">>}}.

%% function_call_output.output is a string OR an array of content parts
%% in the Responses spec — flatten both to a chat tool-message string.
%% Tools cross the chat/responses boundary in different shapes:
%% responses = flat {type,name,parameters,description?}; chat = wrapped
%% {type,function,{name,parameters,description}}. Reshape both ways;
%% already-correct shapes pass through untouched (upstream find, the
%% verbatim passthrough got flat tools rejected by chat providers).

%%--------------------------------------------------------------------
%% OpenAI-style bare built-in tools on the responses face (2026-11-19)
%%
%% qwen-code's webSearch side-request (and any OpenAI-SDK client) sends
%% the OpenAI-legal bare declaration `{type:"web_search"}` — no sibling
%% config object. Responses-protocol upstreams in the DashScope family
%% reject that with `tools[0].web_search 不能为空` before any work
%% happens. The fix is SHAPE COMPLETION at the door, not a dialect
%% adapter: a built-in tool type whose config object is absent gets an
%% EMPTY one, which every observed upstream treats as "defaults". The
%% /v1 surface is OpenAI-shaped, so the OpenAI form must be accepted.
%%--------------------------------------------------------------------

%% The closed set of Responses BUILT-IN tool types this completion (and
%% the cross-protocol gate) knows. EVIDENCE-BACKED ONLY: both entries
%% were verified live against a Responses-family upstream (the bare form
%% 400s, the empty-object form is accepted as defaults —
%% 2026-11-19 qwen-code report variants 3-5). A type is added here only
%% with the same live proof: `file_search` without its required
%% vector_store_ids would merely move the validation failure, and a
%% strict flat-dialect upstream (OpenAI's web_search_preview) would
%% reject a synthetic nested sibling as an unknown property. Unknown
%% custom types are deliberately NOT completed — inventing a config
%% object for a type we do not know is the "judge" the gateway refuses
%% to be. `function` is excluded — a flat function tool is legal
%% responses shape and must not gain a chat-wrapped `function` key.
-define(RESPONSES_BUILT_IN_TOOLS, [
    <<"web_search">>,
    <<"web_extractor">>
]).

responses_built_in_tools() ->
    ?RESPONSES_BUILT_IN_TOOLS.

%% Whether a request Map carries any built-in tool declaration. Total:
%% absent, non-list tools or non-map entries are "no".
-spec has_responses_built_in_tool(map()) -> boolean().
has_responses_built_in_tool(Map) when is_map(Map) ->
    first_built_in_tool(Map) =/= none;
has_responses_built_in_tool(_) ->
    false.

%% The first built-in tool type in the request, for error messages that
%% name the offending type. `none` when there is nothing to name — the
%% single scan both the gate predicate and its message consume.
-spec first_built_in_tool(map()) -> {ok, binary()} | none.
first_built_in_tool(Map) when is_map(Map) ->
    case maps:get(<<"tools">>, Map, undefined) of
        L when is_list(L) ->
            case [
                T
                 || #{<<"type">> := T} <- L,
                    is_binary(T),
                    lists:member(T, ?RESPONSES_BUILT_IN_TOOLS)
            ] of
                [First | _] -> {ok, First};
                [] -> none
            end;
        _ ->
            none
    end;
first_built_in_tool(_) ->
    none.

%% Complete bare built-in declarations: `{type:T}` -> `{type:T, T::{}}`.
%% Returns `{repaired, Map1}` only when something actually changed (the
%% door re-encodes the body in that case alone — untouched requests stay
%% byte-identical). Config objects already present are preserved verbatim,
%% whatever their contents.
-spec normalize_responses_built_in_tools(map()) -> {ok, map()} | {repaired, map()}.
normalize_responses_built_in_tools(Map) when is_map(Map) ->
    case maps:get(<<"tools">>, Map, undefined) of
        L when is_list(L) ->
            case complete_built_in_tools(L, [], false) of
                {true, L1} -> {repaired, Map#{<<"tools">> => L1}};
                {false, _} -> {ok, Map}
            end;
        _ ->
            {ok, Map}
    end;
normalize_responses_built_in_tools(Map) ->
    {ok, Map}.

complete_built_in_tools([], Acc, Changed) ->
    {Changed, lists:reverse(Acc)};
complete_built_in_tools([T | Rest], Acc, Changed) ->
    case T of
        #{<<"type">> := Type} = Tool when is_binary(Type) ->
            %% BARE means map_size 1 — `type` and nothing else. OpenAI's
            %% own built-ins also arrive FLAT with sibling config
            %% (`{"type":"web_search_preview","search_context_size":"low"}`,
            %% `{"type":"file_search","vector_store_ids":[...]}`); keying
            %% on "nested object absent" would inject a spurious empty
            %% object into those and corrupt a valid request.
            case
                map_size(Tool) =:= 1 andalso
                    lists:member(Type, ?RESPONSES_BUILT_IN_TOOLS)
            of
                true ->
                    complete_built_in_tools(Rest, [Tool#{Type => #{}} | Acc], true);
                false ->
                    complete_built_in_tools(Rest, [T | Acc], Changed)
            end;
        _ ->
            complete_built_in_tools(Rest, [T | Acc], Changed)
    end.

responses_tools_to_chat(Tools) ->
    reshape(Tools, fun responses_tool_to_chat/1).

responses_tool_to_chat(#{<<"function">> := _} = T) ->
    %% Already chat-wrapped — pass untouched.
    {ok, T};
responses_tool_to_chat(#{<<"type">> := <<"function">>} = T) ->
    case maps:with([<<"name">>, <<"parameters">>, <<"description">>], T) of
        #{<<"name">> := _} = Fn0 ->
            Fn = Fn0#{<<"type">> => <<"function">>},
            {ok, #{<<"type">> => <<"function">>, <<"function">> => Fn}};
        _ ->
            {error, {translate_unsupported, <<"responses tool missing name">>}}
    end;
responses_tool_to_chat(T) when is_map(T) ->
    %% Custom type — pass.
    {ok, T}.

chat_tools_to_responses(Tools) ->
    reshape(Tools, fun chat_tool_to_responses/1).

chat_tool_to_responses(#{<<"name">> := _, <<"type">> := <<"function">>} = T) ->
    %% Already responses-flat — pass untouched.
    {ok, T};
chat_tool_to_responses(#{<<"type">> := <<"function">>, <<"function">> := Fn} = T) when is_map(Fn) ->
    case maps:get(<<"name">>, Fn, undefined) of
        undefined ->
            {error, {translate_unsupported, <<"chat tool missing name">>}};
        _ ->
            Flat0 = maps:merge(
                maps:with([<<"name">>, <<"parameters">>, <<"description">>], Fn),
                #{<<"type">> => <<"function">>}
            ),
            {ok, maps:merge(Flat0, maps:without([<<"type">>, <<"function">>], T))}
    end;
chat_tool_to_responses(T) when is_map(T) ->
    %% Custom type — pass.
    {ok, T}.

%% tool_choice crosses with the same flat/wrapped split as tools.
responses_tool_choice_to_chat(#{<<"type">> := <<"function">>} = TC) ->
    case maps:get(<<"name">>, TC, undefined) of
        undefined -> undefined;
        Name -> #{<<"type">> => <<"function">>, <<"function">> => #{<<"name">> => Name}}
    end;
responses_tool_choice_to_chat(undefined) -> undefined;
responses_tool_choice_to_chat(null) -> undefined;
responses_tool_choice_to_chat(Bin) when is_binary(Bin) -> Bin;
responses_tool_choice_to_chat(_) -> undefined.

chat_tool_choice_to_responses(#{<<"type">> := <<"function">>, <<"function">> := #{<<"name">> := Name}}) ->
    #{<<"type">> => <<"function">>, <<"name">> => Name};
chat_tool_choice_to_responses(Bin) when is_binary(Bin) -> Bin;
chat_tool_choice_to_responses(_) -> undefined.

reshape(Tools, F) ->
    reshape_loop(Tools, F, []).

reshape_loop([], _F, Acc) ->
    {ok, lists:reverse(Acc)};
reshape_loop([T | Rest], F, Acc) ->
    case F(T) of
        {ok, T2} -> reshape_loop(Rest, F, [T2 | Acc]);
        {error, _} = Err -> Err
    end;
reshape_loop(_, _F, _Acc) ->
    {error, {translate_unsupported, <<"invalid tools">>}}.

%% Tool output (function_call_output.output): a plain string, a
%% text-parts array (both collapse to the legacy binary tool content —
%% byte-identical), or a parts array carrying input_image parts (live
%% 2026-10-27: an agent harness returns screenshots inside tool
%% results). Chat tool messages cannot carry image parts on the
%% compatible-by family, so the images ride the FOLLOWING user message
%% (the standard cross-API workaround); the composed ->anthropic path
%% maps them to image blocks through the existing chat user-parts
%% handling. Returns the messages in final order.
tool_output_to_chat(Out, Id) when is_binary(Out) ->
    {ok, [#{<<"role">> => <<"tool">>, <<"tool_call_id">> => Id, <<"content">> => Out}]};
tool_output_to_chat(null, Id) ->
    %% Agents emit output:null on aborted calls — an empty result, not
    %% a malformed one (live 2026-10-28 shape probe).
    {ok, [#{<<"role">> => <<"tool">>, <<"tool_call_id">> => Id, <<"content">> => <<>>}]};
tool_output_to_chat(List, Id) when is_list(List) ->
    case tool_output_parts(List, [], []) of
        {ok, Texts, []} ->
            {ok, [#{<<"role">> => <<"tool">>, <<"tool_call_id">> => Id,
                    <<"content">> => iolist_to_binary(lists:reverse(Texts))}]};
        {ok, Texts, Images} ->
            ToolMsg = #{
                <<"role">> => <<"tool">>,
                <<"tool_call_id">> => Id,
                <<"content">> => iolist_to_binary(lists:reverse(Texts))
            },
            Marker = <<"[images returned by tool call ", Id/binary, "]">>,
            UserMsg = #{
                <<"role">> => <<"user">>,
                <<"content">> => [#{<<"type">> => <<"text">>, <<"text">> => Marker} | Images]
            },
            {ok, [ToolMsg, UserMsg]};
        {error, _} = Err ->
            Err
    end;
tool_output_to_chat(_, _Id) ->
    {error, {translate_unsupported, <<"invalid function_call_output">>}}.

%% Same part policy as response_parts_to_chat_parts: text-ish parts
%% flatten, input_image/image_url become chat image parts (kept in
%% order), audio/video/file fail closed with the shared message.
tool_output_parts([], Texts, Images) ->
    {ok, Texts, Images};
tool_output_parts([#{<<"type">> := <<"input_text">>, <<"text">> := T} | Rest], Texts, Images) when
    is_binary(T)
->
    tool_output_parts(Rest, [T | Texts], Images);
tool_output_parts([#{<<"type">> := <<"output_text">>, <<"text">> := T} | Rest], Texts, Images) when
    is_binary(T)
->
    tool_output_parts(Rest, [T | Texts], Images);
tool_output_parts([#{<<"type">> := <<"text">>, <<"text">> := T} | Rest], Texts, Images) when
    is_binary(T)
->
    tool_output_parts(Rest, [T | Texts], Images);
tool_output_parts([B | Rest], Texts, Images) when is_binary(B) ->
    tool_output_parts(Rest, [B | Texts], Images);
tool_output_parts([#{<<"type">> := <<"input_image">>} = P | Rest], Texts, Images) ->
    case input_image_to_chat_part(P) of
        {ok, ChatPart} -> tool_output_parts(Rest, Texts, [ChatPart | Images]);
        error -> {error, {translate_unsupported, <<"invalid input_image">>}}
    end;
tool_output_parts([#{<<"type">> := <<"image_url">>} = P | Rest], Texts, Images) ->
    case image_url_part_normalized(P) of
        {ok, ChatPart} -> tool_output_parts(Rest, Texts, [ChatPart | Images]);
        error -> {error, {translate_unsupported, <<"invalid image_url">>}}
    end;
tool_output_parts([#{<<"type">> := T} | _], _, _) when
    T =:= <<"input_audio">>;
    T =:= <<"audio">>;
    T =:= <<"input_video">>;
    T =:= <<"video">>;
    T =:= <<"input_file">>;
    T =:= <<"file">>;
    T =:= <<"document">>
->
    {error, {translate_unsupported, <<"audio/video/file content not supported on translate">>}};
tool_output_parts(_, _, _) ->
    {error, {translate_unsupported, <<"unsupported tool output part">>}}.

%%--------------------------------------------------------------------
%% Response translation
%%--------------------------------------------------------------------

-spec translate_response(proto(), proto(), map()) ->
    {ok, map()} | {error, {translate_unsupported, binary()}}.
translate_response(P, P, Map) ->
    {ok, Map};
translate_response(Client, Provider, Map) ->
    do_translate_response(Client, Provider, Map).

%% Total unix-seconds coercion for translated response timestamps —
%% upstream null/garbage falls back to now, never a case_clause (R2).
created_unix(V) when is_integer(V) ->
    V;
created_unix(_) ->
    erlang:system_time(second).

-spec stream_pair_untranslatable(proto(), proto()) -> boolean().
stream_pair_untranslatable(openai_responses, openai_responses) ->
    false;
%% Responses-provider streaming translates to the Anthropic face
%% (2026-11-21) and to the Chat face (2026-12-03, responses_to_chat/2):
%% the matrix has no empty cell left for the three client faces.
stream_pair_untranslatable(anthropic_messages, openai_responses) ->
    false;
stream_pair_untranslatable(openai_chat, openai_responses) ->
    false;
stream_pair_untranslatable(_, openai_responses) ->
    true;
stream_pair_untranslatable(_, _) ->
    false.

do_translate_response(openai_chat, anthropic_messages, Map) ->
    %% Provider spoke messages; client wants chat.
    messages_resp_to_chat(Map);
do_translate_response(anthropic_messages, openai_chat, Map) ->
    chat_resp_to_messages(Map);
do_translate_response(openai_chat, openai_responses, Map) ->
    responses_resp_to_chat(Map);
do_translate_response(openai_responses, openai_chat, Map) ->
    chat_resp_to_responses(Map);
do_translate_response(anthropic_messages, openai_responses, Map) ->
    case responses_resp_to_chat(Map) of
        {ok, Chat} -> chat_resp_to_messages(Chat);
        {error, _} = Err -> Err
    end;
do_translate_response(openai_responses, anthropic_messages, Map) ->
    case messages_resp_to_chat(Map) of
        {ok, Chat} -> chat_resp_to_responses(Chat);
        {error, _} = Err -> Err
    end;
do_translate_response(_, _, _) ->
    {error, {translate_unsupported, <<"unsupported response protocol pair">>}}.

content_as_text(B) when is_binary(B) ->
    {ok, B};
content_as_text(null) ->
    {ok, <<>>};
content_as_text(List) when is_list(List) ->
    case flatten_text_parts(List) of
        {ok, T} -> {ok, T};
        error ->
            case flatten_response_content(List) of
                {ok, T} -> {ok, T};
                {error, _} -> error
            end
    end;
content_as_text(_) ->
    error.

messages_resp_to_chat(Map) ->
    Content = maps:get(<<"content">>, Map, []),
    case assistant_from_anthropic(Content) of
        {ok, Asst} ->
            Finish =
                case maps:get(<<"stop_reason">>, Map, <<"end_turn">>) of
                    <<"tool_use">> -> <<"tool_calls">>;
                    <<"max_tokens">> -> <<"length">>;
                    <<"end_turn">> -> <<"stop">>;
                    <<"stop_sequence">> -> <<"stop">>;
                    _ -> <<"stop">>
                end,
            UsageIn = maps:get(<<"usage">>, Map, #{}),
            Usage = #{
                <<"prompt_tokens">> => maps:get(<<"input_tokens">>, UsageIn, 0),
                <<"completion_tokens">> => maps:get(<<"output_tokens">>, UsageIn, 0),
                <<"total_tokens">> =>
                    maps:get(<<"input_tokens">>, UsageIn, 0) +
                        maps:get(<<"output_tokens">>, UsageIn, 0)
            },
            Msg = maps:without([<<"tool_calls">>], Asst#{<<"refusal">> => null}),
            Msg2 =
                case maps:get(<<"tool_calls">>, Asst, undefined) of
                    undefined -> Msg;
                    TC -> Msg#{<<"tool_calls">> => TC}
                end,
            {ok, #{
                <<"id">> => maps:get(<<"id">>, Map, <<"chatcmpl-janus">>),
                <<"object">> => <<"chat.completion">>,
                %% Audit find (Kimi 2026-10-07): `created` is a required
                %% chat-completion field — strict clients broke on the
                %% translated non-stream path (the stream path had it).
                <<"created">> => created_unix(maps:get(<<"created">>, Map, undefined)),
                <<"model">> => maps:get(<<"model">>, Map, <<>>),
                <<"choices">> => [
                    #{
                        <<"index">> => 0,
                        <<"message">> => Msg2#{<<"role">> => <<"assistant">>},
                        <<"finish_reason">> => Finish
                    }
                ],
                <<"usage">> => Usage
            }};
        {error, _} = Err ->
            Err
    end.

chat_resp_to_messages(Map) ->
    Choices = maps:get(<<"choices">>, Map, []),
    case Choices of
        [#{<<"message">> := Msg} = Ch | _] ->
            case assistant_to_anthropic(Msg) of
                {ok, #{<<"content">> := Content0}} ->
                    Content =
                        case maps:get(<<"reasoning_content">>, Msg, undefined) of
                            R when is_binary(R), R =/= <<>> ->
                                [
                                    #{
                                        <<"type">> => <<"thinking">>,
                                        <<"thinking">> => R,
                                        <<"signature">> => <<>>
                                    }
                                    | Content0
                                ];
                            _ ->
                                Content0
                        end,
                    Stop =
                        case maps:get(<<"finish_reason">>, Ch, <<"stop">>) of
                            <<"tool_calls">> -> <<"tool_use">>;
                            <<"length">> -> <<"max_tokens">>;
                            _ -> <<"end_turn">>
                        end,
                    UsageIn = maps:get(<<"usage">>, Map, #{}),
                    Usage = #{
                        <<"input_tokens">> => maps:get(<<"prompt_tokens">>, UsageIn, 0),
                        <<"output_tokens">> => maps:get(<<"completion_tokens">>, UsageIn, 0)
                    },
                    {ok, #{
                        <<"id">> => maps:get(<<"id">>, Map, <<"msg_janus">>),
                        <<"type">> => <<"message">>,
                        <<"role">> => <<"assistant">>,
                        <<"model">> => maps:get(<<"model">>, Map, <<>>),
                        <<"content">> => Content,
                        <<"stop_reason">> => Stop,
                        <<"stop_sequence">> => null,
                        <<"usage">> => Usage
                    }};
                {error, _} = Err ->
                    Err
            end;
        _ ->
            {error, {translate_unsupported, <<"empty chat choices">>}}
    end.

responses_resp_to_chat(Map) ->
    Output = maps:get(<<"output">>, Map, []),
    case output_to_assistant_message(Output) of
        {ok, Msg, Finish} ->
            UsageIn = maps:get(<<"usage">>, Map, #{}),
            Usage = #{
                <<"prompt_tokens">> => maps:get(<<"input_tokens">>, UsageIn, 0),
                <<"completion_tokens">> => maps:get(<<"output_tokens">>, UsageIn, 0),
                <<"total_tokens">> =>
                    maps:get(<<"input_tokens">>, UsageIn, 0) +
                        maps:get(<<"output_tokens">>, UsageIn, 0)
            },
            {ok, #{
                <<"id">> => maps:get(<<"id">>, Map, <<"chatcmpl-janus">>),
                <<"object">> => <<"chat.completion">>,
                %% Same required-field fix as the anthropic face (R2):
                %% Responses payloads name the timestamp `created_at`.
                <<"created">> =>
                    created_unix(
                        maps:get(<<"created_at">>, Map, maps:get(<<"created">>, Map, undefined))
                    ),
                <<"model">> => maps:get(<<"model">>, Map, <<>>),
                <<"choices">> => [
                    #{
                        <<"index">> => 0,
                        <<"message">> => Msg,
                        <<"finish_reason">> => Finish
                    }
                ],
                <<"usage">> => Usage
            }};
        {error, _} = Err ->
            Err
    end.

output_to_assistant_message(Output) when is_list(Output) ->
    {Texts, Calls} = lists:foldl(
        fun
            (#{<<"type">> := <<"message">>, <<"content">> := C}, {Ts, Cs}) ->
                case flatten_response_content(C) of
                    {ok, T} -> {[T | Ts], Cs};
                    {error, _} -> {Ts, Cs}
                end;
            (
                #{<<"type">> := <<"function_call">>, <<"call_id">> := Id, <<"name">> := Name, <<"arguments">> := Args},
                {Ts, Cs}
            ) ->
                Call = #{
                    <<"id">> => Id,
                    <<"type">> => <<"function">>,
                    <<"function">> => #{<<"name">> => Name, <<"arguments">> => Args}
                },
                {Ts, [Call | Cs]};
            (_, Acc) ->
                Acc
        end,
        {[], []},
        Output
    ),
    Msg0 = #{
        <<"role">> => <<"assistant">>,
        <<"content">> => iolist_to_binary(lists:reverse(Texts))
    },
    case lists:reverse(Calls) of
        [] -> {ok, Msg0, <<"stop">>};
        TC -> {ok, Msg0#{<<"tool_calls">> => TC}, <<"tool_calls">>}
    end;
output_to_assistant_message(_) ->
    {error, {translate_unsupported, <<"invalid responses output">>}}.

chat_resp_to_responses(Map) ->
    case chat_resp_to_messages(Map) of
        {ok, MsgResp} ->
            %% Reuse messages content as responses output message.
            Content = maps:get(<<"content">>, MsgResp, []),
            OutputItems = content_to_response_output(Content),
            UsageIn = maps:get(<<"usage">>, MsgResp, #{}),
            {ok, #{
                <<"id">> => maps:get(<<"id">>, Map, <<"resp_janus">>),
                <<"object">> => <<"response">>,
                <<"status">> => <<"completed">>,
                %% `created_at` is required on the Responses object (R2);
                %% mirror the chat face's `created`.
                <<"created_at">> => created_unix(maps:get(<<"created">>, Map, undefined)),
                <<"model">> => maps:get(<<"model">>, Map, <<>>),
                <<"output">> => OutputItems,
                <<"usage">> => #{
                    <<"input_tokens">> => maps:get(<<"input_tokens">>, UsageIn, 0),
                    <<"output_tokens">> => maps:get(<<"output_tokens">>, UsageIn, 0)
                }
            }};
        {error, _} = Err ->
            Err
    end.

content_to_response_output(Content) when is_list(Content) ->
    lists:filtermap(
        fun
            (#{<<"type">> := <<"text">>, <<"text">> := T}) ->
                {true, #{
                    <<"type">> => <<"message">>,
                    <<"role">> => <<"assistant">>,
                    <<"content">> => [#{<<"type">> => <<"output_text">>, <<"text">> => T}]
                }};
            (#{<<"type">> := <<"tool_use">>, <<"id">> := Id, <<"name">> := Name, <<"input">> := Input}) ->
                {true, #{
                    <<"type">> => <<"function_call">>,
                    <<"call_id">> => Id,
                    <<"name">> => Name,
                    <<"arguments">> => iolist_to_binary(thoas:encode(Input))
                }};
            (_) ->
                false
        end,
        Content
    );
content_to_response_output(Bin) when is_binary(Bin) ->
    [
        #{
            <<"type">> => <<"message">>,
            <<"role">> => <<"assistant">>,
            <<"content">> => [#{<<"type">> => <<"output_text">>, <<"text">> => Bin}]
        }
    ];
content_to_response_output(_) ->
    [].

copy_if(Src, Dst, Key) ->
    case maps:get(Key, Src, undefined) of
        undefined -> Dst;
        null -> Dst;
        V -> Dst#{Key => V}
    end.

%%====================================================================
%% Streaming translate (Slice A): parser + event mapper + terminator.
%% All pure. Frames are iodata the handler writes immediately.
%%====================================================================

-spec new_sse_st() -> #sse_st{}.
new_sse_st() ->
    #sse_st{}.

%% Variant with the request-side prompt estimate threaded in by the
%% handler: when a provider dialect reports no usable input token count
%% (zero/absent message_start usage), stream emitters substitute this and
%% mark the synthesized usage janus_estimated => true.
-spec new_sse_st(non_neg_integer()) -> #sse_st{}.
new_sse_st(EstIn) when is_integer(EstIn), EstIn >= 0 ->
    #sse_st{est_in_tokens = EstIn}.

%% Request-side prompt token estimate, ASCII bytes/4 + non-ASCII bytes*3/4
%% (the same conservative stand-in the auto-router uses for ctx sizing).
%% Walks ONLY text content of the client request — never tool JSON or
%% framing — so the estimate tracks what the provider actually billed.
-spec est_prompt_tokens(atom(), map()) -> non_neg_integer().
est_prompt_tokens(openai_chat, #{<<"messages">> := Msgs}) when is_list(Msgs) ->
    est_text_sum(Msgs);
est_prompt_tokens(anthropic_messages, #{<<"messages">> := Msgs}) when is_list(Msgs) ->
    est_text_sum(Msgs);
est_prompt_tokens(anthropic_messages, #{<<"system">> := Sys}) when is_binary(Sys) ->
    est_tokens_bin(Sys);
est_prompt_tokens(openai_responses, #{<<"input">> := In}) ->
    est_text_sum([In]);
est_prompt_tokens(openai_responses, #{<<"input">> := In}) when is_list(In) ->
    est_text_sum(In);
est_prompt_tokens(_, _) ->
    0.

est_text_sum(Parts) when is_list(Parts) ->
    lists:foldl(
        fun
            (#{<<"content">> := C}, Acc) -> Acc + est_content(C);
            (B, Acc) when is_binary(B) -> Acc + est_tokens_bin(B);
            (_, Acc) -> Acc
        end,
        0,
        Parts
    ).

est_content(C) when is_binary(C) ->
    est_tokens_bin(C);
est_content(C) when is_list(C) ->
    lists:foldl(
        fun
            (#{<<"text">> := T}, Acc) when is_binary(T) -> Acc + est_tokens_bin(T);
            (_, Acc) -> Acc
        end,
        0,
        C
    );
est_content(_) ->
    0.

est_tokens_bin(Bin) when is_binary(Bin) ->
    {A, H} = split_ascii_est(Bin, 0, 0),
    A div 4 + (H * 3) div 4.

split_ascii_est(<<C, Rest/binary>>, A, H) when C < 128 -> split_ascii_est(Rest, A + 1, H);
split_ascii_est(<<_, Rest/binary>>, A, H) -> split_ascii_est(Rest, A, H + 1);
split_ascii_est(<<>>, A, H) -> {A, H}.

%% Request-side CountTokens estimate for the Anthropic Messages face.
%% Counts system text, message text/thinking, image and document
%% placeholders, tool_use inputs, tool_result content and tool schemas.
%% Images use the documented ~1600-token ceiling for a 1568x1568 image
%% (conservative; the real count scales with pixel area). Framing
%% constants approximate Anthropic's per-message/per-tool overhead —
%% the endpoint is documented as an estimate, and providers' real
%% tokenizers differ anyway.
-spec count_input_tokens(map()) -> non_neg_integer().
count_input_tokens(Map) when is_map(Map) ->
    System = count_system(maps:get(<<"system">>, Map, undefined)),
    {MsgTok, MsgCount} = count_messages(maps:get(<<"messages">>, Map, [])),
    {ToolTok, ToolCount} = count_tools(maps:get(<<"tools">>, Map, undefined)),
    System + MsgTok + ToolTok + MsgCount * 4 + ToolCount * 8.

count_system(undefined) ->
    0;
count_system(null) ->
    0;
count_system(B) when is_binary(B) ->
    est_tokens_bin(B);
count_system(L) when is_list(L) ->
    count_blocks(L);
count_system(_) ->
    0.

count_messages(Msgs) when is_list(Msgs) ->
    lists:foldl(
        fun
            (#{<<"content">> := C}, {Tok, N}) -> {Tok + count_content(C), N + 1};
            (_, Acc) -> Acc
        end,
        {0, 0},
        Msgs
    );
count_messages(_) ->
    {0, 0}.

count_content(B) when is_binary(B) ->
    est_tokens_bin(B);
count_content(L) when is_list(L) ->
    count_blocks(L);
count_content(_) ->
    0.

count_blocks(L) when is_list(L) ->
    lists:foldl(fun count_block/2, 0, L);
count_blocks(_) ->
    0.

count_block(#{<<"type">> := <<"text">>} = B, Acc) ->
    Acc + count_text(maps:get(<<"text">>, B, undefined));
count_block(#{<<"type">> := <<"thinking">>} = B, Acc) ->
    Acc + count_text(maps:get(<<"thinking">>, B, undefined));
count_block(#{<<"type">> := <<"image">>}, Acc) ->
    Acc + ?COUNT_IMAGE_TOKENS;
count_block(#{<<"type">> := <<"document">>} = B, Acc) ->
    case maps:get(<<"source">>, B, undefined) of
        #{<<"type">> := <<"text">>, <<"data">> := D} ->
            Acc + count_text(D);
        #{<<"type">> := <<"base64">>, <<"data">> := D} when is_binary(D) ->
            %% A PDF is billed per page, not as one image; scale with
            %% the decoded payload (base64 is 4/3 of raw bytes).
            Bytes = (byte_size(D) * 3) div 4,
            Pages0 = (Bytes + ?COUNT_DOCUMENT_PAGE_BYTES - 1) div
                ?COUNT_DOCUMENT_PAGE_BYTES,
            Pages = max(1, min(?COUNT_DOCUMENT_MAX_PAGES, Pages0)),
            Acc + Pages * ?COUNT_DOCUMENT_PAGE_TOKENS;
        _ ->
            Acc + ?COUNT_IMAGE_TOKENS
    end;
%% tool_use / tool_result / document carry the billed payload in
%% structured fields; the generic JSON fallback keeps unknown future
%% block types counted instead of silently free.
count_block(#{<<"type">> := <<"tool_use">>} = B, Acc) ->
    Acc + count_text(maps:get(<<"name">>, B, <<>>)) +
        count_json(maps:get(<<"input">>, B, #{}));
count_block(#{<<"type">> := <<"tool_result">>} = B, Acc) ->
    Acc + count_content(maps:get(<<"content">>, B, undefined));
count_block(B, Acc) when is_map(B) ->
    Acc + count_json(B);
count_block(_, Acc) ->
    Acc.

count_text(B) when is_binary(B) ->
    est_tokens_bin(B);
count_text(_) ->
    0.

count_json(V) ->
    try iolist_to_binary(thoas:encode(V)) of
        B when is_binary(B) -> est_tokens_bin(B)
    catch
        _:_ -> 0
    end.

count_tools(L) when is_list(L) ->
    lists:foldl(
        fun(T, {Tok, N}) -> {Tok + count_json(T), N + 1} end,
        {0, 0},
        L
    );
count_tools(_) ->
    {0, 0}.

%% True when a streaming request CANNOT ride the translate path and
%% must stay on a same-protocol route (client openai_responses, or the
%% request carries tools / non-text content / n>1). Single source for
%% the dispatch 400 and the janus-auto tier constraint.
-spec stream_translate_blocked(atom(), map()) -> boolean().
stream_translate_blocked(ClientProto, Map) when is_map(Map) ->
    PairOk =
        case ClientProto of
            openai_chat -> true;
            anthropic_messages -> true;
            _ -> false
        end,
    not PairOk orelse has_non_text_content(Map) orelse has_tools(Map) orelse n_blocked(Map).

n_blocked(Map) ->
    case maps:get(<<"n">>, Map, 1) of
        N when is_integer(N), N > 1 -> true;
        _ -> false
    end.

%% True when tools are the only reason the request is translate-blocked.
%% Vision/n>1 are NOT unblockable by the tools knob (there is no
%% anthropic->responses vision mapper; n>1 never translates), so the
%% proxy's tier/failover overlays must keep those blocked.
-spec stream_translate_tools_only(atom(), map()) -> boolean().
stream_translate_tools_only(ClientProto, Map) when is_map(Map) ->
    (ClientProto =:= openai_chat orelse ClientProto =:= anthropic_messages) andalso
        has_tools(Map) andalso not has_non_text_content(Map) andalso not n_blocked(Map);
stream_translate_tools_only(_, _) ->
    false.

%% Phase-2 dispatch gate eligibility: true when an openai_responses
%% streaming request can ride chat/anthropic →responses stream emitters.
%% Images are allowed (Responses→chat request mapper preserves
%% input_image as chat image_url; the SSE reply path is text-only).
%% n>1 stays blocked. TOOLS already rode this path — the responses
%% knob is independent of the tools knob (plan 2.3's 2x2 matrix).
%% stream_translate_blocked/2 still marks every responses client
%% blocked at the conservative predicate; the LB bias / janus-auto /
%% failover consume stream_blocked_after_knobs which overlays this
%% gatable check + the responses knob.
-spec responses_stream_gatable(map()) -> boolean().
responses_stream_gatable(Map) when is_map(Map) ->
    not n_blocked(Map).

has_tools(Map) ->
    case maps:get(<<"tools">>, Map, undefined) of
        L when is_list(L), L =/= [] -> true;
        _ -> false
    end.

%%%-------------------------------------------------------------------
%%% sse_events/2 — SSE wire parser
%%%-------------------------------------------------------------------

%% Bin holds the bytes not yet consumed since the last event dispatch:
%% an event's lines only leave Bin at its blank-line terminator, so a
%% chunk split mid-event keeps the whole pending region in Rest.
-spec sse_events(binary(), binary()) ->
    {ok, [map()], binary()} | {error, leftover_cap}.
sse_events(Buffer, Chunk) when
    byte_size(Buffer) + byte_size(Chunk) > ?SSE_LEFTOVER_CAP
->
    {error, leftover_cap};
sse_events(Buffer, Chunk) ->
    sse_loop(<<Buffer/binary, Chunk/binary>>, none, [], []).

sse_loop(Bin, Ev, Datas, Acc) ->
    case binary:split(Bin, <<"\n">>) of
        [_Incomplete] when byte_size(Bin) > ?SSE_LEFTOVER_CAP ->
            {error, leftover_cap};
        [_Incomplete] ->
            %% C-2 regression (audit 2026-10-07): the pending event's
            %% already-parsed lines (Ev/Datas) were dropped here, so a
            %% chunk split mid-event lost fields. Re-encode them into
            %% the leftover — self-contained, the next chunk re-parses.
            Pending = pending_prefix(Ev, Datas),
            {ok, lists:reverse(Acc), <<Pending/binary, Bin/binary>>};
        [Line0, Rest] ->
            Line = strip_cr(Line0),
            case Line of
                <<>> ->
                    case Datas of
                        [] ->
                            sse_loop(Rest, none, [], Acc);
                        _ ->
                            sse_loop(Rest, none, [], [sse_event(Ev, Datas) | Acc])
                    end;
                <<":", _/binary>> ->
                    %% SSE comment (keepalive) — never an event.
                    sse_loop(Rest, Ev, Datas, Acc);
                _ ->
                    {Field, Value} =
                        case binary:split(Line, <<":">>) of
                            [F, V] -> {F, strip_one_space(V)};
                            [F] -> {F, <<>>}
                        end,
                    case Field of
                        <<"event">> ->
                            sse_loop(Rest, Value, Datas, Acc);
                        <<"data">> ->
                            case byte_size(Value) > ?SSE_LEFTOVER_CAP of
                                true -> {error, leftover_cap};
                                false -> sse_loop(Rest, Ev, [Value | Datas], Acc)
                            end;
                        _ ->
                            %% id:/retry:/unknown fields are ignored.
                            sse_loop(Rest, Ev, Datas, Acc)
                    end
            end
    end.

strip_cr(Line) ->
    case byte_size(Line) > 0 andalso binary:last(Line) =:= 13 of
        true -> binary:part(Line, 0, byte_size(Line) - 1);
        false -> Line
    end.

strip_one_space(<<$\s, V/binary>>) -> V;
strip_one_space(V) -> V.

%% Rebuild the pending event's parsed lines as literal SSE text so the
%% leftover binary is self-contained across chunk boundaries.
%%
%% Cost note (review 2026-10-17 L3): a drain chunk re-encodes and
%% re-parses the pending event, so an event delivered in k chunks costs
%% O(k * event_size). Bounded by ?SSE_LEFTOVER_CAP (the pathological
%% case is a 1MiB event dribbled one byte per chunk); correctness is
%% unaffected. Dropping the re-encode needs the parser state to survive
%% across sse_events/2 calls, i.e. an API change.
pending_prefix(none, []) ->
    <<>>;
pending_prefix(Ev, Datas) ->
    EvLine =
        case Ev of
            none -> <<>>;
            _ -> [<<"event: ">>, Ev, <<"
">>]
        end,
    DataLines = [[<<"data: ">>, D, <<"
">>] || D <- lists:reverse(Datas)],
    iolist_to_binary([EvLine, DataLines]).

%% Anthropic events carry the type on the `event:` line; OpenAI chunks
%% have no event line. [DONE] becomes a bare done marker.
sse_event(Ev, Datas) ->
    Data = iolist_to_binary(lists:join(<<"\n">>, lists:reverse(Datas))),
    case Data of
        <<"[DONE]">> ->
            %% The terminal sentinel is deliberately NOT JSON. Match it
            %% before thoas:decode so every translated OpenAI stream
            %% stops logging janus_translate_sse_bad_json for its
            %% expected end-of-stream marker (and real bad JSON keeps
            %% that signal to itself).
            #{type => <<"done">>, data => <<>>};
        _ ->
            Decoded = decode_sse_data(Data),
            case Ev of
                none -> #{type => <<"chunk">>, data => Decoded};
                _ -> #{type => Ev, data => Decoded}
            end
    end.

decode_sse_data(Data) ->
    case thoas:decode(Data) of
        {ok, Map} when is_map(Map) ->
            Map;
        _ ->
            _ = logger:warning(#{what => janus_translate_sse_bad_json}),
            Data
    end.

%%%-------------------------------------------------------------------
%%% Frame helpers
%%%-------------------------------------------------------------------

%% One frame = one complete SSE event as a flat binary (the handler
%% writes frames verbatim; tests assert on them directly).
chat_frame(Map) ->
    iolist_to_binary([<<"data: ">>, thoas:encode(Map), <<"\n\n">>]).

anthropic_frame(Event, Map) ->
    %% Anthropic's Messages streaming schema tags every SSE data object with
    %% `"type": "<event>"` (e.g. `content_block_start`, `content_block_delta`,
    %% `content_block_stop`). Strict SDKs / Rust serde clients deserialize the
    %% `data:` payload as a tagged enum on `type` and reject frames without it.
    Payload =
        case maps:is_key(<<"type">>, Map) of
            true -> Map;
            false -> Map#{<<"type">> => Event}
        end,
    iolist_to_binary([<<"event: ">>, Event, <<"\ndata: ">>, thoas:encode(Payload), <<"\n\n">>]).

%% Phase-2 ->responses face: same event-framed shape (the terminal
%% EVENT is the terminator — no chat [DONE] on this face, C1).
responses_frame(Event, Map) ->
    iolist_to_binary([<<"event: ">>, Event, <<"\ndata: ">>, thoas:encode(Map), <<"\n\n">>]).

chat_synthetic_id() ->
    <<"chatcmpl-", (integer_to_binary(erlang:unique_integer([positive]), 16))/binary>>.

anthropic_synthetic_id() ->
    Hex = string:lowercase(integer_to_binary(erlang:unique_integer([positive]), 16)),
    <<"msg_", (binary:part(Hex, 0, min(8, byte_size(Hex))))/binary>>.

%% Janus-namespaced synthesized ids (C5): the response object id and
%% the responses output-item id are SEPARATE id spaces from tool call
%% ids (jfc_, see tool_synthetic_id/0) and never collide with upstream
%% id prefixes (chatcmpl-/msg_/call_/tool_/fc_/item_). Per-attempt,
%% non-repeating (erlang:unique_integer, C4).
responses_resp_id() ->
    <<"jresp_", (integer_to_binary(erlang:unique_integer([positive]), 16))/binary>>.

responses_item_id() ->
    <<"jitem_", (integer_to_binary(erlang:unique_integer([positive]), 16))/binary>>.

int_or_undef(V) when is_integer(V), V >= 0 -> V;
int_or_undef(_) -> undefined.

input_or_zero(undefined) -> 0;
input_or_zero(V) when is_integer(V), V >= 0 -> V.

bin_or(B, _Default) when is_binary(B), B =/= <<>> -> B;
bin_or(_, Default) -> Default.

%% Terminal-frame messages carry the UPSTREAM's own words, which are
%% often non-ASCII (the 2026-10-29 providers replied in Chinese). A raw
%% byte cut can split a multi-byte codepoint, and the encoder emits such
%% bytes unescaped — the client would receive invalid UTF-8 JSON and
%% reject (or fail to parse) the very frame explaining the failure.
trunc_200(B) when byte_size(B) > 200 ->
    trim_partial_utf8(binary:part(B, 0, 200));
trunc_200(B) ->
    B.

%% Drop an incomplete trailing UTF-8 sequence left by a byte-offset cut.
%% Mirrors janus_auto:trim_partial_utf8/1 (kept local: the two modules
%% must not depend on each other for a 20-line helper).
trim_partial_utf8(B) -> trim_partial_utf8(B, byte_size(B) - 1, 0).

trim_partial_utf8(B, I, _Extra) when I < 0; _Extra >= 3 -> B;
trim_partial_utf8(B, I, Extra) ->
    case binary:at(B, I) of
        C when C < 128 ->
            B;
        C when C >= 192 ->
            Need =
                if
                    C < 224 -> 2;
                    C < 240 -> 3;
                    true -> 4
                end,
            case Need =< Extra + 1 of
                true -> B;
                false -> binary:part(B, 0, I)
            end;
        _ ->
            trim_partial_utf8(B, I - 1, Extra + 1)
    end.

created_now(#sse_st{created = C}) when is_integer(C) ->
    C;
created_now(_) ->
    erlang:system_time(second).

%%%-------------------------------------------------------------------
%%% translate_sse/4 — provider Anthropic -> client Chat
%%%-------------------------------------------------------------------

%% Error tuples of translate_sse/4:
%%  - translate_unsupported: an upstream construct the mapper cannot
%%    carry (incl. tool arguments that fail the ONE decode-at-close
%%    completeness check — truncated by an upstream cut or bug).
%%  - {tool_args_cap | content_budget, CapInfo}: one of THIS GATEWAY's own
%%    accumulator ceilings tripped, with the limit and the observed value
%%    that crossed it. These are operator-configured LIMITS, not upstream
%%    faults and not translation gaps, so they carry a distinct kind on the
%%    wire (see cap_error_text/2 and error_type/1) instead of arriving as an
%%    anonymous `api_error` an operator cannot act on. Phase-1 contract: the
%%    caller terminates the stream on this tuple.

%%% --- upstream in-band error text -----------------------------------
%% An upstream can report failure INSIDE the stream ("error" object on
%% a chat chunk) long after the 200 + headers committed. The mapper
%% fails closed, but the PROVIDER's words must survive: the generic
%% "unsupported stream construct" naming nothing sent operators
%% hunting a translate bug that did not exist (live 2026-10-29: a
%% deepseek stream failed at 58s with exactly that string while the
%% provider had named its own reason). Recorded here, read by the proxy
%% from the process dictionary it already uses for request-scoped state.

-define(UPSTREAM_ERR_KEY, janus_sse_upstream_error).

%% Chat-shaped error object: {error: {message, type, code}} or a bare
%% string under "error".
upstream_error_text(#{<<"message">> := M}) when is_binary(M), M =/= <<>> -> M;
upstream_error_text(#{<<"error">> := E}) when is_map(E) -> upstream_error_text(E);
upstream_error_text(#{<<"error">> := E}) when is_binary(E), E =/= <<>> -> E;
upstream_error_text(E) when is_binary(E), E =/= <<>> -> E;
upstream_error_text(#{<<"code">> := C}) when is_binary(C), C =/= <<>> -> C;
upstream_error_text(#{<<"type">> := T}) when is_binary(T), T =/= <<>> -> T;
upstream_error_text(_) -> undefined.

%% Anthropic SSE error events carry the failure under data.error; some
%% upstreams flatten it to data directly. Accept both.
anthro_error_object(#{<<"error">> := E}) -> E;
anthro_error_object(D) when is_map(D) -> D;
anthro_error_object(_) -> #{}.

%% Accepts a map OR a bare binary: the call-site guard is
%% `Err when is_map(Err)`, but upstreams also send {"error": "text"} and
%% anthropic events whose data.error is a plain string. Matching only on
%% is_map/1 here made the binary clauses of upstream_error_text/1
%% unreachable, defeating the extraction entirely.
stash_upstream_stream_error(Err) when is_map(Err); is_binary(Err) ->
    case upstream_error_text(Err) of
        undefined -> ok;
        Text -> put(?UPSTREAM_ERR_KEY, Text), ok
    end;
stash_upstream_stream_error(_) ->
    ok.

%% The proxy asks for it once the translate fold reported the failure.
take_upstream_stream_error() ->
    case erase(?UPSTREAM_ERR_KEY) of
        undefined -> undefined;
        Text -> Text
    end.

-spec translate_sse(atom(), atom(), map(), #sse_st{}) ->
    {ok, [iodata()], #sse_st{}}
    | {error, translate_unsupported, #sse_st{}}
    | {error, tool_args_cap, cap_info(), #sse_st{}}
    | {error, content_budget, cap_info(), #sse_st{}}.
translate_sse(openai_chat, anthropic_messages, Event, St) ->
    anthro_to_chat(Event, St);
translate_sse(anthropic_messages, openai_chat, Event, St) ->
    chat_to_anthropic(Event, St);
translate_sse(openai_responses, openai_chat, Event, St) ->
    chat_to_responses_stream(Event, St);
translate_sse(openai_responses, anthropic_messages, Event, St) ->
    anthro_to_responses_stream(Event, St);
translate_sse(anthropic_messages, openai_responses, Event, St) ->
    responses_to_anthropic(Event, St);
translate_sse(openai_chat, openai_responses, Event, St) ->
    responses_to_chat(Event, St);
translate_sse(_ClientProto, _ProviderProto, _Event, St) ->
    {error, translate_unsupported, St}.
anthro_to_chat(#{type := <<"ping">>}, St) ->
    {ok, [<<": ping\n\n">>], St};
anthro_to_chat(#{type := <<"message_start">>, data := D}, St) when
    is_map(D)
->
    Msg = maps:get(<<"message">>, D, #{}),
    Id = bin_or(maps:get(<<"id">>, Msg, undefined), chat_synthetic_id()),
    Model = bin_or(maps:get(<<"model">>, Msg, undefined), <<"unknown">>),
    Created = created_now(St),
    U = maps:get(<<"usage">>, Msg, #{}),
    InTok = int_or_undef(maps:get(<<"input_tokens">>, U, undefined)),
    Chunk = #{
        <<"id">> => Id,
        <<"object">> => <<"chat.completion.chunk">>,
        <<"created">> => Created,
        <<"model">> => Model,
        <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{<<"role">> => <<"assistant">>}}]
    },
    {ok, [chat_frame(Chunk)], St#sse_st{
        role_sent = true, msg_id = Id, model = Model, created = Created, in_tokens = InTok
    }};
anthro_to_chat(#{type := <<"message_start">>}, St) ->
    %% Undecodable data: skip, never crash the fold.
    {ok, [], St};
anthro_to_chat(#{type := <<"content_block_start">>, data := D}, St) when
    is_map(D)
->
    B = maps:get(<<"content_block">>, D, #{}),
    case maps:get(<<"type">>, B, undefined) of
        <<"text">> ->
            emit_chat_first_delta(<<"content">>, maps:get(<<"text">>, B, undefined), St#sse_st{block_kind = text});
        <<"thinking">> ->
            emit_chat_first_delta(
                <<"reasoning_content">>, maps:get(<<"thinking">>, B, undefined), St#sse_st{block_kind = thinking}
            );
        <<"tool_use">> ->
            anthro_tool_start(D, St);
        _ ->
            {error, translate_unsupported, St}
    end;
anthro_to_chat(#{type := <<"content_block_start">>}, St) ->
    {ok, [], St};
anthro_to_chat(#{type := <<"content_block_delta">>, data := D}, St) when
    is_map(D)
->
    Delta = maps:get(<<"delta">>, D, #{}),
    case maps:get(<<"type">>, Delta, undefined) of
        <<"text_delta">> ->
            chat_delta_frame(<<"content">>, maps:get(<<"text">>, Delta, undefined), St);
        <<"thinking_delta">> ->
            chat_delta_frame(<<"reasoning_content">>, maps:get(<<"thinking">>, Delta, undefined), St);
        <<"signature_delta">> ->
            {ok, [], St};
        <<"input_json_delta">> ->
            anthro_tool_fragment(D, St);
        _ ->
            {ok, [], St}
    end;
anthro_to_chat(#{type := <<"content_block_delta">>}, St) ->
    {ok, [], St};
anthro_to_chat(#{type := <<"content_block_stop">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"index">>, D, undefined) of
        Idx when is_map_key(Idx, St#sse_st.tools) ->
            anthro_tool_stop(Idx, St);
        _ ->
            %% text/thinking block stop: no chat-face equivalent.
            {ok, [], St}
    end;
anthro_to_chat(#{type := <<"message_delta">>, data := D}, St) when
    is_map(D)
->
    StopIn = maps:get(<<"stop_reason">>, maps:get(<<"delta">>, D, #{}), undefined),
    case St#sse_st.open_tool of
        undefined ->
            anthro_message_delta_finish(D, StopIn, St);
        _ ->
            %% A stop while a tool block is still open: upstream skipped
            %% content_block_stop; never make the call look finished (C5).
            {error, translate_unsupported, St}
    end;
anthro_to_chat(#{type := <<"message_delta">>}, St) ->
    {ok, [], St};
anthro_to_chat(#{type := <<"message_stop">>}, St) ->
    {UsageFrames, St1} = chat_pending_usage(St),
    {ok, UsageFrames ++ [<<"data: [DONE]\n\n">>], St1#sse_st{terminal_sent = true}};
anthro_to_chat(#{type := <<"error">>, data := D}, St) ->
    stash_upstream_stream_error(anthro_error_object(D)),
    {error, translate_unsupported, St};
anthro_to_chat(#{type := <<"error">>}, St) ->
    {error, translate_unsupported, St};
anthro_to_chat(#{type := _}, St) ->
    %% Unknown events: no-op.
    {ok, [], St}.

anthro_message_delta_finish(D, StopIn, St) ->
    FR = chat_finish_reason(StopIn),
    U = maps:get(<<"usage">>, D, #{}),
    OutTok = int_or_undef(maps:get(<<"output_tokens">>, U, undefined)),
    Chunk = #{
        <<"id">> => bin_or(St#sse_st.msg_id, chat_synthetic_id()),
        <<"object">> => <<"chat.completion.chunk">>,
        <<"created">> => created_now(St),
        <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
        <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{}, <<"finish_reason">> => FR}]
    },
    %% Usage is NEVER on the finish chunk — message_stop emits it.
    {ok, [chat_frame(Chunk)], St#sse_st{finish_sent = true, finish_reason = FR, out_tokens = OutTok}}.

%%%-------------------------------------------------------------------
%%% Tool-call streaming (Phase 1) — anthropic upstream -> chat face.
%%% tool_use blocks render as chat tool_calls chunks; the chat index is
%%% the per-stream tool ORDINAL (tool_seq), never the anthropic block
%%% index (C5: separate index/id spaces). Fragments stream through;
%%% content_block_stop runs the ONE decode-at-close check; the zero-arg
%%% call closes with "{}" (C5).
%%%-------------------------------------------------------------------

anthro_tool_start(D, St) ->
    case maps:get(<<"index">>, D, undefined) of
        Idx when is_integer(Idx), Idx >= 0 ->
            case St#sse_st.tools of
                #{Idx := _} ->
                    %% Duplicate block index: upstream bug, fail closed.
                    {error, translate_unsupported, St};
                _ ->
                    case map_size(St#sse_st.tools) >= tool_cap(calls) of
                        true ->
                            {error, tool_args_cap, cap_info(calls, map_size(St#sse_st.tools) + 1), St};
                        false ->
                            anthro_tool_start_validated(Idx, D, St)
                    end
            end;
        _ ->
            {error, translate_unsupported, St}
    end.

anthro_tool_start_validated(Idx, D, St) ->
    B = maps:get(<<"content_block">>, D, #{}),
    case maps:get(<<"name">>, B, undefined) of
        Name when is_binary(Name), Name =/= <<>> ->
            Id =
                case maps:get(<<"id">>, B, undefined) of
                    I when is_binary(I), I =/= <<>> -> I;
                    _ -> tool_synthetic_id()
                end,
            ChatIdx = St#sse_st.tool_seq,
            TA = #tool_acc{id = Id, name = Name, chat_index = ChatIdx, block = Idx},
            %% No frame yet: the chat chunk waits for the first argument
            %% fragment (or the close, which carries "{}").
            {ok, [], St#sse_st{
                tools = (St#sse_st.tools)#{Idx => TA},
                open_tool = Idx,
                tool_seq = ChatIdx + 1,
                block_kind = tool_use,
                block = Idx
            }};
        _ ->
            {error, translate_unsupported, St}
    end.

anthro_tool_fragment(D, St) ->
    case maps:get(<<"partial_json">>, maps:get(<<"delta">>, D, #{}), undefined) of
        P when is_binary(P), P =/= <<>> ->
            anthro_tool_fragment_bytes(maps:get(<<"index">>, D, undefined), P, St);
        _ ->
            %% Empty fragment: no bytes, no frame.
            {ok, [], St}
    end.

anthro_tool_fragment_bytes(Idx, P, St) ->
    case St#sse_st.tools of
        #{Idx := #tool_acc{closed = false} = TA0} when St#sse_st.open_tool =:= Idx ->
            PerCall = TA0#tool_acc.args_bytes + byte_size(P),
            Total = St#sse_st.total_args + byte_size(P),
            case
                PerCall > tool_cap(per_call) orelse
                    Total > tool_cap(total)
            of
                true ->
                    {error, tool_args_cap, args_cap_info(PerCall, Total), St};
                false ->
                    %% The id/type/name ride the FIRST chunk of the call;
                    %% fragments carry index + arguments only.
                    Entry =
                        case TA0#tool_acc.header_sent of
                            false ->
                                #{
                                    <<"index">> => TA0#tool_acc.chat_index,
                                    <<"id">> => TA0#tool_acc.id,
                                    <<"type">> => <<"function">>,
                                    <<"function">> => #{
                                        <<"name">> => TA0#tool_acc.name,
                                        <<"arguments">> => P
                                    }
                                };
                            true ->
                                #{
                                    <<"index">> => TA0#tool_acc.chat_index,
                                    <<"type">> => <<"function">>,
                                    <<"function">> => #{<<"arguments">> => P}
                                }
                        end,
                    TA1 = TA0#tool_acc{
                        args = [P | TA0#tool_acc.args],
                        args_bytes = PerCall,
                        header_sent = true
                    },
                    {ok, [chat_tool_call_frame(Entry, St)], St#sse_st{
                        tools = (St#sse_st.tools)#{Idx := TA1},
                        total_args = Total
                    }}
            end;
        #{Idx := _} ->
            %% Fragment after the block closed (or before it opened):
            %% upstream bug, fail closed.
            {error, translate_unsupported, St};
        _ ->
            {error, translate_unsupported, St}
    end.

anthro_tool_stop(Idx, St) ->
    TA0 = maps:get(Idx, St#sse_st.tools),
    case tool_args_complete(tool_args_of(TA0)) of
        ok ->
            %% Zero-argument call: the whole call rides one chunk whose
            %% arguments are "{}" — complete on arrival (C5).
            {Frames, TA1} =
                case TA0#tool_acc.header_sent of
                    true ->
                        {[], TA0};
                    false ->
                        Entry = #{
                            <<"index">> => TA0#tool_acc.chat_index,
                            <<"id">> => TA0#tool_acc.id,
                            <<"type">> => <<"function">>,
                            <<"function">> => #{
                                <<"name">> => TA0#tool_acc.name,
                                <<"arguments">> => <<"{}">>
                            }
                        },
                        {[chat_tool_call_frame(Entry, St)], TA0#tool_acc{header_sent = true}}
                end,
            St1 = St#sse_st{
                tools = (St#sse_st.tools)#{Idx := TA1#tool_acc{args = [], args_bytes = 0, closed = true}},
                open_tool = case St#sse_st.open_tool of Idx -> undefined; Other -> Other end
            },
            {ok, Frames, St1};
        {error, incomplete_json} ->
            %% Truncated arguments at close time: never emit the finish
            %% as tool_calls — C2 error path via the caller.
            {error, translate_unsupported, St}
    end.

chat_tool_call_frame(Entry, St) ->
    Chunk = #{
        <<"id">> => bin_or(St#sse_st.msg_id, chat_synthetic_id()),
        <<"object">> => <<"chat.completion.chunk">>,
        <<"created">> => created_now(St),
        <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
        <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{<<"tool_calls">> => [Entry]}}]
    },
    chat_frame(Chunk).

chat_to_anthropic(#{type := <<"done">>}, St) ->
    case chat_close_open_tool(St) of
        Err when ?IS_ERR(Err) ->
            Err;
        {ToolFrames, St1} ->
            {CloseFrames, St2} = close_open_block(St1),
            {DeltaFrames, St3} = anthropic_pending_stop(St2),
            {ok,
                ToolFrames ++ CloseFrames ++ DeltaFrames ++
                    [anthropic_frame(<<"message_stop">>, #{<<"type">> => <<"message_stop">>})],
                St3#sse_st{terminal_sent = true}}
    end;
chat_to_anthropic(#{type := <<"chunk">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"error">>, D, undefined) of
        Err when is_map(Err); is_binary(Err) ->
            stash_upstream_stream_error(Err),
            {error, translate_unsupported, St};
        _ ->
            {StartFrames, St1} = anthropic_ensure_start(D, St),
            chat_chunk_body(D, St1, StartFrames)
    end;
chat_to_anthropic(#{type := _}, St) ->
    %% Undecodable data (binary): skip.
    {ok, [], St}.
%% Emit a start object's non-empty text/thinking as the first delta.
emit_chat_first_delta(Field, Text, St) when is_binary(Text), Text =/= <<>> ->
    chat_delta_frame(Field, Text, St);
emit_chat_first_delta(_Field, _Text, St) ->
    {ok, [], St}.

chat_delta_frame(_Field, undefined, St) ->
    {ok, [], St};
chat_delta_frame(_Field, <<>>, St) ->
    {ok, [], St};
chat_delta_frame(Field, Text, St) when is_binary(Text) ->
    Chunk = #{
        <<"id">> => bin_or(St#sse_st.msg_id, chat_synthetic_id()),
        <<"object">> => <<"chat.completion.chunk">>,
        <<"created">> => created_now(St),
        <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
        <<"choices">> => [#{<<"index">> => 0, <<"delta">> => #{Field => Text}}]
    },
    {ok, [chat_frame(Chunk)], St}.

chat_finish_reason(<<"end_turn">>) -> <<"stop">>;
chat_finish_reason(<<"stop_sequence">>) -> <<"stop">>;
chat_finish_reason(<<"max_tokens">>) -> <<"length">>;
chat_finish_reason(<<"tool_use">>) -> <<"tool_calls">>;
chat_finish_reason(<<"refusal">>) -> <<"content_filter">>;
chat_finish_reason(<<"pause_turn">>) -> <<"stop">>;
chat_finish_reason(undefined) -> <<"stop">>;
chat_finish_reason(null) -> <<"stop">>;
chat_finish_reason(Other) when is_binary(Other) ->
    _ = logger:warning(#{what => janus_translate_sse_unknown_stop, stop_reason => Other}),
    <<"stop">>;
chat_finish_reason(_) ->
    %% JSON null decodes to the atom null; any other shape must not
    %% crash the fold (function_clause escapes translate_sse/4).
    <<"stop">>.

%% At most one empty-choices usage chunk; omitted when both unknown.
%% Input-side fill (2026-10-24): a dialect that reports input_tokens=0
%% or nothing gets the request-side estimate instead, marked
%% janus_estimated — a zero prompt_tokens was observed live on an
%% anthropic-compatible upstream that zeroes message_start usage.
chat_pending_usage(#sse_st{usage_sent = true} = St) ->
    {[], St};
chat_pending_usage(St) ->
    {In0, EstFlag} = usable_in_tokens(St),
    case {In0, St#sse_st.out_tokens} of
        {undefined, undefined} ->
            {[], St};
        {In, Out} ->
            Usage0 =
                case In of
                    undefined -> #{};
                    _ -> #{<<"prompt_tokens">> => In}
                end,
            Usage1 =
                case Out of
                    undefined -> Usage0;
                    _ -> Usage0#{<<"completion_tokens">> => Out}
                end,
            Usage =
                case EstFlag of
                    true -> Usage1#{<<"janus_estimated">> => true};
                    false -> Usage1
                end,
            Chunk = #{
                <<"id">> => bin_or(St#sse_st.msg_id, chat_synthetic_id()),
                <<"object">> => <<"chat.completion.chunk">>,
                <<"created">> => created_now(St),
                <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
                <<"choices">> => [],
                <<"usage">> => Usage
            },
            {[chat_frame(Chunk)], St#sse_st{usage_sent = true}}
    end.

%% Upstream input count, or the request estimate when the upstream never
%% produced a usable (nonzero) one. {Tokens, EstimatedFlag}.
-spec usable_in_tokens(#sse_st{}) -> {undefined | non_neg_integer(), boolean()}.
usable_in_tokens(#sse_st{in_tokens = N}) when is_integer(N), N > 0 ->
    {N, false};
usable_in_tokens(#sse_st{est_in_tokens = Est}) when is_integer(Est), Est > 0 ->
    {Est, true};
usable_in_tokens(_) ->
    {undefined, false}.

%%%-------------------------------------------------------------------
%%% translate_sse/4 — provider Chat -> client Anthropic
%%%-------------------------------------------------------------------

%% Emit message_start on the first provider chunk (role optional).
anthropic_ensure_start(_D, #sse_st{role_sent = true} = St) ->
    {[], St};
anthropic_ensure_start(D, St) ->
    {In, Est} = usable_in_tokens(St),
    Usage =
        case Est of
            true -> #{<<"input_tokens">> => In, <<"janus_estimated">> => true};
            false -> #{<<"input_tokens">> => input_or_zero(In)}
        end,
    Msg = #{
        <<"type">> => <<"message">>,
        %% Empty-event callers (finalize) fall back to ids captured
        %% from an earlier provider frame — never a fresh synthetic
        %% id when the response id is already known.
        <<"id">> =>
            bin_or(
                maps:get(<<"id">>, D, undefined),
                bin_or(St#sse_st.msg_id, anthropic_synthetic_id())
            ),
        <<"role">> => <<"assistant">>,
        <<"model">> =>
            bin_or(maps:get(<<"model">>, D, undefined), bin_or(St#sse_st.model, <<"unknown">>)),
        <<"content">> => [],
        <<"stop_reason">> => null,
        <<"stop_sequence">> => null,
        <<"usage">> => Usage#{<<"output_tokens">> => 0}
    },
    Frame = anthropic_frame(
        <<"message_start">>, #{<<"type">> => <<"message_start">>, <<"message">> => Msg}
    ),
    {[Frame], St#sse_st{role_sent = true}}.

chat_chunk_body(D, St, Acc) ->
    Choice = first_choice(D),
    Delta = maps:get(<<"delta">>, Choice, #{}),
    case maps:get(<<"tool_calls">>, Delta, undefined) of
        Entries when is_list(Entries), Entries =/= [] ->
            case chat_tool_entries(Entries, St, Acc) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {Frames, St1} ->
                    %% Text on a tool-bearing chunk defers while the call
                    %% stays open (C5); the wire normally carries "".
                    chat_chunk_usage(D, Choice, Delta, St1, Frames)
            end;
        _ ->
            case maps:get(<<"function_call">>, Delta, undefined) of
                FC when FC =/= undefined, FC =/= null ->
                    %% Legacy function_call deltas do not translate.
                    {error, translate_unsupported, St};
                _ ->
                    chat_chunk_usage(D, Choice, Delta, St, Acc)
            end
    end.

chat_chunk_usage(D, Choice, Delta, St, Acc) ->
    St1 =
        case maps:get(<<"usage">>, D, undefined) of
            UMap when is_map(UMap) ->
                In = int_or_undef(maps:get(<<"prompt_tokens">>, UMap, undefined)),
                Out = int_or_undef(maps:get(<<"completion_tokens">>, UMap, undefined)),
                merge_tokens(St, In, Out);
            _ ->
                St
        end,
    case maps:get(<<"finish_reason">>, Choice, undefined) of
        <<"function_call">> ->
            {error, translate_unsupported, St1};
        FR when is_binary(FR), FR =/= <<>>, not St1#sse_st.finish_sent ->
            case chat_close_open_tool(St1) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {ToolFrames, St2} ->
                    {StopFrames, St3} = close_open_block(St2),
                    St4 = St3#sse_st{
                        finish_sent = true,
                        stop_reason = anthropic_stop_reason(FR),
                        finish_reason = FR
                    },
                    %% message_delta is delayed until the usage chunk or [DONE].
                    chat_flush_or_delta(Delta, St4, Acc ++ ToolFrames ++ StopFrames)
            end;
        _ ->
            chat_flush_or_delta(Delta, St1, Acc)
    end.

%%%-------------------------------------------------------------------
%%% Tool-call streaming (Phase 1) — chat upstream -> anthropic face.
%%% Fragments stream through as input_json_delta; the ONLY close point
%%% (content_block_stop) is chat_close_open_tool/1, guarded by the ONE
%%% decode-at-close completeness check; text interleaving defers to the
%%% close point (C5). All pure folds over #sse_st{}.
%%%-------------------------------------------------------------------

chat_tool_entries([], St, Acc) ->
    {Acc, St};
chat_tool_entries([E | Rest], St, Acc) ->
    case chat_tool_entry(E, St, Acc) of
        Err when ?IS_ERR(Err) ->
            Err;
        {Frames, St1} ->
            chat_tool_entries(Rest, St1, Acc ++ Frames)
    end.

%% Returns only its OWN frames (the chat_tool_entries fold threads Acc).
chat_tool_entry(#{<<"index">> := Idx} = E, St, _Acc) when is_integer(Idx), Idx >= 0 ->
    Fragment = maps:get(<<"arguments">>, maps:get(<<"function">>, E, #{}), undefined),
    case St#sse_st.open_tool of
        Idx ->
            chat_tool_fragment(Idx, Fragment, St);
        _ ->
            %% Different call (or none open): close the current one,
            %% then open for Idx — anthropic blocks are sequential.
            case chat_close_open_tool(St) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {CloseFrames, St1} ->
                    case chat_tool_open(Idx, E, St1) of
                        Err when ?IS_ERR(Err) ->
                            Err;
                        {OpenFrames, St2} ->
                            case chat_tool_fragment(Idx, Fragment, St2) of
                                Err when ?IS_ERR(Err) ->
                                    Err;
                                {FragFrames, St3} ->
                                    {CloseFrames ++ OpenFrames ++ FragFrames, St3}
                            end
                    end
            end
    end;
chat_tool_entry(_, St, _Acc) ->
    %% Entries always carry an integer index on the wire.
    {error, translate_unsupported, St}.

chat_tool_open(Idx, E, St) ->
    case St#sse_st.tools of
        #{Idx := _} ->
            %% Index re-opened after its call closed: the wire cannot
            %% splice a call in half; fail closed.
            {error, translate_unsupported, St};
        _ ->
            case map_size(St#sse_st.tools) >= tool_cap(calls) of
                true ->
                    {error, tool_args_cap, cap_info(calls, map_size(St#sse_st.tools) + 1), St};
                false ->
                    chat_tool_open_validated(Idx, E, St)
            end
    end.

chat_tool_open_validated(Idx, E, St) ->
    case maps:get(<<"name">>, maps:get(<<"function">>, E, #{}), undefined) of
        Name when is_binary(Name), Name =/= <<>> ->
            Id =
                case maps:get(<<"id">>, E, undefined) of
                    I when is_binary(I), I =/= <<>> -> I;
                    _ -> tool_synthetic_id()
                end,
            {StopFrames, St1} = close_open_block(St),
            BlockIdx = St1#sse_st.next_block,
            Start = anthropic_frame(
                <<"content_block_start">>,
                #{
                    <<"index">> => BlockIdx,
                    <<"content_block">> => #{
                        <<"type">> => <<"tool_use">>,
                        <<"id">> => Id,
                        <<"name">> => Name,
                        <<"input">> => #{}
                    }
                }
            ),
            TA = #tool_acc{id = Id, name = Name, block = BlockIdx},
            {StopFrames ++ [Start], St1#sse_st{
                tools = (St1#sse_st.tools)#{Idx => TA},
                open_tool = Idx,
                next_block = BlockIdx + 1
            }};
        _ ->
            {error, translate_unsupported, St}
    end.

chat_tool_fragment(Idx, Fragment, St) ->
    TA = maps:get(Idx, St#sse_st.tools),
    case Fragment of
        F when is_binary(F), F =/= <<>> ->
            PerCall = TA#tool_acc.args_bytes + byte_size(F),
            Total = St#sse_st.total_args + byte_size(F),
            case
                PerCall > tool_cap(per_call) orelse
                    Total > tool_cap(total)
            of
                true ->
                    {error, tool_args_cap, args_cap_info(PerCall, Total), St};
                false ->
                    Frame = anthropic_frame(
                        <<"content_block_delta">>,
                        #{
                            <<"index">> => TA#tool_acc.block,
                            <<"delta">> => #{
                                <<"type">> => <<"input_json_delta">>,
                                <<"partial_json">> => F
                            }
                        }
                    ),
                    TA1 = TA#tool_acc{
                        args = [F | TA#tool_acc.args],
                        args_bytes = PerCall
                    },
                    {[Frame], St#sse_st{
                        tools = (St#sse_st.tools)#{Idx := TA1},
                        total_args = Total
                    }}
            end;
        _ ->
            %% "" / null / absent: no bytes, no frame.
            {[], St}
    end.

%% The ONLY emitter of a tool block's content_block_stop — and only
%% after the ONE decode-at-close completeness check. Deferred text
%% flushes after the stop as sequential blocks (C5).
chat_close_open_tool(#sse_st{open_tool = undefined} = St) ->
    {[], St};
chat_close_open_tool(St) ->
    Key = St#sse_st.open_tool,
    TA = maps:get(Key, St#sse_st.tools),
    case tool_args_complete(tool_args_of(TA)) of
        ok ->
            Stop = anthropic_frame(
                <<"content_block_stop">>, #{<<"index">> => TA#tool_acc.block}
            ),
            St1 = St#sse_st{
                tools = (St#sse_st.tools)#{Key := TA#tool_acc{args = [], args_bytes = 0, closed = true}},
                open_tool = undefined
            },
            {FlushFrames, St2} = flush_deferred(St1),
            {[Stop] ++ FlushFrames, St2};
        {error, incomplete_json} ->
            %% Truncated arguments at close time: never make the call
            %% look finished — C2 error path via the caller.
            {error, translate_unsupported, St}
    end.

%%%-------------------------------------------------------------------
%%% Shared tool-call helpers (both directions)
%%%-------------------------------------------------------------------

tool_synthetic_id() ->
    <<"jfc_", (integer_to_binary(erlang:unique_integer([positive]), 16))/binary>>.

%% C5 completeness: ONE decode of the FULL concat at close time (never
%% per fragment — a UTF-8 sequence split across fragments would fake
%% truncation); zero accumulated bytes are complete as "{}".
tool_args_complete(<<>>) ->
    ok;
tool_args_complete(Bin) when is_binary(Bin) ->
    case thoas:decode(Bin) of
        {ok, Map} when is_map(Map) -> ok;
        _ -> {error, incomplete_json}
    end.

tool_args_of(#tool_acc{args = []}) ->
    <<>>;
tool_args_of(#tool_acc{args = Frags}) ->
    iolist_to_binary(lists:reverse(Frags)).

%% A usage chunk arriving after finish flushes message_delta now.
chat_flush_or_delta(Delta, St, Acc) ->
    case {St#sse_st.finish_sent, St#sse_st.usage_sent, has_usage_evidence(St)} of
        {true, false, true} ->
            {DeltaFrames, St1} = anthropic_pending_stop(St),
            chat_text_reasoning(Delta, St1, Acc ++ DeltaFrames);
        _ ->
            chat_text_reasoning(Delta, St, Acc)
    end.

has_usage_evidence(#sse_st{in_tokens = In, out_tokens = Out}) ->
    In =/= undefined orelse Out =/= undefined.

chat_text_reasoning(Delta, St, Acc) ->
    case St#sse_st.open_tool of
        undefined ->
            chat_text_reasoning_emit(Delta, St, Acc);
        _ ->
            %% A tool call is open: text fragments defer to its close
            %% point and flush there as sequential blocks (C5).
            {ok, Acc, defer_delta_text(Delta, St)}
    end.

chat_text_reasoning_emit(Delta, St, Acc) ->
    %% Content first, then reasoning — one transition per chunk.
    {Frames1, St1} =
        case maps:get(<<"content">>, Delta, undefined) of
            C when is_binary(C), C =/= <<>> ->
                open_block_and_delta(text, <<"text">>, C, St, Acc);
            _ ->
                {Acc, St}
        end,
    {Frames2, St2} =
        case maps:get(<<"reasoning_content">>, Delta, undefined) of
            R when is_binary(R), R =/= <<>> ->
                open_block_and_delta(thinking, <<"thinking">>, R, St1, Frames1);
            _ ->
                {Frames1, St1}
        end,
    {ok, Frames2, St2}.

%% Defer non-empty content/reasoning while a tool call is open; kept
%% reversed, flushed in wire order with text before reasoning (the
%% chat_text_reasoning_emit order).
defer_delta_text(Delta, St) ->
    St1 = defer_field(<<"content">>, text, Delta, St),
    defer_field(<<"reasoning_content">>, thinking, Delta, St1).

defer_field(Field, Kind, Delta, St) ->
    case maps:get(Field, Delta, undefined) of
        B when is_binary(B), B =/= <<>> ->
            St#sse_st{deferred = [{Kind, B} | St#sse_st.deferred]};
        _ ->
            St
    end.

%% Flush deferred text at the tool close point as sequential blocks:
%% consecutive same-kind runs coalesce, order is preserved, and the
%% last block stays open so following deltas stream on.
flush_deferred(#sse_st{deferred = []} = St) ->
    {[], St};
flush_deferred(St) ->
    Runs = merge_runs(lists:reverse(St#sse_st.deferred), []),
    lists:foldl(
        fun({Kind, Bin}, {FAcc, SAcc}) ->
            open_block_and_delta(Kind, block_text_field(Kind), Bin, SAcc, FAcc)
        end,
        {[], St#sse_st{deferred = []}},
        Runs
    ).

merge_runs([], Acc) ->
    lists:reverse(Acc);
merge_runs([{Kind, Bin} | Rest], [{Kind, AccBin} | RAcc]) ->
    merge_runs(Rest, [{Kind, <<AccBin/binary, Bin/binary>>} | RAcc]);
merge_runs([{Kind, Bin} | Rest], Acc) ->
    merge_runs(Rest, [{Kind, Bin} | Acc]).

block_text_field(text) -> <<"text">>;
block_text_field(thinking) -> <<"thinking">>.

%% Transition into the requested block kind if needed, then the delta.
open_block_and_delta(Kind, TextField, Text, St, Acc) ->
    {TransFrames, St1} =
        case St#sse_st.block_kind of
            Kind when St#sse_st.block =/= undefined ->
                {[], St};
            _ ->
                {Stop, St0} = close_open_block(St),
                Idx = St0#sse_st.next_block,
                BlockField =
                    case Kind of
                        text ->
                            #{<<"type">> => <<"text">>, <<"text">> => <<>>};
                        thinking ->
                            #{
                                <<"type">> => <<"thinking">>,
                                <<"thinking">> => <<>>,
                                <<"signature">> => <<>>
                            }
                    end,
                Start = anthropic_frame(
                    <<"content_block_start">>,
                    #{<<"index">> => Idx, <<"content_block">> => BlockField}
                ),
                {Stop ++ [Start], St0#sse_st{block = Idx, block_kind = Kind, next_block = Idx + 1}}
        end,
    Delta = anthropic_frame(
        <<"content_block_delta">>,
        #{
            <<"index">> => St1#sse_st.block,
            <<"delta">> => #{<<"type">> => block_delta_type(Kind), TextField => Text}
        }
    ),
    {Acc ++ TransFrames ++ [Delta], St1}.

block_delta_type(text) -> <<"text_delta">>;
block_delta_type(thinking) -> <<"thinking_delta">>.

close_open_block(#sse_st{block = undefined} = St) ->
    {[], St};
close_open_block(St) ->
    Frame = anthropic_frame(<<"content_block_stop">>, #{<<"index">> => St#sse_st.block}),
    {[Frame], St#sse_st{block = undefined, block_kind = undefined}}.

anthropic_stop_reason(<<"stop">>) -> <<"end_turn">>;
anthropic_stop_reason(<<"length">>) -> <<"max_tokens">>;
anthropic_stop_reason(<<"content_filter">>) -> <<"refusal">>;
anthropic_stop_reason(<<"tool_calls">>) -> <<"tool_use">>;
anthropic_stop_reason(Other) when is_binary(Other), Other =/= <<>> ->
    _ = logger:warning(#{what => janus_translate_sse_unknown_stop, stop_reason => Other}),
    <<"end_turn">>;
anthropic_stop_reason(_) ->
    <<"end_turn">>.

%% The delayed message_delta (stop + usage) — emitted once, either at
%% the usage chunk or at [DONE]/finalize.
anthropic_pending_stop(#sse_st{finish_sent = false} = St) ->
    %% No finish seen at all (EOF): synthesize the default stop.
    anthropic_pending_stop(St#sse_st{finish_sent = true, stop_reason = <<"end_turn">>});
anthropic_pending_stop(#sse_st{usage_sent = true} = St) ->
    {[], St};
anthropic_pending_stop(St) ->
    {In0, EstFlag} = usable_in_tokens(St),
    Usage0 =
        case In0 of
            undefined -> #{};
            In -> #{<<"input_tokens">> => In}
        end,
    Usage1 =
        case EstFlag of
            true -> Usage0#{<<"janus_estimated">> => true};
            false -> Usage0
        end,
    Usage =
        case St#sse_st.out_tokens of
            Out when is_integer(Out) -> Usage1#{<<"output_tokens">> => Out};
            _ -> Usage1#{<<"output_tokens">> => 0}
        end,
    StopReason = stop_reason_of(St),
    Map = #{
        <<"type">> => <<"message_delta">>,
        <<"delta">> => #{<<"stop_reason">> => StopReason, <<"stop_sequence">> => null},
        <<"usage">> => Usage
    },
    {[anthropic_frame(<<"message_delta">>, Map)], St#sse_st{usage_sent = true}}.

merge_tokens(St, In, Out) ->
    St#sse_st{
        in_tokens = first_defined(In, St#sse_st.in_tokens),
        out_tokens = first_defined(Out, St#sse_st.out_tokens)
    }.

first_defined(undefined, Existing) -> Existing;
first_defined(New, _Existing) -> New.

first_choice(D) ->
    case maps:get(<<"choices">>, D, []) of
        [C | _] when is_map(C) -> C;
        _ -> #{}
    end.

%%%-------------------------------------------------------------------
%%% translate_sse/4 — provider Chat -> client Responses (Phase 2)
%%%
%%% C1 skeleton: response.created (LAZY — the first content-bearing
%%% chunk only; role-only and reasoning-only chunks never trigger it,
%%% C4), then per output item output_item.added -> delta events ->
%%% output_item.done, then exactly ONE terminal event carrying usage on
%%% the response object (C3). response.incomplete is the legal terminal
%%% when the source finished `length` (C2 map). Chat reasoning_content
%%% deltas are DROPPED: reasoning/summary item framing waits for the
%%% 1.0 responses corpus (no event names invented here). tool_calls
%%% become function_call items (C5: arguments decode ONCE at close;
%%% text interleaved with an open call defers to its close point and
%%% flushes as a sequential message item; jitem_/jfc_ id spaces).
%%%-------------------------------------------------------------------

chat_to_responses_stream(#{type := <<"done">>}, St) ->
    %% The chat [DONE] terminator: close anything open, then the ONE
    %% terminal. [DONE] itself has NO responses-face bytes (the
    %% terminal event is the terminator, C1); finalize covers an EOF
    %% without [DONE] with the same emitters (terminal_sent guard).
    responses_finish(St);
chat_to_responses_stream(#{type := <<"chunk">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"error">>, D, undefined) of
        Err when is_map(Err); is_binary(Err) ->
            stash_upstream_stream_error(Err),
            {error, translate_unsupported, St};
        _ ->
            St1 = resp_capture_model(D, resp_capture_usage(D, St)),
            chat_resp_chunk(D, St1)
    end;
chat_to_responses_stream(#{type := _}, St) ->
    %% Undecodable data (binary): skip, never crash the fold.
    {ok, [], St}.

chat_resp_chunk(D, St) ->
    Choice = first_choice(D),
    Delta = maps:get(<<"delta">>, Choice, #{}),
    case maps:get(<<"tool_calls">>, Delta, undefined) of
        Entries when is_list(Entries), Entries =/= [] ->
            case chat_resp_tool_entries(Entries, St, []) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {Frames, St1} ->
                    %% finish_reason may ride the same chunk as the last
                    %% fragment (dashscope wire) — handled after entries.
                    chat_resp_finish(Choice, Delta, St1, Frames)
            end;
        _ ->
            case maps:get(<<"function_call">>, Delta, undefined) of
                FC when FC =/= undefined, FC =/= null ->
                    %% Legacy function_call deltas do not translate.
                    {error, translate_unsupported, St};
                _ ->
                    chat_resp_finish(Choice, Delta, St, [])
            end
    end.

%% Finish handling: the finish chunk CLOSES every open item; the
%% terminal itself waits for [DONE]/finalize (usage may still arrive on
%% a trailing usage-only chunk, C1 ->chat wire order).
chat_resp_finish(Choice, Delta, St, Acc) ->
    case maps:get(<<"finish_reason">>, Choice, undefined) of
        FR when is_binary(FR), FR =/= <<>>, not St#sse_st.finish_sent ->
            case resp_close_tool(St) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {ToolFrames, St1} ->
                    %% Content on the finish chunk still streams (mirrors
                    %% the chat face's flush-after-close order).
                    case resp_text_delta(Delta, St1) of
                        Err when ?IS_ERR(Err) ->
                            Err;
                        {TextFrames, St2} ->
                            {ok, Acc ++ ToolFrames ++ TextFrames, St2#sse_st{
                                finish_sent = true, finish_reason = FR
                            }}
                    end
            end;
        _ ->
            case resp_text_delta(Delta, St) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {Frames, St1} ->
                    {ok, Acc ++ Frames, St1}
            end
    end.

%% Non-empty content streams through immediately UNLESS a tool call is
%% open — then it defers to the close point (C5 interleaving rule).
%% reasoning_content is dropped on this face (corpus-pending, C1).
%% Deferred bytes count against the content budget AT DEFER TIME (the
%% only accumulation point for them — the flush never re-counts).
resp_text_delta(Delta, St) ->
    %% Reasoning first: a chat upstream may send reasoning_content and
    %% content in the same delta, and they belong to different output
    %% items. Dropping reasoning_content here was the chat-side half of
    %% the empty-answer bug (a turn that only reasons streamed no text at
    %% all).
    case resp_reasoning_delta(Delta, St) of
        Err when ?IS_ERR(Err) ->
            Err;
        {ReasonFrames, St1} -> resp_text_delta_1(Delta, ReasonFrames, St1)
    end.

resp_reasoning_delta(Delta, St) ->
    case maps:get(<<"reasoning_content">>, Delta, undefined) of
        R when is_binary(R), R =/= <<>> ->
            case St#sse_st.open_tool of
                undefined ->
                    resp_emit_reasoning(R, St);
                _ ->
                    %% Deferred under C5 exactly like text: emitting while a
                    %% tool call is open would interleave items.
                    case resp_budget(St, byte_size(R)) of
                        true ->
                            {[],
                                St#sse_st{
                                    deferred = [{reasoning, R} | St#sse_st.deferred],
                                    content_bytes = St#sse_st.content_bytes + byte_size(R)
                                }};
                        false ->
                            {error, content_budget,
                                cap_info(content, St#sse_st.content_bytes + byte_size(R)), St}
                    end
            end;
        _ ->
            {[], St}
    end.

resp_text_delta_1(Delta, Acc, St) ->
    case maps:get(<<"content">>, Delta, undefined) of
        C when is_binary(C), C =/= <<>> ->
            case St#sse_st.open_tool of
                undefined ->
                    case resp_emit_text(C, St) of
                        Err when ?IS_ERR(Err) -> Err;
                        {TextFrames, St2} -> {Acc ++ TextFrames, St2}
                    end;
                _ ->
                    case resp_budget(St, byte_size(C)) of
                        true ->
                            {Acc,
                                St#sse_st{
                                    deferred = [{text, C} | St#sse_st.deferred],
                                    content_bytes = St#sse_st.content_bytes + byte_size(C)
                                }};
                        false ->
                            {error, content_budget,
                                cap_info(content, St#sse_st.content_bytes + byte_size(C)), St}
                    end
            end;
        _ ->
            {Acc, St}
    end.

chat_resp_tool_entries([], St, Acc) ->
    {Acc, St};
chat_resp_tool_entries([E | Rest], St, Acc) ->
    case chat_resp_tool_entry(E, St) of
        Err when ?IS_ERR(Err) ->
            Err;
        {Frames, St1} ->
            chat_resp_tool_entries(Rest, St1, Acc ++ Frames)
    end.

%% Returns only its OWN frames (the chat_resp_tool_entries fold threads
%% Acc). The chat tool_calls INDEX is the accumulator key — never the
%% responses output_index (C5).
chat_resp_tool_entry(#{<<"index">> := Idx} = E, St) when is_integer(Idx), Idx >= 0 ->
    Fragment = maps:get(<<"arguments">>, maps:get(<<"function">>, E, #{}), undefined),
    case St#sse_st.open_tool of
        Idx ->
            resp_tool_fragment(Idx, Fragment, St);
        _ ->
            %% Different call (or none open): close the current one,
            %% then open for Idx — output items are sequential.
            case resp_close_tool(St) of
                Err when ?IS_ERR(Err) ->
                    Err;
                {CloseFrames, St1} ->
                    case resp_tool_open_chat(Idx, E, St1) of
                        Err when ?IS_ERR(Err) ->
                            Err;
                        {OpenFrames, St2} ->
                            case resp_tool_fragment(Idx, Fragment, St2) of
                                Err when ?IS_ERR(Err) ->
                                    Err;
                                {FragFrames, St3} ->
                                    {CloseFrames ++ OpenFrames ++ FragFrames, St3}
                            end
                    end
            end
    end;
chat_resp_tool_entry(_, St) ->
    %% Entries always carry an integer index on the wire.
    {error, translate_unsupported, St}.

resp_tool_open_chat(Idx, E, St) ->
    case St#sse_st.tools of
        #{Idx := _} ->
            %% Index re-opened after its call closed: the wire cannot
            %% splice a call in half; fail closed.
            {error, translate_unsupported, St};
        _ ->
            case map_size(St#sse_st.tools) >= tool_cap(calls) of
                true ->
                    {error, tool_args_cap, cap_info(calls, map_size(St#sse_st.tools) + 1), St};
                false ->
                    resp_tool_open_chat_validated(Idx, E, St)
            end
    end.

resp_tool_open_chat_validated(Idx, E, St) ->
    case maps:get(<<"name">>, maps:get(<<"function">>, E, #{}), undefined) of
        Name when is_binary(Name), Name =/= <<>> ->
            CallId =
                case maps:get(<<"id">>, E, undefined) of
                    I when is_binary(I), I =/= <<>> -> I;
                    _ -> tool_synthetic_id()
                end,
            resp_tool_open_item(CallId, Name, Idx, St);
        _ ->
            {error, translate_unsupported, St}
    end.

%%%-------------------------------------------------------------------
%%% translate_sse/4 — provider Anthropic -> client Responses (Phase 2)
%%%
%%% message_start captures model/input tokens but emits NOTHING (C1
%%% lazy — the C4 failover window must not close on an eager
%%% response.created). Thinking/signature deltas are dropped (reasoning
%%% framing is corpus-pending). tool_use blocks become function_call
%%% items keyed by the anthropic content_block INDEX (never reused as
%%% output_index, C5); message_delta with an open tool block fails
%%% closed; message_stop drives the single terminal.
%%%-------------------------------------------------------------------

anthro_to_responses_stream(#{type := <<"ping">>}, St) ->
    {ok, [<<": ping\n\n">>], St};
anthro_to_responses_stream(#{type := <<"message_start">>, data := D}, St) when
    is_map(D)
->
    Msg = maps:get(<<"message">>, D, #{}),
    U = maps:get(<<"usage">>, Msg, #{}),
    InTok = int_or_undef(maps:get(<<"input_tokens">>, U, undefined)),
    Model =
        case maps:get(<<"model">>, Msg, undefined) of
            M when is_binary(M), M =/= <<>> -> M;
            _ -> undefined
        end,
    St1 = merge_tokens(St, InTok, undefined),
    {ok, [], St1#sse_st{model = first_defined(Model, St1#sse_st.model)}};
anthro_to_responses_stream(#{type := <<"message_start">>}, St) ->
    %% Undecodable data: skip, never crash the fold.
    {ok, [], St};
anthro_to_responses_stream(#{type := <<"content_block_start">>, data := D}, St) when
    is_map(D)
->
    B = maps:get(<<"content_block">>, D, #{}),
    case maps:get(<<"type">>, B, undefined) of
        <<"text">> ->
            %% Non-empty text on the start object emits as the first delta.
            case maps:get(<<"text">>, B, undefined) of
                T when is_binary(T), T =/= <<>> -> resp_wrap(resp_emit_text(T, St));
                _ -> {ok, [], St}
            end;
        <<"thinking">> ->
            %% A thinking block carries its first text on the start
            %% object, same as text blocks do.
            case maps:get(<<"thinking">>, B, undefined) of
                T when is_binary(T), T =/= <<>> -> resp_wrap(resp_emit_reasoning(T, St));
                _ -> {ok, [], St}
            end;
        <<"tool_use">> ->
            anthro_resp_tool_start(D, St);
        _ ->
            {error, translate_unsupported, St}
    end;
anthro_to_responses_stream(#{type := <<"content_block_start">>}, St) ->
    {ok, [], St};
anthro_to_responses_stream(#{type := <<"content_block_delta">>, data := D}, St) when
    is_map(D)
->
    Delta = maps:get(<<"delta">>, D, #{}),
    case maps:get(<<"type">>, Delta, undefined) of
        <<"text_delta">> ->
            case maps:get(<<"text">>, Delta, undefined) of
                T when is_binary(T), T =/= <<>> -> resp_wrap(resp_emit_text(T, St));
                _ -> {ok, [], St}
            end;
        <<"thinking_delta">> ->
            case maps:get(<<"thinking">>, Delta, undefined) of
                T when is_binary(T), T =/= <<>> -> resp_wrap(resp_emit_reasoning(T, St));
                _ -> {ok, [], St}
            end;
        <<"signature_delta">> ->
            {ok, [], St};
        <<"input_json_delta">> ->
            anthro_resp_tool_fragment(D, St);
        _ ->
            {ok, [], St}
    end;
anthro_to_responses_stream(#{type := <<"content_block_delta">>}, St) ->
    {ok, [], St};
anthro_to_responses_stream(#{type := <<"content_block_stop">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"index">>, D, undefined) of
        Idx when is_map_key(Idx, St#sse_st.tools), St#sse_st.open_tool =:= Idx ->
            %% The ONLY close point: ONE decode of the full concat at
            %% close time (C5) gates output_item.done.
            case resp_close_tool(St) of
                Err when ?IS_ERR(Err) -> Err;
                {Frames, St1} -> {ok, Frames, St1}
            end;
        Idx when is_map_key(Idx, St#sse_st.tools) ->
            %% Duplicate stop for an already-closed call: no-op (a
            %% second output_item.done must never be emitted).
            {ok, [], St};
        _ ->
            %% Text/thinking block stop: the message item stays open so
            %% later text deltas continue the same output item, but a
            %% reasoning item CLOSES here. Two consecutive thinking blocks
            %% are two summaries; leaving the first open would append the
            %% second into it and emit one merged summary where the
            %% upstream sent two.
            {ReasonFrames, St1} = resp_reason_close(St),
            {ok, ReasonFrames, St1}
    end;
anthro_to_responses_stream(#{type := <<"content_block_stop">>}, St) ->
    {ok, [], St};
anthro_to_responses_stream(#{type := <<"message_delta">>, data := D}, St) when
    is_map(D)
->
    case St#sse_st.open_tool of
        undefined ->
            StopIn = maps:get(<<"stop_reason">>, maps:get(<<"delta">>, D, #{}), undefined),
            U = maps:get(<<"usage">>, D, #{}),
            OutTok = int_or_undef(maps:get(<<"output_tokens">>, U, undefined)),
            %% C3 merge rule: message_start.input_tokens +
            %% message_delta.output_tokens. message_delta's repeated
            %% input_tokens is IGNORED (the message_start value is
            %% authoritative — same choice as the ->chat face).
            St1 = merge_tokens(St, undefined, OutTok),
            Stop =
                case StopIn of
                    S when is_binary(S), S =/= <<>> -> S;
                    _ -> undefined
                end,
            {ok, [], St1#sse_st{stop_reason = first_defined(Stop, St1#sse_st.stop_reason)}};
        _ ->
            %% A stop while a tool block is still open: upstream skipped
            %% content_block_stop; never make the call look finished (C5).
            {error, translate_unsupported, St}
    end;
anthro_to_responses_stream(#{type := <<"message_delta">>}, St) ->
    {ok, [], St};
anthro_to_responses_stream(#{type := <<"message_stop">>}, St) ->
    responses_finish(St);
anthro_to_responses_stream(#{type := <<"error">>, data := D}, St) ->
    stash_upstream_stream_error(anthro_error_object(D)),
    {error, translate_unsupported, St};
anthro_to_responses_stream(#{type := <<"error">>}, St) ->
    {error, translate_unsupported, St};
anthro_to_responses_stream(#{type := _}, St) ->
    %% Unknown events: no-op.
    {ok, [], St}.

anthro_resp_tool_start(D, St) ->
    case maps:get(<<"index">>, D, undefined) of
        Idx when is_integer(Idx), Idx >= 0 ->
            case St#sse_st.tools of
                #{Idx := _} ->
                    %% Duplicate block index: upstream bug, fail closed.
                    {error, translate_unsupported, St};
                _ ->
                    case map_size(St#sse_st.tools) >= tool_cap(calls) of
                        true ->
                            {error, tool_args_cap, cap_info(calls, map_size(St#sse_st.tools) + 1), St};
                        false ->
                            anthro_resp_tool_start_validated(Idx, D, St)
                    end
            end;
        _ ->
            {error, translate_unsupported, St}
    end.

anthro_resp_tool_start_validated(Idx, D, St) ->
    B = maps:get(<<"content_block">>, D, #{}),
    case maps:get(<<"name">>, B, undefined) of
        Name when is_binary(Name), Name =/= <<>> ->
            CallId =
                case maps:get(<<"id">>, B, undefined) of
                    I when is_binary(I), I =/= <<>> -> I;
                    _ -> tool_synthetic_id()
                end,
            resp_wrap(resp_tool_open_item(CallId, Name, Idx, St));
        _ ->
            {error, translate_unsupported, St}
    end.

anthro_resp_tool_fragment(D, St) ->
    case maps:get(<<"partial_json">>, maps:get(<<"delta">>, D, #{}), undefined) of
        P when is_binary(P), P =/= <<>> ->
            resp_wrap(resp_tool_fragment(maps:get(<<"index">>, D, undefined), P, St));
        _ ->
            %% Empty fragment: no bytes, no frame.
            {ok, [], St}
    end.

%%%-------------------------------------------------------------------
%%% Shared responses-face helpers (both source protocols)
%%%-------------------------------------------------------------------

%% Tag a helper's {Frames, St} result as a translate_sse success;
%% tagged error tuples pass through unchanged.
resp_wrap({error, _, _} = Err) ->
    Err;
resp_wrap({Frames, St}) ->
    {ok, Frames, St}.

%% Envelope capture: model + usage only — the response id is ALWAYS
%% janus-synthesized (jresp_; the upstream chatcmpl-/msg_ id is a
%% different id space, C5).
resp_capture_model(D, #sse_st{model = undefined} = St) ->
    case maps:get(<<"model">>, D, undefined) of
        M when is_binary(M), M =/= <<>> -> St#sse_st{model = M};
        _ -> St
    end;
resp_capture_model(_, St) ->
    St.

resp_capture_usage(D, St) ->
    case maps:get(<<"usage">>, D, undefined) of
        UMap when is_map(UMap) ->
            In = int_or_undef(maps:get(<<"prompt_tokens">>, UMap, undefined)),
            Out = int_or_undef(maps:get(<<"completion_tokens">>, UMap, undefined)),
            merge_tokens(St, In, Out);
        _ ->
            St
    end.

%% 4MiB total-content budget (C5): bounds text + argument bytes (the
%% terminal response.output reconstruction reuses the accumulated
%% bytes, so this bounds both).
resp_budget(St, N) ->
    St#sse_st.content_bytes + N =< content_cap().

%% Lazy skeleton (C1): response.created exactly once, on the first
%% content-bearing event. Usage ZEROED here (framing, not a count —
%% same convention as the ->anthropic message_start); totals land on
%% the terminal event.
resp_ensure_created(#sse_st{role_sent = true} = St) ->
    {[], St};
resp_ensure_created(St) ->
    Id = responses_resp_id(),
    Frame = responses_frame(
        <<"response.created">>,
        #{
            <<"type">> => <<"response.created">>,
            <<"response">> => #{
                <<"id">> => Id,
                <<"object">> => <<"response">>,
                <<"status">> => <<"in_progress">>,
                <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
                <<"usage">> => #{
                    <<"input_tokens">> => 0,
                    <<"output_tokens">> => 0,
                    <<"total_tokens">> => 0
                }
            }
        }
    ),
    {[Frame], St#sse_st{role_sent = true, resp_id = Id}}.

%% A reasoning summary delta on the responses face. Emitted as its own
%% output item (`reasoning`) ahead of the message item, because that is
%% what the wire shape means: the client renders the summary separately
%% from the answer and PI, for one, reports the answer as empty when the
%% summary is folded into it.
%%
%% Upstreams that hand us thinking text today: anthropic `thinking`
%% blocks and chat `reasoning_content`. Both reach here as plain text.
%% Budget-checked like any other content; a cap trip surfaces as the
%% same translate_unsupported the text path raises.
resp_emit_reasoning(C, St) when is_binary(C), C =/= <<>> ->
    case resp_budget(St, byte_size(C)) of
        false ->
            {error, content_budget, cap_info(content, St#sse_st.content_bytes + byte_size(C)), St};
        true ->
            resp_reasoning_frames(C, St#sse_st{
                content_bytes = St#sse_st.content_bytes + byte_size(C)
            })
    end;
resp_emit_reasoning(_C, St) ->
    {ok, [], St}.

resp_reasoning_frames(C, St) ->
    {Created, St1} = resp_ensure_created(St),
    {Added, St2} = resp_ensure_reason_item(St1),
    #{id := Rid, index := RIdx} = St2#sse_st.reason_item,
    Delta = responses_frame(
        <<"response.reasoning_summary_text.delta">>,
        #{
            <<"type">> => <<"response.reasoning_summary_text.delta">>,
            <<"item_id">> => Rid,
            <<"output_index">> => RIdx,
            <<"summary_index">> => 0,
            <<"delta">> => C
        }
    ),
    St3 = St2#sse_st{
        reason_item = (St2#sse_st.reason_item)#{text := [C | maps:get(text, St2#sse_st.reason_item)]}
    },
    {Created ++ Added ++ [Delta], St3}.

resp_ensure_reason_item(#sse_st{reason_item = I} = St) when is_map(I) ->
    {[], St};
resp_ensure_reason_item(St) ->
    %% Items are SEQUENTIAL: a new item takes the next output_index, so an
    %% item already open must be closed first or the wire hands out
    %% indices out of order (done before done-of-lower, and the terminal
    %% `output` array no longer matches its own indices). Reasoning
    %% normally arrives before any text, but a chat upstream may send
    %% `content` in one chunk and `reasoning_content` in a later one, and
    %% a deferred flush at a tool close can put text first.
    {MsgFrames, St1} = resp_msg_close_1(St),
    {Added, St2} = resp_ensure_reason_item_1(St1),
    {MsgFrames ++ Added, St2}.

resp_ensure_reason_item_1(St) ->
    Id = responses_item_id(),
    Idx = St#sse_st.item_seq,
    Frame = responses_frame(
        <<"response.output_item.added">>,
        #{
            <<"type">> => <<"response.output_item.added">>,
            <<"output_index">> => Idx,
            <<"item">> => #{
                <<"id">> => Id,
                <<"type">> => <<"reasoning">>,
                <<"summary">> => []
            }
        }
    ),
    {[Frame], St#sse_st{
        reason_item = #{id => Id, index => Idx, text => []},
        item_seq = Idx + 1
    }}.

%% Open the message output item if none is open, then the text delta.
%% Budget-checked and counted HERE (direct/anthropic text path); the
%% deferred flush uses resp_text_frames/2 directly (already counted at
%% defer time — every byte counts against the cap exactly once).
resp_emit_text(C, St) ->
    case resp_budget(St, byte_size(C)) of
        false ->
            {error, content_budget, cap_info(content, St#sse_st.content_bytes + byte_size(C)), St};
        true ->
            resp_text_frames(C, St#sse_st{
                content_bytes = St#sse_st.content_bytes + byte_size(C)
            })
    end.

%% Build created/added/delta frames and append the text to the open
%% message item. Never fails (budget decided by the caller).
resp_text_frames(C, St) ->
    {Created, St1} = resp_ensure_created(St),
    {Added, St2} = resp_ensure_msg_item(St1),
    #{id := MsgId, index := MsgIdx} = St2#sse_st.msg_item,
    Delta = responses_frame(
        <<"response.output_text.delta">>,
        #{
            <<"type">> => <<"response.output_text.delta">>,
            <<"item_id">> => MsgId,
            <<"output_index">> => MsgIdx,
            <<"content_index">> => 0,
            <<"delta">> => C
        }
    ),
    #{text := Rev} = St2#sse_st.msg_item,
    St3 = St2#sse_st{msg_item = (St2#sse_st.msg_item)#{text := [C | Rev]}},
    {Created ++ Added ++ [Delta], St3}.

resp_ensure_msg_item(#sse_st{msg_item = undefined} = St0) ->
    %% Same sequencing rule as the reasoning side: items are sequential,
    %% so an open reasoning item closes before the message item takes the
    %% next index. This IS the normal path — a chat delta carrying both
    %% reasoning and content opens the summary first, and the answer
    %% follows in the same fold.
    {ReasonFrames, St} = resp_reason_close(St0),
    {MsgFrames, St2} = resp_ensure_msg_item_1(St),
    {ReasonFrames ++ MsgFrames, St2};
resp_ensure_msg_item(St) ->
    {[], St}.

resp_ensure_msg_item_1(#sse_st{msg_item = undefined} = St) ->
    Id = responses_item_id(),
    Idx = St#sse_st.item_seq,
    Frame = responses_frame(
        <<"response.output_item.added">>,
        #{
            <<"type">> => <<"response.output_item.added">>,
            <<"output_index">> => Idx,
            <<"item">> => #{
                <<"id">> => Id,
                <<"type">> => <<"message">>,
                <<"status">> => <<"in_progress">>,
                <<"role">> => <<"assistant">>,
                <<"content">> => []
            }
        }
    ),
    {[Frame], St#sse_st{
        msg_item = #{id => Id, index => Idx, text => []},
        item_seq = Idx + 1
    }}.

%% Close the open reasoning item (output_item.done carrying the collected
%% summary). A reasoning item is ALWAYS closed before the message item:
%% the summary precedes the answer on the wire, and leaving it open left
%% a client with an item that never completed — the terminal event named
%% output indices the client had never seen finished.
resp_reason_close(#sse_st{reason_item = undefined} = St) ->
    {[], St};
resp_reason_close(St) ->
    #{id := Id, index := Idx, text := Rev} = St#sse_st.reason_item,
    Summary = iolist_to_binary(lists:reverse(Rev)),
    Item = #{
        <<"id">> => Id,
        <<"type">> => <<"reasoning">>,
        <<"summary">> => [
            #{<<"type">> => <<"summary_text">>, <<"text">> => Summary}
        ]
    },
    Frame = responses_frame(
        <<"response.output_item.done">>,
        #{
            <<"type">> => <<"response.output_item.done">>,
            <<"output_index">> => Idx,
            <<"item">> => Item
        }
    ),
    {[Frame], St#sse_st{reason_item = undefined, items = [Item | St#sse_st.items]}}.

%% Close the open message item (output_item.done with the full text);
%% no-op when none is open. Text items always have content (they only
%% open on the first delta). The reasoning item closes first, so no
%% caller has to remember the order.
resp_msg_close(St0) ->
    {ReasonFrames, St} = resp_reason_close(St0),
    {MsgFrames, St2} = resp_msg_close_1(St),
    {ReasonFrames ++ MsgFrames, St2}.

resp_msg_close_1(#sse_st{msg_item = undefined} = St) ->
    {[], St};
resp_msg_close_1(St) ->
    #{id := Id, index := Idx, text := Rev} = St#sse_st.msg_item,
    Full = iolist_to_binary(lists:reverse(Rev)),
    Item = #{
        <<"id">> => Id,
        <<"type">> => <<"message">>,
        <<"status">> => <<"completed">>,
        <<"role">> => <<"assistant">>,
        <<"content">> => [
            #{<<"type">> => <<"output_text">>, <<"text">> => Full, <<"annotations">> => []}
        ]
    },
    Frame = responses_frame(
        <<"response.output_item.done">>,
        #{
            <<"type">> => <<"response.output_item.done">>,
            <<"output_index">> => Idx,
            <<"item">> => Item
        }
    ),
    {[Frame], St#sse_st{msg_item = undefined, items = [Item | St#sse_st.items]}}.

%% Open a function_call output item: closes the open message item
%% first (items are sequential), flushes the lazy skeleton, allocates
%% the responses output_index and the jitem_ item id. `Key` is the
%% SOURCE-local index space (chat tool_calls index / anthropic block
%% index) — only ever an accumulator key, never on the wire (C5).
resp_tool_open_item(CallId, Name, Key, St) ->
    {MsgFrames, St1} = resp_msg_close(St),
    {Created, St2} = resp_ensure_created(St1),
    ItemId = responses_item_id(),
    Idx = St2#sse_st.item_seq,
    Added = responses_frame(
        <<"response.output_item.added">>,
        #{
            <<"type">> => <<"response.output_item.added">>,
            <<"output_index">> => Idx,
            <<"item">> => #{
                <<"id">> => ItemId,
                <<"type">> => <<"function_call">>,
                <<"status">> => <<"in_progress">>,
                <<"call_id">> => CallId,
                <<"name">> => Name,
                <<"arguments">> => <<>>
            }
        }
    ),
    TA = #tool_acc{id = CallId, name = Name, item_id = ItemId, resp_index = Idx},
    {MsgFrames ++ Created ++ [Added], St2#sse_st{
        tools = (St2#sse_st.tools)#{Key => TA},
        open_tool = Key,
        item_seq = Idx + 1
    }}.

%% Argument fragment: streams through immediately; bytes accumulate
%% for the ONE decode at close. Caps: 256KiB/call, 1MiB total (C5);
%% the 4MiB content budget covers the reconstruction.
resp_tool_fragment(Idx, Fragment, St) ->
    case St#sse_st.tools of
        #{Idx := #tool_acc{} = TA0} when St#sse_st.open_tool =:= Idx ->
            case Fragment of
                F when is_binary(F), F =/= <<>> ->
                    PerCall = TA0#tool_acc.args_bytes + byte_size(F),
                    Total = St#sse_st.total_args + byte_size(F),
                    case
                        PerCall > tool_cap(per_call) orelse
                            Total > tool_cap(total)
                    of
                        true ->
                            {error, tool_args_cap, args_cap_info(PerCall, Total), St};
                        false ->
                            case resp_budget(St, byte_size(F)) of
                                false ->
                                    {error, content_budget,
                                        cap_info(content, St#sse_st.content_bytes + byte_size(F)), St};
                                true ->
                                    Delta = responses_frame(
                                        <<"response.function_call_arguments.delta">>,
                                        #{
                                            <<"type">> => <<"response.function_call_arguments.delta">>,
                                            <<"item_id">> => TA0#tool_acc.item_id,
                                            <<"output_index">> => TA0#tool_acc.resp_index,
                                            <<"delta">> => F
                                        }
                                    ),
                                    TA1 = TA0#tool_acc{
                                        args = [F | TA0#tool_acc.args], args_bytes = PerCall
                                    },
                                    {[Delta], St#sse_st{
                                        tools = (St#sse_st.tools)#{Idx := TA1},
                                        total_args = Total,
                                        content_bytes = St#sse_st.content_bytes + byte_size(F)
                                    }}
                            end
                    end;
                _ ->
                    %% ""/null/absent: no bytes, no frame.
                    {[], St}
            end;
        #{Idx := _} ->
            %% Fragment after the call closed (or before it opened):
            %% upstream bug, fail closed.
            {error, translate_unsupported, St};
        _ ->
            {error, translate_unsupported, St}
    end.

%% The ONLY emitter of a function_call item's output_item.done — and
%% only after the ONE decode-at-close completeness check. Deferred
%% interleaved text flushes after the done, as a sequential message
%% item (C5). Zero accumulated bytes close with "{}".
resp_close_tool(#sse_st{open_tool = undefined} = St) ->
    {[], St};
resp_close_tool(St) ->
    Key = St#sse_st.open_tool,
    TA = maps:get(Key, St#sse_st.tools),
    Args = tool_args_of(TA),
    case tool_args_complete(Args) of
        ok ->
            Full =
                case Args of
                    <<>> -> <<"{}">>;
                    _ -> Args
                end,
            Item = #{
                <<"id">> => TA#tool_acc.item_id,
                <<"type">> => <<"function_call">>,
                <<"status">> => <<"completed">>,
                <<"call_id">> => TA#tool_acc.id,
                <<"name">> => TA#tool_acc.name,
                <<"arguments">> => Full
            },
            Done = responses_frame(
                <<"response.output_item.done">>,
                #{
                    <<"type">> => <<"response.output_item.done">>,
                    <<"output_index">> => TA#tool_acc.resp_index,
                    <<"item">> => Item
                }
            ),
            St1 = St#sse_st{
                tools = (St#sse_st.tools)#{Key := TA#tool_acc{args = [], args_bytes = 0, closed = true}},
                open_tool = undefined,
                items = [Item | St#sse_st.items]
            },
            {FlushFrames, St2} = resp_flush_deferred(St1),
            {[Done] ++ FlushFrames, St2};
        {error, incomplete_json} ->
            %% Truncated arguments at close time: output_item.done must
            %% never follow a truncated call — C2 error path via the
            %% caller (response.failed replaces the terminal).
            {error, translate_unsupported, St}
    end.

%% Flush deferred text at the tool close point: consecutive text runs
%% coalesce (merge_runs), order is preserved, and each run continues
%% into a (possibly new) sequential message item. Bytes were counted at
%% DEFER time — the flush emits without re-counting.
resp_flush_deferred(#sse_st{deferred = []} = St) ->
    {[], St};
resp_flush_deferred(St) ->
    Runs = merge_runs(lists:reverse(St#sse_st.deferred), []),
    lists:foldl(
        fun
            ({text, Bin}, {FAcc, SAcc}) ->
                {F, S2} = resp_text_frames(Bin, SAcc),
                {FAcc ++ F, S2};
            ({reasoning, Bin}, {FAcc, SAcc}) ->
                {F, S2} = resp_reasoning_frames(Bin, SAcc),
                {FAcc ++ F, S2}
        end,
        {[], St#sse_st{deferred = []}},
        Runs
    ).

%% Terminator driver for [DONE] / message_stop: close anything open,
%% then exactly ONE terminal event.
responses_finish(#sse_st{terminal_sent = true} = St) ->
    {ok, [], St};
responses_finish(St) ->
    case resp_close_tool(St) of
        Err when ?IS_ERR(Err) ->
            Err;
        {ToolFrames, St1} ->
            {Frames, St2} = responses_finish_tail(St1),
            {ok, ToolFrames ++ Frames, St2}
    end.

%% Close the open message item, ensure the skeleton, emit the ONE
%% terminal. Usage totals ride the response object (C3); nulls when
%% the upstream reported nothing (never invented).
responses_finish_tail(St) ->
    {MsgFrames, St1} = resp_msg_close(St),
    {TermFrames, St2} = resp_terminal(St1),
    {MsgFrames ++ TermFrames, St2}.

resp_terminal(St0) ->
    {Created, St} = resp_ensure_created(St0),
    Incomplete = responses_incomplete(St),
    Resp0 = #{
        <<"id">> => resp_id_of(St),
        <<"object">> => <<"response">>,
        <<"status">> =>
            case Incomplete of
                true -> <<"incomplete">>;
                false -> <<"completed">>
            end,
        <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
        <<"output">> => lists:reverse(St#sse_st.items),
        <<"usage">> => resp_usage(St)
    },
    {Ev, Resp} =
        case Incomplete of
            true ->
                {<<"response.incomplete">>, Resp0#{
                    <<"incomplete_details">> => #{<<"reason">> => <<"max_output_tokens">>}
                }};
            false ->
                {<<"response.completed">>, Resp0}
        end,
    Frame = responses_frame(Ev, #{<<"type">> => Ev, <<"response">> => Resp}),
    {Created ++ [Frame], St#sse_st{terminal_sent = true, usage_sent = true}}.

%% C2 map: chat finish_reason=length / anthropic stop_reason=max_tokens
%% -> response.incomplete(incomplete_details.reason=max_output_tokens).
responses_incomplete(St) ->
    St#sse_st.finish_reason =:= <<"length">> orelse St#sse_st.stop_reason =:= <<"max_tokens">>.

resp_id_of(#sse_st{resp_id = Id}) when is_binary(Id), Id =/= <<>> ->
    Id;
resp_id_of(_) ->
    responses_resp_id().

resp_usage(St) ->
    {In, Est} = usable_in_tokens(St),
    Out = St#sse_st.out_tokens,
    Base = #{
        <<"input_tokens">> => resp_usage_val(In),
        <<"output_tokens">> => resp_usage_val(Out),
        <<"total_tokens">> => resp_total(In, Out)
    },
    case Est of
        true -> Base#{<<"janus_estimated">> => true};
        false -> Base
    end.

resp_usage_val(undefined) -> null;
resp_usage_val(N) when is_integer(N) -> N.

resp_total(In, Out) when is_integer(In), is_integer(Out) -> In + Out;
resp_total(_, _) -> null.

%%%-------------------------------------------------------------------
%%% translate_sse/4 — provider Responses -> client Anthropic (2026-11-21)
%%%
%%% Reverse of the Phase-2 ->responses emitters. The upstream grammar
%%% is the provider's native Responses event stream. Captured live from
%%% dashscope (2026-11-21) it omits output_item.added/done for message
%%% and function_call items — text arrives as content_part.added +
%%% output_text.delta, and a tool call arrives only as
%%% function_call_arguments.delta/done (the name is carried by .done).
%%% The mapper therefore opens Anthropic blocks LAZILY on the first
%%% delta and buffers each tool call until arguments.done, so both the
%%% dashscope dialect and the standard OpenAI grammar work.
%%%
%%% Reasoning deltas pass through as thinking blocks (the chat-provider
%%% face maps anthropic thinking to reasoning_content and back, same
%%% convention). Usage lands on the terminal response object, merged by
%%% merge_tokens/3 and emitted by anthropic_pending_stop/1.
%%%-------------------------------------------------------------------

responses_to_anthropic(_Event, #sse_st{terminal_sent = true} = St) ->
    {ok, [], St};
responses_to_anthropic(#{type := <<"response.created">>, data := D}, St) when is_map(D) ->
    Resp = responses_response_map(D),
    St1 = St#sse_st{
        msg_id = first_defined(
            bin_or(maps:get(<<"id">>, Resp, undefined), undefined),
            St#sse_st.msg_id
        ),
        model = first_defined(
            bin_or(maps:get(<<"model">>, Resp, undefined), undefined),
            St#sse_st.model
        )
    },
    {ok, [], St1};
responses_to_anthropic(#{type := <<"response.in_progress">>}, St) ->
    {ok, [], St};
responses_to_anthropic(#{type := <<"response.output_item.added">>, data := D}, St) when
    is_map(D)
->
    responses_tool_added(D, responses_item_flags(D, St));
responses_to_anthropic(#{type := <<"response.output_item.done">>, data := D}, St) when
    is_map(D)
->
    responses_tool_done(D, St);
responses_to_anthropic(#{type := <<"response.content_part.added">>}, St) ->
    {ok, [], St};
responses_to_anthropic(#{type := <<"response.content_part.done">>}, St) ->
    {ok, [], St};
responses_to_anthropic(#{type := <<"response.output_text.delta">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"delta">>, D, undefined) of
        C when is_binary(C), C =/= <<>> -> responses_emit_text(C, St);
        _ -> {ok, [], St}
    end;
responses_to_anthropic(#{type := <<"response.output_text.done">>}, St) ->
    {ok, [], St};
responses_to_anthropic(#{type := <<"response.reasoning_text.delta">>, data := D}, St) when
    is_map(D)
->
    responses_emit_thinking(D, St);
responses_to_anthropic(#{type := <<"response.reasoning_summary_text.delta">>, data := D}, St) when
    is_map(D)
->
    responses_emit_thinking(D, St);
responses_to_anthropic(#{type := T}, St) when
    T =:= <<"response.reasoning_text.done">>;
    T =:= <<"response.reasoning_summary_text.done">>
->
    {ok, [], St};
responses_to_anthropic(#{type := <<"response.function_call_arguments.delta">>, data := D}, St) when
    is_map(D)
->
    responses_tool_fragment(D, St);
responses_to_anthropic(#{type := <<"response.function_call_arguments.done">>, data := D}, St) when
    is_map(D)
->
    responses_tool_complete(D, St);
responses_to_anthropic(#{type := <<"response.completed">>, data := D}, St) when is_map(D) ->
    responses_anthropic_terminal(D, <<"completed">>, St);
responses_to_anthropic(#{type := <<"response.incomplete">>, data := D}, St) when is_map(D) ->
    responses_anthropic_terminal(D, <<"incomplete">>, St);
responses_to_anthropic(#{type := T}, St) when
    T =:= <<"response.failed">>; T =:= <<"error">>
->
    {error, translate_unsupported, St};
responses_to_anthropic(#{type := <<"done">>}, St) ->
    %% No [DONE] on a Responses wire; tolerate a dialect that appends it.
    responses_anthropic_terminal(#{}, <<"completed">>, St);
responses_to_anthropic(#{type := <<"chunk">>, data := #{<<"type">> := T} = D}, St) when
    T =/= <<"chunk">>
->
    %% Event-line-less dialect: sse_events/2 labels these "chunk"; the
    %% inner type carries the real event name. A self-named "chunk"
    %% falls through to the fail-closed clause (no infinite recursion).
    responses_to_anthropic(#{type => T, data => D}, St);
responses_to_anthropic(#{type := <<"chunk">>}, St) ->
    %% An event-line-less frame with no inner type is uninterpretable;
    %% fail closed rather than silently dropping content.
    {error, translate_unsupported, St};
responses_to_anthropic(#{type := _}, St) ->
    {ok, [], St}.

responses_emit_text(C, St) ->
    {Start, St1} = anthropic_ensure_start(#{}, St),
    {Open, St2} = responses_open_block(text, St1),
    Delta = anthropic_frame(<<"content_block_delta">>, #{
        <<"index">> => St2#sse_st.block,
        <<"delta">> => #{<<"type">> => <<"text_delta">>, <<"text">> => C}
    }),
    {ok, Start ++ Open ++ [Delta], St2#sse_st{text_seen = true}}.

responses_emit_thinking(D, St) ->
    case maps:get(<<"delta">>, D, undefined) of
        C when is_binary(C), C =/= <<>> ->
            {Start, St1} = anthropic_ensure_start(#{}, St),
            {Open, St2} = responses_open_block(thinking, St1),
            Delta = anthropic_frame(<<"content_block_delta">>, #{
                <<"index">> => St2#sse_st.block,
                <<"delta">> => #{<<"type">> => <<"thinking_delta">>, <<"thinking">> => C}
            }),
            {ok, Start ++ Open ++ [Delta], St2#sse_st{reasoning_seen = true}};
        _ ->
            {ok, [], St}
    end.

responses_open_block(text, #sse_st{block_kind = text} = St) ->
    {[], St};
responses_open_block(thinking, #sse_st{block_kind = thinking} = St) ->
    {[], St};
responses_open_block(text, St) ->
    responses_open_block_new(text, #{<<"type">> => <<"text">>, <<"text">> => <<>>}, St);
responses_open_block(thinking, St) ->
    responses_open_block_new(
        thinking,
        #{<<"type">> => <<"thinking">>, <<"thinking">> => <<>>, <<"signature">> => <<>>},
        St
    ).

responses_open_block_new(Kind, Block, St) ->
    {Close, St1} = close_open_block(St),
    Idx = St1#sse_st.next_block,
    Start = anthropic_frame(<<"content_block_start">>, #{
        <<"index">> => Idx,
        <<"content_block">> => Block
    }),
    {Close ++ [Start], St1#sse_st{
        block = Idx, block_kind = Kind, next_block = Idx + 1
    }}.

%% output_item.added: only function_call carries state; reasoning and
%% message blocks open lazily on their first delta.
responses_tool_added(
    #{<<"item">> := #{<<"type">> := <<"function_call">>} = Item} = D, St
) ->
    case responses_tool_key(D, St) of
        undefined ->
            %% No output_index/item_id: concurrent calls would collapse
            %% onto one slot and emit garbled arguments. Fail closed.
            {error, translate_unsupported, St};
        Key ->
            case maps:get(Key, St#sse_st.tools, undefined) of
                #tool_acc{closed = true} ->
                    %% Replayed output_item.added for a call that
                    %% already went out: never re-create a pending
                    %% accumulator (the terminal guard would abort).
                    {ok, [], St};
                _ ->
                    case responses_tool_room(Key, St) of
                        true ->
                            Name = maps:get(<<"name">>, Item, undefined),
                            ItemId = bin_or(
                                maps:get(<<"id">>, Item, undefined), undefined
                            ),
                            {ok, [],
                                responses_tool_store(
                                    Key, responses_call_id(Item), Name, ItemId, St
                                )};
                        false ->
                            %% 4-tuple with cap_info(): the only
                            %% tool_args_cap shape translate_chunk/4
                            %% finishes (a bare 3-tuple is a case_clause
                            %% there). Shared with responses_pending/2.
                            {error, tool_args_cap,
                                cap_info(
                                    calls,
                                    map_size(St#sse_st.pending_tools) +
                                        map_size(St#sse_st.tools)
                                ),
                                St}
                    end
            end
    end;
responses_tool_added(_D, St) ->
    {ok, [], St}.

%% A new message/reasoning item starts a fresh dedupe window: its
%% output_item.done payload is only a duplicate if THIS item streamed
%% deltas. Stream-global flags would drop every item after the first
%% in a reduced dialect.
responses_item_flags(
    #{<<"item">> := #{<<"type">> := <<"message">>}}, St
) ->
    St#sse_st{text_seen = false};
responses_item_flags(
    #{<<"item">> := #{<<"type">> := <<"reasoning">>}}, St
) ->
    St#sse_st{reasoning_seen = false};
responses_item_flags(_, St) ->
    St.

%% A provider may send a non-map `response` (or null); every lookup
%% below expects a map and must degrade, not badmap the fold.
responses_response_map(D) ->
    case maps:get(<<"response">>, D, #{}) of
        R when is_map(R) -> R;
        _ -> #{}
    end.

%% output_item.done closes a message/reasoning block; a function_call
%% item carries the complete call on the standard grammar.
responses_tool_done(#{<<"item">> := #{<<"type">> := <<"function_call">>} = Item} = D, St) ->
    case responses_tool_key(D, St) of
        undefined ->
            {error, translate_unsupported, St};
        Key ->
            responses_tool_emit(
                Key,
                maps:get(<<"name">>, Item, undefined),
                maps:get(<<"arguments">>, Item, undefined),
                St
            )
    end;
responses_tool_done(#{<<"item">> := #{<<"type">> := <<"message">>} = Item}, St) ->
    {TextFrames, St1} = responses_done_text(Item, St),
    {Close, St2} = close_open_block(St1),
    {ok, TextFrames ++ Close, St2};
responses_tool_done(#{<<"item">> := #{<<"type">> := <<"reasoning">>} = Item}, St) ->
    {TextFrames, St1} = responses_done_reasoning(Item, St),
    {Close, St2} = close_open_block(St1),
    {ok, TextFrames ++ Close, St2};
responses_tool_done(_D, St) ->
    {ok, [], St}.

%% Reduced dialects may send NO output_text.delta and only the full
%% text on output_item.done; emit it then, but never duplicate a
%% delta-derived block.
responses_done_text(_Item, #sse_st{text_seen = true} = St) ->
    {[], St};
responses_done_text(Item, St) ->
    case responses_item_text(Item, <<"output_text">>, <<"content">>) of
        <<>> ->
            {[], St};
        Text ->
            {ok, Frames, St1} = responses_emit_text(Text, St),
            {Frames, St1}
    end.

responses_done_reasoning(_Item, #sse_st{reasoning_seen = true} = St) ->
    {[], St};
responses_done_reasoning(Item, St) ->
    Text =
        case responses_item_text(Item, <<"summary_text">>, <<"summary">>) of
            <<>> -> responses_item_text(Item, <<"reasoning_text">>, <<"content">>);
            Summary -> Summary
        end,
    case Text of
        <<>> ->
            {[], St};
        _ ->
            {ok, Frames, St1} = responses_emit_thinking(#{<<"delta">> => Text}, St),
            {Frames, St1}
    end.

responses_item_text(Item, PartType, Field) ->
    case maps:get(Field, Item, undefined) of
        Parts when is_list(Parts) ->
            iolist_to_binary([
                T
             || #{<<"type">> := Ty, <<"text">> := T} <- Parts,
                Ty =:= PartType,
                is_binary(T)
            ]);
        _ ->
            <<>>
    end.

responses_tool_fragment(D, St) ->
    case maps:get(<<"delta">>, D, undefined) of
        F when is_binary(F), F =/= <<>> ->
            case responses_tool_key(D, St) of
                undefined ->
                    {error, translate_unsupported, St};
                Key ->
                    case maps:get(Key, St#sse_st.tools, undefined) of
                        #tool_acc{closed = true} ->
                            %% A late/replayed fragment for a call that
                            %% already went out: drop it rather than
                            %% resurrect a pending accumulator (which
                            %% would fail the terminal half-call guard).
                            {ok, [], St};
                        _ ->
                            ItemId = maps:get(<<"item_id">>, D, undefined),
                            responses_tool_fragment_pending(Key, F, ItemId, St)
                    end
            end;
        _ ->
            {ok, [], St}
    end.

responses_tool_fragment_pending(Key, F, ItemId, St) ->
    case responses_pending(Key, St) of
        {error, _, _, _} = Err ->
            Err;
        {TA, St1} when is_record(TA, tool_acc) ->
            TA0 = TA#tool_acc{
                item_id = first_defined(ItemId, TA#tool_acc.item_id)
            },
            %% Same ceilings as every other tool path — the hot tool_cap/1
            %% settings, not the compile-time defaults — and the same 4-tuple
            %% cap trip the chat->anthropic direction returns: that is the
            %% only tool_args_cap shape janus_http_proxy:translate_chunk/4
            %% finishes (a bare 3-tuple would be a case_clause there).
            PerCall = TA0#tool_acc.args_bytes + byte_size(F),
            Total = St1#sse_st.total_args + byte_size(F),
            case PerCall > tool_cap(per_call) orelse Total > tool_cap(total) of
                true ->
                    {error, tool_args_cap, args_cap_info(PerCall, Total), St1};
                false ->
                    TA1 = TA0#tool_acc{
                        args = [F | TA0#tool_acc.args],
                        args_bytes = PerCall
                    },
                    {ok, [], St1#sse_st{
                        pending_tools = (St1#sse_st.pending_tools)#{Key => TA1},
                        total_args = Total
                    }}
            end
    end.

responses_tool_complete(D, St) ->
    case responses_tool_key(D, St) of
        undefined ->
            {error, translate_unsupported, St};
        Key ->
            responses_tool_emit(
                Key,
                maps:get(<<"name">>, D, undefined),
                maps:get(<<"arguments">>, D, undefined),
                St
            )
    end.

%% Emit one Anthropic tool_use block (start + one input_json_delta +
%% stop). Called from arguments.done and output_item.done; the `tools`
%% closed flag makes the second call a no-op.
responses_tool_emit(Key, Name0, Args0, St) ->
    case maps:get(Key, St#sse_st.tools, undefined) of
        #tool_acc{closed = true} ->
            {ok, [], St};
        _ ->
            case responses_pending(Key, St) of
                {error, _, _, _} = Err -> Err;
                {TA, St1} -> responses_tool_emit_acc(Key, Name0, Args0, TA, St1)
            end
    end.

responses_tool_emit_acc(Key, Name0, Args0, TA, St1) ->
    Name = first_defined(Name0, TA#tool_acc.name),
    Args = responses_tool_args(Args0, TA),
    Added =
        case is_binary(Args0) andalso Args0 =/= <<>> of
            true -> max(0, byte_size(Args0) - TA#tool_acc.args_bytes);
            false -> 0
        end,
    Total = St1#sse_st.total_args + Added,
    %% Cheap size caps BEFORE the JSON decode: a single SSE
    %% event may carry up to 1MiB of provider arguments.
    case
        is_binary(Name) andalso Name =/= <<>> andalso
            byte_size(Args) =< ?TOOL_ARGS_PER_CALL_CAP andalso
            Total =< ?TOOL_ARGS_TOTAL_CAP andalso
            valid_tool_args(Args)
    of
        false ->
            {error, translate_unsupported, St1};
        true ->
            {Start, St2} = anthropic_ensure_start(#{}, St1),
            {Close, St3} = close_open_block(St2),
            Idx = St3#sse_st.next_block,
            CallId = bin_or(
                first_defined(TA#tool_acc.id, undefined), tool_synthetic_id()
            ),
            BlockStart = anthropic_frame(<<"content_block_start">>, #{
                <<"index">> => Idx,
                <<"content_block">> => #{
                    <<"type">> => <<"tool_use">>,
                    <<"id">> => CallId,
                    <<"name">> => Name,
                    <<"input">> => #{}
                }
            }),
            Delta = anthropic_frame(<<"content_block_delta">>, #{
                <<"index">> => Idx,
                <<"delta">> => #{
                    <<"type">> => <<"input_json_delta">>,
                    <<"partial_json">> => Args
                }
            }),
            Stop = anthropic_frame(<<"content_block_stop">>, #{<<"index">> => Idx}),
            TA1 = TA#tool_acc{
                id = CallId,
                name = Name,
                closed = true,
                block = Idx,
                args = [],
                %% Closed accumulators always reset the pair
                %% (args = [], args_bytes = 0); Added above
                %% already counted these bytes.
                args_bytes = 0
            },
            St4 = St3#sse_st{
                next_block = Idx + 1,
                total_args = Total,
                tools = (St3#sse_st.tools)#{Key => TA1},
                pending_tools = maps:remove(Key, St3#sse_st.pending_tools)
            },
            {ok, Start ++ Close ++ [BlockStart, Delta, Stop], St4}
    end.

%% A call with no buffered fragments and no authoritative arguments is
%% still a call with EMPTY input: Anthropic's tool_use input is an
%% object, and clients reconstruct it from the partial_json text.
responses_tool_args(Args0, #tool_acc{}) when is_binary(Args0), Args0 =/= <<>> ->
    Args0;
responses_tool_args(_, #tool_acc{args = Rev}) when Rev =/= [] ->
    iolist_to_binary(lists:reverse(Rev));
responses_tool_args(_, _) ->
    <<"{}">>.

%% Anthropic tool_use.input must be a JSON OBJECT; a provider that
%% streamed [] / null / a scalar is not a complete call and must fail
%% closed (same rule as tool_args_complete/1).
valid_tool_args(Bin) when is_binary(Bin) ->
    case thoas:decode(Bin) of
        {ok, Map} when is_map(Map) -> true;
        _ -> false
    end;
valid_tool_args(_) ->
    false.

%% Resolve a call's accumulator key from either identifier. Events in
%% one dialect may not carry the same fields on every frame, so the
%% lookup prefers an ALREADY-KNOWN call (matched by output_index or
%% item_id) and fails closed when the two identifiers point at
%% different in-flight calls. This prevents one call from splitting
%% into two accumulators (duplicate tool_use or a half-call abort).
responses_tool_key(D, St) ->
    OI = maps:get(<<"output_index">>, D, undefined),
    ItemId = maps:get(<<"item_id">>, D, undefined),
    HasOI = is_integer(OI),
    HasItem = is_binary(ItemId) andalso ItemId =/= <<>>,
    ByItem =
        case HasItem of
            true -> responses_find_tool(ItemId, St);
            false -> none
        end,
    case {HasOI, HasItem, ByItem} of
        {true, true, {ok, Key}} ->
            case responses_key_exists(OI, St) andalso Key =/= OI of
                true -> undefined;
                false -> Key
            end;
        {true, true, none} ->
            OI;
        {true, false, _} ->
            OI;
        {false, true, {ok, Key}} ->
            Key;
        {false, true, none} ->
            %% The done frame is the first one to carry an item_id
            %% while buffered call(s) exist (their fragments carried
            %% only output_index): the link is genuinely ambiguous.
            %% Fail closed rather than emit a spurious empty call or
            %% attach this payload to the wrong accumulator.
            case map_size(St#sse_st.pending_tools) of
                0 -> ItemId;
                _ -> undefined
            end;
        {false, false, _} ->
            undefined
    end.

responses_key_exists(Key, St) ->
    maps:is_key(Key, St#sse_st.pending_tools) orelse
        maps:is_key(Key, St#sse_st.tools).

responses_find_tool(ItemId, St) ->
    case find_tool_in(maps:to_list(St#sse_st.pending_tools), ItemId) of
        {ok, _} = Ok -> Ok;
        none -> find_tool_in(maps:to_list(St#sse_st.tools), ItemId)
    end.

find_tool_in([], _ItemId) ->
    none;
find_tool_in([{Key, #tool_acc{item_id = I, id = C}} | _Rest], ItemId) when
    I =:= ItemId; C =:= ItemId
->
    {ok, Key};
find_tool_in([_ | Rest], ItemId) ->
    find_tool_in(Rest, ItemId).

responses_call_id(Item) ->
    case maps:get(<<"call_id">>, Item, undefined) of
        C when is_binary(C), C =/= <<>> -> C;
        _ -> bin_or(maps:get(<<"id">>, Item, undefined), undefined)
    end.

responses_tool_room(Key, St) ->
    maps:is_key(Key, St#sse_st.pending_tools) orelse
        maps:is_key(Key, St#sse_st.tools) orelse
        map_size(St#sse_st.pending_tools) + map_size(St#sse_st.tools) <
            tool_cap(calls).

responses_tool_store(Key, CallId, Name, ItemId, St) ->
    case maps:get(Key, St#sse_st.pending_tools, undefined) of
        undefined ->
            St#sse_st{pending_tools = (St#sse_st.pending_tools)#{Key => #tool_acc{
                id = CallId, name = Name, item_id = ItemId
            }}};
        TA ->
            TA1 = TA#tool_acc{
                id = first_defined(CallId, TA#tool_acc.id),
                name = first_defined(Name, TA#tool_acc.name),
                item_id = first_defined(ItemId, TA#tool_acc.item_id)
            },
            St#sse_st{pending_tools = (St#sse_st.pending_tools)#{Key => TA1}}
    end.

responses_pending(Key, St) ->
    case maps:get(Key, St#sse_st.pending_tools, undefined) of
        undefined ->
            case responses_tool_room(Key, St) of
                true -> {#tool_acc{}, St};
                %% 4-tuple cap trip with cap_info(), the shape the proxy's
                %% translate_chunk finishes; `calls` is the ceiling here.
                false ->
                    {error, tool_args_cap,
                        cap_info(
                            calls,
                            map_size(St#sse_st.pending_tools) + map_size(St#sse_st.tools)
                        ),
                        St}
            end;
        TA ->
            {TA, St}
    end.

responses_anthropic_terminal(D, Kind, St) ->
    Resp = responses_response_map(D),
    Usage0 = maps:get(<<"usage">>, Resp, #{}),
    Usage =
        case is_map(Usage0) of
            true -> Usage0;
            _ -> #{}
        end,
    In = int_or_undef(maps:get(<<"input_tokens">>, Usage, undefined)),
    Out = int_or_undef(maps:get(<<"output_tokens">>, Usage, undefined)),
    St1 = merge_tokens(St, In, Out),
    case map_size(St1#sse_st.pending_tools) of
        0 ->
            Stop = responses_anthropic_stop(Kind, Resp, St1),
            St2 = St1#sse_st{finish_sent = true, stop_reason = Stop},
            {Frames, St3} = finalize_anthropic_normal(St2),
            {ok, Frames, St3#sse_st{terminal_sent = true}};
        _ ->
            %% The provider terminated with buffered tool arguments that
            %% never got a .done: a half call must never be emitted.
            {error, translate_unsupported, St1}
    end.

responses_anthropic_stop(<<"incomplete">>, Resp, _St) ->
    case maps:get(<<"incomplete_details">>, Resp, #{}) of
        #{<<"reason">> := <<"content_filter">>} -> <<"refusal">>;
        _ -> <<"max_tokens">>
    end;
responses_anthropic_stop(_, _Resp, St) ->
    case map_size(St#sse_st.tools) of
        0 -> <<"end_turn">>;
        _ -> <<"tool_use">>
    end.

%%%-------------------------------------------------------------------
%%% Responses-provider streaming -> Chat client (2026-12-03): the last
%%% empty cell of the protocol matrix. A model served only on the
%%% Responses face used to be a pre-flight 400 for chat clients; its
%%% stream is now re-framed as chat.completion.chunk. Tool calls go out
%%% ONCE at arguments.done / output_item.done, because the DashScope
%%% dialect may never carry the name on the way in — a nameless
%%% tool_call is unusable client-side, so a name that never arrives
%%% fails closed instead of guessing. The accumulator helpers, caps and
%%% the half-call terminal guard are shared with the anthropic mapper.
%%%-------------------------------------------------------------------

responses_to_chat(_Event, #sse_st{terminal_sent = true} = St) ->
    {ok, [], St};
responses_to_chat(#{type := <<"response.created">>, data := D}, St) when is_map(D) ->
    Resp = responses_response_map(D),
    Id = bin_or(maps:get(<<"id">>, Resp, undefined), chat_synthetic_id()),
    Model = bin_or(maps:get(<<"model">>, Resp, undefined), <<"unknown">>),
    Created = created_now(St),
    Chunk = #{
        <<"id">> => Id,
        <<"object">> => <<"chat.completion.chunk">>,
        <<"created">> => Created,
        <<"model">> => Model,
        <<"choices">> => [
            #{<<"index">> => 0, <<"delta">> => #{<<"role">> => <<"assistant">>}}
        ]
    },
    {ok, [chat_frame(Chunk)], St#sse_st{
        role_sent = true, msg_id = Id, model = Model, created = Created
    }};
responses_to_chat(#{type := <<"response.in_progress">>}, St) ->
    {ok, [], St};
responses_to_chat(#{type := <<"response.output_item.added">>, data := D}, St) when
    is_map(D)
->
    %% Reset the per-item dedupe window, exactly like the anthropic
    %% mapper: a second message item's output_item.done is only a
    %% duplicate if THIS item streamed deltas.
    responses_tool_added(D, responses_item_flags(D, St));
responses_to_chat(#{type := <<"response.output_item.done">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"item">>, D, #{}) of
        #{<<"type">> := <<"function_call">>} = Item ->
            case responses_tool_key(D, St) of
                undefined ->
                    {error, translate_unsupported, St};
                Key ->
                    responses_chat_tool_emit(
                        Key,
                        maps:get(<<"name">>, Item, undefined),
                        maps:get(<<"arguments">>, Item, undefined),
                        St
                    )
            end;
        #{<<"type">> := <<"message">>} = Item ->
            %% A reduced dialect may deliver the whole message only here,
            %% with no deltas: recover the text unless it already streamed.
            responses_chat_done_text(Item, St);
        #{<<"type">> := <<"reasoning">>} = Item ->
            responses_chat_done_reasoning(Item, St);
        _ ->
            {ok, [], St}
    end;
responses_to_chat(#{type := <<"response.content_part.added">>}, St) ->
    {ok, [], St};
responses_to_chat(#{type := <<"response.content_part.done">>}, St) ->
    {ok, [], St};
responses_to_chat(#{type := <<"response.output_text.delta">>, data := D}, St) when
    is_map(D)
->
    case maps:get(<<"delta">>, D, undefined) of
        C when is_binary(C), C =/= <<>> -> responses_chat_text(C, St);
        _ ->
            {ok, [], St}
    end;
responses_to_chat(#{type := <<"response.output_text.done">>}, St) ->
    {ok, [], St};
responses_to_chat(#{type := <<"response.reasoning_text.delta">>, data := D}, St) when
    is_map(D)
->
    responses_chat_thinking(D, St);
responses_to_chat(#{type := <<"response.reasoning_summary_text.delta">>, data := D}, St) when
    is_map(D)
->
    responses_chat_thinking(D, St);
responses_to_chat(#{type := T}, St) when
    T =:= <<"response.reasoning_text.done">>;
    T =:= <<"response.reasoning_summary_text.done">>
->
    {ok, [], St};
responses_to_chat(#{type := <<"response.function_call_arguments.delta">>, data := D}, St) when
    is_map(D)
->
    %% Buffer only: the header cannot go out before the name is known.
    responses_tool_fragment(D, St);
responses_to_chat(#{type := <<"response.function_call_arguments.done">>, data := D}, St) when
    is_map(D)
->
    case responses_tool_key(D, St) of
        undefined ->
            {error, translate_unsupported, St};
        Key ->
            responses_chat_tool_emit(
                Key,
                maps:get(<<"name">>, D, undefined),
                maps:get(<<"arguments">>, D, undefined),
                St
            )
    end;
responses_to_chat(#{type := <<"response.completed">>, data := D}, St) when is_map(D) ->
    responses_chat_terminal(D, <<"completed">>, St);
responses_to_chat(#{type := <<"response.incomplete">>, data := D}, St) when is_map(D) ->
    responses_chat_terminal(D, <<"incomplete">>, St);
responses_to_chat(#{type := T}, St) when
    T =:= <<"response.failed">>; T =:= <<"error">>
->
    %% The caller surfaces the upstream error object; no chat terminator
    %% may follow a failure.
    {error, translate_unsupported, St};
responses_to_chat(#{type := <<"done">>}, St) ->
    %% No [DONE] on a Responses wire; tolerate a dialect that appends it.
    responses_chat_terminal(#{}, <<"completed">>, St);
responses_to_chat(#{type := <<"chunk">>, data := #{<<"type">> := T}}, St) when
    T =:= <<"chunk">>
->
    %% A self-named "chunk" would recurse forever; fail closed.
    {error, translate_unsupported, St};
responses_to_chat(#{type := <<"chunk">>, data := #{<<"type">> := T} = D}, St) ->
    %% Event-line-less dialect: sse_events/2 labels these "chunk"; the
    %% inner type carries the real event name.
    responses_to_chat(#{type => T, data => D}, St);
responses_to_chat(#{type := _}, St) ->
    {ok, [], St}.

responses_chat_thinking(D, St) ->
    case maps:get(<<"delta">>, D, undefined) of
        C when is_binary(C), C =/= <<>> ->
            {Role, St1} = chat_ensure_role(St),
            case emit_chat_first_delta(<<"reasoning_content">>, C, St1) of
                {ok, Frames, St2} -> {ok, Role ++ Frames, St2#sse_st{reasoning_seen = true}};
                Other -> Other
            end;
        _ ->
            {ok, [], St}
    end.

responses_chat_text(C, St) ->
    {Role, St1} = chat_ensure_role(St),
    case emit_chat_first_delta(<<"content">>, C, St1) of
        {ok, Frames, St2} -> {ok, Role ++ Frames, St2#sse_st{text_seen = true}};
        Other -> Other
    end.

%% Reduced dialect: the message/reasoning item arrives whole at
%% output_item.done with no deltas. Recover it once; a second delivery
%% (or one after deltas) is a no-op, mirroring the anthropic mapper.
responses_chat_done_text(_Item, #sse_st{text_seen = true} = St) ->
    {ok, [], St};
responses_chat_done_text(Item, St) ->
    case responses_item_text(Item, <<"output_text">>, <<"content">>) of
        <<>> -> {ok, [], St};
        Text -> responses_chat_text(Text, St)
    end.

responses_chat_done_reasoning(_Item, #sse_st{reasoning_seen = true} = St) ->
    {ok, [], St};
responses_chat_done_reasoning(Item, St) ->
    Text =
        case responses_item_text(Item, <<"summary_text">>, <<"summary">>) of
            <<>> -> responses_item_text(Item, <<"reasoning_text">>, <<"content">>);
            Summary -> Summary
        end,
    case Text of
        <<>> -> {ok, [], St};
        _ -> responses_chat_thinking(#{<<"delta">> => Text}, St)
    end.

%% A dialect that omits response.created still owes the chat client its
%% role delta before the first content/reasoning/tool frame.
chat_ensure_role(#sse_st{role_sent = true} = St) ->
    {[], St};
chat_ensure_role(St) ->
    %% The synthesized id/created/model must be STORED, not just used:
    %% every later chunk reads them from the state, and a regenerated id
    %% per chunk would make one stream look like many.
    Id = bin_or(St#sse_st.msg_id, chat_synthetic_id()),
    Created = created_now(St),
    Model = bin_or(St#sse_st.model, <<"unknown">>),
    Chunk = #{
        <<"id">> => Id,
        <<"object">> => <<"chat.completion.chunk">>,
        <<"created">> => Created,
        <<"model">> => Model,
        <<"choices">> => [
            #{<<"index">> => 0, <<"delta">> => #{<<"role">> => <<"assistant">>}}
        ]
    },
    {[chat_frame(Chunk)], St#sse_st{
        role_sent = true, msg_id = Id, created = Created, model = Model
    }}.

%% One complete chat tool_call chunk. Emitted at arguments.done and
%% again at output_item.done in some dialects; the closed flag makes the
%% second call a no-op. The chat index is the per-stream tool ORDINAL
%% (tool_seq), never the provider's output_index (C5: separate index
%% spaces), and the name must be known — a nameless call is refused.
responses_chat_tool_emit(Key, Name0, Args0, St) ->
    case maps:get(Key, St#sse_st.tools, undefined) of
        #tool_acc{closed = true} ->
            {ok, [], St};
        _ ->
            case responses_pending(Key, St) of
                {error, _, _, _} = Err ->
                    Err;
                {TA, St1} ->
                    Name = first_defined(Name0, TA#tool_acc.name),
                    Args = responses_tool_args(Args0, TA),
                    Added =
                        case is_binary(Args0) andalso Args0 =/= <<>> of
                            true -> max(0, byte_size(Args0) - TA#tool_acc.args_bytes);
                            false -> 0
                        end,
                    Total = St1#sse_st.total_args + Added,
                    case
                        is_binary(Name) andalso
                            Name =/= <<>> andalso
                            byte_size(Args) =< tool_cap(per_call) andalso
                            Total =< tool_cap(total) andalso
                            valid_tool_args(Args)
                    of
                        false ->
                            {error, translate_unsupported, St1};
                        true ->
                            ChatIdx = St1#sse_st.tool_seq,
                            Id = bin_or(
                                first_defined(TA#tool_acc.id, undefined), tool_synthetic_id()
                            ),
                            Entry = #{
                                <<"index">> => ChatIdx,
                                <<"id">> => Id,
                                <<"type">> => <<"function">>,
                                <<"function">> => #{
                                    <<"name">> => Name,
                                    <<"arguments">> => Args
                                }
                            },
                            TA1 = TA#tool_acc{
                                id = Id,
                                name = Name,
                                closed = true,
                                chat_index = ChatIdx,
                                args = [],
                                args_bytes = 0
                            },
                            St2 = St1#sse_st{
                                tools = (St1#sse_st.tools)#{Key => TA1},
                                pending_tools = maps:remove(Key, St1#sse_st.pending_tools),
                                tool_seq = ChatIdx + 1,
                                total_args = Total
                            },
                            {Role, St3} = chat_ensure_role(St2),
                            {ok, Role ++ [chat_tool_call_frame(Entry, St3)], St3}
                    end
            end
    end.

responses_chat_terminal(D, Kind, St) ->
    Resp = responses_response_map(D),
    Usage0 = maps:get(<<"usage">>, Resp, #{}),
    Usage =
        case is_map(Usage0) of
            true -> Usage0;
            _ -> #{}
        end,
    St1 = merge_tokens(
        St,
        int_or_undef(maps:get(<<"input_tokens">>, Usage, undefined)),
        int_or_undef(maps:get(<<"output_tokens">>, Usage, undefined))
    ),
    case map_size(St1#sse_st.pending_tools) of
        0 ->
            FR = responses_chat_stop(Kind, Resp, St1),
            Finish = #{
                <<"id">> => bin_or(St1#sse_st.msg_id, chat_synthetic_id()),
                <<"object">> => <<"chat.completion.chunk">>,
                <<"created">> => created_now(St1),
                <<"model">> => bin_or(St1#sse_st.model, <<"unknown">>),
                <<"choices">> => [
                    #{<<"index">> => 0, <<"delta">> => #{}, <<"finish_reason">> => FR}
                ]
            },
            {UsageFrames, St2} = chat_pending_usage(St1),
            {ok, [chat_frame(Finish)] ++ UsageFrames ++ [<<"data: [DONE]\n\n">>],
                St2#sse_st{finish_sent = true, finish_reason = FR, terminal_sent = true}};
        _ ->
            %% Terminated with buffered arguments that never got a .done:
            %% a half call must never be emitted.
            {error, translate_unsupported, St1}
    end.

responses_chat_stop(_, _Resp, #sse_st{tool_seq = N}) when N > 0 ->
    <<"tool_calls">>;
responses_chat_stop(<<"incomplete">>, Resp, _St) ->
    case maps:get(<<"incomplete_details">>, Resp, #{}) of
        #{<<"reason">> := <<"max_output_tokens">>} -> <<"length">>;
        #{<<"reason">> := <<"content_filter">>} -> <<"content_filter">>;
        _ -> <<"stop">>
    end;
responses_chat_stop(_, _Resp, _St) ->
    <<"stop">>.

%%%-------------------------------------------------------------------
%%% finalize_sse/3 — exactly one terminator
%%%-------------------------------------------------------------------

%% `limit` is a distinct kind, not sugar for `upstream`: a tripped accumulator
%% ceiling is one of OUR configured caps, so it must be reported as a limit
%% (see error_type/1) rather than as a server fault.
-spec finalize_sse(
    atom(),
    normal | disconnect | {error, invalid_request | upstream | limit, binary()},
    #sse_st{}
) ->
    {ok, [iodata()], #sse_st{}}.
finalize_sse(_ClientProto, _Reason, #sse_st{terminal_sent = true} = St) ->
    {ok, [], St};
finalize_sse(_ClientProto, disconnect, St) ->
    %% Frames are discarded — the socket cannot receive them.
    {ok, [], St#sse_st{terminal_sent = true}};
finalize_sse(openai_chat, normal, #sse_st{pending_tools = Pending} = St) when Pending =/= #{} ->
    %% EOF with tool arguments that never got a .done (a responses
    %% provider cut mid-call): the finish chunk must not follow a half
    %% call, exactly like the open_tool case below.
    finalize_sse(openai_chat, {error, upstream, <<"stream ended inside a tool call">>}, St);
finalize_sse(openai_chat, normal, #sse_st{open_tool = Open} = St) when Open =/= undefined ->
    %% EOF inside a tool call (upstream cut): fragments may already be
    %% out; the finish chunk must NOT follow a truncated call (C5) —
    %% the C2 error event replaces the terminator instead.
    finalize_sse(openai_chat, {error, upstream, <<"stream ended inside a tool call">>}, St);
finalize_sse(openai_chat, normal, St) ->
    {FinishFrames, St1} =
        case St#sse_st.finish_sent of
            true ->
                {[], St};
            false ->
                %% EOF without a terminal event: the finish reason must
                %% still reflect what streamed — a call that already went
                %% out ends in tool_calls, never a bare stop (the client
                %% would not execute it).
                FR =
                    case St#sse_st.tool_seq of
                        N when N > 0 -> <<"tool_calls">>;
                        _ -> <<"stop">>
                    end,
                Chunk = #{
                    <<"id">> => bin_or(St#sse_st.msg_id, chat_synthetic_id()),
                    <<"object">> => <<"chat.completion.chunk">>,
                    <<"created">> => created_now(St),
                    <<"model">> => bin_or(St#sse_st.model, <<"unknown">>),
                    <<"choices">> => [
                        #{<<"index">> => 0, <<"delta">> => #{}, <<"finish_reason">> => FR}
                    ]
                },
                {[chat_frame(Chunk)], St#sse_st{finish_sent = true, finish_reason = FR}}
        end,
    {UsageFrames, St2} = chat_pending_usage(St1),
    {ok, FinishFrames ++ UsageFrames ++ [<<"data: [DONE]\n\n">>], St2#sse_st{terminal_sent = true}};
finalize_sse(anthropic_messages, normal, #sse_st{open_tool = Open} = St) when Open =/= undefined ->
    %% EOF inside a tool call: the ONE decode at close decides —
    %% complete args close normally, truncated args take the C2 error
    %% path (a half-open block is closed by the error event itself).
    case chat_close_open_tool(St) of
        {error, _, _} ->
            finalize_sse(
                anthropic_messages, {error, upstream, <<"truncated tool arguments">>}, St
            );
        {ToolFrames, St1} ->
            {Frames, St2} = finalize_anthropic_normal(anthropic_tool_stop(St1)),
            {ok, ToolFrames ++ Frames, St2#sse_st{terminal_sent = true}}
    end;
finalize_sse(anthropic_messages, normal, #sse_st{pending_tools = P} = St) when
    map_size(P) > 0
->
    %% Provider-Responses -> Anthropic: an EOF with buffered tool
    %% arguments never received their .done — emitting the half call
    %% would hand the client a truncated tool_use.
    finalize_sse(
        anthropic_messages, {error, upstream, <<"stream ended inside a tool call">>}, St
    );
finalize_sse(anthropic_messages, normal, St) ->
    {Frames, St2} = finalize_anthropic_normal(anthropic_tool_stop(St)),
    {ok, Frames, St2#sse_st{terminal_sent = true}};
finalize_sse(openai_responses, normal, #sse_st{open_tool = Open} = St) when Open =/= undefined ->
    %% EOF inside a tool call: the ONE decode at close decides —
    %% complete args close the item normally, truncated args take the
    %% C2 error path (output_item.done must never follow a truncated
    %% call, C5).
    case resp_close_tool(St) of
        {error, _, _} ->
            finalize_sse(
                openai_responses, {error, upstream, <<"truncated tool arguments">>}, St
            );
        {ToolFrames, St1} ->
            {Frames, St2} = responses_finish_tail(St1),
            {ok, ToolFrames ++ Frames, St2#sse_st{terminal_sent = true}}
    end;
finalize_sse(openai_responses, normal, St) ->
    {Frames, St1} = responses_finish_tail(St),
    {ok, Frames, St1#sse_st{terminal_sent = true}};
finalize_sse(openai_chat, {error, Kind, Msg}, St) ->
    Err = chat_frame(#{
        <<"error">> => #{<<"message">> => trunc_200(Msg), <<"type">> => error_type(Kind)}
    }),
    {ok, [Err, <<"data: [DONE]\n\n">>], St#sse_st{terminal_sent = true}};
finalize_sse(anthropic_messages, {error, Kind, Msg}, St) ->
    Err = anthropic_frame(
        <<"error">>,
        #{
            <<"type">> => <<"error">>,
            <<"error">> => #{<<"type">> => error_type(Kind), <<"message">> => trunc_200(Msg)}
        }
    ),
    StopFrame = anthropic_frame(<<"message_stop">>, #{<<"type">> => <<"message_stop">>}),
    {ok, [Err, StopFrame], St#sse_st{terminal_sent = true}};
finalize_sse(openai_responses, {error, Kind, Msg}, St) ->
    %% C2: a failure before any content frame still flushes the OPENING
    %% skeleton (responses SDKs require response.created), then
    %% response.failed ALONE — no completed may follow a failure, and
    %% usage never rides the failure wire (usage row only).
    {Created, St1} = resp_ensure_created(St),
    Failed = responses_frame(
        <<"response.failed">>,
        #{
            <<"type">> => <<"response.failed">>,
            <<"response">> => #{
                <<"id">> => resp_id_of(St1),
                <<"object">> => <<"response">>,
                <<"status">> => <<"failed">>,
                <<"error">> => #{
                    <<"type">> => error_type(Kind),
                    <<"code">> => error_type(Kind),
                    <<"message">> => trunc_200(Msg)
                }
            }
        }
    ),
    {ok, Created ++ [Failed], St1#sse_st{terminal_sent = true}}.

%% A stream that already emitted tool_use blocks and then EOFs without
%% a finish must still report tool_use — the client only executes
%% tools when stop_reason says so. An explicit upstream finish
%% (finish_sent) stays authoritative. Applied on BOTH anthropic EOF
%% paths: the open_tool close path and the plain path.
anthropic_tool_stop(St) ->
    case {St#sse_st.finish_sent, map_size(St#sse_st.tools)} of
        {false, N} when N > 0 ->
            St#sse_st{finish_sent = true, stop_reason = <<"tool_use">>};
        _ ->
            St
    end.

%% The anthropic normal-EOF tail: start (if never sent), a zero-content
%% block for an empty face, close, delayed message_delta, message_stop.
finalize_anthropic_normal(St) ->
    {StartIfMissing, St0} = anthropic_ensure_start(#{}, St),
    {ZeroFrames, St1} =
        case St0#sse_st.next_block of
            0 ->
                Start = anthropic_frame(
                    <<"content_block_start">>,
                    #{<<"index">> => 0, <<"content_block">> => #{<<"type">> => <<"text">>, <<"text">> => <<>>}}
                ),
                Stop = anthropic_frame(<<"content_block_stop">>, #{<<"index">> => 0}),
                {[Start, Stop], St0#sse_st{next_block = 1}};
            _ ->
                {[], St0}
        end,
    {CloseFrames, St2} = close_open_block(St1),
    {DeltaFrames, St3} = anthropic_pending_stop(St2),
    StopFrame = anthropic_frame(<<"message_stop">>, #{<<"type">> => <<"message_stop">>}),
    {StartIfMissing ++ ZeroFrames ++ CloseFrames ++ DeltaFrames ++ [StopFrame], St3}.

%% Kind -> the client-visible `type`/`code`. The default is the generic
%% `api_error`, which clients treat as a server fault; a tripped accumulator
%% ceiling is neither a server fault nor an upstream failure but a configured
%% LIMIT, so it gets its own name. Without that, `tool call accumulator cap
%% exceeded` arrived as `api_error: ...` and was indistinguishable from a
%% stalled stream — and unretryable where a limit is simply a signal to
%% reshape the work.
error_type(invalid_request) -> <<"invalid_request_error">>;
error_type(limit) -> <<"limit_error">>;
error_type(_) -> <<"api_error">>.

%% Stop reason for the delayed message_delta: the mapped value when
%% present, else derived from the raw finish_reason, else end_turn.
stop_reason_of(#sse_st{stop_reason = SR}) when is_binary(SR), SR =/= <<>> ->
    SR;
stop_reason_of(#sse_st{finish_reason = FR}) when is_binary(FR), FR =/= <<>> ->
    anthropic_stop_reason(FR);
stop_reason_of(_) ->
    <<"end_turn">>.
