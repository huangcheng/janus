%% @doc /v1/files — the standard OpenAI Files API, gateway-owned.
%%
%% POST   /v1/files            multipart upload (file + purpose field)
%% GET    /v1/files            list (this key's files only)
%% GET    /v1/files/{id}       retrieve metadata
%% GET    /v1/files/{id}/content  raw bytes
%% DELETE /v1/files/{id}       remove (blob shared by sha256 dies with
%%                             its last row)
%%
%% Auth: the same agent-key bearer as /v1/chat; every file belongs to
%% its uploading key — cross-key access answers 404 model_not_found
%% style (existence is not leaked). Knob `files.enabled` (default off)
%% gates the whole surface; knob-off answers 503 files_disabled like
%% the modality gates.
-module(janus_http_files).
-behaviour(cowboy_handler).
-export([init/2]).


-define(MAX_BODY, 200 * 1024 * 1024).

init(Req0, State) ->
    erase(janus_req_counted),
    %% This face resolves no trace context, so drop any log context the
    %% previous request left on this keep-alive process; its log lines
    %% must not claim a foreign trace id.
    ok = janus_trace:clear_log_context(),
    ReqId = janus_request_id:resolve(cowboy_req:header(<<"x-request-id">>, Req0)),
    Req1 = cowboy_req:set_resp_header(<<"x-request-id">>, ReqId, Req0),
    put(janus_request_id, ReqId),
    %% This face never charges, but a keep-alive-reused process could
    %% carry the PREVIOUS request's nonce — drop it so a future charge
    %% site here can never dedupe against a stale id.
    erase(janus_quota_charge_id),
    case janus_files:enabled() of
        false ->
            reply_json(Req1, State, 503, #{
                error => #{
                    message =>
                        <<"files API disabled on this gateway (settings knob files, default off)">>,
                    type => <<"janus_error">>,
                    code => <<"files_disabled">>
                }
            });
        true ->
            case signed_content_request(Req1) of
                {ok, Id, ReqS} ->
                    %% The video relay's public fetch: no bearer, a
                    %% signature bound to this file id and an expiry
                    %% (janus_files_video). Providers fetch this way.
                    signed_content(Id, ReqS, State);
                _ ->
                    case janus_http_auth:require_agent(Req1) of
                        {ok, #{id := AgentKeyId} = _Agent, Req2} ->
                            route(cowboy_req:method(Req2), cowboy_req:path_info(Req2), AgentKeyId, Req2, State);
                        {ok, _AgentWithoutId, Req2} ->
                            reply_json(Req2, State, 401, #{
                                error => #{message => <<"agent key has no id">>, type => <<"janus_error">>}
                            });
                        {error, ReqErr} ->
                            {ok, ReqErr, State}
                    end
            end
    end.

%% GET /v1/files/{id}/content?exp=…&sig=… WITHOUT an Authorization header.
%% A request that carries a bearer keeps the normal agent-scoped path
%% (the signature is never a way around ownership for authenticated
%% callers — it simply is not consulted).
signed_content_request(Req) ->
    case cowboy_req:method(Req) of
        <<"GET">> ->
            case cowboy_req:path_info(Req) of
                [Id, <<"content">>] ->
                    Qs = cowboy_req:parse_qs(Req),
                    HasBearer =
                        case cowboy_req:header(<<"authorization">>, Req, <<>>) of
                            B when byte_size(B) > 0 -> true;
                            _ -> false
                        end,
                    case {HasBearer, lists:keyfind(<<"sig">>, 1, Qs), lists:keyfind(<<"exp">>, 1, Qs)} of
                        {false, {_, Sig}, {_, Exp}} -> {ok, Id, Req#{janus_signed => {Sig, Exp}}};
                        _ -> not_signed
                    end;
                _ ->
                    not_signed
            end;
        _ ->
            not_signed
    end.

signed_content(Id, Req, State) ->
    {Sig, Exp} = maps:get(janus_signed, Req),
    case janus_files_video:verify(Id, Exp, Sig) of
        true ->
            case janus_files:fetch_public(Id) of
                {ok, #{content_type := Mime}, Bytes} ->
                    reply_bytes(Req, State, Mime, Bytes);
                {error, not_found} ->
                    not_found(Req, State, Id);
                {error, Reason} ->
                    reply_json(Req, State, 500, #{error => #{message => fmt(Reason), type => <<"janus_error">>}})
            end;
        false ->
            %% Same answer as a missing file: a bad signature must not
            %% learn that the id exists.
            not_found(Req, State, Id)
    end.

%% Bytes with single-range support: a provider's fetcher may ask for
%% `Range: bytes=…` on an mp4; answering 206 keeps it from re-pulling
%% the whole object, and 416 with the size is the honest refusal.
reply_bytes(Req, State, Mime, Bytes) ->
    Size = byte_size(Bytes),
    case janus_files_video:byte_range(cowboy_req:header(<<"range">>, Req), Size) of
        full ->
            Req2 = cowboy_req:reply(200, #{
                <<"content-type">> => Mime,
                <<"content-length">> => integer_to_binary(Size),
                <<"accept-ranges">> => <<"bytes">>
            }, Bytes, Req),
            {ok, Req2, State};
        {Start, End} ->
            Len = End - Start + 1,
            Req2 = cowboy_req:reply(206, #{
                <<"content-type">> => Mime,
                <<"content-length">> => integer_to_binary(Len),
                <<"content-range">> => <<"bytes ", (integer_to_binary(Start))/binary, "-",
                    (integer_to_binary(End))/binary, "/", (integer_to_binary(Size))/binary>>,
                <<"accept-ranges">> => <<"bytes">>
            }, binary:part(Bytes, Start, Len), Req),
            {ok, Req2, State};
        unsatisfiable ->
            Req2 = cowboy_req:reply(416, #{
                <<"content-range">> => <<"bytes */", (integer_to_binary(Size))/binary>>
            }, <<>>, Req),
            {ok, Req2, State};
        invalid ->
            Req2 = cowboy_req:reply(200, #{
                <<"content-type">> => Mime,
                <<"content-length">> => integer_to_binary(Size),
                <<"accept-ranges">> => <<"bytes">>
            }, Bytes, Req),
            {ok, Req2, State}
    end.

route(<<"POST">>, undefined, AgentKeyId, Req, State) ->
    upload(AgentKeyId, Req, State);
route(<<"POST">>, [], AgentKeyId, Req, State) ->
    upload(AgentKeyId, Req, State);
route(<<"GET">>, undefined, AgentKeyId, Req, State) ->
    list_files(AgentKeyId, Req, State);
route(<<"GET">>, [], AgentKeyId, Req, State) ->
    list_files(AgentKeyId, Req, State);
route(<<"GET">>, [Id], AgentKeyId, Req, State) ->
    case janus_files:fetch(AgentKeyId, Id) of
        {ok, Meta, _Bytes} ->
            reply_json(Req, State, 200, Meta);
        {error, not_found} ->
            not_found(Req, State, Id);
        {error, Reason} ->
            reply_json(Req, State, 500, #{
                error => #{message => fmt(Reason), type => <<"janus_error">>}
            })
    end;
route(<<"GET">>, [Id, <<"content">>], AgentKeyId, Req, State) ->
    case janus_files:fetch(AgentKeyId, Id) of
        {ok, #{content_type := Mime}, Bytes} ->
            reply_bytes(Req, State, Mime, Bytes);
        {error, not_found} ->
            not_found(Req, State, Id);
        {error, Reason} ->
            reply_json(Req, State, 500, #{
                error => #{message => fmt(Reason), type => <<"janus_error">>}
            })
    end;
route(<<"DELETE">>, [Id], AgentKeyId, Req, State) ->
    case janus_files:remove(AgentKeyId, Id) of
        ok ->
            reply_json(Req, State, 200, #{id => Id, object => <<"file">>, deleted => true});
        {error, not_found} ->
            not_found(Req, State, Id);
        {error, Reason} ->
            reply_json(Req, State, 500, #{
                error => #{message => fmt(Reason), type => <<"janus_error">>}
            })
    end;
route(_Method, _Path, _AgentKeyId, Req, State) ->
    reply_json(Req, State, 405, #{
        error => #{message => <<"method not allowed">>, type => <<"invalid_request_error">>}
    }).

upload(AgentKeyId, Req, State) ->
    Ct = cowboy_req:header(<<"content-type">>, Req, <<>>),
    %% Use the shared multipart parser — the local hand-roll mishandled
    %% quoted / empty / parameter-tailed boundaries (ocr critical).
    case janus_multipart:boundary_of(Ct) of
        {ok, Boundary} ->
            case janus_http_preamble:read_full(Req, ?MAX_BODY) of
                {ok, Body, Req2} ->
                    case janus_multipart:parse(Body, Boundary) of
                        {ok, #{files := [File | _], fields := Fields}} ->
                            Filename = filename_of(File),
                            Mime = mime_of(File, Filename),
                            Bytes = content_of(File),
                            Purpose =
                                case Fields of
                                    #{<<"purpose">> := P} when is_binary(P) -> P;
                                    _ -> <<"file-extract">>
                                end,
                            IsVideo = Purpose =:= janus_files_video:purpose(),
                            case IsVideo andalso not janus_files_video:mime_allowed(Mime) of
                                true ->
                                    reply_json(Req2, State, 400, #{
                                        error => #{
                                            message =>
                                                <<"purpose=video accepts video/mp4, video/webm, video/quicktime or video/x-matroska; got '", Mime/binary, "'">>,
                                            type => <<"invalid_request_error">>,
                                            code => <<"unsupported_video_type">>
                                        }
                                    });
                                false ->
                            case janus_files:create(AgentKeyId, Filename, Mime, Bytes, Purpose) of
                                {ok, Obj} ->
                                    reply_json(Req2, State, 200, with_video_url(Obj, Req2));
                                {error, too_large} ->
                                    reply_json(Req2, State, 413, #{
                                        error => #{
                                            message => too_large_message(Purpose),
                                            type => <<"invalid_request_error">>,
                                            code => <<"file_too_large">>
                                        }
                                    });
                                {error, quota_exceeded} ->
                                    reply_json(Req2, State, 413, #{
                                        error => #{
                                            message => <<"agent key file quota (2 GiB) exceeded">>,
                                            type => <<"invalid_request_error">>,
                                            code => <<"quota_exceeded">>
                                        }
                                    });
                                {error, empty_file} ->
                                    reply_json(Req2, State, 400, #{
                                        error => #{
                                            message => <<"empty file">>,
                                            type => <<"invalid_request_error">>
                                        }
                                    });
                                {error, Reason} ->
                                    reply_json(Req2, State, 500, #{
                                        error => #{
                                            message => fmt(Reason),
                                            type => <<"janus_error">>
                                        }
                                    })
                            end
                            end;
                        {ok, #{files := []}} ->
                            reply_json(Req, State, 400, #{
                                error => #{
                                    message => <<"multipart body carries no file part">>,
                                    type => <<"invalid_request_error">>
                                }
                            });
                        {error, _} ->
                            reply_json(Req, State, 400, #{
                                error => #{
                                    message => <<"malformed multipart body">>,
                                    type => <<"invalid_request_error">>
                                }
                            })
                    end;
                {too_large, Req2} ->
                    reply_json(Req2, State, 413, #{
                        error => #{
                            message => <<"request body exceeds limit">>,
                            type => <<"invalid_request_error">>
                        }
                    })
            end;
        error ->
            reply_json(Req, State, 400, #{
                error => #{
                    message => <<"content-type must be multipart/form-data">>,
                    type => <<"invalid_request_error">>
                }
            })
    end.

list_files(AgentKeyId, Req, State) ->
    {ok, Objs} = janus_files:list(AgentKeyId),
    reply_json(Req, State, 200, #{object => <<"list">>, data => Objs}).

not_found(Req, State, Id) ->
    reply_json(Req, State, 404, #{
        error => #{
            message => <<"The file '", Id/binary, "' does not exist">>,
            type => <<"invalid_request_error">>,
            code => <<"file_not_found">>
        }
    }).

%% ---- helpers ---------------------------------------------------------

%% The video relay's hand-off: a `purpose=video` upload answers the
%% standard file object plus `url` — a signed, expiring public content
%% URL the client pastes into the chat `video_url` part, and which the
%% PROVIDER fetches. The base is the client's own view of the gateway
%% (Host + forwarded proto), so no public base URL has to be configured;
%% `JANUS_PUBLIC_BASE_URL` overrides it when the front proxy rewrites
%% hosts. Only video uploads get a URL: every other purpose is fetched
%% with the bearer, and minting public links for them would widen their
%% exposure for nothing.
with_video_url(#{purpose := P, id := Id} = Obj, Req) when is_map(Obj) ->
    case P =:= janus_files_video:purpose() of
        true ->
            Exp = os:system_time(second) + janus_files_video:url_ttl(),
            Obj#{url => janus_files_video:signed_url(public_base(Req), Id, Exp)};
        false ->
            Obj
    end;
with_video_url(Obj, _Req) ->
    Obj.

public_base(Req) ->
    case os:getenv("JANUS_PUBLIC_BASE_URL") of
        S when is_list(S), S =/= "" ->
            iolist_to_binary(string:trim(S, trailing, "/"));
        _ ->
            %% Behind a front proxy (production: Caddy terminates TLS and
            %% forwards x-forwarded-proto) the public port is the PROXY's
            %% — never the listener's (the first live roll minted
            %% `https://host:80/…` from the listener port and no provider
            %% could fetch it). x-forwarded-port wins when present.
            %% Direct connections (e2e, dev) keep a non-default listener
            %% port so the URL stays reachable.
            Forwarded = cowboy_req:header(<<"x-forwarded-proto">>, Req, <<>>),
            {Scheme, PortSuffix} =
                case Forwarded of
                    <<"http">> ->
                        {<<"http">>, forwarded_port_suffix(Req, <<"80">>)};
                    <<"https">> ->
                        {<<"https">>, forwarded_port_suffix(Req, <<"443">>)};
                    _ ->
                        %% cowboy_req:scheme/1 is a binary in Cowboy 2.x
                        %% (the req map's `scheme` field); an atom only
                        %% in older releases — accept both rather than
                        %%  crash the upload answer on a badarg.
                        S = scheme_bin(cowboy_req:scheme(Req)),
                        P = cowboy_req:port(Req),
                        Default = case S of <<"http">> -> 80; _ -> 443 end,
                        case P =:= Default of
                            true -> {S, <<>>};
                            false -> {S, <<":", (integer_to_binary(P))/binary>>}
                        end
                end,
            <<Scheme/binary, "://", (cowboy_req:host(Req))/binary, PortSuffix/binary>>
    end.

scheme_bin(S) when is_binary(S) -> S;
scheme_bin(S) when is_atom(S) -> atom_to_binary(S, utf8).

forwarded_port_suffix(Req, DefaultPort) ->
    case cowboy_req:header(<<"x-forwarded-port">>, Req, <<>>) of
        P when byte_size(P) > 0, P =/= DefaultPort -> <<":", P/binary>>;
        _ -> <<>>
    end.

too_large_message(Purpose) ->
    case Purpose =:= janus_files_video:purpose() of
        true ->
            Lim = janus_files_video:max_bytes() div (1024 * 1024),
            <<"file exceeds the video per-file limit of ", (integer_to_binary(Lim))/binary, " MiB">>;
        false ->
            <<"file exceeds the 50 MiB per-file limit">>
    end.

%% janus_multipart's file parts carry name/filename/content_type/data.
filename_of(#{filename := F}) when is_binary(F), F =/= <<>> -> F;
filename_of(_) -> <<"attachment">>.

mime_of(#{content_type := CT}, _F) when is_binary(CT), CT =/= <<>> -> CT;
mime_of(_, F) -> mime_by_ext(F).

mime_by_ext(F) ->
    case filename:extension(binary_to_list(F)) of
        ".txt" -> <<"text/plain">>;
        ".md" -> <<"text/markdown">>;
        ".json" -> <<"application/json">>;
        ".csv" -> <<"text/csv">>;
        ".png" -> <<"image/png">>;
        ".jpg" -> <<"image/jpeg">>;
        ".jpeg" -> <<"image/jpeg">>;
        ".gif" -> <<"image/gif">>;
        ".pdf" -> <<"application/pdf">>;
        _ -> <<"application/octet-stream">>
    end.

content_of(#{data := D}) when is_binary(D) -> D;
content_of(_) -> <<>>.

reply_json(Req, State, Status, Map) ->
    Body = thoas:encode(Map),
    Req2 = cowboy_req:reply(
        Status,
        #{<<"content-type">> => <<"application/json">>},
        Body,
        Req
    ),
    {ok, Req2, State}.

fmt(T) when is_binary(T) -> T;
fmt(T) -> list_to_binary(io_lib:format("~p", [T])).
