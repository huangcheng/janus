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
  /** What the left column is a list of. It decides where a pulse starts. */
  sourceKind: "agent" | "tier" | "provider"
  sourceTitle: string
  sourceTotal: FlowRate
  sources: FlowNode[]
  /** Under the chips: how many are not shown, or why there are none. */
  sourceMore: string | null
  sourceKeys: string[]
  hub: { label: string; sub: string | null }
  targetTitle: string
  targetTotal: FlowRate
  targets: FlowNode[]
  targetMore: string | null
  targetKeys: string[]
  /** The dashed last row: where a request goes when no target took it. */
  fallback: FlowNode | null
  links: FlowLink[]
  notes: string[]
  empty: string | null
}

export const TARGET_TOP = 5
export const SOURCE_TOP = 4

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

function bindingNode(b: FlowBinding, member: { name: string; tier: Tier }, max: number): FlowNode {
  const facts = [
    // Only when the upstream id is not simply the public name.
    b.upstream ? `serves ${member.name}` : null,
    `tier ${member.tier}`,
    b.weight !== null ? `weight ${b.weight}` : null,
    b.priority !== null ? `priority ${b.priority}` : null,
    b.attempts_1m !== null
      ? `${b.failures_1m ?? 0} of ${b.attempts_1m} attempts failed in the last 60 s`
      : null,
  ].filter((fact): fact is string => fact !== null)
  return {
    key: bindingKeyOf(b.model_id, b.provider_id, b.upstream),
    // The name sent upstream: the binding's explicit upstream id, else the
    // model's public name (most bindings have no separate id).
    label: `${b.provider} / ${b.upstream ?? member.name}`,
    rateText: fmtPerMinute(b.rate),
    rate: b.rate,
    tone: bindingTone(b),
    badges: [
      ...(b.cooling ? [{ label: "cooling", tone: "bad" as const }] : []),
      ...(b.degraded ? [{ label: "degraded", tone: "warn" as const }] : []),
      ...(b.enabled === false ? [{ label: "off", tone: "muted" as const }] : []),
    ],
    // The busiest binding fills its bar; the rest show their share of it.
    bar: share(b.rate, max),
    barTone: bindingTone(b),
    detail: facts.join(" · "),
  }
}

/** What a card's left column is built from: the per-pick ring's state, and
 * the snapshot's calling tokens. */
export type CardSource = { ringOn: boolean; agents?: FlowAgents }

/** `none` cannot collide with a key id: the gateway emits numbers. */
const NO_TOKEN = "none"
const agentKey = (id: string | null | undefined) => `agent:${id ?? NO_TOKEN}`
const NO_CALLS = "No calls in the window"

/** Under the source chips: how many are not shown, or why there are none. */
function moreOrIdle(total: number, noun: string): string | null {
  if (total > SOURCE_TOP) return `+${total - SOURCE_TOP} more ${noun}`
  return total ? null : NO_CALLS
}

/** The calling tokens as source chips: busiest first, the public prefix as
 * the label and the comment beside it. The dashboard is sent no more of a
 * token than that. */
function agentNodes(agents: FlowAgent[] | undefined): FlowNode[] {
  return (agents ?? [])
    .slice()
    .sort((a, b) => rateFirst(a, b) || a.label.localeCompare(b.label))
    .map((a) => ({
      key: agentKey(a.id),
      label: a.label,
      sub: a.comment,
      rateText: fmtPerMinute(a.rate),
      rate: a.rate,
      // Muted only when the gateway could not say who sent the pick.
      tone: (a.id === null ? "muted" : "ok") as Tone,
      badges: [],
      bar: null,
      barTone: "muted" as Tone,
      detail:
        [a.comment, a.id === null ? null : `key #${a.id}`]
          .filter((fact): fact is string => !!fact)
          .join(" · ") || null,
    }))
}

/** Where a recorded pick starts on a card: the chip its source is shown
 * as, or null when that chip is not on screen. */
function sourceOf(model: FlowCardModel, e: FlowEvent): string | null {
  const key =
    model.sourceKind === "agent"
      ? agentKey(e.token?.id)
      : model.sourceKind === "provider"
        ? e.provider_id != null
          ? `prov:${e.provider_id}`
          : null
        : e.tier
          ? `tier:${e.tier}`
          : null
  return key !== null && model.sourceKeys.includes(key) ? key : null
}

/** The auto-router card. With per-pick events on, the calling tokens flow
 * in and the bindings they resolve to flow out; with them off, the tier
 * verdicts flow in. Link endpoints are `agent:<id>` or `tier:<t>`, then
 * `bind:…` and `refused`. */
export function routerCard(r: FlowRouter, o: CardSource): FlowCardModel {
  const ranked = r.members
    .flatMap((member) => member.bindings.map((b) => ({ b, member })))
    .sort((x, y) => rateFirst(x.b, y.b))
  const max = Math.max(0, ...ranked.map(({ b }) => b.rate ?? 0))
  const targets = ranked.slice(0, TARGET_TOP).map(({ b, member }) => bindingNode(b, member, max))
  const tierRates = TIERS.map((t) => r.tier_rates[t] ?? null)
  const routed = total(...tierRates)
  const refused = total(...REFUSED.map((name) => r.refused_rates[name] ?? null))
  // The tokens the auto router resolved for; a direct call to a real model
  // is not a resolution and is the dispatch card's business alone.
  const tokens = o.ringOn ? agentNodes(o.agents?.routed) : []
  const sources: FlowNode[] = o.ringOn
    ? tokens.slice(0, SOURCE_TOP)
    : TIERS.map((t): FlowNode => {
        const members = r.tiers[t] ?? []
        return {
          key: `tier:${t}`,
          label: t,
          rateText: fmtPerMinute(r.tier_rates[t] ?? null),
          rate: r.tier_rates[t] ?? null,
          tone: members.length ? "ok" : "muted",
          badges: [],
          bar: null,
          barTone: "muted",
          detail: members.length ? members.join(", ") : "No models in this tier",
        }
      })
  const fallback: FlowNode = {
    key: "refused",
    label: "Refused before a pick",
    rateText: fmtPerMinute(refused),
    rate: refused,
    tone: refused ? "bad" : "muted",
    badges: [],
    bar: null,
    barTone: "muted",
    detail: REFUSED.map((name) => `${name} ${fmtPerMinute(r.refused_rates[name] ?? null)}`).join(
      " · ",
    ),
  }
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
  notes.push(
    o.ringOn
      ? "Calling tokens and binding rates come from the gateway's per-pick events."
      : "Tier rates come from the gateway's counters and binding rates from its 60 s route window. Turn on Per-request events to see which token is calling.",
  )
  const shareOf = (rate: FlowRate) => (rate !== null && routed ? rate / routed : 0)
  const configured = TIERS.some((t) => (r.tiers[t] ?? []).length)
  return {
    title: "Auto-router resolution",
    description: o.ringOn
      ? `Where each request to ${r.model ?? "janus-auto"} lands: which token sent it, the tier it was judged into, then the binding that serves it.`
      : `Where each request to ${r.model ?? "janus-auto"} lands: the tier it was judged into, then the binding that serves it.`,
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
    sourceKind: o.ringOn ? "agent" : "tier",
    sourceTitle: o.ringOn ? "Calling tokens" : "Routed by tier",
    sourceTotal: o.ringOn ? total(...tokens.map((t) => t.rate)) : routed,
    sources,
    sourceMore: o.ringOn ? moreOrIdle(tokens.length, "tokens") : null,
    sourceKeys: sources.map((s) => s.key),
    hub: { label: r.model ?? "janus-auto", sub: "auto router" },
    targetTitle: "Serving",
    targetTotal: total(...ranked.map(({ b }) => b.rate)),
    targets,
    targetMore: ranked.length > TARGET_TOP ? `+${ranked.length - TARGET_TOP} more bindings` : null,
    targetKeys: targets.map((t) => t.key),
    fallback,
    links: [
      ...sources.map((s) => ({
        key: `in:${s.key}`,
        from: s.key,
        to: "hub",
        rate: s.rate,
        tone: "ok" as Tone,
      })),
      ...targets.map((t) => ({
        key: `out:${t.key}`,
        from: "hub",
        to: t.key,
        rate: t.rate,
        tone: t.tone,
      })),
      { key: "out:refused", from: "hub", to: "refused", rate: refused, tone: fallback.tone },
    ],
    notes,
    empty: configured ? null : "No tier members configured. Add models to a tier on the Router page.",
  }
}

/** The dispatch card. With per-pick events on, the calling tokens flow in
 * and the node that took each of their jobs flows out; with them off, the
 * demand by provider flows in. Link endpoints are `agent:<id>` or
 * `prov:<id>`, then `node:<name>` and `local`. */
export function fleetCard(f: FlowFleet, masterName: string, o: CardSource): FlowCardModel {
  const workers = [...f.workers].sort(
    (a, b) => rateFirst(a, b) || a.node.localeCompare(b.node),
  )
  const providers = [...f.providers].sort(
    (a, b) => rateFirst(a, b) || a.id.localeCompare(b.id),
  )
  const targets: FlowNode[] = workers.slice(0, TARGET_TOP).map((w) => {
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
      // Whose work this node is taking: the demand the left column stands
      // in for when the calling tokens are not being recorded.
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
  // Every pick goes through the dispatcher, so every calling token counts
  // here — direct calls included.
  const tokens = o.ringOn ? agentNodes(o.agents?.any) : []
  const sources: FlowNode[] = o.ringOn
    ? tokens.slice(0, SOURCE_TOP)
    : providers.slice(0, SOURCE_TOP).map(
        (p): FlowNode => ({
          key: `prov:${p.id}`,
          label: p.name,
          rateText: fmtPerMinute(p.rate),
          rate: p.rate,
          tone: "ok",
          badges: [],
          bar: null,
          barTone: "muted",
          detail: Object.entries(p.nodes)
            .map(([node, rate]) => `${shortNode(node)} ${fmtPerMinute(rate)}`)
            .join(" · "),
        }),
      )
  const pooled = workers.length > 0
  const localReasons = Object.entries(f.local_rates)
    .filter(([, rate]) => rate)
    .map(([reason, rate]) => `${reason} ${fmtPerMinute(rate)}`)
    .join(" · ")
  const fallback: FlowNode = {
    key: "local",
    label: pooled ? "Master-local fallback" : "Runs on the master",
    rateText: fmtPerMinute(f.local_rate),
    rate: f.local_rate,
    tone: !pooled ? "ok" : f.local_rate ? "warn" : "muted",
    badges: [],
    bar: null,
    barTone: "muted",
    detail: localReasons || null,
  }
  const inflight = total(...workers.map((w) => w.inflight))
  const ceiling = total(...workers.map((w) => w.effective_capacity ?? w.capacity ?? null))
  const load = inflight !== null && ceiling !== null && ceiling > 0 ? inflight / ceiling : null
  const notes: string[] = []
  if (!pooled) notes.push("No workers in the pool, so every request runs on the master.")
  if (pooled && f.local_rate && localReasons) notes.push(`Master-local: ${localReasons}`)
  notes.push(
    o.ringOn
      ? "Calling-token rates come from the gateway's per-pick events."
      : "Turn on Per-request events to see which token is calling, instead of demand by provider.",
  )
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
    sourceKind: o.ringOn ? "agent" : "provider",
    sourceTitle: o.ringOn ? "Calling tokens" : "Demand by provider",
    sourceTotal: o.ringOn
      ? total(...tokens.map((t) => t.rate))
      : total(...providers.map((p) => p.rate)),
    sources,
    sourceMore: o.ringOn
      ? moreOrIdle(tokens.length, "tokens")
      : providers.length > SOURCE_TOP
        ? `+${providers.length - SOURCE_TOP} more providers`
        : null,
    sourceKeys: sources.map((s) => s.key),
    hub: { label: shortNode(masterName), sub: pooled ? "dispatcher" : "master" },
    targetTitle: "Workers",
    targetTotal: total(...workers.map((w) => w.rate)),
    targets,
    targetMore: workers.length > TARGET_TOP ? `+${workers.length - TARGET_TOP} more workers` : null,
    targetKeys: targets.map((t) => t.key),
    fallback,
    links: [
      ...sources.map((s) => ({
        key: `in:${s.key}`,
        from: s.key,
        to: "hub",
        rate: s.rate,
        tone: "ok" as Tone,
      })),
      ...targets.map((t) => ({
        key: `out:${t.key}`,
        from: "hub",
        to: t.key,
        rate: t.rate,
        tone: t.tone,
      })),
      { key: "out:local", from: "hub", to: "local", rate: f.local_rate, tone: fallback.tone },
    ],
    notes,
    empty: null,
  }
}

// --- one pulse per recorded pick ---

/** One recorded pick, drawn as a short dash travelling source → hub → target.
 * A null endpoint means that end is not on screen (not in the top rows). */
export type Pulse = { id: string; source: string | null; target: string | null; tone: Tone; at: number }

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
      source: sourceOf(model, e),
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
      source: sourceOf(model, e),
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
  line: string
  note: string | null
  /** The calling token's comment, for the row's tooltip. */
  detail: string | null
}

function clock(ms: number): string {
  const d = new Date(ms)
  const p = (n: number, width = 2) => String(n).padStart(width, "0")
  return `${p(d.getHours())}:${p(d.getMinutes())}:${p(d.getSeconds())}.${p(d.getMilliseconds(), 3)}`
}

/** The newest picks as one line each: token → verdict → binding → node. */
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
    return {
      id: `${e.boot_id}:${e.idx}`,
      time: clock(e.ts_ms),
      line: `${e.token?.label ?? "no token"} → ${origin} → ${provider}/${target} → ${
        e.node ? shortNode(e.node) : "master"
      }`,
      note: e.attempt > 1 ? `attempt ${e.attempt}` : null,
      detail: e.token?.comment ?? null,
    }
  })
}
