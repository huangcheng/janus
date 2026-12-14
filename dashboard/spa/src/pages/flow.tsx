import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { GitBranch, LoaderCircle, Pause, Play, Server } from "lucide-react"
import { Link } from "@tanstack/react-router"
import { toast } from "sonner"
import { api } from "../api"
import { EmptyState, ErrorFlash, Layout } from "../components"
import { FlowCard } from "../components/flow-card"
import { Alert } from "@/components/ui/alert"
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
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table"
import { cn } from "@/lib/utils"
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
 * Flow page: two live graphs of where requests go — which binding the
 * auto router serves, and which node the master picks.
 *
 * Rates are per-minute averages over a rolling window that the dashboard
 * computes from the gateway's counters / route health, so they exist on
 * any gateway image. With the per-pick ring on, the page polls faster,
 * draws one pulse per recorded pick (hub → destination), and lists
 * calling tokens in Recent picks — not as a third graph column.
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
      description="Where requests go as they happen: which binding and which node take each job. Turn on Per-request events to list the calling token in Recent picks."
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
            </div>
            {notices.length > 0 && (
              <Alert tone="warning" title="Partial view">
                <p className="text-xs leading-relaxed">{notices.join(" ")}</p>
              </Alert>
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
              <CardHeader className="border-b">
                <CardTitle>Per-request events</CardTitle>
                <CardDescription>
                  Off by default. On, each pick records the calling token, tier, binding, and
                  node — the graphs pulse per pick and Recent picks lists who called.
                  Tokens show by public prefix and comment only, never the key.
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
                          ? "Waiting for the gateway to pick the setting up (it re-reads settings every 2 s)."
                          : ringOn
                            ? `Recording the last ${snap.ring?.capacity ?? 4000} picks.`
                            : "Not recording. Applies without a restart."}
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
                  <div className="flex flex-wrap items-baseline justify-between gap-2">
                    <CardTitle>Recent picks</CardTitle>
                    <span className="font-mono text-[11px] text-muted-foreground tabular-nums">
                      {rows.length} shown
                    </span>
                  </div>
                  <CardDescription>
                    Newest first: calling token, verdict or direct, binding, then the node that
                    took the job.
                  </CardDescription>
                </CardHeader>
                <CardContent className="px-0 pt-0">
                  {rows.length === 0 ? (
                    <p className="px-4 py-6 text-sm text-muted-foreground">No picks recorded yet.</p>
                  ) : (
                    <div className="max-h-80 overflow-y-auto">
                      <Table flush className="table-fixed">
                        <TableHeader>
                          <TableRow>
                            <TableHead className="w-[7.5rem]">Time</TableHead>
                            <TableHead className="w-[7rem]">Token</TableHead>
                            <TableHead className="w-[5.5rem]">Origin</TableHead>
                            <TableHead>Binding</TableHead>
                            <TableHead className="w-[7rem]">Node</TableHead>
                            <TableHead className="w-[5.5rem]" />
                          </TableRow>
                        </TableHeader>
                        <TableBody>
                          {rows.map((row) => (
                            <TableRow key={row.id} title={row.detail ?? undefined}>
                              <TableCell className="font-mono text-[11px] text-muted-foreground tabular-nums">
                                {row.time}
                              </TableCell>
                              <TableCell className="max-w-0 truncate font-mono text-xs" title={row.token}>
                                {row.token}
                              </TableCell>
                              <TableCell className="font-mono text-xs text-muted-foreground">
                                {row.origin}
                              </TableCell>
                              <TableCell
                                className="max-w-0 truncate font-mono text-xs"
                                title={row.binding}
                              >
                                {row.binding}
                              </TableCell>
                              <TableCell className="max-w-0 truncate font-mono text-xs" title={row.node}>
                                {row.node}
                              </TableCell>
                              <TableCell>
                                {row.note && (
                                  <Badge variant="warning" className="font-normal">
                                    {row.note}
                                  </Badge>
                                )}
                              </TableCell>
                            </TableRow>
                          ))}
                        </TableBody>
                      </Table>
                    </div>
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

function fmtPerMinuteWindow(windowSec: number): string {
  return `Rates /min over ${windowSec}s`
}
