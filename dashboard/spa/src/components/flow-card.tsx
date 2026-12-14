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
  type FlowCardModel,
  type FlowLink,
  type FlowNode,
  type Pulse,
  type Tone,
} from "@/lib/flow-model"

/**
 * One flow card: a hub on the left fans out to destinations on the right.
 * Chips and rows are ordinary HTML; only the links are SVG. Callers are
 * not drawn here — they belong in Recent picks when the ring is on.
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
  return keys.every((key) => current[key] && current[key].x === next[key].x && current[key].y === next[key].y)
}

/** Where each row and the hub sit, in the card body's own pixels. */
function useAnchors(ref: { readonly current: HTMLDivElement | null }, layoutKey: string) {
  const [anchors, setAnchors] = useState<Record<string, Anchor> | null>(null)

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
    const put = (key: string, x: number, y: number) => {
      next[key] = { x: round(x - base.left), y: round(y - base.top) }
    }
    body.querySelectorAll<HTMLElement>("[data-flow-node]").forEach((el) => {
      const key = el.dataset.flowNode
      if (!key) return
      const rect = el.getBoundingClientRect()
      const mid = rect.top + rect.height / 2
      if (key === "hub") {
        put("hub:right", rect.right + GAP, mid)
      } else {
        put(key, rect.left - GAP, mid)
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

function ColumnHead({ title, rate }: { title: string; rate: FlowNode["rate"] }) {
  return (
    <div className="flex items-baseline justify-between gap-2 px-1">
      <span className="text-[11px] font-semibold tracking-wide text-muted-foreground uppercase">
        {title}
      </span>
      <span className="font-mono text-[11px] text-muted-foreground tabular-nums">
        {fmtPerMinute(rate)}
      </span>
    </div>
  )
}

function MoreToggle({
  label,
  expanded,
  onToggle,
}: {
  label: string
  expanded: boolean
  onToggle: () => void
}) {
  return (
    <button
      type="button"
      onClick={onToggle}
      className="self-start rounded-md px-1 py-0.5 text-left text-[11px] text-link transition-colors hover:bg-muted/60"
      aria-expanded={expanded}
    >
      {expanded ? "Show less" : label}
    </button>
  )
}

function TargetRow({ node, dashed }: { node: FlowNode; dashed?: boolean }) {
  const idle = !node.rate
  return (
    <div
      data-flow-node={node.key}
      data-flow-side="target"
      title={node.detail ?? undefined}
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

function linksFor(base: FlowLink[], extraTargets: FlowNode[]): FlowLink[] {
  if (!extraTargets.length) return base
  return [
    ...base,
    ...extraTargets.map(
      (t): FlowLink => ({
        key: `out:${t.key}`,
        from: "hub",
        to: t.key,
        rate: t.rate,
        tone: t.tone,
      }),
    ),
  ]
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
  const [expandTargets, setExpandTargets] = useState(false)

  useEffect(() => {
    setExpandTargets(false)
  }, [model.title])

  const targets = expandTargets ? [...model.targets, ...model.targetsRest] : model.targets
  const links = useMemo(
    () => linksFor(model.links, expandTargets ? model.targetsRest : []),
    [model.links, model.targetsRest, expandTargets],
  )
  const layoutKey = useMemo(
    () => `${targets.map((n) => n.key).join(",")}|${model.fallback?.key ?? ""}`,
    [targets, model.fallback?.key],
  )
  const anchors = useAnchors(body, layoutKey)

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
            <FlowLinks links={links} anchors={anchors} pulses={pulses} paused={paused} />
            <div className="order-1 flex justify-center lg:justify-start">
              <div
                data-flow-node="hub"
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
              {targets.map((node) => (
                <TargetRow key={node.key} node={node} />
              ))}
              {model.targetsRest.length > 0 && (
                <MoreToggle
                  label={model.targetMore ?? `+${model.targetsRest.length} more`}
                  expanded={expandTargets}
                  onToggle={() => setExpandTargets((v) => !v)}
                />
              )}
              {model.fallback && <TargetRow node={model.fallback} dashed />}
            </div>
          </div>
        )}
        <div className="mt-4 flex flex-col gap-1 border-t border-border/60 pt-3 text-[11px] leading-relaxed text-muted-foreground">
          <p className="flex flex-wrap items-center gap-x-4 gap-y-1">
            <span className="inline-flex items-center gap-1.5">
              <svg viewBox="0 0 16 8" className="h-2 w-4" aria-hidden="true">
                <line
                  x1="1"
                  y1="4"
                  x2="15"
                  y2="4"
                  strokeWidth="1.5"
                  className="stroke-link"
                  strokeDasharray="3 2"
                />
              </svg>
              traffic — busier links bolder and faster
            </span>
            <span className="inline-flex items-center gap-1.5">
              <svg viewBox="0 0 16 8" className="h-2 w-4" aria-hidden="true">
                <line x1="1" y1="4" x2="15" y2="4" strokeWidth="1.5" className="stroke-foreground/35" />
              </svg>
              idle — nothing in the window
            </span>
          </p>
          {model.notes.map((note) => (
            <p key={note}>{note}</p>
          ))}
        </div>
      </CardContent>
    </Card>
  )
}

export const FlowCard = memo(FlowCardImpl)
