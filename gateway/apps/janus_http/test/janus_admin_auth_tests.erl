%%%-------------------------------------------------------------------
%%% @doc Characterization of the shared admin-plane auth (/stats,
%%% /metrics and the fleet routes): with no token configured only a
%%% loopback peer is admitted, and with a token only its bearer is.
%%% The loopback branch once matched a one-element tuple against the
%%% peer pair, so every token-less request crashed with a 500; that path
%%% is pinned through authorize/1 itself.
%%% @end
%%%-------------------------------------------------------------------
-module(janus_admin_auth_tests).

-include_lib("eunit/include/eunit.hrl").

-define(ENV, "JANUS_STATS_TOKEN").
-define(NO_TOKEN_MSG, <<"stats token not configured; loopback only">>).
-define(BAD_TOKEN_MSG, <<"invalid or missing stats token">>).
-define(TOKEN, <<"e2e-stats-token">>).

verdict_test_() ->
    [
        %% No token configured: the peer address alone decides.
        {"loopback IPv4 peer admitted with no token configured",
            ?_assertEqual(ok, janus_admin_auth:verdict(undefined, req({127, 0, 0, 1}, undefined)))},
        {"loopback IPv6 peer admitted with no token configured",
            ?_assertEqual(
                ok,
                janus_admin_auth:verdict(undefined, req({0, 0, 0, 0, 0, 0, 0, 1}, undefined))
            )},
        {"IPv4 peer from elsewhere refused with no token configured, whatever it sends",
            ?_assertEqual(
                {error, ?NO_TOKEN_MSG},
                janus_admin_auth:verdict(undefined, req({203, 0, 113, 9}, <<"Bearer anything">>))
            )},
        {"IPv6 peer from elsewhere refused with no token configured",
            ?_assertEqual(
                {error, ?NO_TOKEN_MSG},
                janus_admin_auth:verdict(undefined, req({2001, 16, 58, 0, 0, 0, 0, 1}, undefined))
            )},
        %% A token is configured: only its bearer is admitted, from anywhere.
        {"the matching bearer admitted",
            ?_assertEqual(ok, janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, <<"Bearer ", ?TOKEN/binary>>)))},
        {"the matching bearer admitted from a remote peer",
            ?_assertEqual(
                ok,
                janus_admin_auth:verdict(?TOKEN, req({203, 0, 113, 9}, <<"Bearer ", ?TOKEN/binary>>))
            )},
        {"the bearer scheme matched without regard to case",
            ?_assertEqual(ok, janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, <<"bearer ", ?TOKEN/binary>>)))},
        {"no authorization header refused",
            ?_assertEqual({error, ?BAD_TOKEN_MSG}, janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, undefined)))},
        {"a wrong bearer refused",
            ?_assertEqual(
                {error, ?BAD_TOKEN_MSG},
                janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, <<"Bearer nope">>))
            )},
        {"another scheme refused",
            ?_assertEqual(
                {error, ?BAD_TOKEN_MSG},
                janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, <<"Basic ", ?TOKEN/binary>>))
            )},
        {"a bare token without a scheme refused",
            ?_assertEqual({error, ?BAD_TOKEN_MSG}, janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, ?TOKEN)))},
        {"an empty bearer refused",
            ?_assertEqual(
                {error, ?BAD_TOKEN_MSG},
                janus_admin_auth:verdict(?TOKEN, req({127, 0, 0, 1}, <<"Bearer ">>))
            )}
    ].

%% authorize/1 reads the token itself, from the OS environment first and
%% then the application environment, so the token-less case needs both
%% sources empty. Both are process-wide, hence the fixture.
authorize_test_() ->
    {setup,
        fun() ->
            Saved = {os:getenv(?ENV), application:get_env(janus, stats_token, undefined)},
            os:unsetenv(?ENV),
            _ = application:unset_env(janus, stats_token),
            Saved
        end,
        fun({Env, App}) ->
            case Env of
                false -> os:unsetenv(?ENV);
                _ -> os:putenv(?ENV, Env)
            end,
            case App of
                undefined -> ok;
                _ -> ok = application:set_env(janus, stats_token, App)
            end
        end,
        [
            {"authorize/1 admits a loopback peer with no token configured",
                ?_assertEqual(ok, janus_admin_auth:authorize(req({127, 0, 0, 1}, undefined)))},
            {"authorize/1 admits the IPv6 loopback peer with no token configured",
                ?_assertEqual(ok, janus_admin_auth:authorize(req({0, 0, 0, 0, 0, 0, 0, 1}, undefined)))}
        ]}.

%% What cowboy_req reads of a request for this decision: the peer and the
%% headers. The port is the peer's own and never takes part.
req(Ip, Authorization) ->
    Headers =
        case Authorization of
            undefined -> #{};
            _ -> #{<<"authorization">> => Authorization}
        end,
    #{peer => {Ip, 54321}, headers => Headers}.
