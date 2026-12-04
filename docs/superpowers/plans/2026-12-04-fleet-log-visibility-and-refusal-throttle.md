# Fleet Log Visibility + Refusal Log Throttle Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make worker log rings visible in the dashboard (today only the master's ring is scraped, so worker warnings are invisible), and stop repeated entitlement refusals from flooding the master log ring (~3,600 near-identical warnings/24h observed in production).

**Architecture:** Two independent parts. Part A relays each worker's `janus_log_tail` ring to the master over the existing Erlang distribution (bounded `rpc:call`, master-side ETS cache), exposes it as an additive `workers` section on `GET /stats/logs`, and teaches the dashboard log puller to ingest those events as pseudo-nodes keyed by the worker's short node name — reusing the existing per-node high-water/restart machinery unchanged. Part B adds a pure per-key throttle seam in `janus_lb` and applies it to the three `janus_entitlement_refused` warning sites only; counters and refusal behavior are untouched.

**Tech Stack:** Erlang/OTP (cowboy admin plane, ETS, gen_server), Python asyncio dashboard (`nodes.py` log puller), Postgres (`gateway_log_events`, existing `UNIQUE (node, idx, ts)`), EUnit + pytest.

**Spec:** No standalone spec; this plan is the design record. Evidence: 2026-12-04 fleet sweep — `gateway_log_events` contains only node `aliyun` (master); `gateway_nodes` has one row; workers run no reachable `:8090` (loopback-only by design, `janus_http_sup:worker_http_children/3`). Refusal volume: `gateway_log_events` 24h warnings dominated by `janus_entitlement_refused` for two models.

## Global Constraints

- Public repo: no host names, IPs, node names from the real fleet, or operator identity in code, tests, or commit messages. Test fixtures use invented names (`w1`, `m1`).
- New capability ships behind a settings/env knob, default OFF; knob-off `/stats/logs` response is byte-identical to today (AGENTS.md iron rule). Knob: env `JANUS_WORKER_LOG_RELAY` (read once into `persistent_term` at module use, following the `janus_worker_pool` env-gate pattern).
- Additive wire changes only; rolling-deploy safe: an old worker (no relay export) or old master (no `workers` key) must degrade to today's behavior, never an error.
- `#{}` matches every map — use `map_size/1` for emptiness. `enabled`-style booleans on the wire are `true`/`false` JSON; SMALLINT rules apply only to SQL catalog columns (not used here).
- No new files over ~1500 lines; do NOT grow `janus_worker_pool.erl` (4225 lines, over hard budget) — the relay reader lives in `janus_log_tail.erl`.
- One logical change per commit; `ocr review --audience agent` before each commit (hooks: `git config core.hooksPath .githooks`).
- Production is never mutated by verification: read-only curl/logs only. Live E2E happens on the operator's dev mirror or after a normal deploy, never by poking prod.
- Erlang comments/docs/commits in English.

## Review Focus

- A worker that is down, partitioned, or running an old beam must not stall or 500 the master's `/stats/logs` (bounded RPC, catch-all → empty page for that worker). Pinned in Task 1.
- Knob off ⇒ zero RPCs, zero wire change: byte-identical `/stats/logs`. Pinned in Tasks 1–2.
- Two workers restarting independently must not reset each other's high-water marks (per-pseudo-node state). Pinned in Task 4.
- A malformed/absent `workers` section from an old master must not break the dashboard puller or drop master events. Pinned in Task 4.
- Throttle must suppress only log lines: refusal counters (`entitlement_refused`) and the `{entitlement_unavailable, …}` error path stay exact; a NEW (provider, model) key logs immediately even mid-window. Pinned in Task 5.

## File Structure

- Modify: `gateway/apps/janus_core/src/janus_log_tail.erl` — add `node_page/1` (local boot-stamped page) and `relay_pages/0` (master-side bounded fan-out + cache). Same responsibility (log ring), no new module.
- Modify: `gateway/apps/janus_http/src/janus_gateway_stats.erl` — `[<<"logs">>]` handler adds the `workers` section when the knob is on.
- Create: `gateway/apps/janus_core/test/janus_log_tail_relay_tests.erl` — pure-seam EUnit.
- Modify: `dashboard/app/nodes.py` — `_log_pull_task` ingests relayed worker pages as pseudo-nodes (negative nid keyspace).
- Create: `dashboard/app/tests/test_log_pull_workers.py` — pytest with a fake fetch + in-memory mark state.
- Modify: `gateway/apps/janus_core/src/janus_lb.erl` — `refusal_log_allowed/3` pure seam + call-site wrappers at the three warning sites (~lines 779, 872, 984).
- Create: `gateway/apps/janus_core/test/janus_lb_refusal_throttle_tests.erl`.

Part A tasks (1–4) and Part B tasks (5–6) are independent; either can ship alone.

---

### Task 1: Worker log ring relay seam (`janus_log_tail`)

**Files:**
- Modify: `gateway/apps/janus_core/src/janus_log_tail.erl`
- Test: `gateway/apps/janus_core/test/janus_log_tail_relay_tests.erl`

**Interfaces:**
- Produces: `janus_log_tail:node_page(Limit :: non_neg_integer()) -> #{node => binary(), started_at => integer(), events => [map()], total => non_neg_integer()}` — local read, safe on master AND worker. `node` is the short node name (`hd(binary:split(atom_to_binary(node(), utf8), <<"@">>))`), `started_at` is unix seconds of this beam's boot (same source `/stats` uses for `started_at`; find it via `rg -n "started_at" gateway/apps/janus_http/src/janus_http_stats.erl` and reuse that helper).
- Produces: `janus_log_tail:relay_pages(Limit) -> [Page]` where `Page` is the `node_page/1` shape. Master-only; knob-off returns `[]` without any RPC. Worker list comes from `janus_worker_pool:sched_stats()` → `maps:get(workers, …, [])`, rows with `status => up` and `node` an atom or binary (normalize with `binary_to_atom`/`to_bin` as needed). Per worker: `rpc:call(Node, janus_log_tail, node_page, [Limit], 2000)` inside try/catch; `{badrpc, _}` or exit ⇒ skip that worker (no error entry on the wire — absence is the signal, dashboard treats it as "no data this cycle").
- Produces: `janus_log_tail:relay_enabled() -> boolean()` — env knob `JANUS_WORKER_LOG_RELAY` (`"1"`/`"true"` ⇒ true), cached in `persistent_term` key `{janus, worker_log_relay}` on first read, following the existing env-gate pattern in `janus_worker_pool` (`rg -n "persistent_term" gateway/apps/janus_core/src/janus_worker_pool.erl` for the idiom).

- [ ] **Step 1: Characterization EUnit for the existing seam** — `recent/2` on a live ring: start `janus_log_tail:start_link()`, `push/1` three events with distinct levels, assert `recent(2, undefined)` returns newest-first, length 2, and `total = 3`. Run: `cd gateway && rebar3 eunit --module=janus_log_tail_relay_tests`. Expected: PASS (this pins today's behavior before extending the module).
- [ ] **Step 2: Write failing tests for the new seams** in the same module:
  - `node_page_test_`: with the ring from Step 1, `node_page(10)` returns a map with binary `node` (no `@`), integer `started_at > 0`, 3 events, `total = 3`.
  - `relay_knob_off_test_`: ensure knob unset/false, `relay_pages(100) =:= []`.
  - `relay_badrpc_test_`: pure helper `relay_fetch(Node, Limit, RpcFun)` (inject the RPC as a fun so no distribution is needed in EUnit): `RpcFun` returning `{badrpc, nodedown}` ⇒ `skip`; returning a valid page ⇒ `{ok, Page}`; a page missing `events` ⇒ `skip`.
- [ ] **Step 3: Run to verify the new tests fail** — `rebar3 eunit --module=janus_log_tail_relay_tests`. Expected: FAIL, function undefined.
- [ ] **Step 4: Implement** `node_page/1`, `relay_enabled/0`, `relay_fetch/3` (exported for EUnit), and `relay_pages/1` composing them over `sched_stats()` workers. `relay_pages` runs the RPCs sequentially — 4 workers × ≤2s is inside the dashboard's 3s GET budget only when workers are healthy; use a 1500ms RPC timeout so worst case (all down) stays under the puller's fetch deadline. No cache in this task (YAGNI — single-flight puller means at most one fan-out in flight).
- [ ] **Step 5: Run full gates** — `rebar3 eunit --module=janus_log_tail_relay_tests` PASS; `rebar3 compile` and `rebar3 fmt --check` clean; `./scripts/verification/assert_eunit_nonempty.sh` PASS.
- [ ] **Step 6: OCR + commit** — `ocr review --audience agent`, resolve findings, then commit: `logs: worker log-ring relay seam in janus_log_tail (knob-off, default off)`.

### Task 2: `/stats/logs` additive `workers` section

**Files:**
- Modify: `gateway/apps/janus_http/src/janus_gateway_stats.erl` (the `[<<"logs">>]` clause, ~line 109)
- Test: `gateway/apps/janus_core/test/janus_log_tail_relay_tests.erl` (assembler is pure, keep tests beside Task 1's)

**Interfaces:**
- Consumes: `janus_log_tail:relay_enabled/0`, `janus_log_tail:relay_pages/1` from Task 1.
- Produces: wire shape `GET /stats/logs?limit=N` → `{"events": [...], "total": T, "workers": [Page, ...]}` — `workers` key present ONLY when `relay_enabled()` is true. `Page` = Task 1's `node_page` JSON (atom keys become binary via the existing `reply_json` encoder).
- Produces: pure assembler `logs_json(Events :: [map()], Total :: integer(), RelayOn :: boolean(), WorkerPages :: [map()]) -> map()` exported for EUnit from `janus_gateway_stats` (same pattern as `sched_json/1`).

- [ ] **Step 1: Write failing EUnit** `logs_json_test_`: `logs_json([e1], 1, false, [])` has exactly keys `events, total` (no `workers`); `logs_json([e1], 1, true, [])` includes `workers => []`; `logs_json([], 0, true, [Page])` passes `Page` through untouched.
- [ ] **Step 2: Run to verify FAIL** — function undefined.
- [ ] **Step 3: Implement** `logs_json/4` and rewrite the handler clause to: read local `recent/2` as today, compute `RelayOn = janus_log_tail:relay_enabled()`, `Pages = case RelayOn of true -> janus_log_tail:relay_pages(Limit); false -> [] end`, reply `logs_json(...)`. When the knob is on but this node is a worker (`janus_role:get() =:= worker`), `relay_pages` still returns `[]` — guard inside `relay_pages` via role check so a worker's optional loopback admin never fans out.
- [ ] **Step 4: Run gates** — module EUnit PASS, `rebar3 compile`, `rebar3 fmt --check`, nonempty gate PASS.
- [ ] **Step 5: Wire-level check on the SQLite mock fleet** — run `./scripts/verification/video_relay_e2e.sh` from `gateway/` to prove the boot path is undisturbed (it boots the gateway with the admin plane). Then manual: boot per that script's harness with `JANUS_WORKER_LOG_RELAY` unset, `curl -s -H "Authorization: Bearer $JANUS_STATS_TOKEN" localhost:8090/stats/logs | jq 'has("workers")'` ⇒ `false`; with `JANUS_WORKER_LOG_RELAY=1` ⇒ `true` and `workers: []` (no workers on the mock fleet). Record commands in the commit body.
- [ ] **Step 6: OCR + commit** — `stats: additive workers section on /stats/logs behind JANUS_WORKER_LOG_RELAY`.

### Task 3: Dashboard puller — ingest relayed worker pages

**Files:**
- Modify: `dashboard/app/nodes.py` (`_log_pull_task` ~line 528, `spawn_log_pull` ~line 672)
- Test: `dashboard/app/tests/test_log_pull_workers.py`

**Interfaces:**
- Consumes: Task 2's wire shape (`workers` optional list of `{node, started_at, events, total}`).
- Produces: worker events stored in `gateway_log_events` with `node = <worker short name>` — no schema change (`UNIQUE (node, idx, ts)` already tolerates per-boot idx resets). Pseudo-node id key: `-(crc32(short_name) & 0x7FFFFFFF) - 1` via helper `worker_pseudo_nid(name: str) -> int` (deterministic, never collides with real BIGSERIAL ids which are positive). High-water/started-at/in-flight state uses the existing dicts keyed by this pseudo-nid — no new state machinery.

- [ ] **Step 1: Refactor for testability, no behavior change** — extract the per-page ingest body of `_log_pull_task` (parse → restart check → insert → mark advance) into `async def _ingest_log_page(nid: int, name: str, events: list, started_at: Any, fetch_ok: bool) -> None`. `_log_pull_task` calls it once with the master page exactly as before. Run existing lint/typecheck: `cd dashboard && scripts/lint_all.sh`. Expected: PASS, no behavior change.
- [ ] **Step 2: Write failing pytest** (`pytest-asyncio`, monkeypatch the DB insert and `_get_json`):
  - `test_worker_pages_become_pseudo_nodes`: fake fetch returns master events + `workers: [{"node": "w1", "started_at": 100, "events": [...], "total": 1}]`; assert inserts carry `node="w1"` and marks advanced under `worker_pseudo_nid("w1")`, master mark unaffected.
  - `test_absent_workers_key_is_noop`: response without `workers` (old master) ⇒ master ingest unchanged, no worker inserts, no exception.
  - `test_worker_restart_resets_only_its_mark`: two cycles, `w1` `started_at` changes, `w2` unchanged ⇒ only `w1`'s mark resets.
  - `test_worker_absent_from_page_keeps_mark`: cycle 2 omits `w1` (worker down) ⇒ `w1` mark retained, no reset (absence ≠ restart).
  - `test_pseudo_nid_negative_and_stable`: `worker_pseudo_nid("w1") < 0` and equal across calls.
- [ ] **Step 3: Run to verify FAIL** — `cd dashboard && python -m pytest app/tests/test_log_pull_workers.py -v`. Expected: FAIL (helper undefined / worker pages ignored).
- [ ] **Step 4: Implement** — after the master `_ingest_log_page`, loop `for page in payload.get("workers") or []:` validate `node` is a non-empty str without `@`… (accept and shorten if an `@` sneaks in: `name.split("@")[0]`), `events` a list; call `_ingest_log_page(worker_pseudo_nid(name), name, page["events"], page.get("started_at"), fetch_ok=True)`. Single-flight stays per REAL node (the master pull carries all workers) — do not add pseudo-nids to `_log_pull_in_flight`. Malformed page ⇒ count `events_dropped`, log one warning, continue (never poison the master batch; master ingest already committed its mark).
- [ ] **Step 5: Run gates** — pytest file PASS; `scripts/lint_all.sh` PASS (ruff + SPA typecheck/build).
- [ ] **Step 6: OCR + commit** — `logs: puller ingests relayed worker rings as pseudo-nodes`.

### Task 4: Part A end-to-end proof + knob documentation

**Files:**
- Modify: `gateway/README.md` (env table: `JANUS_WORKER_LOG_RELAY`, default off, one row)
- Modify: `docs/DEPLOY-WITH-AGENTS.md` (verification section: worker rings now visible when knob on)

**Interfaces:**
- Consumes: Tasks 1–3 deployed to the dev mirror (never prod).

- [ ] **Step 1: Deploy to the dev mirror** via the normal ship path (`scripts/deploy/fleet.sh deploy <tag>` against the mirror inventory), knob ON in the mirror's env file only.
- [ ] **Step 2: E2E assertions (read-only against the mirror):** generate a warning on a worker (e.g. dispatch a job that logs); within 2 poll cycles, `GET /api/logs?source=db&node=<worker-short-name>` returns it; `GET /api/logs?source=live` still merges; dashboard Logs page shows the worker in the node filter (real browser click-through per repo convention). Restart one worker: its events resume without duplicates (`SELECT node, idx, ts, count(*) FROM gateway_log_events GROUP BY 1,2,3 HAVING count(*) > 1` ⇒ 0 rows) and the other worker's mark is untouched.
- [ ] **Step 3: Knob-off regression:** flip the mirror env knob off, redeploy master only, confirm `/stats/logs` has no `workers` key and the puller logs no errors.
- [ ] **Step 4: OCR + commit docs** — `docs: JANUS_WORKER_LOG_RELAY knob and worker-ring verification path`. Include the exact curl/SQL commands used in the commit body.

### Task 5: Entitlement-refusal log throttle (`janus_lb`)

**Files:**
- Modify: `gateway/apps/janus_core/src/janus_lb.erl` (three warning sites ~779, ~872, ~984; new seam near `bump_stat/1` ~1097)
- Test: `gateway/apps/janus_core/test/janus_lb_refusal_throttle_tests.erl`

**Interfaces:**
- Produces: pure seam `refusal_log_allowed(Key :: term(), NowMs :: integer(), LastMap :: map()) -> {boolean(), map()}` — allowed when `Key` absent or `NowMs - Last >= 60_000`; on allow, `LastMap#{Key => NowMs}`; on suppress, map unchanged. Window constant `-define(REFUSAL_LOG_WINDOW_MS, 60_000).` No map pruning in the pure seam; the stateful wrapper (Step 4) caps the ETS table at 1000 keys by dropping the oldest entry on insert when full (keys are `{ProviderId, ModelBin}` — bounded by catalog size in practice).
- Produces: `log_entitlement_refused(ProviderId, ModelBin, Excluded :: integer()) -> ok` — bumps nothing (call sites keep their existing `bump_stat(entitlement_refused)`), checks the throttle via ETS table `janus_lb_refusal_log` (created lazily in the same place `?ENT_STATS` is created — find with `rg -n "ENT_STATS" gateway/apps/janus_core/src/janus_lb.erl`), and emits today's exact warning map plus `suppressed_since_last` count when > 0 (per-key counter in the same ETS row; additive field, knob-free: this is log hygiene, not a capability — behavior of requests is unchanged).

- [ ] **Step 1: Write failing EUnit** for the pure seam:
  - first occurrence ⇒ `{true, #{k := 1000}}`
  - same key at +59_999ms ⇒ `{false, unchanged}`
  - same key at +60_000ms ⇒ `{true, updated}`
  - different key mid-window ⇒ `{true, …}` (new bindings log immediately)
  - empty `LastMap` checked with `map_size/1` semantics (a `#{}` pattern would match everything — the implementation must not branch on `#{}`).
- [ ] **Step 2: Run to verify FAIL** — `rebar3 eunit --module=janus_lb_refusal_throttle_tests`.
- [ ] **Step 3: Implement the pure seam**, run module EUnit PASS.
- [ ] **Step 4: Implement the stateful wrapper** `log_entitlement_refused/3` and replace ONLY the `logger:warning(#{what => janus_entitlement_refused, …})` expressions at the three sites with the wrapper call. The `{error, {entitlement_unavailable, …}}` returns and `bump_stat` calls are untouched — assert this by diff review: the commit diff must show zero changes to lines containing `entitlement_unavailable` or `bump_stat`.
- [ ] **Step 5: Characterization on the refusal path** — extend `gateway/apps/janus_http/test/janus_failover_entitlement_codes_tests.erl` (or the nearest existing entitlement suite; locate with `rg -ln "entitlement_unavailable" gateway/apps/*/test`) with a case asserting the error tuple is unchanged and `janus_lb:stats()` `entitlement_refused` increments on EVERY refusal even when the log is suppressed (call the wrapper twice for the same key, assert counter +2).
- [ ] **Step 6: Run gates** — both EUnit modules PASS, `rebar3 compile`, `rebar3 fmt --check`, nonempty gate PASS, line-budget script PASS (`janus_lb.erl` grows ~60 lines; confirm still under budget).
- [ ] **Step 7: OCR + commit** — `lb: throttle repeated entitlement-refused warnings to one per key per minute`.

### Task 6: Part B live verification

**Files:** none (verification only; artifact = commands in commit body of Task 5 or a follow-up docs note).

- [ ] **Step 1: After normal deploy to the mirror**, drive repeated requests to a model whose keys are all denied (mirror catalog), ≥5 requests inside one minute.
- [ ] **Step 2: Assert:** exactly ONE `janus_entitlement_refused` warning for that (provider, model) in `gateway_log_events` for the window; `entitlement_refused` counter in `/stats` `lb` section rose by the number of requests; every request still got the same refusal status/body as before the change (capture one pre-change response on the mirror first).
- [ ] **Step 3: Record** the curl + SQL commands and outputs in `docs/DEPLOY-WITH-AGENTS.md` verification section (one short paragraph), OCR + commit.

---

## Out of scope (separate plans, per repo one-peel-per-commit rule)

- `janus_protocol_translate.erl` (5849 lines) and `janus_worker_pool.erl` (4225 lines) peels — each needs its own characterization-first plan; tracked next after this one.
- `markers` setting removal — gated on a production counter check (`auto-router-prompt-only.md`), cheap ride-along later.
- 4xx volume breakdown (`model_not_found` / `invalid_parameter_error`) — investigation, not a feature.