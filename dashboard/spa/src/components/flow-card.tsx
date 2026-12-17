import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
  useMemo,
  useRef,
  useState,
  type ReactNode,
} from "react"
import { GitBranch, Network, Waypoints } from "lucide-react"
import { cn } from "@/lib/utils"
import { Badge } from "@/components/ui/badge"
import {
  Card,
  CardAction,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card"
import { FlowLinks, type Anchor } from "@/components/flow-links"
import {
  fmtPerMinute,
  type AutoRouteGraph,
  type FlowCardModel,
  type FlowLink,
  type FlowNode,
  type ModelRouteGraph,
  type Pulse,
  type Tone,
} from "@/lib/flow-model"

/**
 * Flow cards: hubs on the left fan out to destinations on the right.
 * Chips and rows are ordinary HTML; only the links are SVG. Callers are
 * not drawn here — they live in Recent picks on the Router page.
 *
 * Below the wide breakpoint the columns stack and no link is drawn, so
 * the card fits a narrow viewport without horizontal scroll.
 */

/** Links attach this far outside a chip's edge. */
const GAP = 6
/** Below this width the card stacks. */
const WIDE = "(min-width: 1024px)"

const DOT: Record<Tone, string> = {
  ok: "bg-success",
  warn: "bg-warning",
  bad: "bg-destructive",
  muted: "bg-muted-foreground/50",
}

const BADGE: Record<Tone, "success" | "warning" | "danger" | "outline"> = {
  ok: "success",
  warn: "warning",
  bad: "danger",
  muted: "outline",
}

function sameAnchors(current: Record<string, Anchor> | null, next: Record<string, Anchor>) {
  if (!current) return false
  const keys = Object.keys(next)
  if (Object.keys(current).length !== keys.length) return false
  return keys.every((key) => {
    const a = current[key]
    const b = next[key]
    return a && a.left === b.left && a.right === b.right && a.y === b.y
  })
}

/** Re-measure when hubs or targets move, even if the card is still the same size. */
function useAnchors(ref: { readonly current: HTMLDivElement | null }, links: FlowLink[]) {
  const [anchors, setAnchors] = useState<Record<string, Anchor> | null>(null)
  const layoutKey = useMemo(() => JSON.stringify(links.map((l) => [l.from, l.to])), [links])

  const measure = useCallback(() => {
    const body = ref.current
    if (!body) return
    if (!window.matchMedia(WIDE).matches) {
      setAnchors(null)
      return
    }
    const base = body.getBoundingClientRect()
    const round = (v: number) => Math.round(v * 2) / 2
    const next: Record<string, Anchor> = {}
    body.querySelectorAll<HTMLElement>("[data-flow-node]").forEach((el) => {
      const key = el.dataset.flowNode
      if (!key) return
      const rect = el.getBoundingClientRect()
      next[key] = {
        left: round(rect.left - base.left - GAP),
        right: round(rect.right - base.left + GAP),
        y: round(rect.top + rect.height / 2 - base.top),
      }
    })
    setAnchors((current) => (sameAnchors(current, next) ? current : next))
  }, [ref])

  useLayoutEffect(() => {
    measure()
  }, [layoutKey, measure])

  useEffect(() => {
    const body = ref.current
    if (!body) return
    const observer = new ResizeObserver(measure)
    observer.observe(body)
    window.addEventListener("resize", measure)
    return () => {
      observer.disconnect()
      window.removeEventListener("resize", measure)
    }
  }, [ref, measure])

  return anchors
}

function Meter({ meter }: { meter: NonNullable<FlowCardModel["meter"]> }) {
  return (
    <div className="flex flex-wrap items-center gap-2">
      <div
        className="flex h-1.5 w-36 overflow-hidden rounded-full bg-muted"
        role="img"
        aria-label={meter.label}
      >
        {meter.segments.map((segment, i) => (
          <span
            key={i}
            className={cn("h-full", segment.className)}
            style={{ width: `${segment.share * 100}%` }}
          />
        ))}
      </div>
      <span className="font-mono text-[11px] text-muted-foreground tabular-nums">{meter.label}</span>
    </div>
  )
}

function ColumnHead({ title, rate }: { title: string; rate?: FlowNode["rate"] }) {
  return (
    <div className="flex items-baseline justify-between gap-2 px-1">
      <span className="text-[11px] font-semibold tracking-wide text-muted-foreground uppercase">
        {title}
      </span>
      {rate !== undefined && (
        <span className="font-mono text-[11px] text-muted-foreground tabular-nums">
          {fmtPerMinute(rate)}
        </span>
      )}
    </div>
  )
}

function TargetRow({ node, dashed }: { node: FlowNode; dashed?: boolean }) {
  const idle = !node.rate
  return (
    <div
      data-flow-node={node.key}
      data-flow-side="target"
      title={node.detail ? `${node.label} · ${node.detail}` : node.label}
      className={cn(
        "relative flex h-8 w-full items-center gap-2 overflow-hidden rounded-md border bg-card px-2.5",
        dashed ? "border-dashed border-border/60" : idle ? "border-border/50" : "border-border/70",
      )}
    >
      {dashed ? null : (
        <span className={cn("size-1.5 shrink-0 rounded-full", DOT[node.tone])} aria-hidden="true" />
      )}
      <span
        className={cn(
          "min-w-0 flex-1 truncate font-mono text-xs",
          !dashed && "font-medium",
          idle && "text-muted-foreground",
        )}
      >
        {node.label}
      </span>
      {node.badges.map((badge) => (
        <Badge
          key={badge.label}
          variant={BADGE[badge.tone]}
          className="h-4 px-1.5 text-[10px] font-normal"
        >
          {badge.label}
        </Badge>
      ))}
      <span className="shrink-0 font-mono text-[11px] text-muted-foreground tabular-nums">
        {node.rateText}
      </span>
      {node.bar !== null && (
        <span
          aria-hidden="true"
          className={cn(
            "absolute inset-x-1 bottom-0 h-0.5 origin-left rounded-full transition-transform duration-200 ease-[cubic-bezier(0.2,0,0,1)]",
            DOT[node.barTone],
          )}
          style={{ transform: `scaleX(${node.bar})` }}
        />
      )}
    </div>
  )
}

function ModelBranch({ group }: { group: ModelRouteGraph["groups"][number] }) {
  return (
    <div
      role="group"
      aria-label={group.name}
      className="grid min-w-0 grid-cols-1 gap-y-1.5 lg:col-span-2 lg:grid-cols-subgrid lg:items-center"
    >
      <div
        data-flow-node={group.key}
        data-flow-side="model"
        title={group.enabled ? group.name : `${group.name} is off; bindings will not take traffic.`}
        className="flex h-8 min-w-0 items-center gap-2 rounded-md border border-border/80 bg-muted/30 px-2.5"
      >
        <Waypoints
          className={cn(
            "size-3.5 shrink-0 lg:max-xl:hidden",
            group.enabled ? "text-link" : "text-muted-foreground",
          )}
          aria-hidden="true"
        />
        <span className="min-w-0 flex-1 truncate font-mono text-xs font-medium">{group.name}</span>
        {!group.enabled && (
          <Badge variant="outline" className="h-4 px-1.5 text-[10px] font-normal">
            off
          </Badge>
        )}
        <span className="shrink-0 font-mono text-[11px] text-muted-foreground tabular-nums">
          {fmtPerMinute(group.rate)}
        </span>
      </div>
      <div className="ml-3 flex min-w-0 flex-col gap-1.5 border-l border-border/70 pl-3 lg:ml-0 lg:border-0 lg:pl-0">
        {group.targets.map((node) => (
          <TargetRow key={node.key} node={node} />
        ))}
      </div>
    </div>
  )
}

/** Virtual model → Auto router box → bindings. The inbound arrow lands on
 * the Auto router; serving rows fan out from there. */
function AutoRoutingCardImpl({
  model,
  pulses,
  paused,
}: {
  model: AutoRouteGraph
  pulses: Pulse[]
  paused: boolean
}) {
  const body = useRef<HTMLDivElement>(null)
  const anchors = useAnchors(body, model.links)

  return (
    <Card className="w-full overflow-hidden">
      <CardHeader className="border-b">
        <CardTitle className="flex flex-wrap items-center gap-2">
          {model.title}
          {model.badges.map((badge) => (
            <Badge
              key={badge.label}
              variant={badge.tone === "accent" ? "outline" : BADGE[badge.tone]}
              className="font-normal"
            >
              {badge.label}
            </Badge>
          ))}
        </CardTitle>
        <CardDescription>{model.description}</CardDescription>
        {model.meter && (
          <CardAction>
            <Meter meter={model.meter} />
          </CardAction>
        )}
      </CardHeader>
      <CardContent className="pt-4">
        {model.empty ? (
          <p className="text-sm text-muted-foreground">{model.empty}</p>
        ) : (
          <div
            ref={body}
            className="relative grid grid-cols-1 gap-y-4 lg:grid-cols-[6rem_minmax(0,2fr)_minmax(0,4fr)] lg:items-center lg:gap-x-14 lg:gap-y-2 xl:grid-cols-[7rem_minmax(0,1.5fr)_minmax(0,3fr)] xl:gap-x-20 2xl:gap-x-28"
          >
            <FlowLinks links={model.links} anchors={anchors} pulses={pulses} paused={paused} />
            <div className="hidden lg:col-start-2 lg:col-end-4 lg:grid lg:grid-cols-subgrid">
              <ColumnHead title="Auto router" />
              <ColumnHead title={model.targetTitle} rate={model.targetTotal} />
            </div>
            <div
              data-flow-node="hub"
              data-flow-side="hub"
              title={`Traffic requested as ${model.hub.label}`}
              className="flex items-center gap-2 rounded-xl border border-border/80 bg-muted/50 px-3 py-2 lg:h-20 lg:w-24 lg:flex-col lg:justify-center lg:gap-1 lg:px-1.5"
            >
              <Network className="size-4 text-link lg:size-5" aria-hidden="true" />
              <span className="max-w-full truncate font-mono text-[10px] font-semibold leading-tight">
                {model.hub.label}
              </span>
              <span className="ml-auto font-mono text-[11px] text-muted-foreground tabular-nums lg:ml-0">
                {fmtPerMinute(model.router.rate)}
              </span>
            </div>
            <div
              data-flow-node={model.router.key}
              data-flow-side="router"
              title="Auto router resolves the virtual model onto a tier binding"
              className="flex h-10 min-w-0 items-center gap-2 rounded-xl border border-border/80 bg-muted/40 px-3 lg:h-16"
            >
              <GitBranch
                className={cn(
                  "size-4 shrink-0",
                  model.router.tone === "ok"
                    ? "text-link"
                    : model.router.tone === "warn"
                      ? "text-warning"
                      : "text-muted-foreground",
                )}
                aria-hidden="true"
              />
              <span className="min-w-0 flex-1 truncate text-xs font-semibold">
                {model.router.label}
              </span>
              <span className="shrink-0 font-mono text-[11px] text-muted-foreground tabular-nums">
                {fmtPerMinute(model.router.rate)}
              </span>
            </div>
            <div className="flex min-w-0 flex-col gap-2">
              <div className="lg:hidden">
                <ColumnHead title={model.targetTitle} rate={model.targetTotal} />
              </div>
              {model.targets.map((node) => (
                <TargetRow key={node.key} node={node} />
              ))}
              {model.fallback && <TargetRow node={model.fallback} dashed />}
            </div>
          </div>
        )}
        {model.notes.length > 0 && (
          <div className="mt-4 flex flex-col gap-1 border-t border-border/60 pt-3 text-[11px] leading-relaxed text-muted-foreground">
            {model.notes.map((note) => (
              <p key={note}>{note}</p>
            ))}
          </div>
        )}
      </CardContent>
    </Card>
  )
}

/** Center the router on the full stack and each model on its own binding rows. */
function ModelRoutingCardImpl({
  model,
  pulses,
  paused,
}: {
  model: ModelRouteGraph
  pulses: Pulse[]
  paused: boolean
}) {
  const body = useRef<HTMLDivElement>(null)
  const anchors = useAnchors(body, model.links)
  const count = model.groups.length

  return (
    <Card className="w-full overflow-hidden">
      <CardHeader className="border-b">
        <CardTitle className="flex flex-wrap items-center gap-2">
          Model routing
          <Badge variant="outline" className="font-normal">
            {count} {count === 1 ? "model" : "models"}
          </Badge>
        </CardTitle>
        <CardDescription>How each model’s traffic splits across upstream bindings.</CardDescription>
      </CardHeader>
      <CardContent>
        <div
          ref={body}
          className="relative grid grid-cols-1 gap-y-4 lg:grid-cols-[6rem_minmax(0,3fr)_minmax(0,4fr)] lg:items-center lg:gap-x-14 lg:gap-y-2 xl:grid-cols-[8rem_minmax(0,2fr)_minmax(0,3fr)] xl:gap-x-24 2xl:gap-x-32"
        >
          <FlowLinks links={model.links} anchors={anchors} pulses={pulses} paused={paused} />
          <div className="hidden lg:col-start-2 lg:col-end-4 lg:grid lg:grid-cols-subgrid">
            <ColumnHead title="Models" />
            <ColumnHead title="Bindings" />
          </div>
          <div
            data-flow-node="hub"
            data-flow-side="hub"
            title="Total traffic across all bound models"
            className="flex items-center gap-2 rounded-xl border border-border/80 bg-muted/50 px-3 py-2 lg:h-20 lg:w-24 lg:flex-col lg:justify-center lg:gap-1 lg:px-1.5"
          >
            <Network className="size-4 text-link lg:size-5" aria-hidden="true" />
            <span className="text-xs font-semibold">Model router</span>
            <span className="ml-auto font-mono text-[11px] text-muted-foreground tabular-nums lg:ml-0">
              {fmtPerMinute(model.targetTotal)}
            </span>
          </div>
          <div className="grid min-w-0 grid-cols-1 gap-y-4 lg:col-span-2 lg:grid-cols-subgrid lg:gap-y-2">
            {model.groups.map((group) => (
              <ModelBranch key={group.key} group={group} />
            ))}
          </div>
        </div>
      </CardContent>
    </Card>
  )
}

function FlowCardImpl({
  model,
  pulses,
  paused,
  icon,
}: {
  model: FlowCardModel
  pulses: Pulse[]
  paused: boolean
  icon: ReactNode
}) {
  const body = useRef<HTMLDivElement>(null)
  const anchors = useAnchors(body, model.links)

  return (
    <Card className="w-full overflow-hidden">
      <CardHeader className="border-b">
        <CardTitle className="flex flex-wrap items-center gap-2">
          {model.title}
          {model.badges.map((badge) => (
            <Badge
              key={badge.label}
              variant={badge.tone === "accent" ? "outline" : BADGE[badge.tone]}
              className="font-normal"
            >
              {badge.label}
            </Badge>
          ))}
        </CardTitle>
        <CardDescription>{model.description}</CardDescription>
        {model.meter && (
          <CardAction>
            <Meter meter={model.meter} />
          </CardAction>
        )}
      </CardHeader>
      <CardContent className="pt-4">
        {model.empty ? (
          <p className="text-sm text-muted-foreground">{model.empty}</p>
        ) : (
          <div
            ref={body}
            className="relative grid w-full grid-cols-1 gap-x-10 gap-y-4 lg:grid-cols-[7rem_minmax(0,1fr)] lg:items-center"
          >
            <FlowLinks links={model.links} anchors={anchors} pulses={pulses} paused={paused} />
            <div className="order-1 flex justify-center lg:justify-start">
              <div
                data-flow-node="hub"
                data-flow-side="hub"
                className="flex h-[4.75rem] w-[4.75rem] flex-col items-center justify-center gap-1 rounded-xl border border-border/80 bg-muted/30 px-1.5 text-center shadow-[inset_0_1px_0_0_color-mix(in_oklch,var(--foreground)_6%,transparent)]"
              >
                <span className="text-link" aria-hidden="true">
                  {icon}
                </span>
                <span className="max-w-full truncate font-mono text-[10px] leading-tight font-semibold">
                  {model.hub.label}
                </span>
                <span className="text-[9px] leading-tight tracking-wide text-muted-foreground uppercase">
                  {model.hub.sub}
                </span>
              </div>
            </div>
            <div className="order-2 flex min-w-0 flex-col gap-2">
              <ColumnHead title={model.targetTitle} rate={model.targetTotal} />
              {model.targets.map((node) => (
                <TargetRow key={node.key} node={node} />
              ))}
              {model.fallback && <TargetRow node={model.fallback} dashed />}
            </div>
          </div>
        )}
        {model.notes.length > 0 && (
          <div className="mt-4 flex flex-col gap-1 border-t border-border/60 pt-3 text-[11px] leading-relaxed text-muted-foreground">
            {model.notes.map((note) => (
              <p key={note}>{note}</p>
            ))}
          </div>
        )}
      </CardContent>
    </Card>
  )
}

export const FlowCard = memo(FlowCardImpl)
export const AutoRoutingCard = memo(AutoRoutingCardImpl)
export const ModelRoutingCard = memo(ModelRoutingCardImpl)
