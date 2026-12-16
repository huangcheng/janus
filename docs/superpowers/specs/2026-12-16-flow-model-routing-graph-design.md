# Flow page: Model routing graph — design

Date: 2026-12-16
Status: approved in conversation; ready for planning.

## Intent

The Flow page draws two live graphs: auto-router resolution
(`janus-auto` → tier-member bindings) and fleet dispatch (master →
workers). A directly-called bound model such as `deepseek-v4.1-flash`
can fan out to several upstream bindings, but that fan-out is only
visible as rows in the Recent picks table — never as a graph. Add a
third graph that shows, for a picked bound model, which upstream
bindings serve it and how traffic and health split across them.

## Goals

- One "Model routing" card on the Flow page, same hub → targets shape
  as the existing cards.
- Hub = the picked model (sub-label "direct"); targets = its bindings
  (`provider / upstream-id`) with live per-minute rate, share bar,
  weight/priority tooltip facts, cooling/degraded/off badges — the same
  row vocabulary as the auto-router card.
- A compact picker in the card header listing ALL bound models,
  busiest first, each with its rate. Default = hottest model with
  direct traffic in the window; first bound model when all quiet.
  Selection survives polls; a manual pick sticks until changed.
- With the per-pick ring on, Recent-picks events whose `requested`
  equals the picked model animate hub → binding pulses on this card.
  With the ring off the graph still shows route-health rates, no
  pulses (same as the existing cards).

## Non-goals / anti-goals

- No gateway changes, no new endpoint, no settings knob (pure view
  over data the snapshot already gathers).
- Not a per-model card explosion and not a many-hub graph — one card,
  one picked model at a time.
- Must not clutter the page when nothing is bound: card hidden when
  the catalog has no bound models.
- No secret material; rates and names only, as elsewhere on the page.

## Constraints

- Reuse `FlowCard` / `FlowLinks` / pulse machinery as-is
  (`dashboard/spa/src/components/flow-card.tsx`, `flow-links.tsx`).
- Backend: `dashboard/app/routers/flow.py` `_catalog()` already reads
  all models, all `model_routes` (provider, upstream id, weight,
  priority, enabled) and provider names; `_binding()` already merges
  ring-event rates (ring on) with `/stats/health` 1m rates (ring off).
  The new view reuses both.
- Ring `recent` events already include direct picks (`requested` =
  public model name), so pulses need no new event plumbing.
- Module budget: `flow.py` ~539 lines, `flow-model.ts` ~700 — both
  under the soft target; keep additions cohesive, no new tiny files.

## Approaches considered

1. **One card + model picker (chosen).** Scales to any catalog size,
   reuses the card and pulse machinery untouched, picker sorted by
   rate doubles as the overview. Picked by the user.
2. One card per multi-binding model, ranked, top few + expand. True
   overview but the page grows long and quiet models clutter it.
3. One multi-hub graph (models left, bindings right, many-to-many
   links). Prettiest overview but needs extending the single-hub SVG
   link layer and gets unreadable past ~5 models.

## Shape of the change

- Backend (`flow.py`): add a `models` array to the snapshot — one
  entry per bound model: `{name, model_id, enabled, rate, bindings}`,
  bindings built with `_binding()` exactly as `_router_view` does.
  Model rate = total of its binding display rates. Sorted busiest
  first in the SPA, not the API.
- Wire types (`flow-model.ts`): `FlowModelRoute` type + snapshot
  field; a `modelRouteCard()` builder producing `FlowCardModel` from
  the picked entry (mirrors `routerCard`'s binding rows);
  a pulse filter for `requested === picked` reusing `routerPulses`'
  binding-key logic.
- Page (`flow.tsx`): render the third card between the two existing
  ones; picker state (manual pick vs auto default), default selection
  rule, hide when no bound models, fall back when the picked model
  disappears from the snapshot.
- Card header picker: small select styled like the page's existing
  controls; entries `name · rate`.

## Edge cases

- No bound models → card hidden entirely.
- Picked model unbound/deleted between polls → fall back to default.
- All-zero window → idle rows with "—", honest empty state.
- Ring off → health rates only, no pulses, no Recent picks dependency.

## Verification

Live browser against the real fleet (ego-browser): open Flow, pick
`deepseek-v4.1-flash`, drive a real direct call through the gateway,
watch the graph split rates/pulses across its upstream bindings; also
check ring-off mode and a quiet model. Dashboard lint/typecheck/build
via `scripts/lint_all.sh`. Production untouched (read-only + one
inference call).