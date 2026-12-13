import {
  memo,
  useCallback,
  useEffect,
  useLayoutEffect,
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
  type FlowNode,
  type Pulse,
  type Tone,
} from "@/lib/flow-model"

/**
 * One flow card, laid out like a swarm view: sources fan into a hub on the
 * left, the hub fans out to targets on the right, and the link layer draws
 * between them. The chips and rows are ordinary HTML (theme tokens, real
 * text, tooltips); only the links are SVG.
 *
 * Below the wide breakpoint the three columns stack and no link is drawn,
 * so the card fits a narrow viewport without horizontal scroll.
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

/** Where each chip, row and the hub sits, in the card body's own pixels. */
function useAnchors(ref: { readonly current: HTMLDivElement | null }, model: FlowCardModel) {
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
        put("hub:left", rect.left - GAP, mid)
        put("hub:right", rect.right + GAP, mid)
      } else if (el.dataset.flowSide === "source") {
        put(key, rect.right + GAP, mid)
      } else {
        put(key, rect.left - GAP, mid)
      }
    })
    // Every poll builds a new model; only a real move is worth a render.
    setAnchors((current) => (sameAnchors(current, next) ? current : next))
  }, [ref])

  useLayoutEffect(() => {
    measure()
  }, [model, measure])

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
    <div className="flex items-baseline justify-between gap-2 px-3">
      <span className="text-xs font-semibold">{title}</span>
      <span className="font-mono text-[11px] text-muted-foreground tabular-nums">
        {fmtPerMinute(rate)}
      </span>
    </div>
  )
}

/** A source chip. `tall` gives every chip of the column the height of one
 * that carries a comment, so the column keeps one rhythm. */
function SourceChip({ node, tall }: { node: FlowNode; tall: boolean }) {
  return (
    <div
      data-flow-node={node.key}
      data-flow-side="source"
      title={node.detail ?? undefined}
      className={cn(
        "flex w-full items-center gap-2 rounded-full border border-border/70 bg-card px-3",
        tall ? "min-h-12" : "min-h-8",
      )}
    >
      <span className={cn("size-1.5 shrink-0 rounded-full", DOT[node.tone])} aria-hidden="true" />
      {/* The label keeps its whole width; a token's comment goes under it,
          where there is room for it to be read rather than a few cut
          characters beside it. With the padding, one line is exactly
          min-h-8 and two are exactly min-h-12. */}
      <span className="flex min-w-0 flex-1 flex-col justify-center py-[7px] leading-4">
        <span className="truncate font-mono text-xs font-semibold">{node.label}</span>
        {node.sub && (
          <span className="truncate text-[11px] text-muted-foreground">{node.sub}</span>
        )}
      </span>
      <span className="shrink-0 font-mono text-[11px] text-muted-foreground tabular-nums">
        {node.rateText}
      </span>
    </div>
  )
}

function TargetRow({ node, dashed }: { node: FlowNode; dashed?: boolean }) {
  return (
    <div
      data-flow-node={node.key}
      data-flow-side="target"
      title={node.detail ?? undefined}
      className={cn(
        "relative flex h-8 w-full items-center gap-2 overflow-hidden rounded-md border bg-card px-2.5",
        dashed ? "border-dashed" : "border-border/70",
      )}
    >
      {dashed ? null : (
        <span className={cn("size-1.5 shrink-0 rounded-full", DOT[node.tone])} aria-hidden="true" />
      )}
      <span
        className={cn("min-w-0 flex-1 truncate font-mono text-xs", !dashed && "font-medium")}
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
  const anchors = useAnchors(body, model)
  // A chip with a comment is two lines tall; its neighbours match it.
  const tall = model.sources.some((node) => node.sub)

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
            className="relative grid grid-cols-1 gap-x-14 gap-y-3 lg:grid-cols-[minmax(0,12rem)_8rem_minmax(0,16rem)] lg:items-center"
          >
            <FlowLinks links={model.links} anchors={anchors} pulses={pulses} paused={paused} />
            <div className="order-2 flex flex-col gap-2 lg:order-1">
              <ColumnHead title={model.sourceTitle} rate={model.sourceTotal} />
              {model.sources.map((node) => (
                <SourceChip key={node.key} node={node} tall={tall} />
              ))}
              {model.sourceMore && (
                <p className="px-3 text-[11px] text-muted-foreground">{model.sourceMore}</p>
              )}
            </div>
            <div className="order-1 flex justify-center lg:order-2">
              <div
                data-flow-node="hub"
                className="flex h-20 w-20 flex-col items-center justify-center gap-1 rounded-lg border border-border/70 bg-card px-1 text-center"
              >
                <span className="text-link" aria-hidden="true">
                  {icon}
                </span>
                <span className="max-w-full truncate font-mono text-[10px] leading-tight font-semibold">
                  {model.hub.label}
                </span>
                <span className="text-[9px] leading-tight text-muted-foreground">{model.hub.sub}</span>
              </div>
            </div>
            <div className="order-3 flex flex-col gap-2">
              <ColumnHead title={model.targetTitle} rate={model.targetTotal} />
              {model.targets.map((node) => (
                <TargetRow key={node.key} node={node} />
              ))}
              {model.targetMore && (
                <p className="px-2.5 text-[11px] text-muted-foreground">{model.targetMore}</p>
              )}
              {model.fallback && <TargetRow node={model.fallback} dashed />}
            </div>
          </div>
        )}
        <div className="mt-4 flex flex-col gap-1.5 text-[11px] leading-relaxed text-muted-foreground">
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
              moving while traffic flows, busier links bolder and faster
            </span>
            <span className="inline-flex items-center gap-1.5">
              <svg viewBox="0 0 16 8" className="h-2 w-4" aria-hidden="true">
                <line x1="1" y1="4" x2="15" y2="4" strokeWidth="1.5" className="stroke-foreground/35" />
              </svg>
              still, nothing in the window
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
