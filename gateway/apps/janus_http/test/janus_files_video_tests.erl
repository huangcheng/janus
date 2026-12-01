%%%-------------------------------------------------------------------
%%% @doc Video relay policy: signature round trip and refusal, Range
%%% parsing, the MIME allowlist, and the knob ceilings.
%%%-------------------------------------------------------------------
-module(janus_files_video_tests).

-include_lib("eunit/include/eunit.hrl").

-ifdef(TEST).
setup() ->
    os:putenv("JANUS_API_KEY_PEPPER", "video-relay-test-pepper"),
    persistent_term:put({janus, files_cfg}, #{<<"enabled">> => true}),
    fun() -> persistent_term:erase({janus, files_cfg}) end.
-endif.

signing_test_() ->
    {setup, fun setup/0, fun(_) ->
        Exp = os:system_time(second) + 60,
        Sig = janus_files_video:sign(<<"file-abc">>, Exp),
        [
            ?_assert(janus_files_video:verify(<<"file-abc">>, integer_to_binary(Exp), Sig)),
            %% Hex is case-insensitive on the way back in.
            ?_assert(janus_files_video:verify(<<"file-abc">>, integer_to_binary(Exp), string:uppercase(Sig))),
            %% Bound to the id: the same signature does not open another file.
            ?_assertNot(janus_files_video:verify(<<"file-other">>, integer_to_binary(Exp), Sig)),
            %% Expired: refused even with a valid signature.
            ?_assertNot(janus_files_video:verify(<<"file-abc">>, <<"1">>, janus_files_video:sign(<<"file-abc">>, 1))),
            %% Untrusted shapes are false, never a crash.
            ?_assertNot(janus_files_video:verify(<<"file-abc">>, <<"soon">>, Sig)),
            ?_assertNot(janus_files_video:verify(<<"file-abc">>, <<"123">>, <<"nothex">>)),
            ?_assertNot(janus_files_video:verify(<<"file-abc">>, 123, <<"00">>)),
            ?_assertNot(janus_files_video:verify(id, <<"123">>, <<"00">>))
        ]
    end}.

url_test_() ->
    {setup, fun setup/0, fun(_) ->
        Url = janus_files_video:signed_url(<<"https://gw.example">>, <<"file-abc">>, 1700000000),
        [?_assertMatch(<<"https://gw.example/v1/files/file-abc/content?exp=1700000000&sig=", _/binary>>, Url)]
    end}.

mime_test_() ->
    [
        ?_assert(janus_files_video:mime_allowed(<<"video/mp4">>)),
        ?_assert(janus_files_video:mime_allowed(<<"video/webm">>)),
        ?_assert(janus_files_video:mime_allowed(<<"video/quicktime">>)),
        ?_assertNot(janus_files_video:mime_allowed(<<"image/png">>)),
        ?_assertNot(janus_files_video:mime_allowed(<<"application/octet-stream">>))
    ].

range_test_() ->
    [
        ?_assertEqual(full, janus_files_video:byte_range(undefined, 100)),
        ?_assertEqual(full, janus_files_video:byte_range(<<>>, 100)),
        ?_assertEqual({0, 99}, janus_files_video:byte_range(<<"bytes=0-">>, 100)),
        ?_assertEqual({10, 19}, janus_files_video:byte_range(<<"bytes=10-19">>, 100)),
        %% An end past the size clamps to the last byte.
        ?_assertEqual({10, 99}, janus_files_video:byte_range(<<"bytes=10-500">>, 100)),
        %% Suffix form: the last N bytes.
        ?_assertEqual({90, 99}, janus_files_video:byte_range(<<"bytes=-10">>, 100)),
        ?_assertEqual({0, 99}, janus_files_video:byte_range(<<"bytes=-500">>, 100)),
        ?_assertEqual(unsatisfiable, janus_files_video:byte_range(<<"bytes=100-">>, 100)),
        ?_assertEqual(unsatisfiable, janus_files_video:byte_range(<<"bytes=-0">>, 100)),
        ?_assertEqual(invalid, janus_files_video:byte_range(<<"items=0-1">>, 100)),
        ?_assertEqual(invalid, janus_files_video:byte_range(<<"bytes=abc">>, 100)),
        ?_assertEqual(invalid, janus_files_video:byte_range(<<"bytes=0-1,5-9">>, 100))
    ].

knobs_test_() ->
    {setup, fun setup/0, fun(_) ->
        DefaultMax = janus_files_video:max_bytes(),
        DefaultTtl = janus_files_video:url_ttl(),
        persistent_term:put({janus, files_cfg}, #{
            <<"enabled">> => true, <<"video_max_bytes">> => 5_000_000, <<"video_url_ttl_s">> => 120
        }),
        [
            ?_assertEqual(200 * 1024 * 1024, DefaultMax),
            ?_assertEqual(3600, DefaultTtl),
            ?_assertEqual(5_000_000, janus_files_video:max_bytes()),
            ?_assertEqual(120, janus_files_video:url_ttl())
        ]
    end}.

%% The knob can only LOWER the limit: a value above the handler's hard
%% body ceiling is clamped, never honoured.
max_bytes_clamped_test_() ->
    {setup, fun setup/0, fun(_) ->
        persistent_term:put({janus, files_cfg}, #{<<"enabled">> => true, <<"video_max_bytes">> => 10_000_000_000}),
        ?_assertEqual(200 * 1024 * 1024, janus_files_video:max_bytes())
    end}.
