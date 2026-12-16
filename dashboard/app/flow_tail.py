"""Per-pick ring drain and rolling rates for the Flow page.

The gateway's `janus_flow_tail` ring (settings knob `flow_tail`, default
off) records one event per upstream attempt: the tier verdict, the binding
the LB picked and the node the scheduler chose. This module owns, per master
node:

  * the drain cursor — `(boot_id, after_idx)`, the same contract as the
    ops-events puller (`reset` on a gateway restart, `gap` when the ring
    overflowed past the cursor);
  * binding buckets — attempts per binding and per calling token, one
    table per event second;
  * counter samples — the cumulative counters every snapshot carries (tier
    verdicts, per-worker and per-provider dispatch, local-fallback
    reasons), so rates exist while the ring is off and on gateway images
    that predate it.

Rates are per minute over the last WINDOW_SEC, prorated by the seconds
actually covered, and stay None until MIN_COVER_SEC is covered: a rate
over one or two seconds is noise.

Event time is the GATEWAY clock (every event carries its own `ts_ms`), so
dashboard/gateway skew cannot open or close the binding window by accident.
Counter samples are stamped on the dashboard clock and compared only with
each other.
"""

from __future__ import annotations

import asyncio
import time
from collections import deque
from dataclasses import dataclass, field
from typing import Any
from urllib.parse import quote

from . import nodes

WINDOW_SEC = 30
MIN_COVER_SEC = 5
KEEP_SEC = 120
PAGE_LIMIT = 500
# One poll drains at most one ring capacity; a busier ring than that shows
# up as a `gap` on the next poll instead of stalling this one.
MAX_PAGES = 8
RECENT_MAX = 40
SAMPLES_MAX = 64
# An event older than this never enters a window: it is what the ring still
# holds from before the knob was turned back on, or from a page nobody
# drained. /stats reports the gateway clock to the second, so "now" can sit
# a little behind the newest event.
STALE_MS = KEEP_SEC * 1000
SKEW_MS = 10_000


def _int(value: Any) -> int | None:
    """A plain int — bool is an int in Python and is never a counter."""
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value


def gateway_now_ms(stats: dict[str, Any]) -> int | None:
    """The gateway's wall clock as its /stats reports it (1 s resolution):
    boot time plus uptime. None when the node reports neither."""
    started = _int(stats.get("started_at"))
    uptime = _int(stats.get("uptime_sec"))
    if started is None or uptime is None:
        return None
    return (started + uptime) * 1000


def fold(
    buckets: dict[int, dict[tuple, int]],
    events: list[Any],
    ref_ms: int | None,
    virtual: str | None,
    agents: dict[int, dict[tuple, int]] | None = None,
) -> list[dict[str, Any]]:
    """Add a drained page to the binding buckets.

    Binding buckets count EVERY pick, direct calls included: a binding's
    rate is the traffic it served, whatever name the request carried (the
    Model routing card rates direct calls from these). Only the `routed`
    agent scope keeps the resolutions-only rule — a direct call to a real
    model is not a resolution (the usage page's by_resolution rule).
    Returns the events young enough to enter a window, oldest first;
    those feed the recent list whatever they requested.

    `agents`, when given, is a second family of buckets keyed by the
    calling token, `(scope, key id)`: "any" counts every pick, "routed"
    only the resolutions. The fleet serves every pick; the auto router
    only resolves.
    """
    kept: list[dict[str, Any]] = []
    for ev in events:
        if not isinstance(ev, dict):
            continue
        ts = _int(ev.get("ts_ms"))
        if ts is None:
            continue
        if ref_ms is not None and not ref_ms - STALE_MS <= ts <= ref_ms + SKEW_MS:
            continue
        kept.append(ev)
        if agents is not None:
            any_key = ("any", ev.get("key_id"))
            table = agents.setdefault(ts // 1000, {})
            table[any_key] = table.get(any_key, 0) + 1
        key = (ev.get("model_id"), ev.get("provider_id"), ev.get("upstream"))
        # A pick without a binding identity (a malformed or pre-binding
        # event) still feeds the recent list, but must not create a phantom
        # null-id binding the Model routing card would list.
        if key[0] is not None and key[1] is not None:
            table = buckets.setdefault(ts // 1000, {})
            table[key] = table.get(key, 0) + 1
        if agents is not None and (virtual is None or ev.get("requested") == virtual):
            routed_key = ("routed", ev.get("key_id"))
            table = agents[ts // 1000]
            table[routed_key] = table.get(routed_key, 0) + 1
    return kept


def trim(buckets: dict[int, dict[tuple, int]], ref_ms: int) -> None:
    """Drop the seconds older than KEEP_SEC (in place)."""
    floor = ref_ms // 1000 - KEEP_SEC
    for sec in [s for s in buckets if s < floor]:
        del buckets[sec]


def binding_rates(
    buckets: dict[int, dict[tuple, int]], ref_ms: int, cover_from_ms: int | None
) -> tuple[dict[tuple, float | None], float]:
    """(per-minute rate per binding, seconds covered).

    A binding seen in the window but with too little coverage reads None —
    "not known yet", never a number prorated from two seconds.
    """
    low = ref_ms // 1000 - WINDOW_SEC
    counts: dict[tuple, int] = {}
    for sec, table in buckets.items():
        if sec >= low:
            for key, n in table.items():
                counts[key] = counts.get(key, 0) + n
    if cover_from_ms is None:
        return dict.fromkeys(counts), 0.0
    covered = min(float(WINDOW_SEC), max(0.0, (ref_ms - cover_from_ms) / 1000.0))
    if covered < MIN_COVER_SEC:
        return dict.fromkeys(counts), covered
    return {key: n * 60.0 / covered for key, n in counts.items()}, covered


def add_sample(samples: deque, now_ms: float, counters: dict[str, int]) -> None:
    """Append one snapshot of cumulative counters (newest last)."""
    if samples and samples[-1][0] >= now_ms:
        samples.pop()
    samples.append((now_ms, counters))


def counter_rates(samples: deque, now_ms: float) -> tuple[dict[str, float | None], bool]:
    """Per-minute change of every counter over the window, and whether the
    window is covered enough to trust them.

    The first sample is the newest one at least WINDOW_SEC old (the oldest
    one when less time is covered); the last is the newest. A counter that
    went backwards — the gateway restarted, or the entity left the pool —
    reads None instead of a negative rate.
    """
    if not samples:
        return {}, False
    if len(samples) < 2:
        # Nothing to diff against yet. The counters are still named, each
        # without a rate, so the graphs draw their nodes on the first poll
        # instead of waiting for the second.
        return dict.fromkeys(samples[-1][1]), False
    horizon = now_ms - WINDOW_SEC * 1000
    first_ts, first = samples[0]
    for ts, snap in samples:
        if ts > horizon:
            break
        first_ts, first = ts, snap
    last_ts, last = samples[-1]
    span = (last_ts - first_ts) / 1000.0
    if span < MIN_COVER_SEC:
        return dict.fromkeys(last), False
    return (
        {
            name: (value - first.get(name, 0)) * 60.0 / span
            if value >= first.get(name, 0)
            else None
            for name, value in last.items()
        },
        True,
    )


@dataclass
class _Master:
    """What one master's Flow-page polls remember between requests."""

    # Two tabs polling the same master must not both drain the same cursor
    # position: the second would fold the first one's events again.
    lock: asyncio.Lock = field(default_factory=asyncio.Lock)
    boot_id: str | None = None
    after_idx: int = 0
    # Gateway-clock start of the covered window. None until a drain decides
    # it (first contact, or after a reset/gap).
    cover_from_ms: int | None = None
    partial_until_ms: float = 0.0
    gaps: int = 0
    buckets: dict[int, dict[tuple, int]] = field(default_factory=dict)
    # Per calling token, `(scope, key id)` — see fold().
    agents: dict[int, dict[tuple, int]] = field(default_factory=dict)
    recent: deque = field(default_factory=lambda: deque(maxlen=RECENT_MAX))
    samples: deque = field(default_factory=lambda: deque(maxlen=SAMPLES_MAX))
    started_at: int | None = None


_masters: dict[int, _Master] = {}


def forget_node(node_id: int) -> None:
    """Drop a master's drain state (the node left the registry)."""
    _masters.pop(node_id, None)


async def _drain(
    st: _Master,
    host: str,
    port: int,
    token: str | None,
    ref_ms: int | None,
    virtual: str | None,
    now_ms: float,
) -> tuple[dict[str, Any] | None, str | None]:
    """Drain the ring since the cursor and fold what came back.

    Returns (ring meta, error). The meta is None when the node answers 404
    — the knob is off, or the image predates the endpoint.
    """
    meta: dict[str, Any] | None = None
    for _ in range(MAX_PAGES):
        query = (
            f"/stats/flow?boot_id={quote(st.boot_id or '')}"
            f"&after_idx={st.after_idx}&limit={PAGE_LIMIT}"
        )
        res = await nodes.poll_path(host, port, query, token)
        if not res.get("ok"):
            if meta is None and res.get("status") == 404:
                return None, None
            return meta, str(res.get("error") or "flow ring scrape failed")
        body = res["body"]
        if not isinstance(body, dict):
            return meta, "flow ring scrape returned a non-object body"
        if body.get("reset") or body.get("gap"):
            # Events before this point are not complete any more (a new
            # boot, or the ring overflowed past our cursor): rate the window
            # from the oldest surviving event, and say so for a full window.
            st.cover_from_ms = None
            st.partial_until_ms = now_ms + WINDOW_SEC * 1000
            st.gaps += 1
        st.boot_id = body.get("boot_id") or st.boot_id
        events = body.get("events") or []
        # The cursor advances on the PAGE, not on what survives the age
        # filter: a page of nothing but stale events must still be left
        # behind, or every poll would read it again.
        last = _int(events[-1].get("idx")) if events and isinstance(events[-1], dict) else None
        if last is not None:
            st.after_idx = max(st.after_idx, last)
        kept = fold(st.buckets, events, ref_ms, virtual, st.agents)
        if kept:
            st.recent.extend(kept)
            oldest = min(ev["ts_ms"] for ev in kept)
            st.cover_from_ms = oldest if st.cover_from_ms is None else min(st.cover_from_ms, oldest)
        meta = {
            k: body.get(k)
            for k in ("boot_id", "capacity", "next_idx", "oldest_idx", "overflow_count")
        }
        if len(events) < PAGE_LIMIT:
            break
    if st.cover_from_ms is None:
        st.cover_from_ms = ref_ms
    return meta, None


async def sample(
    node_id: int,
    stats_host: str,
    stats_port: int,
    token: str | None,
    *,
    stats: dict[str, Any],
    counters: dict[str, int],
) -> dict[str, Any]:
    """One Flow-page poll for one master.

    `stats` is the node's live /stats body and `counters` the flat
    cumulative counters the caller read out of it and of /stats/sched.
    Returns the ring view (None while the knob is off), the newest events
    and the counter rates.
    """
    st = _masters.setdefault(node_id, _Master())
    now_ms = time.time() * 1000
    ref_ms = gateway_now_ms(stats)
    started_at = stats.get("started_at")
    auto = stats.get("auto") if isinstance(stats.get("auto"), dict) else {}
    async with st.lock:
        if started_at != st.started_at:
            # A restarted gateway restarts every cumulative counter; a diff
            # across the restart would read as a negative rate.
            st.started_at = started_at
            st.samples.clear()
        add_sample(st.samples, now_ms, counters)
        rates, ready = counter_rates(st.samples, now_ms)
        ring: dict[str, Any] | None = None
        error: str | None = None
        if isinstance(stats.get("flow"), dict):
            ring, error = await _drain(
                st, stats_host, stats_port, token, ref_ms, auto.get("model"), now_ms
            )
            if ref_ms is not None:
                trim(st.buckets, ref_ms)
                trim(st.agents, ref_ms)
        # Binding buckets live on the gateway clock; without it there is no
        # window to sum, so the caller falls back to /stats/health.
        bindings, covered = (
            binding_rates(st.buckets, ref_ms, st.cover_from_ms) if ref_ms is not None else ({}, 0.0)
        )
        agent_rates = (
            binding_rates(st.agents, ref_ms, st.cover_from_ms)[0] if ref_ms is not None else {}
        )
        return {
            "ring": ring,
            "ring_error": error,
            "recent": list(st.recent),
            "counters": rates,
            "ready": ready,
            "bindings": bindings,
            "agents": agent_rates,
            "covered_sec": covered,
            "partial": now_ms < st.partial_until_ms,
            "gaps": st.gaps,
        }
