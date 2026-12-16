# Live verification — Flow page Model routing graph

Date: 2026-12-16
Branch: `flow-model-routing-graph` (commits f46a3a0, 183e17d)
Environment: production console, deployed via the one ship path.

## Ship

- Built from a clean detached worktree at 183e17d (unrelated entitlement
  WIP excluded): `REPO_ROOT=<worktree> bash ~/.janus/deploy/build_push.sh --dashboard`
  → image tag `183e17d99accc1acceeffbff2eb99593bfad7654` (build log:
  `/tmp/janus-dash-build.log` on the operator machine).
- `bash scripts/deploy/fleet.sh dashboard 183e17d…` → web console +
  Temporal worker rolled together, `web health: OK`. Previous tag
  recorded by the script (`c6ff999…`).

## Browser checks (ego-browser, real Chromium, production console)

Traffic driven with real inference calls:
`curl POST /v1/chat/completions {"model":"deepseek-v4.1-flash","max_tokens":5,…}`
(20 calls total across the passes, all HTTP 200; logs `/tmp/traffic*.log`).

1. **Card present** between Auto-router resolution and Fleet dispatch;
   picker lists all 11 bound models busiest-first with rates
   (`deepseek-v4.1-flash · 1.0/min` first, quiet models `0/min`).
2. **Fan-out**: picking `deepseek-v4.1-flash` shows both upstream
   bindings — `voyah / deepseek-v4.1-flash-1214` and
   `volcengine / deepseek-v4-1-flash-1214-261214` — with live rates
   splitting 4.0/min + 2.0/min = 6.0/min total during traffic.
   Screenshot: `/tmp/flow-model-routing-picked.png`,
   `/tmp/flow-model-card-live.png`.
3. **Pulses**: while traffic ran, the model card's SVG path count rose
   from 4 (2 links × still+dash) to 5 — a pulse dash travelling
   hub → binding. Sampler: 48 × 250 ms, distinct counts {4,5}.
   Screenshot: `/tmp/flow-pulse-moment.png`.
4. **Manual pick sticks**: switched to quiet `glm-5.4` while deepseek
   traffic was hottest; after 6 s of polls the pick stayed on glm-5.4.
   Quiet model shows idle rows, `off` badge on the disabled
   `voyah / glm-5.4-spec` binding. Screenshot: `/tmp/flow-quiet-model.png`.
5. **Ring off**: unchecked "Record every pick"; Recent picks disappeared,
   the card fell back to health rates (`—` where no health rows exist,
   `0/min` where they do), no crash. Ring re-enabled afterwards and
   Recent picks returned — production knob left as found (on).
6. **Narrow viewport (800 px)**: card stacks, zero SVG link layers,
   no horizontal scroll. Screenshot: `/tmp/flow-narrow.png`.

## Not verified live

- Picked model deleted/unbound mid-session → the fallback is code-reviewed
  (`find` on the ranked list, then hottest, then first) but no model was
  deleted in production to exercise it (production is not mutated).
- A stale browser cache served the old SPA chunk after the roll; a
  cache-busted load picked up the new one. Not a code defect; noted so
  the next operator reloads hard after a dashboard roll.

## Backend gates (same branch)

- `cd dashboard && .venv/bin/python -m pytest -q` → 89 passed.
- `bash dashboard/scripts/lint_all.sh` → ruff, ruff format, SPA
  typecheck, SPA build all ok.