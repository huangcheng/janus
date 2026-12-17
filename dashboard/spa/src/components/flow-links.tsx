import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react"
import type { FlowLink, Pulse, Tone } from "@/lib/flow-model"
import { cn } from "@/lib/utils"

export type FlowLinksProps = {
  links: FlowLink[]
  anchors: Record<string, Anchor> | null
  pulses: Pulse[]
  paused: boolean
}

/** Models receive traffic on the left and send it on from the right. */
export type Anchor = { left: number; right: number; y: number }
type Curve = FlowLink & { d: string }

/** Dash + gap in px: exactly one period travels per animation cycle. */
const DASH = "7 11"
const DASH_TRAVEL = 18
/** One dash period at full speed. A slower link stretches the same running
 * cycle instead of starting a new one, so a rate change never makes the
 * dashes jump. */
const CYCLE_MS = 1400
/** A pulse is a short dash travelling one link at a time. */
const PULSE_LEN = 0.08
const HOP_MS = 620

const STROKE: Record<Tone, string> = {
  ok: "stroke-link",
  warn: "stroke-warning",
  bad: "stroke-destructive",
  muted: "stroke-muted-foreground",
}

/** The global rule in index.css only zeroes CSS animations and transitions.
 * The Web Animations API used here is not covered by it, so the preference
 * is read separately. */
function useReducedMotion(): boolean {
  const [reduced, setReduced] = useState(
    () =>
      typeof window !== "undefined" &&
      window.matchMedia("(prefers-reduced-motion: reduce)").matches,
  )
  useEffect(() => {
    const query = window.matchMedia("(prefers-reduced-motion: reduce)")
    const update = () => setReduced(query.matches)
    query.addEventListener("change", update)
    return () => query.removeEventListener("change", update)
  }, [])
  return reduced
}

/** A cubic curve that leaves and arrives horizontally. */
function linkPath(a: Anchor, b: Anchor): string {
  const mid = (a.right + b.left) / 2
  return `M ${a.right} ${a.y} C ${mid} ${a.y}, ${mid} ${b.y}, ${b.left} ${b.y}`
}

/** A model pick travels router → model before model → binding. Start the
 * animation once per hop, even if the card re-measures mid-flight. */
function PulseDash({
  pulse,
  entry,
  target,
  onDone,
}: {
  pulse: Pulse
  entry?: Curve
  target: Curve
  onDone: (id: string) => void
}) {
  const ref = useRef<SVGPathElement>(null)
  const [pastEntry, setPastEntry] = useState(false)
  const entering = !pastEntry && entry !== undefined
  const delay = pastEntry ? 0 : pulse.at

  useEffect(() => {
    const el = ref.current
    if (!el) return
    const anim = el.animate(
      [{ opacity: 1, strokeDashoffset: PULSE_LEN }, { opacity: 1, strokeDashoffset: -1 }],
      { duration: HOP_MS, delay, easing: "cubic-bezier(0.45, 0, 0.55, 1)" },
    )
    anim.onfinish = () => {
      if (entering) setPastEntry(true)
      else onDone(pulse.id)
    }
    return () => {
      anim.onfinish = null
      anim.cancel()
    }
  }, [delay, entering, pulse.id, onDone])

  return (
    <path
      ref={ref}
      d={entering ? entry.d : target.d}
      pathLength={1}
      fill="none"
      opacity={0}
      strokeWidth={2.5}
      strokeLinecap="round"
      strokeDasharray={`${PULSE_LEN} 1`}
      className={STROKE[entering ? entry.tone : pulse.tone]}
    />
  )
}

/**
 * The link layer of a flow card: one curve per link, drawn between points
 * the card measured from its hubs and destination rows.
 *
 * What moves here is measured, never decorative. A link's dashes travel
 * only while its rate is above zero, and their speed and weight are that
 * rate relative to the busiest link on the card; an idle link is a still
 * line. With the gateway's per-pick ring on, each recorded pick is one
 * short dash travelling hub → target.
 */
export function FlowLinks({ links, anchors, pulses, paused }: FlowLinksProps) {
  const reduced = useReducedMotion()
  // Each non-root node has one incoming link (binding keys include the model id).
  // Continuous traffic and individual picks must travel the exact same curve.
  const curves = useMemo(() => {
    const out = new Map<string, Curve>()
    if (!anchors) return out
    for (const link of links) {
      const a = anchors[link.from]
      const b = anchors[link.to]
      if (a && b) out.set(link.to, { ...link, d: linkPath(a, b) })
    }
    return out
  }, [links, anchors])
  const maxRate = useMemo(() => Math.max(0, ...links.map((link) => link.rate ?? 0)), [links])
  const paths = useRef(new Map<string, SVGPathElement>())
  const flows = useRef(new Map<string, Animation>())
  const [queue, setQueue] = useState<Pulse[]>([])

  const setFlow = useCallback(
    (key: string) => (el: SVGPathElement | null) => {
      if (el) paths.current.set(key, el)
      else paths.current.delete(key)
    },
    [],
  )

  // Speed and weight follow the rate through the running animation, so a
  // new poll adjusts it in place instead of rebuilding the paths.
  useLayoutEffect(() => {
    const live = new Set<string>()
    paths.current.forEach((el, key) => {
      const link = curves.get(key)
      if (!link) return
      live.add(key)
      const rate = link.rate ?? 0
      const weight = rate > 0 && maxRate > 0 ? rate / maxRate : 0
      el.style.opacity = rate > 0 ? String(0.35 + 0.65 * weight) : "0"
      el.style.strokeWidth = String(1.25 + weight)
      let anim = flows.current.get(key)
      if (!anim && !reduced && rate > 0) {
        anim = el.animate(
          [{ strokeDashoffset: 0 }, { strokeDashoffset: -DASH_TRAVEL }],
          { duration: CYCLE_MS, iterations: Infinity },
        )
        flows.current.set(key, anim)
      }
      if (anim) {
        anim.playbackRate = 0.35 + 2.65 * Math.sqrt(weight)
        if (paused || rate <= 0) anim.pause()
        else anim.play()
      }
    })
    for (const [key, anim] of flows.current) {
      if (!live.has(key) || reduced) {
        anim.cancel()
        flows.current.delete(key)
      }
    }
  }, [curves, maxRate, reduced, paused])

  useEffect(
    () => () => {
      flows.current.forEach((anim) => anim.cancel())
      flows.current.clear()
    },
    [],
  )

  // New picks join the queue once; pausing, reduced motion or a stacked
  // (narrow) layout drops whatever has not travelled yet.
  useEffect(() => {
    setQueue((current) => {
      if (paused || reduced || !curves.size) return current.length ? [] : current
      const visible = (p: Pulse) => p.target !== null && curves.has(p.target)
      const keep = current.filter(visible)
      const add = pulses.filter((p) => visible(p) && !current.some((x) => x.id === p.id))
      if (!add.length && keep.length === current.length) return current
      return [...keep, ...add]
    })
  }, [pulses, paused, reduced, curves])

  const finish = useCallback(
    (id: string) => setQueue((current) => current.filter((p) => p.id !== id)),
    [],
  )

  if (!anchors) return null

  return (
    <svg
      className="pointer-events-none absolute inset-0 h-full w-full overflow-visible"
      aria-hidden="true"
    >
      {Array.from(curves.values(), (link) => (
        <g key={link.to}>
          {/* The still line under every link: what an idle one looks like. */}
          <path d={link.d} fill="none" strokeWidth={1} className="stroke-foreground/15" />
          <path
            ref={setFlow(link.to)}
            d={link.d}
            fill="none"
            strokeLinecap="round"
            strokeDasharray={reduced ? undefined : DASH}
            className={cn(STROKE[link.tone], "transition-[opacity] duration-200")}
            style={{ opacity: 0 }}
          />
        </g>
      ))}
      {queue.map((pulse) => {
        const target = pulse.target && curves.get(pulse.target)
        if (!target) return null
        return (
          <PulseDash
            key={pulse.id}
            pulse={pulse}
            entry={curves.get(target.from)}
            target={target}
            onDone={finish}
          />
        )
      })}
    </svg>
  )
}
