import { useCallback, useEffect, useMemo, useRef, useState } from "react"
import { Link } from "@tanstack/react-router"
import { LoaderCircle } from "lucide-react"
import { toast } from "sonner"
import { api } from "../api"
import { Pagination, useClientPagination } from "@/components/pagination"
import { Badge } from "@/components/ui/badge"
import {
  Card,
  CardContent,
  CardDescription,
  CardHeader,
  CardTitle,
} from "@/components/ui/card"
import { Checkbox } from "@/components/ui/checkbox"
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from "@/components/ui/table"
import { pickRows, type FlowSnapshot } from "@/lib/flow-model"

/** API keeps at most 40; page locally so the table stays scannable. */
const PICKS_PAGE_SIZE = 20
const POLL_RING_ON_MS = 2000
const POLL_RING_OFF_MS = 5000

/**
 * Recent picks for the Router page: calling tokens recorded when the
 * per-pick ring is on. Owns its own /flow poll and the Record-every-pick
 * knob so Flow can stay graph-only.
 */
export function RecentPicksCard() {
  const [snap, setSnap] = useState<FlowSnapshot | null>(null)
  const [error, setError] = useState("")
  const [knobBusy, setKnobBusy] = useState(false)
  const [page, setPage] = useState(1)
  const snapRef = useRef<FlowSnapshot | null>(null)
  const gen = useRef(0)
  const busy = useRef(false)

  const refresh = useCallback(async () => {
    if (busy.current) return
    busy.current = true
    const myGen = gen.current
    try {
      const next = await api<FlowSnapshot>("/flow")
      if (myGen !== gen.current) return
      snapRef.current = next
      setSnap(next)
      setError("")
    } catch (e) {
      if (myGen === gen.current) setError(e instanceof Error ? e.message : String(e))
    } finally {
      busy.current = false
    }
  }, [])

  useEffect(() => {
    let cancelled = false
    let timer: ReturnType<typeof setTimeout> | undefined
    const tick = async () => {
      if (!document.hidden) await refresh()
      if (cancelled) return
      timer = setTimeout(tick, snapRef.current?.ring ? POLL_RING_ON_MS : POLL_RING_OFF_MS)
    }
    const onVisible = () => {
      if (document.visibilityState !== "visible") return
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
  }, [refresh])

  const setKnob = async (enabled: boolean) => {
    setKnobBusy(true)
    try {
      await api("/flow/settings", { method: "PUT", body: { enabled } })
      await refresh()
    } catch (e) {
      toast.error(e instanceof Error ? e.message : String(e))
    } finally {
      setKnobBusy(false)
    }
  }

  const ringOn = !!snap?.ring
  const storedOn = snap?.stored_enabled === true
  const knobWaiting = snap ? storedOn !== ringOn : false
  useEffect(() => {
    if (!ringOn) setPage(1)
  }, [ringOn])

  const rows = useMemo(() => (snap ? pickRows(snap) : []), [snap])
  const { slice, pageCount, page: safePage, total } = useClientPagination(
    rows,
    PICKS_PAGE_SIZE,
    page,
  )

  return (
    <Card className="w-full overflow-hidden">
      <CardHeader className="border-b">
        <div className="flex flex-wrap items-baseline justify-between gap-2">
          <CardTitle>Recent picks</CardTitle>
          {ringOn && (
            <span className="font-mono text-[11px] text-muted-foreground tabular-nums">
              {total === 0
                ? "0"
                : `${(safePage - 1) * PICKS_PAGE_SIZE + 1}–${Math.min(
                    safePage * PICKS_PAGE_SIZE,
                    total,
                  )} of ${total}`}
            </span>
          )}
        </div>
        <CardDescription>
          Newest first, {PICKS_PAGE_SIZE} per page (API keeps at most 40). Tokens by public
          prefix and comment only — never the key. Binding opens this page’s bindings; node
          opens Nodes. Pulses on Flow use the same recording.
        </CardDescription>
        <label
          htmlFor="router-flow-ring"
          className="inline-flex cursor-pointer items-center gap-2 text-xs text-foreground"
          title={
            knobWaiting
              ? "Waiting for the gateway to pick the setting up (it re-reads settings every 2 s)."
              : ringOn
                ? `Recording the last ${snap?.ring?.capacity ?? 4000} picks.`
                : "Off by default. On, each pick records token, tier, binding, and node."
          }
        >
          <Checkbox
            id="router-flow-ring"
            checked={storedOn}
            disabled={knobBusy || !snap}
            onCheckedChange={(v) => setKnob(v === true)}
          />
          <span className="select-none">Record every pick</span>
          {knobBusy && <LoaderCircle className="size-3.5 animate-spin text-muted-foreground" />}
          {knobWaiting && !knobBusy && (
            <span className="text-muted-foreground">applying…</span>
          )}
        </label>
      </CardHeader>
      <CardContent className="px-0 pt-0">
        {error && !snap && (
          <p className="px-4 py-6 text-sm text-destructive">{error}</p>
        )}
        {!snap && !error && (
          <p className="px-4 py-6 text-sm text-muted-foreground">Loading picks…</p>
        )}
        {snap && !ringOn && (
          <p className="px-4 py-6 text-sm text-muted-foreground">
            Recording is off. Turn on Record every pick to list calling tokens here and to
            animate picks on Flow.
          </p>
        )}
        {snap && ringOn && total === 0 && (
          <p className="px-4 py-6 text-sm text-muted-foreground">No picks recorded yet.</p>
        )}
        {snap && ringOn && total > 0 && (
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
                  {slice.map((row) => (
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
                        <span title={row.binding}>{row.binding}</span>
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
              page={safePage}
              pageCount={pageCount}
              total={total}
              pageSize={PICKS_PAGE_SIZE}
              onPageChange={setPage}
            />
          </>
        )}
      </CardContent>
    </Card>
  )
}
