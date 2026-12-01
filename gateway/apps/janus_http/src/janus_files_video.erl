%%%-------------------------------------------------------------------
%%% @doc Video relay policy for the Files API (v0.4).
%%%
%%% A local video cannot be posted inline to a provider: the body would
%%% carry hundreds of MB as base64. The relay is: the client uploads the
%%% file (`purpose=video`), the upload answer carries a SIGNED public
%%% content URL, the client puts that URL in the chat `video_url` part,
%%% and the PROVIDER fetches the bytes from the gateway like any public
%%% mp4 — the request body itself is never rewritten (no dialect, no
%%% video bytes through the gateway's request path).
%%%
%%% The signature is the only thing standing between the public internet
%%% and a stored file, so: HMAC-SHA256 over `janus-file-url:<id>.<exp>`
%%% keyed with the fleet's API-key pepper (stable across restarts, master
%%% only), compared in constant time, bound to one file id, and expiring
%%% within the file's own retention. Whoever holds the URL can fetch
%%% until `exp` — exactly presigned-S3 semantics, documented as such.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_files_video).

-export([
    purpose/0,
    mime_allowed/1,
    max_bytes/0,
    url_ttl/0,
    sign/2,
    verify/3,
    signed_url/3,
    byte_range/2
]).

-define(DEFAULT_MAX_BYTES, 200 * 1024 * 1024).
-define(DEFAULT_TTL_S, 3600).

-spec purpose() -> binary().
purpose() -> <<"video">>.

%% Containers the OpenAI-compatible providers accept for `video_url`.
-spec mime_allowed(binary()) -> boolean().
mime_allowed(<<"video/mp4">>) -> true;
mime_allowed(<<"video/webm">>) -> true;
mime_allowed(<<"video/quicktime">>) -> true;
mime_allowed(<<"video/x-matroska">>) -> true;
mime_allowed(_) -> false.

%% Operator knob `files.video_max_bytes` (settings key `files`), capped by
%% the handler's hard body ceiling so it can only LOWER the limit.
-spec max_bytes() -> pos_integer().
max_bytes() ->
    case persistent_term:get({janus, files_cfg}, undefined) of
        #{<<"video_max_bytes">> := N} when is_number(N), N > 0 ->
            erlang:min(round(N), ?DEFAULT_MAX_BYTES);
        _ ->
            ?DEFAULT_MAX_BYTES
    end.

%% Operator knob `files.video_url_ttl_s`; never longer than the file's
%% own retention (a URL outliving its file is a guaranteed 404).
-spec url_ttl() -> pos_integer().
url_ttl() ->
    RetCap =
        case janus_files:retention_days() of
            0 -> ?DEFAULT_TTL_S;
            D -> erlang:min(?DEFAULT_TTL_S, D * 86400)
        end,
    case persistent_term:get({janus, files_cfg}, undefined) of
        #{<<"video_url_ttl_s">> := N} when is_number(N), N > 0 ->
            erlang:min(round(N), RetCap);
        _ ->
            RetCap
    end.

-spec sign(binary(), pos_integer()) -> binary().
sign(Id, Exp) when is_binary(Id), is_integer(Exp) ->
    Key = iolist_to_binary(janus_crypto_env:api_key_pepper()),
    Msg = <<"janus-file-url:", Id/binary, ".", (integer_to_binary(Exp))/binary>>,
    binary:encode_hex(crypto:mac(hmac, sha256, Key, Msg)).

%% Total over untrusted input: wrong shape, expired, or a non-matching
%% signature all answer false — the caller's 404 says "not found", never
%% which check failed.
-spec verify(binary(), binary() | pos_integer(), binary()) -> boolean().
verify(Id, Exp, Sig) when is_binary(Id), is_binary(Sig) ->
    try
        ExpI = binary_to_integer(Exp),
        Expected = string:lowercase(?MODULE:sign(Id, ExpI)),
        ExpI > os:system_time(second) andalso
            crypto:hash_equals(Expected, string:lowercase(Sig))
    catch
        _:_ -> false
    end;
verify(_, _, _) ->
    false.

-spec signed_url(binary(), binary(), pos_integer()) -> binary().
signed_url(Base, Id, Exp) when is_binary(Base), is_binary(Id), is_integer(Exp) ->
    <<Base/binary, "/v1/files/", Id/binary, "/content?exp=",
        (integer_to_binary(Exp))/binary, "&sig=", (sign(Id, Exp))/binary>>.

%% `Range: bytes=a-b` over a body of `Size` bytes. Answers
%% {Start, End} (inclusive), `full` when the header is absent, or
%% `invalid` / `unsatisfiable` so the caller can answer 416 with the
%% size. Only the single-range form is honoured; a multi-range request
%% is treated as invalid (no provider fetcher needs it).
-spec byte_range(binary() | undefined, pos_integer()) ->
    {non_neg_integer(), non_neg_integer()} | full | invalid | unsatisfiable.
byte_range(undefined, _Size) -> full;
byte_range(<<>>, _Size) -> full;
byte_range(H, Size) ->
    case binary:split(H, <<"=">>) of
        [<<"bytes">>, Spec] -> parse_range(Spec, Size);
        _ -> invalid
    end.

parse_range(Spec, Size) ->
    Last = Size - 1,
    case binary:split(Spec, <<"-">>) of
        [<<"">>, Suffix] when Suffix =/= <<"">> ->
            try
                N = binary_to_integer(Suffix),
                case N > 0 of
                    true when N >= Size -> {0, Last};
                    true -> {Size - N, Last};
                    false -> unsatisfiable
                end
            catch
                _:_ -> invalid
            end;
        [StartB, EndB] ->
            try
                S0 = binary_to_integer(StartB),
                E0 =
                    case EndB of
                        <<"">> -> Last;
                        _ -> erlang:min(binary_to_integer(EndB), Last)
                    end,
                case S0 >= 0 andalso S0 =< Last andalso E0 >= S0 of
                    true -> {S0, E0};
                    false -> unsatisfiable
                end
            catch
                _:_ -> invalid
            end;
        _ ->
            invalid
    end.
