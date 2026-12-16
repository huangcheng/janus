# Flow Page Model-Routing Graph Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A third FlowCard on the Flow page showing a picked bound model's fan-out to its upstream bindings, with a busiest-first model picker and live pulses.

**Architecture:** The snapshot (`flow.py`) already reads the whole catalog and per-route health; add a `models` view built with the existing `_binding()` helper. The SPA gets a `modelRouteCard()` builder mirroring `routerCard()`, reuses `FlowCard`/`FlowLinks` untouched except one optional header slot for the picker, and reuses `routerPulses()` with the picked model name as `requested`.

**Tech Stack:** FastAPI + asyncpg (dashboard), React + TanStack Router + radix Select (SPA), pytest for the backend wiring pin.

**Spec:** `docs/superpowers/specs/2026-12-16-flow-model-routing-graph-design.md`

## Global Constraints

- No gateway changes, no new endpoint, no settings knob.
- No secret material in the snapshot (names, prefixes, rates only — existing rule).
- English comments/docs/commits; commit only the paths each task lists (the working tree carries unrelated WIP: `dashboard/app/config.py`, entitlements files, `dashboard/README.md`).
- Module budgets: keep `flow.py` and `flow-model.ts` cohesive; no new files for a handful of helpers.
- Rates: `null` until covered; totals `null` if any part is `null` (existing `flow-model.ts` semantics).
- Production verification is read-only browsing plus inference calls only.

## Review Focus

- Picked model unbound/deleted between polls → card falls back to the default pick, never blanks or crashes (Task 3, browser).
- Ring off → binding rows show `/stats/health` 1m rates, no pulses, no Recent-picks dependency (Task 1 test, Task 3 browser).
- Quiet window (all rates 0/None) → idle rows with "—", card still renders (Task 2 typecheck + Task 3 browser).
- No bound models at all → card hidden, page otherwise unchanged (Task 1 test, Task 3 browser).
- Catalog order (priority, provider) must survive into the card rows — the picker sorts models by rate, NOT the bindings within a model (Task 2, browser tooltip check).
- A manual pick sticks across polls even when another model becomes hotter (Task 3, browser).

---

### Task 1: Backend `models` view in the flow snapshot

**Files:**
- Modify: `dashboard/app/routers/flow.py`
- Test: `dashboard/app/tests/test_flow_snapshot.py`

**Interfaces:**
- Consumes: existing `_catalog() -> (models_by_name, routes_by_model_id, providers_by_id)`, `_binding(key, upstream, provider, sample, cool, **row)`, `_route_health(health)`.
- Produces: snapshot key `"models"`: `list[dict]`, one entry per model that has routes, in catalog order (models ORDER BY id): `{"name": str, "model_id": int, "enabled": bool, "rate": float | None, "bindings": list[<same dict shape as router members' bindings>]}`. `rate` = sum of binding display rates (event rate when > 0, else `attempts_1m`), `None` if any binding's display rate is `None`. SPA relies on these exact keys.

- [ ] **Step 1: Write the failing tests**

Append to `test_flow_snapshot.py` (fixture `world` already stands in for DB + gateway; `MODEL_ROWS`/`ROUTE_ROWS` give model-a two routes, model-b and model-c one each; `_health()` gives model 7/provider 3 `attempts_1m=20, failures_1m=2, degraded=True`):

```python
@pytest.mark.asyncio
async def test_the_snapshot_lists_every_bound_model_with_health_rates(world: _World):
    snap = await flow.flow_snapshot(user={})
    entries = snap["models"]
    assert [m["name"] for m in entries] == ["model-a", "model-b", "model-c"]
    a = entries[0]
    assert a["model_id"] == 7 and a["enabled"] is True
    assert [(b["provider"], b["upstream"]) for b in a["bindings"]] == [
        ("prov-a", "upstream-a"),
        ("prov-b", None),
    ]
    # Ring off: rates come from /stats/health, same rows as the router card.
    assert a["bindings"][0]["source"] == "health"
    assert a["bindings"][0]["attempts_1m"] == 20 and a["bindings"][0]["degraded"] is True
    assert a["bindings"][1]["enabled"] is False
    assert a["rate"] == pytest.approx(20.0)
    # No health rows for these routes: honest nulls, not zeros.
    assert entries[1]["rate"] is None and entries[1]["bindings"][0]["rate"] is None


@pytest.mark.asyncio
async def test_with_the_ring_on_direct_picks_feed_the_model_view(world: _World):
    world.stats = {**_stats(), "flow": {"enabled": True, "capacity": 4000, "next_idx": 4}}
    world.ring = [
        _ring_page([_pick(1, "3"), _pick(2, "3"), _pick(3, "5", requested="model-a")])
    ]
    snap = await flow.flow_snapshot(user={})
    a = next(m for m in snap["models"] if m["name"] == "model-a")
    assert a["bindings"][0]["source"] == "events"
    # 3 picks of binding (7, 3, upstream-a) over 20 covered seconds = 9/min.
    assert a["bindings"][0]["rate"] == pytest.approx(9.0)
    assert a["rate"] == pytest.approx(9.0)


@pytest.mark.asyncio
async def test_no_routes_means_an_empty_model_view(world: _World, monkeypatch: pytest.MonkeyPatch):
    async def fetch(sql: str, *args: Any) -> list[dict]:
        if "FROM model_routes" in sql:
            return []
        return await world.fetch(sql, *args)

    monkeypatch.setattr(flow.database, "fetch", fetch)
    snap = await flow.flow_snapshot(user={})
    assert snap["models"] == []
```

Note: verify the 9/min expectation against `flow_tail.binding_rates` semantics when running (3 events, oldest 20 s old, `WINDOW_SEC=30`, `MIN_COVER_SEC=5`); if the covered-seconds maths differs, fix the expected number to the maths, not the maths to the number.

- [ ] **Step 2: Run to verify failure**

Run: `cd dashboard && .venv/bin/python -m pytest app/tests/test_flow_snapshot.py -k model -x -q`
Expected: FAIL — `KeyError: 'models'`.

- [ ] **Step 3: Implement `_models_view` and wire it**

In `flow.py`, next to `_router_view`:

```python
def _binding_rate(b: dict[str, Any]) -> float | None:
    """The rate a row shows: a positive event rate, else the 1m health
    attempts (they include direct calls), else whatever is known."""
    if b["rate"] is not None and b["rate"] > 0:
        return b["rate"]
    if b["attempts_1m"] is not None and b["attempts_1m"] > 0:
        return float(b["attempts_1m"])
    return b["rate"] if b["rate"] is not None else b["attempts_1m"]


def _models_view(
    sample: dict[str, Any],
    catalog: tuple[dict[str, dict], dict[int, list[dict]], dict[str, str]],
    health: dict[str, Any] | None,
) -> list[dict[str, Any]]:
    """Every bound model with its routes, for the Model routing card.
    Catalog order; the page ranks by rate. Same binding rows as the
    router view, so ring/health sourcing matches."""
```

Body: iterate `models.items()` (already ORDER BY id), skip names with no routes, build each binding with `_binding((str(model["id"]), str(route["provider_id"]), route["upstream_model_id"]), route["upstream_model_id"], providers.get(pid, pid), sample, cool, weight=..., priority=..., enabled=bool(route["enabled"]))` exactly as `_router_view` does; entry `rate` = `None` if any `_binding_rate(b)` is `None` else their sum. Compute `cool = _route_health(health)` once.

In `flow_snapshot`'s return dict, after `"router"`: `"models": _models_view(sample, catalog, health),`.

- [ ] **Step 4: Run tests to verify pass**

Run: `cd dashboard && .venv/bin/python -m pytest app/tests/test_flow_snapshot.py app/tests/test_flow_rates.py -q`
Expected: all PASS (existing tests must stay green).

- [ ] **Step 5: Lint**

Run: `cd dashboard && .venv/bin/python -m ruff check app/routers/flow.py app/tests/test_flow_snapshot.py && .venv/bin/python -m ruff format --check app/routers/flow.py app/tests/test_flow_snapshot.py`
Expected: clean (run `ruff format` on the two files if not).

- [ ] **Step 6: Commit**

```bash
git add -- dashboard/app/routers/flow.py dashboard/app/tests/test_flow_snapshot.py
git commit -m "flow: expose every bound model's bindings in the snapshot

The Model routing card needs the same binding rows the router view
builds, for all bound models, not just tier members.

Verify: dashboard/app/tests/test_flow_snapshot.py (pytest, 3 new cases)" -- dashboard/app/routers/flow.py dashboard/app/tests/test_flow_snapshot.py
```

---

### Task 2: SPA card builder, picker slot, page wiring

**Files:**
- Modify: `dashboard/spa/src/lib/flow-model.ts`
- Modify: `dashboard/spa/src/components/flow-card.tsx`
- Modify: `dashboard/spa/src/pages/flow.tsx`

**Interfaces:**
- Consumes: Task 1's `models` snapshot entries; existing `bindingNode`, `displayBindingRate`, `takeTop`, `bindingKeyOf`, `routerPulses`, `fmtPerMinute`, `total` (all private helpers in `flow-model.ts` — reuse in place).
- Produces:
  - `export type FlowModelRoute = { name: string; model_id: number; enabled: boolean; rate: FlowRate; bindings: FlowBinding[] }`; `FlowSnapshot` gains `models?: FlowModelRoute[]`.
  - `export function modelRouteCard(m: FlowModelRoute): FlowCardModel` — hub `{label: m.name, sub: "direct"}`, title `"Model routing"`, description `Where traffic for ${m.name} is being served.`, badges `on`/`off` from `m.enabled`, targets via `bindingNode(b, {name: m.name}, max)` with the tier fact suppressed (Step 1), `targetTitle: "Bindings"`, `targetTotal: m.rate`, no meter/fallback, `empty: null`, notes `[]` (or one note when `!m.enabled`: "Model is off; bindings will not take traffic.").
  - `FlowCard` gains optional prop `headerAction?: ReactNode`, rendered inside `<CardAction>` alongside the meter (meter absent on this card, so the slot is free).
  - Page: `pickedName` state (`string | null`), ranked list, default-pick rule, picker `Select`.

- [ ] **Step 1: Wire types + `modelRouteCard` in `flow-model.ts`**

Add `FlowModelRoute` near `FlowMember`; add `models?: FlowModelRoute[]` to `FlowSnapshot`. Implement `modelRouteCard` mirroring `routerCard`'s target construction: rank bindings by `displayBindingRate` desc, `max` over display rates, `bindingNode` per binding, `takeTop(all, TARGET_TOP, "bindings")`, links `out:${key}` hub → key. Tooltip correction: `bindingNode`'s facts say `tier ${member.tier}` — that fact is wrong for a direct model. Change `bindingNode`'s member parameter to `{ name: string; tier?: Tier }` and emit the `tier ...` fact only when `tier` is defined; `routerCard` keeps passing `member.tier`, `modelRouteCard` passes only the name. Keep the `serves ${member.name}` fact behavior unchanged.

- [ ] **Step 2: Typecheck**

Run: `cd dashboard/spa && npm run typecheck`
Expected: clean.

- [ ] **Step 3: `headerAction` slot in `flow-card.tsx`**

Add `headerAction?: ReactNode` to `FlowCardImpl` props; render `{(model.meter || headerAction) && <CardAction>{headerAction}{model.meter && <Meter meter={model.meter} />}</CardAction>}` replacing the meter-only block. No other changes — memo, anchors, pulses untouched.

- [ ] **Step 4: Page wiring in `flow.tsx`**

- Import `modelRouteCard`, `type FlowModelRoute`, `fmtPerMinute`, the `Select` family from `@/components/ui/select`, and an icon (`Waypoints` from lucide-react).
- State: `const [pickedName, setPickedName] = useState<string | null>(null)`.
- `const boundModels = useMemo(() => [...(snap?.models ?? [])].sort((a, b) => (b.rate ?? -1) - (a.rate ?? -1) || a.name.localeCompare(b.name)), [snap])`.
- `const picked = boundModels.find((m) => m.name === pickedName) ?? boundModels.find((m) => (m.rate ?? 0) > 0) ?? boundModels[0] ?? null` — manual pick sticks while it exists; otherwise hottest with traffic; otherwise first.
- `const modelRoute = useMemo(() => (picked ? modelRouteCard(picked) : null), [picked])`.
- Pulses: `const modelPulseList = useMemo(() => modelRoute && showPulses && picked ? routerPulses(modelRoute, fresh.events, picked.name, intervalMs) : [], [modelRoute, showPulses, fresh, picked, intervalMs])`.
- Render between the router and fleet cards, only when `modelRoute && picked`:

```tsx
<FlowCard
  model={modelRoute}
  pulses={modelPulseList}
  paused={!live}
  icon={<Waypoints className="size-4" />}
  headerAction={
    <Select value={picked.name} onValueChange={setPickedName}>
      <SelectTrigger size="sm" className="max-w-[16rem] font-mono text-xs" aria-label="Pick a bound model">
        <SelectValue />
      </SelectTrigger>
      <SelectContent>
        {boundModels.map((m) => (
          <SelectItem key={m.name} value={m.name} className="font-mono text-xs">
            {m.name} · {fmtPerMinute(m.rate)}
          </SelectItem>
        ))}
      </SelectContent>
    </Select>
  }
/>
```

- Update the page's doc comment: three graphs, not two.

- [ ] **Step 5: Lint + typecheck + build**

Run: `cd dashboard && ./scripts/lint_all.sh`
Expected: all `ok` lines (ruff, ruff format, spa typecheck, spa build).

- [ ] **Step 6: Commit**

```bash
git add -- dashboard/spa/src/lib/flow-model.ts dashboard/spa/src/components/flow-card.tsx dashboard/spa/src/pages/flow.tsx
git commit -m "flow: Model routing card — a picked bound model fans out to its bindings

Third graph between auto-router and fleet dispatch; busiest-first
picker in the card header, pulses reuse the ring's direct picks.

Verify: dashboard/scripts/lint_all.sh (ruff + typecheck + build);
live browser check follows in the verification log" -- dashboard/spa/src/lib/flow-model.ts dashboard/spa/src/components/flow-card.tsx dashboard/spa/src/pages/flow.tsx
```

---

### Task 3: Live end-to-end verification (real fleet, real browser)

**Files:**
- Create: `docs/superpowers/verification/2026-12-16-flow-model-routing-graph.md` (commands + observations log)

**Interfaces:**
- Consumes: Tasks 1–2 deployed to the dashboard the user actually opens (ask the user how the dashboard under test runs — local dev against prod Postgres read-only, or the deployed console after `fleet.sh dashboard <tag>`; do NOT deploy without the user's go-ahead).

- [ ] **Step 1: Serve the change where the user meets it**

Confirm with the user which environment to verify on. If local dev: run the dashboard dev server per `dashboard/README.md` against the real database (read-only page). If deployed: build + `scripts/deploy/fleet.sh dashboard <tag>` only after explicit approval.

- [ ] **Step 2: Drive the real UI with ego-browser**

Read the ego-browser skill, then on the Flow page:
1. Card appears between Auto-router resolution and Fleet dispatch; picker lists bound models busiest-first with rates.
2. Pick `deepseek-v4.1-flash`; hub shows the name, rows show its upstream bindings with weight/priority tooltips and health badges.
3. With the ring on ("Record every pick" checked), send 3–5 real direct inference calls to `deepseek-v4.1-flash` through the gateway (curl, small prompts); watch pulses travel hub → binding and rates move; Recent picks shows the same picks as `direct`.
4. Switch the picker to a quiet model: idle rows, "—", no pulses; switch back — manual pick stuck across polls.
5. Uncheck the ring: rows fall back to health rates, no pulses, page stays healthy.
6. Narrow the window below 1024px: card stacks, no links, no horizontal scroll.

- [ ] **Step 3: Record the log and commit**

Write commands, environment, and each observation (with a screenshot path if taken) to the verification file; note anything not verified honestly.

```bash
git add -- docs/superpowers/verification/2026-12-16-flow-model-routing-graph.md
git commit -m "docs: live verification log for the Flow model-routing graph" -- docs/superpowers/verification/2026-12-16-flow-model-routing-graph.md
```