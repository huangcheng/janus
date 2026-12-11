%%%-------------------------------------------------------------------
%%% @doc Catalog config publisher.
%%%
%%% Boot: try load from DB via `janus_db_conn` when available; otherwise
%%% leave unloaded (`ready = false`) and log. Snapshot cold-start is
%%% owned by another agent — this module does not invent it.
%%%
%%% Reload: Postgres NOTIFY-style messages + poll (default 2000 ms,
%%% `JANUS_CONFIG_POLL_MS`). Compare `config_generation`, rebuild
%%% catalog ETS, swap `persistent_term`. Never wipes LB runtime ETS.
%%%-------------------------------------------------------------------
-module(janus_config).
-behaviour(gen_server).

-export([start_link/0]).
-export([generation/0, get_catalog/0, ready/0, reload/0]).
%% Pure ingest-guard seam (reorder spec Hard sequencing — eunit).
-export([reorder_ingest/2]).
-export([
    init/1,
    handle_call/3,
    handle_cast/2,
    handle_info/2,
    terminate/2,
    code_change/3
]).
%% Exported for eunit: drives ONE listener so the test can assert the
%% refreshed value lands on top-level protocol options rather than in env.
-export([refresh_http_idle_timeout_for/2]).

%% Worker capacity override read seam (worker-capacity-override spec
%% Part 1). Absent key = no override, hence the defaulted accessor.
-export([worker_capacity_overrides/0]).

%% Entitlement knobs (2026-12-03): hide_unentitled filters /v1/models,
%% strict refuses dispatch when every key is freshly denied. Missing
%% group = both OFF (the shipped default).
-export([entitlement_hide_unentitled/0, entitlement_strict/0]).
%% Exported for eunit: the settings-group validator.
-export([validate_entitlement/1]).

-define(SERVER, ?MODULE).
-define(DEFAULT_POLL_MS, 2000).
%% Spell this key consistently with the deferred pool-side reader
%% (effective_capacity/2 in janus_worker_pool): a -define is module-local,
%% so that module repeats the literal. A typo at either site is silently
%% inert rather than a compile error — worth knowing before renaming.
-define(PT_WORKER_CAPACITY, {janus, worker_capacity_cfg}).

-record(state, {
    ready = false :: boolean(),
    generation = 0 :: non_neg_integer(),
    poll_ms = ?DEFAULT_POLL_MS :: pos_integer(),
    poll_ref :: reference() | undefined,
    db_available = false :: boolean(),
    snapshot_only = false :: boolean()
}).

%%--------------------------------------------------------------------
%% API
%%--------------------------------------------------------------------

-spec start_link() -> {ok, pid()} | {error, term()}.
start_link() ->
    gen_server:start_link({local, ?SERVER}, ?MODULE, [], []).

-spec generation() -> non_neg_integer().
generation() ->
    case janus_catalog:generation() of
        0 ->
            try
                gen_server:call(?SERVER, generation, 5000)
            catch
                exit:{noproc, _} -> 0;
                exit:{timeout, _} -> 0
            end;
        Gen ->
            Gen
    end.

-spec get_catalog() -> janus_catalog:published() | undefined.
get_catalog() ->
    janus_catalog:get().

-spec ready() -> boolean().
ready() ->
    try
        gen_server:call(?SERVER, ready, 5000)
    catch
        exit:{noproc, _} -> false;
        exit:{timeout, _} -> false
    end.

-spec reload() -> ok | {error, term()}.
reload() ->
    gen_server:call(?SERVER, reload, 30000).

%%--------------------------------------------------------------------
%% gen_server
%%--------------------------------------------------------------------

init([]) ->
    PollMs = poll_ms(),
    State0 = #state{poll_ms = PollMs},
    State1 = boot_load(State0),
    %% If boot never published (DB+snapshot miss), still resolve fleet
    %% once from env so JANUS_FLEET_ENABLED keeps working offline.
    %%
    %% DEFERRED for the same reason publish_catalog/2 defers it: this runs
    %% inside init/1 while the parent supervisor is still waiting for us, so
    %% a direct start_child would deadlock. `publish_catalog` already queued
    %% the message on the ready path; this covers the not-ready one.
    case State1#state.ready of
        true -> ok;
        false -> _ = erlang:send_after(0, self(), maybe_start_fleet)
    end,
    State = schedule_poll(State1),
    logger:info(#{
        what => janus_config_started,
        ready => State#state.ready,
        generation => State#state.generation,
        poll_ms => PollMs,
        db_available => State#state.db_available
    }),
    {ok, State}.

handle_call(generation, _From, State) ->
    {reply, State#state.generation, State};
handle_call(ready, _From, State) ->
    {reply, State#state.ready, State};
handle_call(reload, _From, State) ->
    {Reply, NewState} = do_reload(State, force),
    {reply, Reply, NewState};
handle_call(_Req, _From, State) ->
    {reply, {error, unknown}, State}.

handle_cast(_Msg, State) ->
    {noreply, State}.

%% Fleet children start once, after the first settings distribute has been
%% applied and init/1 has returned (see publish_catalog/2 for why this can
%% never be a direct call).
handle_info(maybe_start_fleet, State) ->
    _ = maybe_start_fleet_once(),
    {noreply, State};
handle_info(poll_config, State) ->
    {_Reply, State1} = do_reload(State, poll),
    {noreply, schedule_poll(State1#state{poll_ref = undefined})};
%% Postgres NOTIFY forwarded by db listener (several common shapes).
handle_info({notification, _Conn, _Pid, _Channel, <<"janus_config">>}, State) ->
    {_Reply, NewState} = do_reload(State, notify),
    {noreply, NewState};
handle_info({notification, _Conn, _Pid, <<"janus_config">>, _Payload}, State) ->
    {_Reply, NewState} = do_reload(State, notify),
    {noreply, NewState};
handle_info({epgsql, _Conn, {notification, Channel, _Payload}}, State) when
    Channel =:= <<"janus_config">>; Channel =:= janus_config
->
    {_Reply, NewState} = do_reload(State, notify),
    {noreply, NewState};
handle_info({epgsql, _Conn, {notification, _Pid, Channel, _Payload}}, State) when
    Channel =:= <<"janus_config">>; Channel =:= janus_config
->
    {_Reply, NewState} = do_reload(State, notify),
    {noreply, NewState};
handle_info(_Info, State) ->
    {noreply, State}.

terminate(_Reason, #state{poll_ref = Ref}) ->
    cancel_poll(Ref),
    ok.

code_change(_OldVsn, State, _Extra) ->
    {ok, State}.

%%--------------------------------------------------------------------
%% Internals
%%--------------------------------------------------------------------

boot_load(State) ->
    case try_fetch_catalog() of
        {ok, Gen, Rows} ->
            publish_catalog(Gen, Rows),
            State#state{ready = true, generation = Gen, db_available = true};
        {error, DbReason} ->
            case try_snapshot_boot() of
                {ok, Gen, Rows} ->
                    publish_catalog(Gen, Rows),
                    logger:warning(#{
                        what => janus_config_boot_from_snapshot,
                        generation => Gen,
                        db_reason => DbReason
                    }),
                    State#state{
                        ready = true,
                        generation = Gen,
                        db_available = false,
                        snapshot_only = true
                    };
                {error, SnapReason} ->
                    logger:warning(#{
                        what => janus_config_boot_not_ready,
                        db_reason => DbReason,
                        snapshot_reason => SnapReason
                    }),
                    State#state{ready = false, generation = 0, db_available = false}
            end
    end.

do_reload(State, Mode) ->
    case try_fetch_generation() of
        {ok, Gen} when Mode =:= poll, Gen =:= State#state.generation, State#state.ready ->
            {ok, State#state{db_available = true}};
        {ok, Gen} ->
            case try_fetch_rows() of
                {ok, Rows} ->
                    publish_catalog(Gen, Rows),
                    logger:info(#{
                        what => janus_config_reloaded,
                        mode => Mode,
                        generation => Gen,
                        previous => State#state.generation
                    }),
                    {ok, State#state{
                        ready = true,
                        generation = Gen,
                        db_available = true,
                        snapshot_only = false
                    }};
                {error, Reason} ->
                    logger:warning(#{
                        what => janus_config_reload_failed,
                        mode => Mode,
                        reason => Reason,
                        serving_generation => State#state.generation,
                        ready => State#state.ready
                    }),
                    {{error, Reason}, State#state{db_available = false}}
            end;
        {error, Reason} when State#state.ready ->
            %% Keep last good catalog; do not wipe.
            logger:warning(#{
                what => janus_config_db_unreachable,
                mode => Mode,
                reason => Reason,
                serving_generation => State#state.generation
            }),
            {{error, Reason}, State#state{db_available = false}};
        {error, Reason} ->
            logger:warning(#{
                what => janus_config_still_not_ready,
                mode => Mode,
                reason => Reason
            }),
            {{error, Reason}, State#state{ready = false, db_available = false}}
    end.

try_fetch_generation() ->
    call_db(get_generation, []).

try_fetch_rows() ->
    case call_db(fetch_catalog, []) of
        {ok, Rows} when is_map(Rows) ->
            {ok, Rows};
        {ok, Rows} ->
            {error, {bad_catalog, Rows}};
        {error, _} = Err ->
            Err;
        Other ->
            {error, {unexpected_fetch_catalog, Other}}
    end.

try_fetch_catalog() ->
    case try_fetch_generation() of
        {ok, Gen} ->
            case try_fetch_rows() of
                {ok, Rows} -> {ok, Gen, Rows};
                {error, _} = Err -> Err
            end;
        {error, _} = Err ->
            Err
    end.

%% Soft dependency on janus_db_conn — may be wired by the DB agent later.
call_db(Fun, Args) ->
    case code:ensure_loaded(janus_db_conn) of
        {module, janus_db_conn} ->
            case erlang:function_exported(janus_db_conn, Fun, length(Args)) of
                true ->
                    try
                        apply(janus_db_conn, Fun, Args)
                    catch
                        error:undef ->
                            {error, db_api_missing};
                        Class:Reason:Stack ->
                            {error, {Class, Reason, Stack}}
                    end;
                false ->
                    {error, db_api_missing}
            end;
        {error, _} ->
            {error, db_unavailable}
    end.

poll_ms() ->
    case os:getenv("JANUS_CONFIG_POLL_MS") of
        false ->
            ?DEFAULT_POLL_MS;
        "" ->
            ?DEFAULT_POLL_MS;
        Val ->
            try
                case list_to_integer(Val) of
                    N when N > 0 -> N;
                    _ -> ?DEFAULT_POLL_MS
                end
            catch
                _:_ -> ?DEFAULT_POLL_MS
            end
    end.

schedule_poll(#state{poll_ms = Ms, poll_ref = Old} = State) ->
    cancel_poll(Old),
    Ref = erlang:send_after(Ms, self(), poll_config),
    State#state{poll_ref = Ref}.

cancel_poll(undefined) ->
    ok;
cancel_poll(Ref) when is_reference(Ref) ->
    _ = erlang:cancel_timer(Ref),
    ok.

publish_catalog(Gen, Rows) when is_integer(Gen), is_map(Rows) ->
    ok = janus_catalog:publish(Gen, janus_catalog:build(Rows)),
    _ = maybe_write_snapshot(Gen, Rows),
    _ = distribute_settings(Rows),
    %% F9: fleet children start once after the first settings distribute
    %% (not from a cold PT miss / env-only supervisor init).
    %%
    %% DEFERRED, never called inline. publish_catalog/2 runs inside init/1
    %% (boot_load), and this process is a CHILD of janus_core_sup: calling
    %% `supervisor:start_child(janus_core_sup, ...)` from here asks that
    %% supervisor to start a child while it is still waiting for THIS
    %% child's init to return. That is a deadlock — the master hung forever
    %% with `JANUS_FLEET_ENABLED=true`, the VM up and listening on the dist
    %% port, the application tree never completing, and no error logged.
    %% A self-message runs after init returns, when the supervisor is free.
    _ = erlang:send_after(0, self(), maybe_start_fleet),
    ok.

%% Hand dashboard-managed settings (settings table) to their consumers.
%% Soft dependencies — the consumer app may not be running (or loaded)
%% on this node; a missing consumer is not an error.
distribute_settings(Rows) ->
    Settings = maps:get(settings, Rows, []),
    %% Clear raw PT for keys absent from this snapshot so a deleted
    %% row returns to env-only resolve (v1 has no delete API; still
    %% correct if rows are empty on a fresh DB).
    Present = [K || #{key := K} <- Settings],
    maybe_clear_absent(Present, <<"sched">>, fun janus_sched_knobs:put_sched_raw/1),
    maybe_clear_absent(Present, <<"model_sync">>, fun janus_sched_knobs:put_model_sync_raw/1),
    maybe_clear_absent(Present, <<"fleet">>, fun janus_sched_knobs:put_fleet_raw/1),
    maybe_clear_absent(Present, <<"worker_capacity">>, fun clear_worker_capacity/1),
    maybe_clear_absent(Present, <<"telemetry">>, fun clear_telemetry/1),
    maybe_clear_absent(Present, <<"flow_tail">>, fun clear_flow_tail/1),
    lists:foreach(
        fun
            (#{key := <<"failover">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        %% Same direct-PT convention as auto_router:
                        %% consumers read persistent_term, never casts.
                        persistent_term:put({janus, failover_cfg}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => failover
                        })
                end;
            (#{key := <<"sched">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        %% put_sched_raw → publish_resolved writes unary PT.
                        ok = janus_sched_knobs:put_sched_raw(Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => sched
                        })
                end;
            (#{key := <<"model_sync">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        ok = janus_sched_knobs:put_model_sync_raw(Map),
                        {Sec, _} = janus_sched_knobs:resolve_model_sync_interval(),
                        _ = (catch janus_model_sync:set_interval(Sec));
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => model_sync
                        })
                end;
            (#{key := <<"fleet">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        %% Desired only — never start/stop fleet_sup here (F5/F9).
                        ok = janus_sched_knobs:put_fleet_raw(Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => fleet
                        })
                end;
            %% Telemetry knobs (OpenTelemetry alignment spec). Map
            %% {"export": {"enabled": bool, "endpoint": str, ...},
            %%  "sampling": {"ratio": float}}.
            %%
            %% Default OFF, and an ABSENT key means off — the consumer
            %% (`janus_telemetry:enabled/0`) reads persistent_term with a
            %% false default, so a fresh DB, a deleted row and an explicit
            %% false all agree. The sampling ratio is the one field with a
            %% live effect today (the trace sampler reads it per root
            %% span); the export fields are consumed when the exporter
            %% lands.
            (#{key := <<"telemetry">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        case validate_telemetry(Map) of
                            ok ->
                                persistent_term:put({janus, telemetry_cfg}, Map);
                            {error, Why} ->
                                %% Bad value: FAIL CLOSED. Keeping the
                                %% previous config would leave telemetry
                                %% running (or off) on a value the
                                %% operator believes they replaced;
                                %% erasing makes the documented default
                                %% (off) the state, and the warning says
                                %% why. Loud beats stale.
                                _ = persistent_term:erase({janus, telemetry_cfg}),
                                logger:warning(#{
                                    what => janus_settings_bad_value,
                                    key => telemetry,
                                    reason => Why,
                                    action => telemetry_disabled
                                })
                        end;
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => telemetry
                        })
                end;
            %% Translation unblock knobs (translation spec 1.9): map
            %% {"tools": boolean} — default OFF preserves the legacy
            %% translate-blocked 400 until the operator flips it.
            (#{key := <<"translate">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        persistent_term:put({janus, translate_cfg}, Map),
                        %% The stream ceiling may have moved, and Cowboy
                        %% read idle_timeout ONCE at listener start. Without
                        %% this a hot raise would leave the HTTP layer
                        %% closing long streams at the old ceiling — a
                        %% silent stop with no status code and no log line,
                        %% which is the failure this whole knob exists to
                        %% avoid.
                        refresh_http_idle_timeout();
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => translate
                        })
                end;
            %% Modality enable knobs (spec M1.0c): map of modality
            %% name -> boolean. Missing key/all-false = all OFF (the
            %% shipped default); plugins read persistent_term.
            (#{key := <<"modality">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        persistent_term:put({janus, modality_cfg}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => modality
                        })
                end;
            %% Files API knob (2026-10-26): {"enabled": true} turns on
            %% /v1/files + file-janus-* materialization in the chat
            %% pipeline. Missing = OFF (shipped default).
            (#{key := <<"files">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        persistent_term:put({janus, files_cfg}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => files
                        })
                end;
            %% Entitlement knobs (2026-12-03): {"hide_unentitled":
            %% bool, "strict": bool}. Missing = both OFF (shipped
            %% default); janus_http_models and janus_lb read the PT.
            (#{key := <<"entitlement">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        case validate_entitlement(Map) of
                            {ok, Clean} ->
                                persistent_term:put({janus, entitlement_cfg}, Clean);
                            {error, Reason} ->
                                logger:warning(#{
                                    what => janus_settings_bad_value,
                                    key => entitlement,
                                    reason => Reason
                                })
                        end;
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => entitlement
                        })
                end;
            %% Curated per-model capability overrides (spec: janus-auto
            %% image routing). Map of public model name -> #{vision =>
            %% bool, ...}. janus_catalog:vision_capable/1 reads the PT.
            (#{key := <<"model_capabilities">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        persistent_term:put({janus, model_capabilities_cfg}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => model_capabilities
                        })
                end;
            %% Curated per-model token limits (Anthropic Models API
            %% parity). Map of public model name -> #{context_length =>
            %% int, max_output_tokens => int}. janus_catalog merges it
            %% over provider metadata and the models.dev snapshot.
            (#{key := <<"model_limits">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        persistent_term:put({janus, model_limits_cfg}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => model_limits
                        })
                end;
            %% models.dev snapshot (dashboard sync writes it): per-model
            %% community-maintained limits, joined by provider base_url.
            %% Lowest precedence in janus_catalog:listings_summary/0.
            (#{key := <<"models_dev">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        persistent_term:put({janus, models_dev_cfg}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => models_dev
                        })
                end;
            %% Worker capacity overrides (worker-capacity-override spec
            %% Part 1): JSON object of worker Erlang long name -> integer
            %% ceiling. Consumed by the pool's effective capacity
            %% resolution (spec Part 1 "Read path", effective_capacity/2 —
            %% lands with the read-path change); a missing/absent key
            %% means the declared capacity applies. No per-entry
            %% validation here — write-time validation is the
            %% dashboard's job; read time ignores malformed entries.
            (#{key := <<"worker_capacity">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        %% PT is written BEFORE the poke so the pool's
                        %% republish reads the new value. The put is GATED
                        %% on a real change: persistent_term:put/2 is
                        %% VM-wide (it invalidates every process's PT
                        %% references), and this clause re-enters on EVERY
                        %% settings generation bump, so an unconditional put
                        %% would pay that cost for unrelated key edits.
                        Old = persistent_term:get(?PT_WORKER_CAPACITY, undefined),
                        Changed = Old =/= Map,
                        Changed andalso persistent_term:put(?PT_WORKER_CAPACITY, Map),
                        poke_capacity_changed(Changed);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => worker_capacity
                        })
                end;
            (#{key := <<"auto_router">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        %% Write the shared persistent_term key janus_auto's
                        %% normalized/0 merges over sys.config. A direct PT
                        %% write (not a gen_server cast) is immune to start
                        %% order: janus_core boots before janus_http, and a
                        %% cast to the then-unregistered janus_auto name
                        %% would be silently dropped.
                        persistent_term:put({janus, auto_cfg_db}, Map);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => auto_router
                        })
                end;
            %% Reorder-loop knobs (reorder spec D7 / Hard sequencing).
            %% GATEWAY-SIDE INGEST GUARD: `enabled=true` is REFUSED while
            %% migration 018_usage_attempt_rows is not applied (the
            %% TF-A.0b per-attempt rows must be flowing BEFORE the loop
            %% can reorder tiers — a mixed cluster's legacy rows would
            %% bias terminal_count). Knob-only rejection (r10): log +
            %% alert + /stats counter; the REST of this payload (and
            %% every unrelated settings key) still distributes.
            (#{key := <<"auto_router_reorder">>, value := V}) ->
                case decode_json(V) of
                    {ok, Map} when is_map(Map) ->
                        {Verdict, Map1} = reorder_ingest(Map, reorder_attempt_rows()),
                        case Verdict of
                            refused ->
                                logger:error(#{
                                    what => janus_auto_reorder_enabled_refused,
                                    alert => true,
                                    reason => migration_018_not_applied
                                }),
                                bump_reorder_refused();
                            ok ->
                                ok
                        end,
                        %% NOTE (ocr medium): this PT key's consumer is
                        %% the DASHBOARD-side reorder loop (Task 2) —
                        %% it polls this flag as a pre-write mirror.
                        %% On the gateway side the refusal above IS the
                        %% enforcement; the PT write is observability
                        %% for /stats + the future loop reader.
                        persistent_term:put({janus, auto_reorder_cfg}, Map1);
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => auto_router_reorder
                        })
                end;
            %% Per-pick flow ring knob (Flow page): {"enabled": bool}.
            %% Missing = OFF (shipped default); janus_flow_tail:enabled/0
            %% reads the PT and falls back to JANUS_FLOW_TAIL. A valid
            %% JSON object without a boolean FAILS CLOSED — erase +
            %% warning, like telemetry: an operator who replaced the row
            %% must not leave the ring recording on a value they believe
            %% they changed.
            (#{key := <<"flow_tail">>, value := V}) ->
                case decode_json(V) of
                    {ok, #{<<"enabled">> := Flag} = Map} when is_boolean(Flag) ->
                        %% GATED on a real change: persistent_term:put/2
                        %% is VM-wide and this clause re-enters on EVERY
                        %% generation bump (same reasoning as
                        %% worker_capacity above).
                        Old = persistent_term:get({janus, flow_tail_cfg}, undefined),
                        Old =/= Map andalso persistent_term:put({janus, flow_tail_cfg}, Map),
                        ok;
                    {ok, Map} when is_map(Map) ->
                        _ = persistent_term:erase({janus, flow_tail_cfg}),
                        logger:warning(#{
                            what => janus_settings_bad_value,
                            key => flow_tail,
                            action => flow_tail_disabled
                        });
                    _ ->
                        logger:warning(#{
                            what => janus_settings_bad_value, key => flow_tail
                        })
                end;
            (_) ->
                ok
        end,
        Settings
    ),
    %% Even with no model_sync row, apply env/default interval once so
    %% the clamp (§9) is live without a dashboard write.
    maybe_apply_model_sync_interval(Present),
    %% Refresh cached sched resolve + unary PT (env-only boots included).
    _ = (catch janus_sched_knobs:publish_resolved()),
    ok.

maybe_clear_absent(Present, Key, PutFun) ->
    case lists:member(Key, Present) of
        true -> ok;
        false -> PutFun(undefined)
    end.

%% @doc Live worker capacity overrides (worker long name -> ceiling).
%% Absent key is the NORMAL state (no override row), so this is a
%% defaulted read: a bare `persistent_term:get/1` would raise `badarg`
%% inside the pool gen_server and take the scheduler down.
-spec worker_capacity_overrides() -> map().
worker_capacity_overrides() ->
    persistent_term:get(?PT_WORKER_CAPACITY, #{}).

%% Entitlement knobs read at request/list time. Absent group and absent
%% flags both read as false: the shipped behaviour is unchanged until the
%% operator flips them from the dashboard.
entitlement_hide_unentitled() ->
    maps:get(<<"hide_unentitled">>, entitlement_cfg(), false).

entitlement_strict() ->
    maps:get(<<"strict">>, entitlement_cfg(), false).

entitlement_cfg() ->
    persistent_term:get({janus, entitlement_cfg}, #{}).

%% Reject rather than coerce: a truthy string ("yes") silently becoming
%% true would hide models the operator meant to keep listed. Only the two
%% known flags are stored; unknown keys are ignored here because the
%% dashboard PUT already refuses them.
validate_entitlement(Map) ->
    Keys = [<<"hide_unentitled">>, <<"strict">>],
    Clean = lists:foldl(fun(K, Acc) -> Acc#{K => maps:get(K, Map, false)} end, #{}, Keys),
    case [K || K := V <- Clean, not is_boolean(V)] of
        [] -> {ok, Clean};
        [K | _] -> {error, {not_a_boolean, K}}
    end.

%% maybe_clear_absent/3 only ever calls this with `undefined`.
%% Telemetry config validation. Reject rather than coerce: a ratio of
%% "0.5x" silently becoming 0.05 would look like working telemetry that
%% samples a tenth of what the operator asked for.
validate_telemetry(Map) ->
    Sampling = maps:get(<<"sampling">>, Map, #{}),
    Export = maps:get(<<"export">>, Map, #{}),
    case {is_map(Sampling), is_map(Export)} of
        {false, _} ->
            {error, sampling_not_an_object};
        {_, false} ->
            {error, export_not_an_object};
        _ ->
            validate_ratio(maps:get(<<"ratio">>, Sampling, 0.05))
    end.

validate_ratio(R) when is_float(R), R >= 0.0, R =< 1.0 -> ok;
validate_ratio(R) when is_integer(R), R >= 0, R =< 1 -> ok;
validate_ratio(R) -> {error, {bad_sampling_ratio, R}}.

%% Absent telemetry row => off. Erase so the consumer sees its default.
-spec clear_telemetry(term()) -> ok.
clear_telemetry(_Present) ->
    persistent_term:erase({janus, telemetry_cfg}),
    ok.

%% Absent flow_tail row => back to the boot env (JANUS_FLOW_TAIL), which
%% is what a fresh boot resolves. erase/1 on a missing key returns false
%% and costs nothing.
-spec clear_flow_tail(term()) -> ok.
clear_flow_tail(_Present) ->
    _ = persistent_term:erase({janus, flow_tail_cfg}),
    ok.

-spec clear_worker_capacity(undefined) -> ok.
clear_worker_capacity(undefined) ->
    %% Erase (not put(undefined)): a stale override must not survive
    %% deletion of the settings row. erase/1 RETURNS false on a missing
    %% key, which is also the poke gate — no override is the common
    %% deployment, and an unrelated settings edit must not move the
    %% scheduler's snapshot generation.
    Erased = persistent_term:erase(?PT_WORKER_CAPACITY),
    %% Same poke as the write path: a REMOVED override must also land
    %% within the dirty-flush window, not wait for the 30 s tick.
    poke_capacity_changed(Erased).

%% Mark the pool dirty so `build_snapshot/1` republishes on the
%% <= 250 ms flush instead of waiting for the 30 s tick or an unrelated
%% worker event (spec Part 1 "Read path" — staleness is real).
%% Changed=false skips the cast entirely: every generation bump runs
%% distribute_settings/1, so an unconditional poke would republish an
%% identical snapshot on every unrelated key edit and every boot.
%% Inner tag `capacity_changed` has an explicit handle_cast clause in
%% janus_worker_pool — the `{sched, 2, Unknown}` catch-all there drops
%% AND counts unrecognised tags, so a rename is invisible, not loud.
%% No catch: gen_server:cast/2 returns ok immediately for a local atom
%% destination even when that name is unregistered, so it cannot raise
%% here and a catch would be dead code (mirroring release/1's catch, which
%% guards a DIFFERENT shape — a call, not a cast).
-spec poke_capacity_changed(boolean()) -> ok.
poke_capacity_changed(true) ->
    ok = gen_server:cast(janus_worker_pool, {sched, 2, capacity_changed});
poke_capacity_changed(false) ->
    ok.

maybe_apply_model_sync_interval(Present) ->
    case lists:member(<<"model_sync">>, Present) of
        true ->
            ok;
        false ->
            {Sec, _} = janus_sched_knobs:resolve_model_sync_interval(),
            _ = (catch janus_model_sync:set_interval(Sec)),
            ok
    end.

%% Start janus_fleet_sup at most once per boot after first distribute.
maybe_start_fleet_once() ->
    case janus_role:get() of
        worker ->
            ok;
        master ->
            case persistent_term:get({janus, fleet_boot_done}, false) of
                true ->
                    ok;
                false ->
                    Enabled = janus_sched_knobs:fleet_boot_enabled(),
                    ok = janus_sched_knobs:put_fleet_effective(Enabled),
                    case Enabled of
                        true ->
                            case start_fleet_child() of
                                ok ->
                                    persistent_term:put({janus, fleet_boot_done}, true),
                                    ok;
                                {error, _} ->
                                    %% Leave boot_done false so the next
                                    %% publish can retry (ocr High).
                                    ok
                            end;
                        false ->
                            persistent_term:put({janus, fleet_boot_done}, true),
                            ok
                    end
            end
    end.

start_fleet_child() ->
    Child = #{
        id => janus_fleet_sup,
        start => {janus_fleet_sup, start_link, []},
        restart => transient,
        shutdown => 5000,
        type => supervisor,
        modules => [janus_fleet_sup]
    },
    case supervisor:start_child(janus_core_sup, Child) of
        {ok, _} ->
            logger:info(#{what => janus_fleet_started_after_settings}),
            ok;
        {ok, _, _} ->
            logger:info(#{what => janus_fleet_started_after_settings}),
            ok;
        {error, {already_started, _}} ->
            ok;
        {error, already_present} ->
            ok;
        {error, Reason} ->
            logger:error(#{what => janus_fleet_start_failed, reason => Reason}),
            {error, Reason}
    end.

%% Re-apply Cowboy's idle_timeout after the stream ceiling changed.
%% set_env is cheap and idempotent; a listener that is not running (boot,
%% or a stopped node) is simply skipped. Total: never fails a config
%% reload over a cosmetic refresh.
%% idle_timeout is a TOP-LEVEL protocol option, not an entry in the `env`
%% sub-map. cowboy:set_env/3 writes through to env — so using it here set
%% env.idle_timeout, which Cowboy never reads, and every long stream kept
%% dying at the boot-time ceiling while the code looked correct. The value
%% has to be replaced on the protocol options themselves through ranch.
refresh_http_idle_timeout() ->
    Value = janus_http_sup:idle_timeout_ms(),
    lists:foreach(
        fun(Ref) -> refresh_http_idle_timeout_for(Ref, Value) end,
        janus_http_sup:listener_refs()
    ),
    ok.

%% Exported so a test can drive one throwaway listener and prove the value
%% reaches the TOP-LEVEL protocol options (see
%% janus_config_idle_refresh_tests). Total: a listener that is not running
%% is not an error, because a config reload must not fail on it.
refresh_http_idle_timeout_for(Ref, Value) ->
    case catch ranch:get_protocol_options(Ref) of
        Opts when is_map(Opts) ->
            case catch ranch:set_protocol_options(Ref, Opts#{idle_timeout => Value}) of
                ok ->
                    ok;
                Other ->
                    %% The bug this fixes WAS a silent no-op that still
                    %% reported success, so this path must not repeat it:
                    %% an operator who raised the ceiling deserves to know
                    %% the listener did not take it.
                    logger:warning(#{
                        what => janus_http_idle_timeout_refresh_failed,
                        listener => Ref,
                        wanted => Value,
                        reason => Other
                    }),
                    {error, Other}
            end;
        Other ->
            %% Not running is normal and not worth a line. ranch replies
            %% `undefined` (not an exit) when the ref was never started, and
            %% this runs on EVERY settings reload, so logging it would be
            %% recurring noise on a worker with no HTTP face.
            case Other of
                {'EXIT', _} ->
                    ok;
                undefined ->
                    ok;
                _ ->
                    logger:notice(#{
                        what => janus_http_idle_timeout_no_listener,
                        listener => Ref,
                        reason => Other
                    }),
                    ok
            end
    end.

decode_json(Bin) when is_binary(Bin) ->
    try
        thoas:decode(Bin)
    catch
        _:_ -> {error, bad_json}
    end;
decode_json(Term) when is_map(Term) ->
    {ok, Term};
decode_json(_) ->
    {error, bad_json}.

%%--------------------------------------------------------------------
%% auto_router_reorder ingest guard (reorder spec Hard sequencing)
%%--------------------------------------------------------------------

%% Tolerant TF-A.0b capability read (janus_usage memoizes once true;
%% a DB hiccup reads false = refuse — fail-closed on the KNOB only).
reorder_attempt_rows() ->
    try
        janus_usage:usage_attempt_rows()
    catch
        _:_ -> false
    end.

%% PURE knob-only rejection (eunit seam): `enabled=true` with the
%% TF-A.0b marker absent -> the payload ships with `enabled => false`
%% (THE KNOB is rejected; intervals/thresholds in the same map and
%% every unrelated settings key still distribute). Anything else
%% passes through verbatim.
-spec reorder_ingest(map(), boolean()) -> {ok | refused, map()}.
reorder_ingest(#{<<"enabled">> := true} = Map, false) when is_map(Map) ->
    {refused, Map#{<<"enabled">> => false}};
reorder_ingest(Map, _AttemptRows) when is_map(Map) ->
    {ok, Map}.

%% Refusal counter (persistent_term, single writer = this gen_server —
%% serialized by the mailbox, so a plain read-modify-write is safe).
%% Surfaced as `reorder_enabled_refused_total` in /stats.
bump_reorder_refused() ->
    N =
        try
            persistent_term:get({janus, reorder_refused_total}, 0)
        catch
            _:_ -> 0
        end,
    persistent_term:put({janus, reorder_refused_total}, N + 1),
    ok.

maybe_write_snapshot(Gen, Rows) ->
    case code:ensure_loaded(janus_snapshot) of
        {module, janus_snapshot} ->
            Term = snapshot_term(Gen, Rows),
            case janus_snapshot:write_snapshot(Term) of
                ok ->
                    ok;
                {error, Reason} ->
                    logger:debug(#{what => janus_snapshot_write_skipped, reason => Reason}),
                    ok
            end;
        {error, _} ->
            ok
    end.

snapshot_term(Gen, Rows) ->
    maps:merge(Rows, #{generation => Gen}).

try_snapshot_boot() ->
    case code:ensure_loaded(janus_snapshot) of
        {module, janus_snapshot} ->
            case janus_snapshot:load_latest() of
                {ok, Catalog, Meta} ->
                    {Gen, Rows} = catalog_from_snapshot(Catalog, Meta),
                    {ok, Gen, Rows};
                {error, _} = Err ->
                    Err
            end;
        {error, _} ->
            {error, snapshot_unavailable}
    end.

catalog_from_snapshot(Catalog, Meta) when is_map(Catalog) ->
    Gen =
        case maps:get(generation, Catalog, undefined) of
            G when is_integer(G) -> G;
            _ ->
                case Meta of
                    #{generation := G} when is_integer(G) -> G;
                    _ -> 0
                end
        end,
    Rows = maps:without([generation], Catalog),
    {Gen, Rows};
catalog_from_snapshot(Catalog, Meta) ->
    Gen = maps:get(generation, Meta, 0),
    {Gen, Catalog}.
