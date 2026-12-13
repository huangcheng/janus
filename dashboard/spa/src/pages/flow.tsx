import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { GitBranch, LoaderCircle, Pause, Play, Server } from "lucide-react"
import { Link } from "@tanstack/react-router"
import { toast } from "sonner"
import { api } from "../api"
import { EmptyState, ErrorFlash, Layout } from "../components"
import { FlowCard } from "../components/flow-card"
import { Badge } from "@/components/ui/badge"
import { Button } from "@/components/ui/button"
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card"
import { Checkbox } from "@/components/ui/checkbox"
import { Field, FieldDescription, FieldLabel } from "@/components/ui/field"
import { Skeleton } from "@/components/ui/skeleton"
import {
  PULSE_CAP,
  fleetCard,
  fleetPulses,
  freshEvents,
  newSeen,
  pickRows,
  routerCard,
  routerPulses,
  type FlowEvent,
  type FlowSnapshot,
} from "@/lib/flow-model"

/**
 * Flow page: two live graphs of where requests go — how the auto router
 * resolves its model (tier → binding), and which node the master picks.
 *
 * Rates are per-minute averages over a rolling window that the dashboard
 * computes from the gateway's counters, so they exist on any gateway image.
 * With the per-pick ring on, the page polls faster and draws one pulse per
 * recorded pick, and the left side of each graph is the calling tokens;
 * without it, nothing is recorded per request and the left side is what
 * the counters can say: tiers, and demand by provider.
 */

/** The page polls faster with the ring on: a pulse goes stale in seconds,
 * while a 30 s average does not. */
const POLL_RING_ON_MS = 2000
const POLL_RING_OFF_MS = 5000
/** The dashboard quotes no rate until this many seconds are covered. */
const WARMUP_SEC = 5

const NO_FRESH: { events: FlowEvent[]; capped: boolean } = { events: [], capped: false }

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
      // Keep the last good snapshot on screen, labelled stale by its
      // timestamp: a failed poll must not blank the page.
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
      // A hidden tab has nobody watching it: skip the request, look again soon.
      if (!document.hidden) await refresh()
      if (cancelled) return
      timer = setTimeout(tick, snapRef.current?.ring ? POLL_RING_ON_MS : POLL_RING_OFF_MS)
    }
    const onVisible = () => {
      if (document.visibilityState !== "visible") return
      // Whatever arrived while hidden is history, not something happening now.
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
    // Same rule as for a hidden tab: do not replay what arrived while paused.
    seen.current.primed = false
    setLive(true)
  }, [live])

  const setKnob = async (enabled: boolean) => {
    setKnobBusy(true)
    try {
      await api("/flow/settings", { method: "PUT", body: { enabled } })
      // The gateway re-reads its settings on its own 2 s poll; the next
      // snapshots report the ring once it has picked the row up.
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
    () => (snap?.router ? routerCard(snap.router, { ringOn, agents: snap.agents }) : null),
    [snap, ringOn],
  )
  const fleet = useMemo(
    () =>
      snap?.fleet && snap.master
        ? fleetCard(snap.fleet, snap.master.name, { ringOn, agents: snap.agents })
        : null,
    [snap, ringOn],
  )
  const showPulses = live && !fresh.capped
  const routerPulseList = useMemo(
    () =>
      router && showPulses
        ? routerPulses(router, fresh.events, snap?.router?.model ?? null, intervalMs)
        : [],
    [router, showPulses, fresh, snap?.router?.model, intervalMs],
  )
  const fleetPulseList = useMemo(
    () => (fleet && showPulses ? fleetPulses(fleet, fresh.events, intervalMs) : []),
    [fleet, showPulses, fresh, intervalMs],
  )
  const rows = useMemo(() => (snap ? pickRows(snap) : []), [snap])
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
      out.push(`More than ${PULSE_CAP} picks between two refreshes; the links aggregate them.`)
    }
    if (snap.ring_error) out.push(`Per-pick events: ${snap.ring_error}`)
    if (snap.sched_error) out.push(`Fleet numbers: ${snap.sched_error}`)
    return out
  }, [snap, fresh.capped, windowSec])
  const knobWaiting = snap ? (snap.stored_enabled === true) !== ringOn : false

  return (
    <Layout
      title="Flow"
      description="Where requests go as they happen: which token is calling, how the auto router resolves its model, and which node the master picks for each job."
      actions={
        <Button size="sm" variant="outline" onClick={toggleLive} aria-pressed={!live}>
          {live ? <Pause /> : <Play />}
          {live ? "Pause" : "Resume"}
        </Button>
      }
    >
      <div className="flex flex-col gap-4">
        {error && <ErrorFlash message={error} />}
        {!snap && !error && (
          <>
            <CardSkeleton />
            <CardSkeleton />
          </>
        )}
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
            <p role="status" className="text-xs leading-relaxed text-muted-foreground">
              {live
                ? `Rates are per minute over the last ${windowSec} s, refreshed every ${
                    intervalMs / 1000
                  } s`
                : `Paused. Rates were per minute over the last ${windowSec} s`}
              {snap.master ? `, read from ${snap.master.name}` : ""}
              {updatedAt ? `, updated ${clock(updatedAt)}.` : "."}
              {!live && " Press Resume to continue."}
            </p>
            {notices.length > 0 && (
              <p role="status" className="text-xs leading-relaxed text-warning">
                {notices.join(" ")}
              </p>
            )}
            {router && (
              <FlowCard
                model={router}
                pulses={routerPulseList}
                paused={!live}
                icon={<GitBranch className="size-4" />}
              />
            )}
            {fleet && (
              <FlowCard
                model={fleet}
                pulses={fleetPulseList}
                paused={!live}
                icon={<Server className="size-4" />}
              />
            )}
            <Card>
              <CardHeader>
                <CardTitle>Per-request events</CardTitle>
                <CardDescription>
                  Off by default. On, the gateway records each pick it makes — which token sent
                  it, the tier, the binding, the node — so the graphs can draw it, name the
                  calling tokens on their left side, and list it below. A token appears by its
                  public prefix and comment only, never the key. The graphs work without it, from
                  averaged counters.
                </CardDescription>
              </CardHeader>
              <CardContent>
                <Field>
                  <div className="flex items-start gap-2.5">
                    <Checkbox
                      id="flow-ring"
                      checked={snap.stored_enabled === true}
                      disabled={knobBusy}
                      onCheckedChange={(v) => setKnob(v === true)}
                      className="mt-0.5"
                    />
                    <div className="flex min-w-0 flex-1 flex-col gap-1">
                      <FieldLabel htmlFor="flow-ring" className="cursor-pointer">
                        Record every pick
                      </FieldLabel>
                      <FieldDescription>
                        {knobWaiting
                          ? "Waiting for the gateway to pick the setting up (it re-reads its settings every 2 s)."
                          : ringOn
                            ? `Recording. The gateway holds its last ${
                                snap.ring?.capacity ?? 4000
                              } picks.`
                            : "Not recording. The gateway applies the change without a restart."}
                      </FieldDescription>
                    </div>
                    {knobBusy && <LoaderCircle className="size-4 animate-spin text-muted-foreground" />}
                  </div>
                </Field>
              </CardContent>
            </Card>
            {ringOn && (
              <Card>
                <CardHeader className="border-b">
                  <CardTitle>Recent picks</CardTitle>
                  <CardDescription>
                    The newest picks the gateway recorded, newest first. Each line is the calling
                    token (by its public prefix), then tier, then binding, then the node that took
                    the job.
                  </CardDescription>
                </CardHeader>
                <CardContent className="pt-4">
                  {rows.length === 0 ? (
                    <p className="text-sm text-muted-foreground">No picks recorded yet.</p>
                  ) : (
                    <ol className="flex max-h-80 flex-col gap-1 overflow-y-auto font-mono text-xs">
                      {rows.map((row) => (
                        <li
                          key={row.id}
                          title={row.detail ?? undefined}
                          className="flex items-baseline gap-3"
                        >
                          <span className="shrink-0 text-muted-foreground tabular-nums">
                            {row.time}
                          </span>
                          <span className="min-w-0 flex-1 truncate">{row.line}</span>
                          {row.note && (
                            <Badge variant="warning" className="font-normal">
                              {row.note}
                            </Badge>
                          )}
                        </li>
                      ))}
                    </ol>
                  )}
                </CardContent>
              </Card>
            )}
          </>
        )}
      </div>
    </Layout>
  )
}
