import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { LoaderCircle, Pause, Play, Server } from "lucide-react"
import { Link } from "@tanstack/react-router"
import { toast } from "sonner"
import { api } from "../api"
import { EmptyState, ErrorFlash, Layout } from "../components"
import { AutoRoutingCard, FlowCard, ModelRoutingCard } from "../components/flow-card"
import { Alert } from "@/components/ui/alert"
import { Button } from "@/components/ui/button"
import { Checkbox } from "@/components/ui/checkbox"
import { Skeleton } from "@/components/ui/skeleton"
import { Tabs, TabsContent, TabsList, TabsTrigger } from "@/components/ui/tabs"
import { cn } from "@/lib/utils"
import {
  PULSE_CAP,
  fleetCard,
  fleetPulses,
  freshEvents,
  modelRouteCard,
  newSeen,
  routerCard,
  routerPulses,
  type FlowEvent,
  type FlowSnapshot,
} from "@/lib/flow-model"

/**
 * Flow page: one tab per live graph — auto-router resolution, model
 * routing, and fleet dispatch. Rates are per-minute averages over a
 * rolling window. With the per-pick ring on, the page polls faster and
 * draws one pulse per recorded pick; calling tokens live on Router.
 */

const POLL_RING_ON_MS = 2000
const POLL_RING_OFF_MS = 5000
const WARMUP_SEC = 5

const NO_FRESH: { events: FlowEvent[]; capped: boolean } = { events: [], capped: false }

type FlowTab = "auto" | "models" | "fleet"

function clock(ms: number): string {
  const d = new Date(ms)
  return [d.getHours(), d.getMinutes(), d.getSeconds()]
    .map((n) => String(n).padStart(2, "0"))
    .join(":")
}

function CardSkeleton() {
  return (
    <div className="flex flex-col gap-3 rounded-xl border border-border/70 bg-card p-5">
      <Skeleton className="h-4 w-56" />
      <Skeleton className="h-64 w-full" />
    </div>
  )
}

export function Flow() {
  const [snap, setSnap] = useState<FlowSnapshot | null>(null)
  const [error, setError] = useState("")
  const [live, setLive] = useState(true)
  const [updatedAt, setUpdatedAt] = useState<number | null>(null)
  const [fresh, setFresh] = useState(NO_FRESH)
  const [knobBusy, setKnobBusy] = useState(false)
  const [tab, setTab] = useState<FlowTab>("auto")
  const snapRef = useRef<FlowSnapshot | null>(null)
  const seen = useRef(newSeen())
  const gen = useRef(0)
  const busy = useRef(false)

  const refresh = useCallback(async () => {
    if (busy.current) return
    busy.current = true
    const myGen = gen.current
    try {
      const next = await api<FlowSnapshot>("/flow")
      if (myGen !== gen.current) return
      const picked = freshEvents(next, seen.current)
      snapRef.current = next
      setSnap(next)
      setFresh(picked.events.length ? picked : NO_FRESH)
      setUpdatedAt(Date.now())
      setError("")
    } catch (e) {
      if (myGen === gen.current) setError(e instanceof Error ? e.message : String(e))
    } finally {
      busy.current = false
    }
  }, [])

  useEffect(() => {
    if (!live) return
    let cancelled = false
    let timer: ReturnType<typeof setTimeout> | undefined
    const tick = async () => {
      if (!document.hidden) await refresh()
      if (cancelled) return
      timer = setTimeout(tick, snapRef.current?.ring ? POLL_RING_ON_MS : POLL_RING_OFF_MS)
    }
    const onVisible = () => {
      if (document.visibilityState !== "visible") return
      seen.current.primed = false
      if (timer) clearTimeout(timer)
      void tick()
    }
    void tick()
    document.addEventListener("visibilitychange", onVisible)
    return () => {
      cancelled = true
      gen.current += 1
      if (timer) clearTimeout(timer)
      document.removeEventListener("visibilitychange", onVisible)
    }
  }, [live, refresh])

  const toggleLive = useCallback(() => {
    if (live) {
      setLive(false)
      return
    }
    seen.current.primed = false
    setFresh(NO_FRESH)
    setLive(true)
  }, [live])

  const setKnob = async (enabled: boolean) => {
    setKnobBusy(true)
    try {
      await api("/flow/settings", { method: "PUT", body: { enabled } })
      if (!live) await refresh()
    } catch (e) {
      toast.error(e instanceof Error ? e.message : String(e))
    } finally {
      setKnobBusy(false)
    }
  }

  const ringOn = !!snap?.ring
  const intervalMs = ringOn ? POLL_RING_ON_MS : POLL_RING_OFF_MS
  const windowSec = snap?.window_sec ?? 30
  const router = useMemo(
    () => (snap?.router ? routerCard(snap.router, { ringOn }) : null),
    [snap, ringOn],
  )
  const fleet = useMemo(
    () =>
      snap?.fleet && snap.master
        ? fleetCard(snap.fleet, snap.master.name, { ringOn })
        : null,
    [snap, ringOn],
  )
  const modelRoute = useMemo(() => modelRouteCard(snap?.models ?? []), [snap?.models])
  const showPulses = live && ringOn && !fresh.capped
  const routerPulseList = useMemo(
    () => (router && showPulses ? routerPulses(router.links, fresh.events, intervalMs) : []),
    [router, showPulses, fresh, intervalMs],
  )
  const fleetPulseList = useMemo(
    () => (fleet && showPulses ? fleetPulses(fleet, fresh.events, intervalMs) : []),
    [fleet, showPulses, fresh, intervalMs],
  )
  const modelPulseList = useMemo(
    () =>
      modelRoute && showPulses ? routerPulses(modelRoute.links, fresh.events, intervalMs) : [],
    [modelRoute, showPulses, fresh, intervalMs],
  )
  const notices = useMemo(() => {
    const out: string[] = []
    if (!snap || !snap.available) return out
    if (!snap.ready) out.push(`Collecting: rates appear once ${WARMUP_SEC} s of data is in.`)
    if (snap.partial) {
      out.push(
        `The gateway restarted or its ring overflowed inside the window, so the last ${windowSec} s are incomplete.`,
      )
    }
    if (fresh.capped) {
      out.push(
        `More than ${PULSE_CAP} picks arrived since the last poll; pulses for this window were skipped.`,
      )
    }
    if (snap.ring_error) out.push(`Per-pick events: ${snap.ring_error}`)
    if (snap.sched_error) out.push(`Fleet numbers: ${snap.sched_error}`)
    return out
  }, [snap, fresh.capped, windowSec])
  const knobWaiting = snap ? (snap.stored_enabled === true) !== ringOn : false

  const defaultTab = useMemo<FlowTab>(() => {
    if (router) return "auto"
    if (modelRoute) return "models"
    if (fleet) return "fleet"
    return "auto"
  }, [router, modelRoute, fleet])

  useEffect(() => {
    if (tab === "auto" && !router && defaultTab !== "auto") setTab(defaultTab)
    if (tab === "models" && !modelRoute && defaultTab !== "models") setTab(defaultTab)
    if (tab === "fleet" && !fleet && defaultTab !== "fleet") setTab(defaultTab)
  }, [tab, router, modelRoute, fleet, defaultTab])

  return (
    <Layout
      title="Flow"
      description="Where requests go as they happen: which binding and which node take each job. Record every pick to animate routes; calling tokens are listed on Router."
      actions={
        <Button size="sm" variant="outline" onClick={toggleLive} aria-pressed={!live}>
          {live ? <Pause /> : <Play />}
          {live ? "Pause" : "Resume"}
        </Button>
      }
    >
      <div className="flex flex-col gap-4">
        {error && <ErrorFlash message={error} />}
        {!snap && !error && <CardSkeleton />}
        {snap && !snap.available && snap.reason === "no_healthy_master" && (
          <EmptyState
            title="No healthy master gateway"
            description="This page reads the first healthy master in the node registry. Register one under Nodes, or check that it is up."
            action={
              <Button asChild size="sm" variant="outline">
                <Link to="/nodes">Open Nodes</Link>
              </Button>
            }
          />
        )}
        {snap && !snap.available && snap.reason === "master_unreachable" && (
          <ErrorFlash
            message={`${snap.master?.name ?? "The master"} did not answer: ${snap.error ?? "unknown error"}`}
          />
        )}
        {snap && snap.available && (
          <>
            <div
              role="status"
              className="flex flex-wrap items-center gap-x-3 gap-y-1.5 rounded-lg border border-border/70 bg-card/60 px-3 py-2 text-xs text-muted-foreground"
            >
              <span className="inline-flex items-center gap-1.5 font-medium text-foreground">
                <span
                  className={cn(
                    "size-1.5 rounded-full",
                    live ? "bg-success" : "bg-muted-foreground/50",
                  )}
                  aria-hidden="true"
                />
                {live ? "Live" : "Paused"}
              </span>
              <span className="text-border" aria-hidden="true">
                ·
              </span>
              <span>
                {fmtPerMinuteWindow(windowSec)} · every {intervalMs / 1000}s
                {snap.master ? ` · ${snap.master.name}` : ""}
                {updatedAt ? ` · ${clock(updatedAt)}` : ""}
              </span>
              {!live && <span className="text-foreground/80">Press Resume to continue.</span>}
              <span className="text-border" aria-hidden="true">
                ·
              </span>
              <label
                htmlFor="flow-ring"
                className="inline-flex cursor-pointer items-center gap-2 text-foreground"
                title={
                  knobWaiting
                    ? "Waiting for the gateway to pick the setting up (it re-reads settings every 2 s)."
                    : ringOn
                      ? `Recording the last ${snap.ring?.capacity ?? 4000} picks. Tokens are listed on Router.`
                      : "Off by default. On, each pick animates on these graphs; tokens are listed on Router."
                }
              >
                <Checkbox
                  id="flow-ring"
                  checked={snap.stored_enabled === true}
                  disabled={knobBusy}
                  onCheckedChange={(v) => setKnob(v === true)}
                />
                <span className="select-none">Record every pick</span>
                {knobBusy && <LoaderCircle className="size-3.5 animate-spin text-muted-foreground" />}
                {knobWaiting && !knobBusy && (
                  <span className="text-muted-foreground">applying…</span>
                )}
              </label>
            </div>
            {notices.length > 0 && (
              <Alert tone="warning" title="Partial view">
                <p className="text-xs leading-relaxed">{notices.join(" ")}</p>
              </Alert>
            )}
            <p className="flex flex-wrap items-center gap-x-4 gap-y-1 text-[11px] text-muted-foreground">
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
                  <line
                    x1="1"
                    y1="4"
                    x2="15"
                    y2="4"
                    strokeWidth="1.5"
                    className="stroke-foreground/35"
                  />
                </svg>
                idle — nothing in the window
              </span>
            </p>
            <Tabs
              value={tab}
              onValueChange={(value) => setTab(value as FlowTab)}
              className="gap-3"
            >
              <TabsList aria-label="Flow graphs">
                <TabsTrigger value="auto" disabled={!router}>
                  Auto-router
                </TabsTrigger>
                <TabsTrigger value="models" disabled={!modelRoute}>
                  Model routing
                </TabsTrigger>
                <TabsTrigger value="fleet" disabled={!fleet}>
                  Fleet
                </TabsTrigger>
              </TabsList>
              <TabsContent value="auto">
                {router ? (
                  <AutoRoutingCard model={router} pulses={routerPulseList} paused={!live} />
                ) : (
                  <p className="text-sm text-muted-foreground">Auto-router graph is unavailable.</p>
                )}
              </TabsContent>
              <TabsContent value="models">
                {modelRoute ? (
                  <ModelRoutingCard
                    model={modelRoute}
                    pulses={modelPulseList}
                    paused={!live}
                  />
                ) : (
                  <p className="text-sm text-muted-foreground">No bound models to graph.</p>
                )}
              </TabsContent>
              <TabsContent value="fleet">
                {fleet ? (
                  <FlowCard
                    model={fleet}
                    pulses={fleetPulseList}
                    paused={!live}
                    icon={<Server className="size-4" />}
                  />
                ) : (
                  <p className="text-sm text-muted-foreground">Fleet graph is unavailable.</p>
                )}
              </TabsContent>
            </Tabs>
          </>
        )}
      </div>
    </Layout>
  )
}

function fmtPerMinuteWindow(windowSec: number): string {
  return `Rates /min over ${windowSec}s`
}
