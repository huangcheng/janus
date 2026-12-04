# 2026-12-04 — pre-first-byte reasoning vs the inactivity ceiling (proposal)

Status: PROPOSAL — nothing here is implemented or deployed. Operator
decision required before any knob or code change.

## Symptom

A `janus-auto` request that escalated to the flagship tier died with
`504 upstream_timeout` ("upstream first-byte timeout") at ~240 s while
the upstream was healthy and still reasoning. A direct
`qwen4-35b-a3b` non-streaming request with a large generation task died
the same way at the same wall. Both are recorded in the failure ledger
(`kind=upstream, status=504, reason=transport`):

| request_id | requested_model | executed on | provider |
|---|---|---|---|
| req_d5d5b81941bcad04 | janus-auto | qwen4-max | partner gateway |
| req_373c22ab53293b9f | qwen4-35b-a3b | — | dashscope |

Streaming the same task survived but showed a 181 s gap between
`response.created` and the first `response.output_text.delta` — the
reasoning phase is silent on the wire for this upstream.

## Mechanism (code-grounded)

Two independent bounds can kill a healthy pre-first-byte stream, and
the live configuration makes the wrong one win:

1. **Inactivity ceiling** — `translate.stream_inactivity_timeout_ms`,
   live value 240_000. Both drain paths reset the stall deadline only
   on bytes received FROM the upstream
   (`janus_providers_http:drain_stream/7`,
   `janus_http_worker_client:stream_drain/12`). Client-facing SSE
   keepalives are emitted on silence but deliberately do NOT reset the
   stall deadline — that is what makes the ceiling a real stall bound.
   A reasoning model that emits nothing for 240 s is indistinguishable
   from a dead upstream under this rule.
2. **Non-stream TTFB budget** — `failover.ttfb_ms` (shipped default
   120_000, `janus_providers_http.erl`), read from the `failover`
   settings row via persistent_term. There is no dashboard endpoint
   for this key; it is DB-row-only and easy to forget. The observed
   deaths at 240 s (not 120 s) show the live row carries a larger
   value; the inactivity ceiling fired first.

The inactivity ceiling is hard-capped at 299_000
(`janus_worker_wire:MAX_IDLE_MS`, coupled to the 300 s client idle
default; the dashboard refuses larger values with a 400). The observed
181 s pre-text silence means a slightly longer think crosses 299 s and
**cannot be fixed by raising the knob at all**. The same lesson is
already recorded for the total budget in
`master-boot-and-stream-ceilings.md` §2: a time budget cannot tell
"still thinking" from "stuck".

## What is NOT the cause

- The Responses first-event gate (`first_event_gate/4`) is not it: on
  timeout it treats the stream as pass and replays buffered bytes.
- Cowboy `idle_timeout` (300 s) is not it: client-facing keepalives
  keep the front door warm; the death is upstream-side.
- The auto-router judge is not it: routing was correct in every
  observed case (fast tier for cheap work, flagship for the large
  generation task).

## Approaches considered

A. **Raise the inactivity ceiling.** Rejected: capped at 299 s by
   design (client-idle coupling); the failing shape needs minutes, and
   raising the cap re-opens the 2026-10-29 blind-stall incident.

B. **Count client keepalives as activity.** Rejected: destroys the
   stall detector — a permanently silent upstream would keepalive
   forever. The drain comments explicitly forbid this.

C. **Force `stream: true` upstream for non-streaming client requests
   and aggregate.** Real fix for the non-stream face (the gateway
   already translates shapes), but it changes the dispatch contract,
   the first-byte failover predicate, and usage accounting. Large
   blast radius; separate design if ever pursued.

D. **Distinguish "reasoning" from "silent" at the event layer
   (recommended).** The translate layer already knows
   `response.reasoning_text.delta`,
   `response.reasoning_summary_text.delta` and chat
   `reasoning_content` frames. Where the upstream DOES emit them, a
   parsed reasoning event is progress and should reset the stall
   deadline exactly like a text chunk (it is upstream traffic; this
   does not weaken the stall bound). Where the upstream emits NOTHING
   during reasoning (observed on both the partner-gateway and dashscope
   legs), no
   gateway-side signal exists — the honest bound for that shape is a
   dedicated, generous **pre-first-byte budget** separate from the
   mid-stream inactivity ceiling: the current design conflate the two.
   Sketch: a `translate.pre_first_byte_timeout_ms` knob (default off =
   today's behavior), applied only until the first upstream data byte,
   after which the ordinary inactivity ceiling governs. The 299 s
   client-idle coupling does not apply to this budget because
   client-facing keepalives already hold the front door; the coupling
   exists for MID-stream stalls the client must hear about.

E. **Operational mitigation now (no code).** Route long-generation
   tasks away from silent-reasoning upstreams, or cap
   `max_output_tokens` on the affected bindings, or have clients use
   streaming (survives today: `response.created` lands early and
   keepalives hold the connection; the 181 s text gap is inside the
   240 s ceiling only by luck).

## Recommendation

Short term: E (document the shape; prefer streaming clients for
flagship-tier work). Next code change: D, scoped to the pre-first-byte
phase only, knob default off per repo convention, with characterization
EUnit on both drain seams before the peel. C only if non-stream
flagship traffic becomes a first-class requirement.

## Secondary finding — judge timeout vs breaker

Live auto-router snapshot: `judge_timeout_ms: 2000`, `judge_fail: 2`,
`breaker_fails(qwen4-35b-a3b): 2`. The online judge occasionally
exceeds 2 s; each miss silently falls back to `default_tier: fast`.
That is fail-safe but invisible. Options: raise `judge_timeout_ms`
(pays latency on every uncached decision), or keep 2 s and surface
breaker trips in the failures surface. No change made.

## Verification

- Benchmarks + raw results: `/tmp/janus-auto-bench/`
  (`bench.py`, `hard_bench.py`, `results.json`, `hard_results.json`) —
  session-local; regenerate with the scripts against `/v1/responses`.
- Failure rows: dashboard `/api/failures/events?range=24h` filtered on
  `status=504, reason=transport` (read-only).
- Live settings: `/api/settings/translate`, `/api/settings/auto-router`
  (read-only).
- Code anchors: `gateway/apps/janus_core/src/janus_worker_wire.erl`
  (ceilings, keepalive cadence), `gateway/apps/janus_providers/src/
  janus_providers_http.erl` (ttfb, drain, first-event gate),
  `gateway/apps/janus_http/src/janus_http_worker_client.erl`
  (worker-path drain).