import { useCallback, useEffect, useLayoutEffect, useMemo, useRef, useState } from "react"
import type { FlowLink, Pulse, Tone } from "@/lib/flow-model"
import { cn } from "@/lib/utils"

export type FlowLinksProps = {
  links: FlowLink[]
  anchors: Record<string, Anchor> | null
  pulses: Pulse[]
  paused: boolean
}

/**
 * Where a link attaches, in the card body's own pixel space. `hub:left` and
 * `hub:right` are the two edges of the hub box.
 */
export type Anchor = { x: number; y: number }

/** Dash + gap in px: exactly one period travels per animation cycle. */
const DASH = "7 11"
const DASH_TRAVEL = 18
/** One dash period at full speed. A slower link stretches the same running
 * cycle instead of starting a new one, so a rate change never makes the
 * dashes jump. */
const CYCLE_MS = 1400
/** A pulse is a short dash travelling a whole path, one leg at a time. */
const PULSE_LEN = 0.08
const LEG_MS = 620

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
  const round = (v: number) => Math.round(v * 2) / 2
  const bend = Math.max(24, (b.x - a.x) * 0.5)
  return `M ${round(a.x)} ${round(a.y)} C ${round(a.x + bend)} ${round(a.y)}, ${round(
    b.x - bend,
  )} ${round(b.y)}, ${round(b.x)} ${round(b.y)}`
}

type Endpoints = { from: string; to: string }

function pathFor(link: Endpoints, anchors: Record<string, Anchor>): string | null {
  const a = link.from === "hub" ? anchors["hub:right"] : anchors[link.from]
  const b = link.to === "hub" ? anchors["hub:left"] : anchors[link.to]
  return a && b ? linkPath(a, b) : null
}

/** Which links a pulse travels, in order. A null endpoint is not on screen. */
function legsOf(pulse: Pulse): Endpoints[] {
  if (pulse.source && pulse.target) {
    return [
      { from: pulse.source, to: "hub" },
      { from: "hub", to: pulse.target },
    ]
  }
  if (pulse.source) return [{ from: pulse.source, to: "hub" }]
  if (pulse.target) return [{ from: "hub", to: pulse.target }]
  return []
}

/** One leg of one pulse. The animation is started once, on mount: the path
 * may move when the card re-measures, and a running dash must not restart. */
function PulseDash({
  d,
  delay,
  className,
  onDone,
}: {
  d: string
  delay: number
  className: string
  onDone: () => void
}) {
  const ref = useRef<SVGPathElement>(null)
  // The callback closes over the pulse's place in its leg list, which
  // changes as the queue moves on; keep the latest without re-animating.
  const done = useRef(onDone)
  useLayoutEffect(() => {
    done.current = onDone
  })

  useEffect(() => {
    const el = ref.current
    if (!el) return
    const anim = el.animate([{ strokeDashoffset: 1 }, { strokeDashoffset: -PULSE_LEN }], {
      duration: LEG_MS,
      delay,
      easing: "cubic-bezier(0.45, 0, 0.55, 1)",
      fill: "forwards",
    })
    anim.onfinish = () => done.current()
    return () => {
      anim.onfinish = null
      anim.cancel()
    }
  }, [delay])

  return (
    <path
      ref={ref}
      d={d}
      pathLength={1}
      fill="none"
      strokeWidth={2.5}
      strokeLinecap="round"
      strokeDasharray={`${PULSE_LEN} ${1 - PULSE_LEN}`}
      style={{ strokeDashoffset: 1 }}
      className={className}
    />
  )
}

/**
 * The link layer of a flow card: one curve per link, drawn between points
 * the card measured from its own chips and hub.
 *
 * What moves here is measured, never decorative. A link's dashes travel
 * only while its rate is above zero, and their speed and weight are that
 * rate relative to the busiest link on the card; an idle link is a still
 * line. With the gateway's per-pick ring on, each recorded pick is one
 * short dash travelling source → hub → target.
 */
export function FlowLinks({ links, anchors, pulses, paused }: FlowLinksProps) {
  const reduced = useReducedMotion()
  const byKey = useMemo(() => new Map(links.map((link) => [link.key, link])), [links])
  const maxRate = useMemo(() => Math.max(0, ...links.map((link) => link.rate ?? 0)), [links])
  const paths = useRef(new Map<string, SVGPathElement>())
  const flows = useRef(new Map<string, Animation>())
  const [queue, setQueue] = useState<Pulse[]>([])
  const [step, setStep] = useState<Record<string, number>>({})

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
      const link = byKey.get(key)
      if (!link) return
      live.add(key)
      const rate = link.rate ?? 0
      const weight = rate > 0 && maxRate > 0 ? rate / maxRate : 0
      el.style.opacity = rate > 0 ? String(0.35 + 0.65 * weight) : "0"
      el.style.strokeWidth = String(1.25 + weight)
      let anim = flows.current.get(key)
      if (!anim && !reduced) {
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
  }, [byKey, maxRate, reduced, paused])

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
      if (paused || reduced || !anchors) return current.length ? [] : current
      const add = pulses.filter((p) => legsOf(p).length && !current.some((x) => x.id === p.id))
      return add.length ? [...current, ...add] : current
    })
  }, [pulses, paused, reduced, anchors])

  const advance = useCallback(
    (id: string) => setStep((s) => ({ ...s, [id]: (s[id] ?? 0) + 1 })),
    [],
  )
  const finish = useCallback((id: string) => {
    setQueue((current) => current.filter((p) => p.id !== id))
    setStep((s) => {
      if (!(id in s)) return s
      const next = { ...s }
      delete next[id]
      return next
    })
  }, [])

  if (!anchors) return null

  return (
    <svg
      className="pointer-events-none absolute inset-0 h-full w-full overflow-visible"
      aria-hidden="true"
    >
      {links.map((link) => {
        const d = pathFor(link, anchors)
        if (!d) return null
        return (
          <g key={link.key}>
            {/* The still line under every link: what an idle one looks like. */}
            <path d={d} fill="none" strokeWidth={1} className="stroke-foreground/15" />
            <path
              ref={setFlow(link.key)}
              d={d}
              fill="none"
              strokeLinecap="round"
              strokeDasharray={reduced ? undefined : DASH}
              className={cn(STROKE[link.tone], "transition-[opacity] duration-200")}
              style={{ opacity: 0 }}
            />
          </g>
        )
      })}
      {queue.map((pulse) => {
        const legs = legsOf(pulse)
        const index = step[pulse.id] ?? 0
        const d = legs[index] ? pathFor(legs[index], anchors) : null
        if (!d) return null
        return (
          <PulseDash
            key={`${pulse.id}:${index}`}
            d={d}
            delay={index === 0 ? pulse.at : 0}
            className={STROKE[pulse.tone]}
            onDone={() => (index + 1 < legs.length ? advance(pulse.id) : finish(pulse.id))}
          />
        )
      })}
    </svg>
  )
}
