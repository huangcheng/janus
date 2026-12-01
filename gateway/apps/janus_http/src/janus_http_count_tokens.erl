%%%-------------------------------------------------------------------
%%% @doc Anthropic Messages count_tokens endpoint.
%%%
%%% POST /v1/messages/count_tokens — local-only estimate: providers
%%% expose no standard count_tokens upstream, so the input is measured
%%% with janus_protocol_translate's token heuristic (the same stand-in
%%% usage synthesis already trusts). Quota admission runs normally for
%%% the request slot (RPM + existing TPM/daily ceilings — the only
%%% throttle on an authenticated counting walk); there is no token
%%% charge because there is no completion. Auth and the body cap ride
%%% the shared preamble.
%%%
%%% Response is the Anthropic shape `{"input_tokens": N}`. Errors use
%%% the Messages face envelope. No usage row, no upstream call, no
%%% provider/LB interaction.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_http_count_tokens).
-behaviour(cowboy_handler).

-export([init/2]).

%% A full 200k-token context is well under 32 MiB of JSON; larger
%% bodies are counting DoS surface, not real requests.
-define(MAX_BODY, 32 * 1024 * 1024).

init(Req0, State) ->
    case cowboy_req:method(Req0) of
        <<"POST">> ->
            count_tokens(Req0, State);
        _ ->
            method_not_allowed(Req0, State)
    end.

%% The 405 branch bypasses the preamble (no body read / auth / quota),
%% but it still echoes the correlation headers every other reply
%% carries.
method_not_allowed(Req0, State) ->
    ReqId = janus_request_id:resolve(cowboy_req:header(<<"x-request-id">>, Req0)),
    Trace = janus_trace:ensure(cowboy_req:header(<<"traceparent">>, Req0)),
    Req1 = cowboy_req:set_resp_header(
        <<"x-trace-id">>,
        janus_trace:trace_id(Trace),
        cowboy_req:set_resp_header(<<"x-request-id">>, ReqId, Req0)
    ),
    Req2 = cowboy_req:set_resp_header(<<"allow">>, <<"POST">>, Req1),
    reply_error_body(
        405,
        <<"invalid_request_error">>,
        <<"method not allowed (POST only)">>,
        Req2,
        State
    ).

count_tokens(Req0, State) ->
    %% Cowboy reuses the process across keep-alive requests — stale
    %% state from the previous request must never leak into this one.
    erase(janus_requested_model),
    erase(janus_reply_committed),
    Opts = #{
        face => anthropic_messages,
        allow_x_api_key => true,
        %% Never exceed the operator's configured cap: a low
        %% JANUS_MAX_BODY_BYTES must still protect this route.
        max_body => min(?MAX_BODY, janus_http_preamble:max_body_default())
    },
    case janus_http_preamble:read(Req0, Opts) of
        {ok, Agent, Body, Req1} ->
            handle_guarded(Agent, Body, Req1, State);
        {error, Req1} ->
            {ok, Req1, State}
    end.

%% An unexpected crash in the decode/count walk must still produce a
%% metric + an Anthropic error envelope instead of a bare cowboy 500.
handle_guarded(Agent, Body, Req, State) ->
    try
        handle(Agent, Body, Req, State)
    catch
        Class:Reason:Stack ->
            _ = logger:error(#{
                what => janus_count_tokens_crashed,
                class => Class,
                reason => Reason,
                stack => janus_seed:redact_stack(Stack)
            }),
            %% If the crash happened after the reply was committed,
            %% a second cowboy_req:reply would crash the handler.
            case get(janus_reply_committed) of
                true -> {ok, Req, State};
                _ -> reply_error(500, <<"api_error">>, <<"internal error">>, Req, State)
            end
    end.

handle(Agent, Body, Req, State) ->
    case thoas:decode(Body) of
        {ok, Map} when is_map(Map) ->
            handle_map(Agent, Map, Req, State);
        {ok, _} ->
            reply_error(
                400,
                <<"invalid_request_error">>,
                <<"request body must be a JSON object">>,
                Req,
                State
            );
        {error, _} ->
            reply_error(
                400,
                <<"invalid_request_error">>,
                <<"request body must be valid JSON">>,
                Req,
                State
            )
    end.

handle_map(Agent, Map, Req, State) ->
    case maps:get(<<"model">>, Map, undefined) of
        Model when is_binary(Model), Model =/= <<>> ->
            put(janus_requested_model, Model),
            case janus_model_acl:model_allowed(Agent, Model) of
                false ->
                    reply_error(
                        403,
                        <<"permission_error">>,
                        <<"model not in allowlist">>,
                        Req,
                        State
                    );
                true ->
                    %% Anthropic requires a non-empty messages array of
                    %% objects; a zero estimate from a malformed body
                    %% would be silently trusted by context budgeting.
                    case valid_messages(maps:get(<<"messages">>, Map, undefined)) of
                        true ->
                            Tokens = janus_protocol_translate:count_input_tokens(Map),
                            %% Debug: count_tokens precedes every
                            %% Messages call in some clients; the
                            %% metrics counter already records volume.
                            _ = logger:debug(#{
                                what => janus_count_tokens,
                                model => Model,
                                input_tokens => Tokens,
                                request_id => get(janus_request_id)
                            }),
                            reply_json(200, #{<<"input_tokens">> => Tokens}, Req, State);
                        false ->
                            reply_error(
                                400,
                                <<"invalid_request_error">>,
                                <<"messages must be a non-empty array of objects">>,
                                Req,
                                State
                            )
                    end
            end;
        _ ->
            reply_error(
                400,
                <<"invalid_request_error">>,
                <<"model is required">>,
                Req,
                State
            )
    end.

valid_messages(Msgs) when is_list(Msgs), Msgs =/= [] ->
    lists:all(fun(M) -> is_map(M) end, Msgs);
valid_messages(_) ->
    false.

reply_json(Status, Map, Req, State) ->
    %% thoas:encode/1 is iodata, not necessarily a flat binary —
    %% flatten so the gzip seam sees a binary. Mark committed only
    %% AFTER encoding: an encode crash can still take the 500 path.
    Body = iolist_to_binary(thoas:encode(Map)),
    put(janus_reply_committed, true),
    Req1 = janus_downstream_enc:reply(
        Status,
        #{<<"content-type">> => <<"application/json">>},
        Body,
        Req
    ),
    bump_metrics(Status, Req),
    finish_span(Status),
    {ok, Req1, State}.

%% A 5xx is an internal crash, already logged by handle_guarded/4 — it
%% must not be mislabeled as a client agent-reject.
reply_error(Status, Type, Msg, Req, State) when Status >= 500 ->
    reply_error_body(Status, Type, Msg, Req, State);
reply_error(Status, Type, Msg, Req, State) ->
    %% Parity with the proxy's janus_agent_reject warns: a client
    %% reporting a 400/403 here must leave a trace in the log ring.
    Base = #{
        what => janus_agent_reject,
        status => Status,
        code => Type,
        method => cowboy_req:method(Req),
        path => cowboy_req:path(Req),
        request_id => get(janus_request_id)
    },
    Meta =
        case get(janus_requested_model) of
            undefined -> Base;
            Model -> Base#{model => Model}
        end,
    _ = logger:warning(Meta),
    reply_error_body(Status, Type, Msg, Req, State).

reply_error_body(Status, Type, Msg, Req, State) ->
    Body = iolist_to_binary(thoas:encode(#{
        <<"type">> => <<"error">>,
        <<"error">> => #{
            <<"type">> => Type,
            <<"message">> => Msg
        }
    })),
    put(janus_reply_committed, true),
    Req1 = janus_downstream_enc:reply(
        Status,
        #{<<"content-type">> => <<"application/json">>},
        Body,
        Req
    ),
    bump_metrics(Status, Req),
    finish_span(Status),
    {ok, Req1, State}.

%% The preamble opened the SERVER span in janus_http_preamble:read/2, but
%% this handler replies itself instead of delegating to
%% janus_http_proxy:handle/5, so it must close and export the span too —
%% otherwise a sampled count_tokens trace ends in a span no collector ever
%% sees. Both helpers are total and no-ops when no span was opened
%% (unsampled trace), and the reply is already on the wire at this point,
%% so telemetry can never turn a good reply into a failure.
finish_span(Status) ->
    try
        _ = janus_http_proxy:close_server_span(Status),
        _ = janus_http_proxy:export_request_spans()
    catch
        _:_ -> ok
    end.

%% One source with janus_http_auth's 401 labels: classify the path so
%% auth rejects and handler replies share the same series.
bump_metrics(Status, Req) ->
    Path = cowboy_req:path(Req),
    janus_metrics:inc(requests_total, #{
        endpoint => janus_http_classify:endpoint(Path),
        protocol => janus_http_classify:protocol(Path),
        status_class => janus_http_classify:status_class(Status)
    }).
