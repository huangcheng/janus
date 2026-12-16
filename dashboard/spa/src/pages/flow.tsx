import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { GitBranch, LoaderCircle, Pause, Play, Server, Waypoints } from "lucide-react"
import { Link } from "@tanstack/react-router"
import { toast } from "sonner"
import { api } from "../api"
import { EmptyState, ErrorFlash, Layout } from "../components"
import { FlowCard } from "../components/flow-card"
import { Pagination, useClientPagination } from "../components/pagination"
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
import { Skeleton } from "@/components/ui/skeleton"
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from "@/components/ui/select"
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
  fmtPerMinute,
  freshEvents,
  modelRouteCard,
  newSeen,
  pickRows,
  routerCard,
  routerPulses,
  type FlowEvent,
  type FlowSnapshot,
} from "@/lib/flow-model"

/**
 * Flow page: three live graphs of where requests go — which binding the
 * auto router serves, which bindings a directly-called bound model fans
 * out to, and which node the master picks.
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
/** Recent picks page size. The API already caps the ring window at 40. */
const PICKS_PAGE_SIZE = 20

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
  const [picksPage, setPicksPage] = useState(1)
  const [pickedName, setPickedName] = useState<string | null>(null)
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
  useEffect(() => {
    if (!ringOn) setPicksPage(1)
  }, [ringOn])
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
  // Busiest bound model first; the picker lists them in this order.
  const boundModels = useMemo(
    () =>
      [...(snap?.models ?? [])].sort(
        (a, b) => (b.rate ?? -1) - (a.rate ?? -1) || a.name.localeCompare(b.name),
      ),
    [snap],
  )
  // A manual pick sticks while the model exists; otherwise the hottest
  // model with traffic, otherwise the first bound one.
  const picked =
    boundModels.find((m) => m.name === pickedName) ??
    boundModels.find((m) => (m.rate ?? 0) > 0) ??
    boundModels[0] ??
    null
  const modelRoute = useMemo(() => (picked ? modelRouteCard(picked) : null), [picked])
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
  const modelPulseList = useMemo(
    () =>
      modelRoute && showPulses && picked
        ? routerPulses(modelRoute, fresh.events, picked.name, intervalMs)
        : [],
    [modelRoute, showPulses, fresh, picked, intervalMs],
  )
  const rows = useMemo(() => (snap ? pickRows(snap) : []), [snap])
  const {
    slice: shownRows,
    pageCount: picksPageCount,
    page: safePicksPage,
    total: picksTotal,
  } = useClientPagination(rows, PICKS_PAGE_SIZE, picksPage)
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
      description="Where requests go as they happen: which binding and which node take each job. Record every pick to list calling tokens below."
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
                      ? `Recording the last ${snap.ring?.capacity ?? 4000} picks.`
                      : "Off by default. On, each pick records token, tier, binding, and node."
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
            {router && (
              <FlowCard
                model={router}
                pulses={routerPulseList}
                paused={!live}
                icon={<GitBranch className="size-4" />}
              />
            )}
            {modelRoute && picked && (
              <FlowCard
                model={modelRoute}
                pulses={modelPulseList}
                paused={!live}
                icon={<Waypoints className="size-4" />}
                headerAction={
                  <Select value={picked.name} onValueChange={setPickedName}>
                    <SelectTrigger
                      size="sm"
                      className="max-w-[16rem] font-mono text-xs"
                      aria-label="Pick a bound model"
                    >
                      <SelectValue />
                    </SelectTrigger>
                    <SelectContent>
                      {boundModels.map((m) => (
                        <SelectItem key={m.name} value={m.name} className="font-mono text-xs">
                          {m.name} · {fmtPerMinute(m.rate)}
                        </SelectItem>
                      ))}
                    </SelectContent>
                  </Select>
                }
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
            {ringOn && (
              <Card>
                <CardHeader className="border-b">
                  <div className="flex flex-wrap items-baseline justify-between gap-2">
                    <CardTitle>Recent picks</CardTitle>
                    <span className="font-mono text-[11px] text-muted-foreground tabular-nums">
                      {picksTotal === 0
                        ? "0"
                        : `${(safePicksPage - 1) * PICKS_PAGE_SIZE + 1}–${Math.min(
                            safePicksPage * PICKS_PAGE_SIZE,
                            picksTotal,
                          )} of ${picksTotal}`}
                    </span>
                  </div>
                  <CardDescription>
                    Newest first, {PICKS_PAGE_SIZE} per page (API keeps at most 40). Tokens by
                    public prefix and comment only — never the key. Binding opens Router; node
                    opens Nodes.
                  </CardDescription>
                </CardHeader>
                <CardContent className="px-0 pt-0">
                  {picksTotal === 0 ? (
                    <p className="px-4 py-6 text-sm text-muted-foreground">No picks recorded yet.</p>
                  ) : (
                    <>
                      <div className="overflow-x-auto">
                        <Table flush className="min-w-[36rem] table-fixed">
                          <TableHeader>
                            <TableRow>
                              <TableHead className="w-[7.5rem]">Time</TableHead>
                              <TableHead className="w-[9rem]">Token</TableHead>
                              <TableHead className="w-[5.5rem]">Origin</TableHead>
                              <TableHead>Binding</TableHead>
                              <TableHead className="w-[7rem]">Node</TableHead>
                              <TableHead className="w-[5.5rem]" />
                            </TableRow>
                          </TableHeader>
                          <TableBody>
                            {shownRows.map((row) => (
                              <TableRow key={row.id} title={row.detail ?? undefined}>
                                <TableCell className="font-mono text-[11px] text-muted-foreground tabular-nums">
                                  {row.time}
                                </TableCell>
                                <TableCell className="max-w-0">
                                  <div className="flex min-w-0 flex-col gap-0.5">
                                    <Link
                                      to="/keys"
                                      className="truncate font-mono text-xs text-link hover:underline"
                                      title={row.token}
                                    >
                                      {row.token}
                                    </Link>
                                    {row.comment && (
                                      <span
                                        className="truncate text-[11px] text-muted-foreground"
                                        title={row.comment}
                                      >
                                        {row.comment}
                                      </span>
                                    )}
                                  </div>
                                </TableCell>
                                <TableCell>
                                  {row.routed ? (
                                    <span className="font-mono text-xs text-muted-foreground">
                                      {row.origin}
                                    </span>
                                  ) : (
                                    <Badge variant="outline" className="font-normal">
                                      direct
                                    </Badge>
                                  )}
                                </TableCell>
                                <TableCell className="max-w-0 truncate font-mono text-xs">
                                  <Link
                                    to="/router"
                                    className="text-link hover:underline"
                                    title={row.binding}
                                  >
                                    {row.binding}
                                  </Link>
                                </TableCell>
                                <TableCell className="max-w-0 truncate font-mono text-xs">
                                  <Link
                                    to="/nodes"
                                    className="text-link hover:underline"
                                    title={row.node}
                                  >
                                    {row.node}
                                  </Link>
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
                      <Pagination
                        page={safePicksPage}
                        pageCount={picksPageCount}
                        total={picksTotal}
                        pageSize={PICKS_PAGE_SIZE}
                        onPageChange={setPicksPage}
                      />
                    </>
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
