// --- wire types (mirror of GET /api/flow — dashboard/app/routers/flow.py) ---
// A rate is per minute over the page window, or null when the window is not
// covered enough to trust it yet (warm-up, a restart, a counter that left
// the snapshot). A total of rates is null whenever any part is.

export type FlowRate = number | null

export type Tone = "ok" | "warn" | "bad" | "muted"

export type Tier = "fast" | "big" | "flagship"

export const TIERS: readonly Tier[] = ["fast", "big", "flagship"]

export type FlowBinding = {
  model_id: string | null
  provider_id: string
  provider: string
  upstream: string | null
  weight: number | null
  priority: number | null
  enabled: boolean | null
  rate: FlowRate
  source: "events" | "health"
  attempts_1m: number | null
  failures_1m: number | null
  cooling: boolean
  degraded: boolean
}

export type FlowMember = {
  name: string
  tier: Tier
  model_id: number | null
  enabled: boolean | null
  bindings: FlowBinding[]
}

/** One bound model of the catalog with its routes, for the Model routing
 * card. Catalog order on the wire; the page ranks by rate. */
export type FlowModelRoute = {
  name: string
  model_id: number
  enabled: boolean
  rate: FlowRate
  bindings: FlowBinding[]
}

export type FlowRouter = {
  model: string | null
  enabled: boolean
  routable: boolean
  judge_backend: string | null
  judge_model: string | null
  default_tier: string | null
  decision_log: boolean
  tiers: Record<string, string[]>
  tier_rates: Record<string, FlowRate>
  zone_rates: Record<string, FlowRate>
  refused_rates: Record<string, FlowRate>
  members: FlowMember[]
}

export type FlowWorker = {
  node: string
  status: string | null
  inflight: number | null
  capacity: number | null
  effective_capacity: number | null
  dispatchable: boolean
  draining: boolean
  would_demote: boolean
  health_ewma_ms: number | null
  region: string | null
  dispatched_total: number | null
  rate: FlowRate
}

export type FlowProviderDemand = {
  id: string
  name: string
  rate: FlowRate
  nodes: Record<string, FlowRate>
}

export type FlowFleet = {
  workers: FlowWorker[]
  providers: FlowProviderDemand[]
  local_rates: Record<string, FlowRate>
  local_rate: FlowRate
  affinity_total: Record<string, number> | null
  geo_match_total: Record<string, number> | null
  capacity_exhausted_total: number | null
  health_demote_total: number | null
}

export type FlowEvent = {
  boot_id: string
  idx: number
  ts_ms: number
  requested: string | null
  key_id: string | null
  token: FlowToken
  tier: string | null
  decided: string | null
  attempt: number
  model_id: string | null
  provider_id: string | null
  upstream: string | null
  outcome: "dispatched" | "local"
  node: string | null
}

/** How a pick's calling token is named on the page: its public prefix and
 * its comment. The key itself never reaches the dashboard. `id` is null for
 * a pick the gateway recorded without a token. */
export type FlowToken = { id: string | null; label: string; comment: string | null }

export type FlowAgent = FlowToken & { rate: FlowRate }

/** The tokens seen in the window, busiest first: `any` is every pick the
 * fleet served, `routed` only what the auto router resolved. Both are
 * empty while the per-pick ring is off — nothing is recorded then. */
export type FlowAgents = { any: FlowAgent[]; routed: FlowAgent[] }

export type FlowRing = {
  boot_id: string | null
  capacity: number | null
  next_idx: number | null
  oldest_idx: number | null
  overflow_count: number | null
  covered_sec: number
}

export type FlowSnapshot = {
  available: boolean
  reason?: "no_healthy_master" | "master_unreachable"
  error?: string | null
  ts?: number
  master?: { id: number; name: string }
  window_sec?: number
  ready?: boolean
  partial?: boolean
  ring?: FlowRing | null
  ring_error?: string | null
  sched_error?: string | null
  stored_enabled?: boolean | null
  router?: FlowRouter
  models?: FlowModelRoute[]
  fleet?: FlowFleet
  agents?: FlowAgents
  recent?: FlowEvent[]
}

// --- formatting ---

export function fmtPerMinute(rate: FlowRate): string {
  if (rate === null || rate === undefined || Number.isNaN(rate)) return "—"
  if (rate >= 600) return `${(rate / 60).toFixed(0)}/s`
  if (rate >= 120) return `${(rate / 60).toFixed(1)}/s`
  if (rate >= 10) return `${rate.toFixed(0)}/min`
  if (rate >= 1) return `${rate.toFixed(1)}/min`
  if (rate > 0) return "<1/min"
  return "0/min"
}

function total(...parts: FlowRate[]): FlowRate {
  if (parts.some((p) => p === null || p === undefined)) return null
  return parts.reduce<number>((sum, p) => sum + (p ?? 0), 0)
}

/** A row's share of the busiest row, 0..1; null when either is unknown. */
function share(rate: FlowRate, max: number): number | null {
  if (rate === null || max <= 0) return null
  return Math.min(1, rate / max)
}

function pct(part: number, whole: number): string {
  return `${Math.round((part / whole) * 100)}%`
}

export const shortNode = (node: string) => (node.includes("@") ? node.split("@")[1] : node)

// --- what a card draws ---

export type FlowNode = {
  /** Stable key, and the link endpoint the SVG layer measures. */
  key: string
  label: string
  /** A muted second text beside the label, when there is one: a token's
   * comment. */
  sub?: string | null
  /** Right-aligned live rate. */
  rateText: string
  rate: FlowRate
  tone: Tone
  badges: { label: string; tone: Tone }[]
  /** 0..1, drawn as a thin bar along the bottom of a target row. */
  bar: number | null
  barTone: Tone
  /** Tooltip: the facts behind the row. */
  detail: string | null
}

export type FlowLink = { key: string; from: string; to: string; rate: FlowRate; tone: Tone }

export type FlowCardModel = {
  title: string
  description: string
  badges: { label: string; tone: Tone | "accent" }[]
  meter: { segments: { share: number; className: string }[]; label: string } | null
  /** Hub on the left, destinations on the right. Callers are not a third
   * column — they live in Recent picks when the per-pick ring is on. */
  hub: { label: string; sub: string | null }
  targetTitle: string
  targetTotal: FlowRate
  targets: FlowNode[]
  /** Ranked targets beyond the default top; the card can expand them. */
  targetsRest: FlowNode[]
  targetMore: string | null
  targetKeys: string[]
  /** The dashed last row: where a request goes when no target took it. */
  fallback: FlowNode | null
  links: FlowLink[]
  notes: string[]
  empty: string | null
}

export const TARGET_TOP = 5

const REFUSED: readonly string[] = ["no_route", "too_large", "disabled_refused"]
const ZONES: readonly [key: string, label: string][] = [
  ["cache", "cache"],
  ["judge", "judge"],
  ["local", "local judge"],
  ["breaker", "breaker"],
  ["default", "default tier"],
]

const rateFirst = (a: { rate: FlowRate }, b: { rate: FlowRate }) => (b.rate ?? -1) - (a.rate ?? -1)

function bindingKeyOf(
  model_id: string | null | undefined,
  provider_id: string | null | undefined,
  upstream: string | null | undefined,
): string {
  return `bind:${model_id ?? ""}|${provider_id ?? ""}|${upstream ?? ""}`
}

function bindingTone(b: FlowBinding): Tone {
  if (b.cooling) return "bad"
  if (b.degraded) return "warn"
  if (b.attempts_1m && b.failures_1m && b.failures_1m / b.attempts_1m >= 0.5) return "bad"
  if (b.failures_1m) return "warn"
  return "ok"
}

/**
 * Rate shown for a binding. Event rates (ring on) only count janus-auto
 * resolutions, so under direct traffic they read 0 while the route is
 * busy. Prefer a positive event rate; otherwise fall back to the route's
 * 1m health attempts, which include direct calls.
 */
function displayBindingRate(b: FlowBinding): FlowRate {
  if (b.rate != null && b.rate > 0) return b.rate
  if (b.attempts_1m != null && b.attempts_1m > 0) return b.attempts_1m
  if (b.rate != null) return b.rate
  return b.attempts_1m ?? null
}

function bindingNode(
  b: FlowBinding,
  member: { name: string; tier?: Tier },
  max: number,
): FlowNode {
  const rate = displayBindingRate(b)
  const fromHealth = !(b.rate != null && b.rate > 0) && (b.attempts_1m ?? 0) > 0
  const facts = [
    // Only when the upstream id is not simply the public name.
    b.upstream ? `serves ${member.name}` : null,
    member.tier !== undefined ? `tier ${member.tier}` : null,
    b.weight !== null ? `weight ${b.weight}` : null,
    b.priority !== null ? `priority ${b.priority}` : null,
    fromHealth ? "rate from route health (includes direct calls)" : null,
    b.attempts_1m !== null
      ? `${b.failures_1m ?? 0} of ${b.attempts_1m} attempts failed in the last 60 s`
      : null,
  ].filter((fact): fact is string => fact !== null)
  return {
    key: bindingKeyOf(b.model_id, b.provider_id, b.upstream),
    // The name sent upstream: the binding's explicit upstream id, else the
    // model's public name (most bindings have no separate id).
    label: `${b.provider} / ${b.upstream ?? member.name}`,
    rateText: fmtPerMinute(rate),
    rate,
    tone: bindingTone(b),
    badges: [
      ...(b.cooling ? [{ label: "cooling", tone: "bad" as const }] : []),
      ...(b.degraded ? [{ label: "degraded", tone: "warn" as const }] : []),
      ...(b.enabled === false ? [{ label: "off", tone: "muted" as const }] : []),
    ],
    // The busiest binding fills its bar; the rest show their share of it.
    bar: share(rate, max),
    barTone: bindingTone(b),
    detail: facts.join(" · "),
  }
}

/** Kept for call-site compatibility; ring state no longer changes card notes. */
export type CardSource = { ringOn: boolean }

/** Active rows first (already rate-sorted), then idle; fill the default
 * top from that order so a quiet window does not bury the hot ones. */
function takeTop(
  nodes: FlowNode[],
  top: number,
  noun: string,
): { targets: FlowNode[]; targetsRest: FlowNode[]; targetMore: string | null } {
  const active = nodes.filter((n) => (n.rate ?? 0) > 0)
  const idle = nodes.filter((n) => !(n.rate ?? 0))
  const ranked = [...active, ...idle]
  const targets = ranked.slice(0, top)
  const targetsRest = ranked.slice(top)
  return {
    targets,
    targetsRest,
    targetMore: targetsRest.length ? `+${targetsRest.length} more ${noun}` : null,
  }
}

/** Serving rate of one tier from the same numbers the right column shows. */
function servingTier(
  members: { tier: Tier; bindings: FlowBinding[] }[],
): Record<Tier, FlowRate> {
  const out = {} as Record<Tier, FlowRate>
  for (const tier of TIERS) {
    const rates = members
      .filter((m) => m.tier === tier)
      .flatMap((m) => m.bindings.map((b) => displayBindingRate(b)))
    out[tier] = rates.length ? total(...rates) : 0
  }
  return out
}

/** The auto-router card: hub → bindings. Callers are listed under Recent
 * picks when the per-pick ring is on. */
export function routerCard(r: FlowRouter, _o: CardSource): FlowCardModel {
  const ranked = r.members
    .flatMap((member) => member.bindings.map((b) => ({ b, member })))
    .sort((x, y) =>
      rateFirst({ rate: displayBindingRate(x.b) }, { rate: displayBindingRate(y.b) }),
    )
  const displayRates = ranked.map(({ b }) => displayBindingRate(b))
  const max = Math.max(0, ...displayRates.map((rate) => rate ?? 0))
  const allTargets = ranked.map(({ b, member }) => bindingNode(b, member, max))
  const { targets, targetsRest, targetMore } = takeTop(allTargets, TARGET_TOP, "bindings")
  const byTier = servingTier(r.members)
  const tierRates = TIERS.map((t) => byTier[t])
  const routed = total(...tierRates)
  const refused = total(...REFUSED.map((name) => r.refused_rates[name] ?? null))
  // Hide a quiet refused row — zeros only clutter the destinations column.
  const fallback: FlowNode | null =
    refused && refused > 0
      ? {
          key: "refused",
          label: "Refused before a pick",
          rateText: fmtPerMinute(refused),
          rate: refused,
          tone: "bad",
          badges: [],
          bar: null,
          barTone: "muted",
          detail: REFUSED.map(
            (name) => `${name} ${fmtPerMinute(r.refused_rates[name] ?? null)}`,
          ).join(" · "),
        }
      : null
  const notes: string[] = []
  if (!r.enabled) notes.push("Auto router is off, so nothing resolves through it.")
  else if (!r.routable) notes.push("No tier member can serve right now.")
  const zones = ZONES.map(([key, label]) => ({ label, rate: r.zone_rates[key] ?? null }))
  const zoneTotal = total(...zones.map((z) => z.rate))
  if (zoneTotal) {
    notes.push(
      `Tier settled by ${zones
        .filter((z) => z.rate)
        .map((z) => `${z.label} ${pct(z.rate ?? 0, zoneTotal)}`)
        .join(" · ")}`,
    )
  }
  const shareOf = (rate: FlowRate) => (rate !== null && routed ? rate / routed : 0)
  const configured = TIERS.some((t) => (r.tiers[t] ?? []).length)
  return {
    title: "Auto-router resolution",
    description: `Where traffic for ${r.model ?? "janus-auto"} is being served.`,
    badges: [
      { label: r.enabled ? "on" : "off", tone: r.enabled ? "ok" : "muted" },
      ...(r.judge_backend ? [{ label: `judge: ${r.judge_backend}`, tone: "accent" as const }] : []),
    ],
    meter:
      routed !== null
        ? {
            segments: [
              { share: shareOf(tierRates[0]), className: "bg-foreground" },
              { share: shareOf(tierRates[1]), className: "bg-foreground/60" },
              { share: shareOf(tierRates[2]), className: "bg-foreground/35" },
            ],
            label: `fast ${pct(shareOf(tierRates[0]) * 100, 100)} · big ${pct(
              shareOf(tierRates[1]) * 100,
              100,
            )} · flagship ${pct(shareOf(tierRates[2]) * 100, 100)}`,
          }
        : null,
    hub: { label: r.model ?? "janus-auto", sub: "auto router" },
    targetTitle: "Serving",
    targetTotal: total(...displayRates),
    targets,
    targetsRest,
    targetMore,
    targetKeys: targets.map((t) => t.key),
    fallback,
    links: [
      ...targets.map((t) => ({
        key: `out:${t.key}`,
        from: "hub",
        to: t.key,
        rate: t.rate,
        tone: t.tone,
      })),
      ...(fallback
        ? [{ key: "out:refused", from: "hub", to: "refused", rate: refused, tone: fallback.tone }]
        : []),
    ],
    notes,
    empty: configured ? null : "No tier members configured. Add models to a tier on the Router page.",
  }
}

/** The Model routing card: hub → the picked bound model's bindings.
 * Same rows as the router card, but the model was called directly — no
 * tiers, no refused row; the picker in the header chooses the model. */
export function modelRouteCard(m: FlowModelRoute): FlowCardModel {
  const ranked = [...m.bindings].sort((a, b) =>
    rateFirst({ rate: displayBindingRate(a) }, { rate: displayBindingRate(b) }),
  )
  const displayRates = ranked.map((b) => displayBindingRate(b))
  const max = Math.max(0, ...displayRates.map((rate) => rate ?? 0))
  const allTargets = ranked.map((b) => bindingNode(b, { name: m.name }, max))
  const { targets, targetsRest, targetMore } = takeTop(allTargets, TARGET_TOP, "bindings")
  return {
    title: "Model routing",
    description: `Where traffic for ${m.name} is being served.`,
    badges: [{ label: m.enabled ? "on" : "off", tone: m.enabled ? "ok" : "muted" }],
    meter: null,
    hub: { label: m.name, sub: "direct" },
    targetTitle: "Bindings",
    targetTotal: m.rate,
    targets,
    targetsRest,
    targetMore,
    targetKeys: targets.map((t) => t.key),
    fallback: null,
    links: targets.map((t) => ({
      key: `out:${t.key}`,
      from: "hub",
      to: t.key,
      rate: t.rate,
      tone: t.tone,
    })),
    notes: m.enabled ? [] : ["Model is off; bindings will not take traffic."],
    empty: null,
  }
}

/** The dispatch card: hub → workers. Callers are listed under Recent picks
 * when the per-pick ring is on. */
export function fleetCard(f: FlowFleet, masterName: string, _o: CardSource): FlowCardModel {
  const workers = [...f.workers].sort(
    (a, b) => rateFirst(a, b) || a.node.localeCompare(b.node),
  )
  const providers = [...f.providers].sort(
    (a, b) => rateFirst(a, b) || a.id.localeCompare(b.id),
  )
  const allWorkers: FlowNode[] = workers.map((w) => {
    const ceiling = w.effective_capacity ?? w.capacity ?? null
    const used = w.inflight !== null && ceiling !== null && ceiling > 0 ? w.inflight / ceiling : null
    const up = w.status === "up"
    const tone: Tone = !up
      ? "bad"
      : w.draining || w.would_demote || (used !== null && used >= 1)
        ? "warn"
        : "ok"
    const facts = [
      w.node,
      w.inflight !== null ? `${w.inflight} in flight` : null,
      ceiling !== null ? `ceiling ${ceiling}` : "no ceiling",
      w.health_ewma_ms !== null ? `health ${Math.round(w.health_ewma_ms)} ms` : null,
      w.region ? `region ${w.region}` : null,
      providers
        .flatMap((p) => {
          const rate = p.nodes[w.node]
          return rate ? [`${p.name} ${fmtPerMinute(rate)}`] : []
        })
        .join(" · ") || null,
    ].filter((fact): fact is string => fact !== null)
    return {
      key: `node:${w.node}`,
      label: shortNode(w.node),
      rateText: fmtPerMinute(w.rate),
      rate: w.rate,
      tone,
      badges: [
        ...(!up ? [{ label: w.status ?? "down", tone: "bad" as const }] : []),
        ...(w.draining ? [{ label: "draining", tone: "warn" as const }] : []),
        ...(w.would_demote ? [{ label: "would demote", tone: "warn" as const }] : []),
        ...(!w.dispatchable && up && !w.draining
          ? [{ label: "not dispatchable", tone: "warn" as const }]
          : []),
      ],
      // In flight over the admission ceiling: how full the node is.
      bar: used,
      barTone: used === null ? "muted" : used >= 1 ? "bad" : used >= 0.8 ? "warn" : "ok",
      detail: facts.join(" · "),
    }
  })
  const { targets, targetsRest, targetMore } = takeTop(allWorkers, TARGET_TOP, "workers")
  const pooled = workers.length > 0
  const localReasons = Object.entries(f.local_rates)
    .filter(([, rate]) => rate)
    .map(([reason, rate]) => `${reason} ${fmtPerMinute(rate)}`)
    .join(" · ")
  // Empty pool: always show that work runs on the master. Pooled: only when
  // master-local fallback actually fired in the window.
  const showLocal = !pooled || ((f.local_rate ?? 0) > 0)
  const fallback: FlowNode | null = showLocal
    ? {
        key: "local",
        label: pooled ? "Master-local fallback" : "Runs on the master",
        rateText: fmtPerMinute(f.local_rate),
        rate: f.local_rate,
        tone: !pooled ? "ok" : "warn",
        badges: [],
        bar: null,
        barTone: "muted",
        detail: localReasons || null,
      }
    : null
  const inflight = total(...workers.map((w) => w.inflight))
  const ceiling = total(...workers.map((w) => w.effective_capacity ?? w.capacity ?? null))
  const load = inflight !== null && ceiling !== null && ceiling > 0 ? inflight / ceiling : null
  const notes: string[] = []
  if (!pooled) notes.push("No workers in the pool, so every request runs on the master.")
  if (pooled && f.local_rate && localReasons) notes.push(`Master-local: ${localReasons}`)
  const hotProviders = providers
    .filter((p) => (p.rate ?? 0) > 0 && p.name && p.name !== p.id)
    .slice(0, 4)
  if (hotProviders.length) {
    notes.push(
      `Demand by provider: ${hotProviders
        .map((p) => `${p.name} ${fmtPerMinute(p.rate)}`)
        .join(" · ")}`,
    )
  }
  return {
    title: "Fleet dispatch",
    description: `Which node the master ${masterName} sends each job to, and when it keeps the job itself.`,
    badges: [{ label: pooled ? `${workers.length} workers` : "no workers", tone: "accent" }],
    meter:
      load !== null
        ? {
            segments: [
              {
                share: load,
                className: load >= 0.95 ? "bg-destructive" : load >= 0.8 ? "bg-warning" : "bg-foreground",
              },
            ],
            label: `${inflight} / ${ceiling} in flight`,
          }
        : null,
    hub: { label: shortNode(masterName), sub: pooled ? "dispatcher" : "master" },
    targetTitle: "Workers",
    targetTotal: total(...workers.map((w) => w.rate)),
    targets,
    targetsRest,
    targetMore,
    targetKeys: targets.map((t) => t.key),
    fallback,
    links: [
      ...targets.map((t) => ({
        key: `out:${t.key}`,
        from: "hub",
        to: t.key,
        rate: t.rate,
        tone: t.tone,
      })),
      ...(fallback
        ? [
            {
              key: "out:local",
              from: "hub",
              to: "local",
              rate: f.local_rate,
              tone: fallback.tone,
            },
          ]
        : []),
    ],
    notes,
    empty: null,
  }
}

// --- one pulse per recorded pick ---

/** One recorded pick, drawn as a short dash travelling hub → target.
 * A null target means that end is not on screen (not in the top rows). */
export type Pulse = { id: string; target: string | null; tone: Tone; at: number }

/** Above this many picks between two polls the links aggregate them instead
 * of drawing one dash each. */
export const PULSE_CAP = 24

export type Seen = { boot: string | null; idx: number; primed: boolean }

export const newSeen = (): Seen => ({ boot: null, idx: 0, primed: false })

/** The picks the page has not drawn yet, oldest first.
 *
 * The first batch after opening, resuming or a gateway restart is swallowed
 * rather than replayed: it is history, not something happening now. */
export function freshEvents(
  snap: FlowSnapshot,
  seen: Seen,
): { events: FlowEvent[]; capped: boolean } {
  const all = snap.recent ?? []
  const boot = snap.ring?.boot_id ?? null
  if (seen.boot !== boot) {
    seen.boot = boot
    seen.idx = 0
    seen.primed = false
  }
  if (!all.length) return { events: [], capped: false }
  if (!seen.primed) {
    seen.primed = true
    seen.idx = all[0].idx
    return { events: [], capped: false }
  }
  const events = all.filter((e) => e.idx > seen.idx).reverse()
  seen.idx = all[0].idx
  return { events, capped: events.length > PULSE_CAP }
}

/** Only attempts for the virtual name are resolutions; a direct call to a
 * real model is not (the usage page's by_resolution rule). */
export function routerPulses(
  model: FlowCardModel,
  events: FlowEvent[],
  requested: string | null,
  spreadMs: number,
): Pulse[] {
  if (requested === null || !events.length) return []
  const toneOf = new Map(model.targets.map((t) => [t.key, t.tone]))
  const out: Pulse[] = []
  events.forEach((e, i) => {
    if (e.requested !== requested) return
    const key = bindingKeyOf(e.model_id, e.provider_id, e.upstream)
    const shown = model.targetKeys.includes(key)
    out.push({
      id: `${e.boot_id}:${e.idx}`,
      target: shown ? key : null,
      tone: shown ? (toneOf.get(key) ?? "ok") : "ok",
      at: (i * spreadMs) / events.length,
    })
  })
  return out
}

export function fleetPulses(model: FlowCardModel, events: FlowEvent[], spreadMs: number): Pulse[] {
  if (!events.length) return []
  const toneOf = new Map(model.targets.map((t) => [t.key, t.tone]))
  return events.map((e, i) => {
    const nodeKey = e.node ? `node:${e.node}` : null
    const target =
      nodeKey && model.targetKeys.includes(nodeKey)
        ? nodeKey
        : model.fallback
          ? model.fallback.key
          : null
    return {
      id: `${e.boot_id}:${e.idx}`,
      target,
      tone: nodeKey ? (toneOf.get(nodeKey) ?? "ok") : (model.fallback?.tone ?? "warn"),
      at: (i * spreadMs) / events.length,
    }
  })
}

// --- the picks list ---

export type PickRow = {
  id: string
  time: string
  token: string
  /** Token comment shown under the public prefix; never the secret. */
  comment: string | null
  /** True when the request named the virtual model (a resolution). */
  routed: boolean
  origin: string
  binding: string
  node: string
  note: string | null
  /** Full token comment for the row tooltip when truncated. */
  detail: string | null
}

function clock(ms: number): string {
  const d = new Date(ms)
  const p = (n: number, width = 2) => String(n).padStart(width, "0")
  return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}.${p(d.getMilliseconds(), 3)}`
}

/** The newest picks as structured columns: token, verdict, binding, node. */
export function pickRows(snap: FlowSnapshot): PickRow[] {
  const providerName = new Map<string, string>()
  const memberName = new Map<string, string>()
  for (const member of snap.router?.members ?? []) {
    if (member.model_id !== null) memberName.set(String(member.model_id), member.name)
    for (const b of member.bindings) providerName.set(b.provider_id, b.provider)
  }
  for (const p of snap.fleet?.providers ?? []) providerName.set(p.id, p.name)
  const virtual = snap.router?.model ?? null
  return (snap.recent ?? []).map((e) => {
    const provider = e.provider_id ? (providerName.get(e.provider_id) ?? e.provider_id) : "?"
    // The name sent upstream: the binding's explicit upstream id, else the
    // model's public name.
    const member = e.model_id === null ? undefined : memberName.get(e.model_id)
    const target = e.upstream ?? member ?? "?"
    // A pick for the virtual name is a resolution and shows its verdict.
    // Anything else was asked for directly: a tier member still carries the
    // tier its failover walk is armed with, and that is not a verdict.
    const routed = virtual !== null && e.requested === virtual
    const origin = routed ? (e.tier ?? "no tier") : "direct"
    const comment = e.token?.comment ?? null
    return {
      id: `${e.boot_id}:${e.idx}`,
      time: clock(e.ts_ms),
      token: e.token?.label ?? "no token",
      comment,
      routed,
      origin,
      binding: `${provider}/${target}`,
      node: e.node ? shortNode(e.node) : "master",
      note: e.attempt > 1 ? `attempt ${e.attempt}` : null,
      detail: comment,
    }
  })
}
