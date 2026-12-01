%%%-------------------------------------------------------------------
%%% @doc Build provenance: env normalisation and the tolerant PT reads.
%%%-------------------------------------------------------------------
-module(janus_build_tests).

-include_lib("eunit/include/eunit.hrl").

normalize_test_() ->
    [
        ?_assertEqual(<<"unknown">>, janus_build:normalize(false)),
        ?_assertEqual(<<"unknown">>, janus_build:normalize("")),
        ?_assertEqual(<<"0123abcd">>, janus_build:normalize("0123abcd")),
        ?_assertEqual(<<"2026-12-01T04:11:14Z">>, janus_build:normalize(<<"2026-12-01T04:11:14Z">>)),
        %% A unicode codepoint list would make list_to_binary raise:
        %% degrade to unknown instead of crashing boot.
        ?_assertEqual(<<"unknown">>, janus_build:normalize([16#1F600]))
    ].

%% init has not run in a fresh eunit VM: both reads degrade to unknown.
reads_before_init_are_unknown_test() ->
    ?assertEqual(<<"unknown">>, janus_build:sha()),
    ?assertEqual(<<"unknown">>, janus_build:built_at()).

init_reads_both_env_test() ->
    os:putenv("JANUS_GIT_SHA", "feedface"),
    os:putenv("JANUS_BUILD_AT", "2026-12-01T00:00:00Z"),
    try
        ok = janus_build:init(),
        ?assertEqual(<<"feedface">>, janus_build:sha()),
        ?assertEqual(<<"2026-12-01T00:00:00Z">>, janus_build:built_at())
    after
        os:putenv("JANUS_GIT_SHA", ""),
        os:putenv("JANUS_BUILD_AT", ""),
        ok = janus_build:init()
    end.
