# Janus — Agent Instructions

Janus is an Erlang/OTP LLM gateway (data plane) with a Python/React
management plane in `dashboard/`. Most feature work touches both.


## Iron rules for this repository

This is a PUBLIC repository. NEVER commit user-specific or
deployment-specific content — no server IPs, domains, host names,
cloud names, SSH details, registry paths, private key material, or
the contents of `deploy/inventory.env`. The inventory file is
gitignored BY DESIGN; only its `.example` twin is committed, and the
example must contain placeholder values only. Before every commit,
check the diff for anything that names a real machine, provider
account, or operator identity — if a change needs fleet specifics to
work, those specifics belong in an env file or the dashboard
database, not in git.

## Core ideas

- **The gateway translates; it does not judge.** The data plane
  speaks standard protocols (OpenAI Chat/Responses, Anthropic
  Messages, the standard modality endpoint shapes) on both sides and
  translates between them. No provider-dialect adapters — a provider
  without standard-shaped endpoints does not ride the gateway.
- **Master / worker.** The master owns the front door, the catalog
  (Postgres → ETS) and the LB. Workers execute provider I/O and send
  stream chunks back as messages. Empty pool, dispatch failure, or a
  pre-first-byte worker loss falls back to master-local execution.
  In-flight worker loss aborts (`worker_lost`, no mid-stream retry).
- **Everything hot.** Config flows dashboard → Postgres on the
  master → generation bump → hot reload through persistent_term.
  Never edit `sys.config` on servers; never require a restart to
  change a knob.
- **Fail closed, fail LOUD, fail with the provider's own words.**
  Untranslatable shapes get precise, distinct 400s. Terminal failure
  rows carry the upstream's error message. Shape-class failures
  capture a structural fingerprint (never content) —
  `gateway/docs/design/shape-sentinel.md`.
- **`POST /v1/messages/count_tokens` is a LOCAL estimate** (no upstream
  call, no token charge, no usage row; one RPM slot via normal
  admission) — Anthropic clients call it before Messages; it must stay
  cheap and side-effect-free otherwise.
- **Repair agent histories at the door.** Interrupted tool calls get
  a synthesized `[tool call interrupted - no result]`; orphan results
  (ids matching no call) are dropped; every known malformation that
  strict upstreams reject is normalized before dispatch.

## Working conventions

- All comments, docs, and commit messages in English. Respond in the
  user's language.
- Before writing complex code, list the failure modes to guard
  against and the invariants to preserve; only then write the code.
- New capability families ship behind settings knobs, ALL default
  off; the operator flips them. Knob-off paths keep their legacy
  error behavior.
- Catalog is ETS rebuilt from Postgres; `enabled` columns are
  SMALLINT 0/1 — normalize on read, write 1/0 in SQL (never `true`).
- `#{}` matches EVERY map — use `map_size/1` for emptiness checks.
- Cowboy listeners run `idle_timeout => 300_000`; upstreams may take
  60s+ to first byte.
- Migrations live in `gateway/apps/janus_core/priv/migrations/` and
  run automatically at gateway boot; additive only, rolling-deploy
  safe.
- Deployment: `scripts/deploy/fleet.sh` is the one ship path —
  `deploy <tag> [--master|--workers]`, `dashboard <tag>` (web console +
  Temporal worker together), `rollback [tag]`, `status`. Master first,
  health-gated per node, previous tag recorded before anything moves.
  Its topology comes from an inventory file that never enters git
  (`~/.janus/deploy/inventory.local`, template in
  `scripts/deploy/inventory.example`); `gateway/deploy/inventory.env`
  is the per-node env twin (gitignored; see the `.example`).
  `dashboard/scripts/deploy_prod.sh` is deprecated (its leader check
  cannot pass on a registry-pinned fleet) and refuses to run without
  `JANUS_LEGACY_DEPLOY=1`. What runs where is a Prometheus query:
  `janus_build_info{commit}` per node, `janus_worker_build_info` for the
  pool — every build path stamps `JANUS_GIT_SHA` and `JANUS_BUILD_AT`.

### Module size and peels (OCR-scannable granularity)

Keep application modules small enough for OCR full-file review, and
do not compensate by exploding the tree into tiny one-helper files.

- **Never grow a file to thousands of lines. No exceptions, no
  allowlist growth.** A 6000-line module is a failure state, not a
  style choice: if an edit would push a file past ~1500 lines, peel
  at a natural seam FIRST (characterization EUnit on the exported
  seam, one peel per commit), then make the change in the right
  module. Never add new responsibility to a file already over the
  soft budget.
- **Soft target ≤ ~1500 lines** for new or actively edited `.erl` /
  dashboard `.py` modules. Prefer staying under **2500** (CI soft
  warn). **Hard fail at 4000** — OCR skips as `too_large`
  (`scripts/verification/assert_source_line_budget.sh`).
- **One cohesive responsibility per module**, peeled at natural
  seams already marked in-file (e.g. stream reason text, vision
  shape detection, failover, otel) — not one export per file, not
  a shallow `*_utils` dumping ground.
- **Do not explode files.** Prefer extending an existing sibling
  module over adding a new file for a handful of helpers. A peel
  that only moves <~100 lines usually belongs in the caller or an
  existing neighbor. New modules need a clear ownership sentence in
  the `-moduledoc` / `@doc`.
- When splitting a giant: characterization EUnit on the exported
  seam **before** the peel; thin re-exports from the old module are
  OK for one transition; **one peel per commit** so OCR reviews each
  extraction; remove allowlist entries once under the hard budget.
- The allowlist is SHRINK-ONLY: it exists to retire the two legacy
  giants (`janus_protocol_translate`, `janus_worker_pool`), never to
  admit new entries. Later peels (same budget): `janus_auto` and
  oversized dashboard modules currently listed in
  `scripts/verification/line_budget_allowlist.txt`.

## Verification

- Numeric gates, all run by CI on every `main` push:
  - `rebar3 compile` and `rebar3 fmt --check`;
  - `./scripts/verification/assert_eunit_nonempty.sh` — a non-vacuous
    EUnit gate. It fails on a nonzero exit, any failing test, no
    summary line, a zero-count suite, or a summed total of zero,
    because `rebar3 eunit` exits 0 when nothing ran;
  - `../scripts/verification/assert_source_line_budget.sh` — hard-fail
    source files over 4000 lines (OCR `too_large`); warn over 2500;
  - `./scripts/verification/video_relay_e2e.sh` (run from `gateway/`) —
    boots the gateway on SQLite against a mock provider and asserts the
    wire-level paths EUnit cannot see: the signed upload URL (HMAC, no
    bearer, 206/416), byte-identical `video_url` passthrough, and the
    per-binding gate that refuses an unflagged leg with 400 before
    dispatch;
  - dashboard: `scripts/lint_all.sh` (ruff + SPA typecheck + build).
- **OCR audits every commit — locally, never in CI.** Enable the
  checked-in hooks once per clone: `git config core.hooksPath .githooks`.
  `pre-commit` audits the working tree; `pre-push` audits each commit in
  the push range. Missing `ocr` is a soft skip locally unless
  `JANUS_OCR_REQUIRED=1`. Install: `npm i -g @alibaba-group/open-code-review`.
  OCR needs an LLM key, and LLM keys do not go into GitHub Actions
  secrets or any hosted CI — there is deliberately no `ocr` job in
  `.github/workflows`; the review lives on the developer's machine next
  to its own key (`~/.opencodereview/config.json`). Before pushing a
  batch, run `scripts/verification/ocr_audit_commit.sh <sha>` per commit
  with `JANUS_OCR_REQUIRED=1`.
- Checked-in EUnit suites are supported and expected. This supersedes
  the earlier "no checked-in tests" rule: characterization tests are
  the cheapest way to pin a seam before changing it.
- Live verification remains the primary END-TO-END proof — real
  Postgres, real upstreams, curl and a real browser. Unit tests are
  additive; they never replace a live check of a user-visible path.
- Production is never mutated by verification: read-only curl and
  browsing only.
