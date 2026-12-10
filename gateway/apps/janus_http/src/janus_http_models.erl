-module(janus_http_models).
-behaviour(cowboy_handler).

-export([init/2]).
%% Exported for EUnit characterization of the OpenAI + Anthropic /v1/models contract.
-export([auth_opts/0, list_envelope/1, model_entry/2]).

-spec auth_opts() -> map().
auth_opts() ->
    %% Shared by OpenAI (Bearer) and Anthropic (x-api-key) clients.
    #{allow_x_api_key => true}.

init(Req0, State) ->
    erase(janus_req_counted),
    ReqId = janus_request_id:resolve(cowboy_req:header(<<"x-request-id">>, Req0)),
    Req1 = cowboy_req:set_resp_header(<<"x-request-id">>, ReqId, Req0),
    put(janus_request_id, ReqId),
    %% Task 3: /v1/models is deliberately EXCLUDED from trace
    %% resolution/echo — no upstream call, no usage row. It must also
    %% CLEAR any log context left by the previous request on this
    %% keep-alive process, or its log lines would claim a foreign trace.
    ok = janus_trace:clear_log_context(),
    case janus_http_auth:require_agent(Req1, auth_opts()) of
        {ok, Agent, Req2} ->
            %% Exact-match route yields path_info = undefined; the
            %% [...] route yields a (possibly empty) segment list.
            case cowboy_req:path_info(Req2) of
                undefined ->
                    reply_list(Agent, Req2, State);
                [] ->
                    reply_list(Agent, Req2, State);
                Segments ->
                    reply_one(Agent, Segments, Req2, State)
            end;
        {error, ReqErr} ->
            {ok, ReqErr, State}
    end.

reply_list(Agent, Req2, State) ->
    Data =
        try
            list_models(Agent)
        catch
            C:R:S ->
                logger:error(#{what => models_handler_crash, class => C, reason => R, stack => S}),
                exit({models_handler_crash, R})
        end,
    Body = thoas:encode(list_envelope(Data)),
    %% Unary REST JSON (the union listing can be large) — the
    %% downstream gzip seam (spec F6/D8).
    Req = janus_downstream_enc:reply(
        200,
        #{
            <<"content-type">> => <<"application/json">>
        },
        Body,
        Req2
    ),
    janus_metrics:inc(requests_total, #{
        endpoint => models,
        protocol => none,
        status_class => <<"2xx">>
    }),
    {ok, Req, State}.

%% GET /v1/models/{id} — OpenAI retrieve-model shape. The id is matched
%% against the SAME advertised set as the list (allowlist + disabled
%% filtering), so a name the list hides is a 404 here too.
reply_one(Agent, Segments, Req2, State) ->
    %% cowboy already url-decodes path_info segments — no second decode.
    Name = iolist_to_binary(lists:join(<<"/">>, Segments)),
    Advertised =
        try
            list_models(Agent)
        catch
            _:_ -> []
        end,
    case lists:filter(fun(#{id := Id}) -> Id =:= Name end, Advertised) of
        [Entry] ->
            Req = janus_downstream_enc:reply(
                200, #{<<"content-type">> => <<"application/json">>}, thoas:encode(Entry), Req2
            ),
            janus_metrics:inc(requests_total, #{
                endpoint => models, protocol => none, status_class => <<"2xx">>
            }),
            {ok, Req, State};
        _ ->
            Body = thoas:encode(#{
                error => #{
                    message => <<"The model '", Name/binary, "' does not exist">>,
                    type => <<"invalid_request_error">>,
                    param => null,
                    code => <<"model_not_found">>
                }
            }),
            Req = janus_downstream_enc:reply(
                404, #{<<"content-type">> => <<"application/json">>}, Body, Req2
            ),
            janus_metrics:inc(requests_total, #{
                endpoint => models, protocol => none, status_class => <<"4xx">>
            }),
            {ok, Req, State}
    end.

list_models(Agent) ->
    case janus_catalog:get() of
        #{catalog := #{models := Tid}} ->
            Rows =
                try
                    ets:tab2list(Tid)
                catch
                    error:badarg -> []
                end,
            %% Table stores both id and name keys — keep name entries only once.
            Seen = ets:new(janus_models_seen, [set]),
            try
                Bound =
                    lists:filtermap(
                        fun
                            ({Key, #{name := Name, enabled := true}}) when
                                is_binary(Name), Key =:= Name
                            ->
                                case ets:insert_new(Seen, {Name, true}) of
                                    true -> {true, Name};
                                    false -> false
                                end;
                            (_) ->
                                false
                        end,
                        Rows
                    ),
                %% A disabled `models` row is the operator's kill switch
                %% for that name: no component of the agent surface
                %% (listing union, bound models, janus-auto) may
                %% re-advertise it (review 06d H1). Both the id-keyed
                %% and name-keyed entry carry the same name, so either
                %% match is the same set.
                Disabled = maps:from_list([
                    {Name, true}
                 || {_Key, #{name := Name, enabled := false}} <- Rows,
                    is_binary(Name)
                ]),
                %% Union with the provider listings — the agent-visible
                %% surface is every model every provider offers.
                Listings = [
                    Name
                 || Name <- janus_catalog:listing_names(),
                    ets:insert_new(Seen, {Name, true})
                ],
                Names0 = filter_allowed(Agent, lists:sort(Bound ++ Listings) ++ auto_names()),
                Names1 =
                    case janus_config:entitlement_hide_unentitled() of
                        true ->
                            %% Visibility is DERIVED from the entitlement
                            %% carrier: a name stays advertised while at
                            %% least one enabled key on one of its routes
                            %% or listings is eligible. One entitled key
                            %% is enough however many siblings are denied,
                            %% and a name with no candidate at all is kept
                            %% — no evidence never hides, so janus-auto
                            %% and a model whose legs are all disabled are
                            %% untouched. Nothing is written: a new key or
                            %% a console activation restores a name on the
                            %% next carrier reload.
                            [N || N <- Names0, janus_lb:name_available(N)];
                        false ->
                            Names0
                    end,
                Names = [Name || Name <- Names1, not maps:is_key(Name, Disabled)],
                Meta = janus_catalog:listings_summary(),
                [model_entry(Name, maps:get(Name, Meta, #{})) || Name <- Names]
            after
                ets:delete(Seen)
            end;
        _ ->
            []
    end.

filter_allowed(#{model_names := all}, Names) ->
    Names;
filter_allowed(#{model_names := Allowed}, Names) when is_list(Allowed) ->
    Set = sets:from_list(Allowed, [{version, 2}]),
    [N || N <- Names, sets:is_element(N, Set)];
%% Legacy catalog field (pre-022 beams).
filter_allowed(#{model_ids := all}, Names) ->
    Names;
filter_allowed(#{model_ids := Ids}, Names) when is_list(Ids) ->
    Allowed = sets:from_list(allowed_names_by_id(Ids), [{version, 2}]),
    [N || N <- Names, sets:is_element(N, Allowed)];
filter_allowed(_, Names) ->
    Names.

allowed_names_by_id(Ids) ->
    lists:filtermap(
        fun(Id) ->
            case janus_catalog:lookup_model(Id) of
                {ok, #{name := Name}} when is_binary(Name) -> {true, Name};
                _ -> false
            end
        end,
        Ids
    ).

%% Capability fields captured from provider catalogs appear only when
%% at least one provider reports them: context_length / max_output_tokens
%% (integers) and reasoning / vision (true). Anthropic Models API parity:
%% the same integers are also emitted under Anthropic's names
%% (max_input_tokens / max_tokens); OpenAI-shape clients ignore the
%% unknown keys, Anthropic-shape clients read their own spelling.
%%
%% `created` (unix int) is REQUIRED by the OpenAI Model object and the
%% openai-python SDK (Model.created: int, no default) — provider
%% catalogs variously emit `created_at` (string), `created`, or
%% nothing, so the upstream spellings are STRIPPED and a spec-valid
%% int is always emitted (upstream int when present, else 0). The list
%% and single-model paths share these entries, so both faces are
%% compliant by construction.
model_entry(Name, Meta) when map_size(Meta) =:= 0 ->
    base_entry(Name);
model_entry(Name, Meta) ->
    %% Meta carries the upstream's own binary keys; the base map uses
    %% atom keys, so maps:merge would keep BOTH spellings of id/object/
    %% owned_by/type/display_name and thoas would emit duplicate JSON
    %% keys (parsers then pick arbitrarily). Drop the identity keys —
    %% and the timestamp spellings, replaced by our own spec-valid
    %% `created` — from Meta first.
    Base0 = base_entry(Name),
    Base1 =
        case maps:get(<<"display_name">>, Meta, undefined) of
            DN when is_binary(DN), DN =/= <<>> -> Base0#{display_name => DN};
            _ -> Base0
        end,
    Base = maps:merge(
        Base1,
        maps:without(
            [
                <<"id">>,
                <<"object">>,
                <<"owned_by">>,
                <<"type">>,
                <<"display_name">>,
                <<"created">>,
                <<"created_at">>,
                <<"lifecycle">>
            ],
            Meta
        )
    ),
    Created = created_int(Meta),
    anthropic_aliases(Base#{
        created => Created,
        created_at => created_at_iso(Meta, Created)
    }).

base_entry(Name) ->
    #{
        id => Name,
        object => <<"model">>,
        type => <<"model">>,
        display_name => Name,
        owned_by => <<"janus">>,
        created => 0,
        created_at => <<"1970-01-01T00:00:00Z">>,
        lifecycle => <<"active">>
    }.

%% OpenAI (`object: "list"`, `data`) + Anthropic (`data`, `has_more`,
%% `first_id`, `last_id`) list envelope.
-spec list_envelope([map()]) -> map().
list_envelope([]) ->
    #{
        object => <<"list">>,
        data => [],
        has_more => false,
        first_id => null,
        last_id => null
    };
list_envelope([#{id := FirstId} | _] = Data) ->
    #{id := LastId} = lists:last(Data),
    #{
        object => <<"list">>,
        data => Data,
        has_more => false,
        first_id => FirstId,
        last_id => LastId
    }.

created_int(#{<<"created">> := I}) when is_integer(I) -> I;
created_int(#{<<"created_at">> := I}) when is_integer(I) -> I;
created_int(_) -> 0.

%% Anthropic's `ModelInfo.created_at` requires an RFC 3339 datetime string.
%% Preserve an upstream ISO string when valid, else derive from the unix int.
created_at_iso(#{<<"created_at">> := S}, _Created) when is_binary(S), byte_size(S) >= 10 ->
    S;
created_at_iso(_Meta, Created) when is_integer(Created), Created >= 0 ->
    list_to_binary(calendar:system_time_to_rfc3339(Created, [{unit, second}, {offset, "Z"}]));
created_at_iso(_Meta, _Created) ->
    <<"1970-01-01T00:00:00Z">>.

anthropic_aliases(#{<<"context_length">> := C} = M) when is_integer(C) ->
    anthropic_aliases_out(M#{<<"max_input_tokens">> => C});
anthropic_aliases(M) ->
    anthropic_aliases_out(M).

anthropic_aliases_out(#{<<"max_output_tokens">> := O} = M) when is_integer(O) ->
    M#{<<"max_tokens">> => O};
anthropic_aliases_out(M) ->
    M.

%% The janus-auto virtual model appears when at least one tier member
%% resolves to a routable listing — from the LIVE config (sys.config
%% overlaid by dashboard settings). A configured tier list whose members
%% are all gone must not advertise a model every call would 404 on.
auto_names() ->
    try
        case janus_auto:snapshot() of
            #{routable := true, model := M} when is_binary(M) -> [M];
            _ -> []
        end
    catch
        _:_ -> []
    end.
