"""Flow page rate math: the per-pick ring folded into binding buckets and
the cumulative counters diffed into per-minute rates.

The gateway reports on its own clock, restarts without notice and
overflows its ring under load. Each of those must surface as "no rate"
or a flagged partial window — never as a wrong number.
"""

from __future__ import annotations

from collections import deque

import pytest

from app import flow_tail
from app.routers import flow

# 1_000 s after the epoch, on the gateway clock (1 s resolution).
STARTED_AT = 1_000
NOW_MS = (STARTED_AT + 60) * 1000
KEY = ("7", "3", "upstream-1")


def _event(idx: int, ts_ms: int, **overrides) -> dict:
    ev = {
        "boot_id": "boot-1",
        "idx": idx,
        "ts_ms": ts_ms,
        "requested": "janus-auto",
        "tier": "fast",
        "decided": "cache",
        "attempt": 1,
        "model_id": "7",
        "provider_id": "3",
        "upstream": "upstream-1",
        "outcome": "dispatched",
        "node": "janus@w1",
    }
    ev.update(overrides)
    return ev


def _stats(**overrides) -> dict:
    stats = {
        "status": "healthy",
        "role": "master",
        "started_at": STARTED_AT,
        "uptime_sec": 60,
        "auto": {"model": "janus-auto"},
    }
    stats.update(overrides)
    return stats


# --- counter rates -------------------------------------------------------


def test_counter_rate_is_per_minute_over_the_window():
    samples: deque = deque()
    flow_tail.add_sample(samples, 0, {"tier:fast": 100})
    flow_tail.add_sample(samples, 10_000, {"tier:fast": 130})
    rates, ready = flow_tail.counter_rates(samples, 10_000)
    assert ready
    assert rates["tier:fast"] == pytest.approx(180.0)


def test_rate_waits_for_enough_coverage():
    samples: deque = deque()
    flow_tail.add_sample(samples, 0, {"n": 1})
    flow_tail.add_sample(samples, 2_000, {"n": 3})
    rates, ready = flow_tail.counter_rates(samples, 2_000)
    assert not ready
    # Known name, unknown value: the page shows a warm-up state, not 0.
    assert rates == {"n": None}


def test_a_single_sample_names_the_counters_without_a_rate():
    assert flow_tail.counter_rates(deque([(0, {"n": 1})]), 1_000) == ({"n": None}, False)
    assert flow_tail.counter_rates(deque(), 1_000) == ({}, False)


def test_a_restarted_counter_reads_as_no_rate():
    samples: deque = deque()
    flow_tail.add_sample(samples, 0, {"tier:fast": 500})
    flow_tail.add_sample(samples, 10_000, {"tier:fast": 3})
    rates, ready = flow_tail.counter_rates(samples, 10_000)
    assert ready
    assert rates["tier:fast"] is None


def test_a_counter_that_appeared_counts_from_zero():
    samples: deque = deque()
    flow_tail.add_sample(samples, 0, {"node:a": 5})
    flow_tail.add_sample(samples, 10_000, {"node:a": 5, "node:b": 20})
    rates, _ = flow_tail.counter_rates(samples, 10_000)
    assert rates["node:a"] == pytest.approx(0.0)
    assert rates["node:b"] == pytest.approx(120.0)


def test_a_counter_that_left_the_snapshot_is_not_rated():
    samples: deque = deque()
    flow_tail.add_sample(samples, 0, {"node:a": 5, "node:b": 5})
    flow_tail.add_sample(samples, 10_000, {"node:a": 25})
    rates, _ = flow_tail.counter_rates(samples, 10_000)
    assert rates == {"node:a": pytest.approx(120.0)}


def test_the_window_starts_at_the_newest_sample_old_enough():
    samples: deque = deque()
    flow_tail.add_sample(samples, 0, {"n": 0})
    flow_tail.add_sample(samples, 9_000, {"n": 90})
    flow_tail.add_sample(samples, 40_000, {"n": 150})
    # 30 s before "now" is t=10 s; the 9 s sample is the newest one that old.
    rates, _ = flow_tail.counter_rates(samples, 40_000)
    assert rates["n"] == pytest.approx(60 * 60 / 31)


def test_a_second_sample_in_the_same_instant_replaces_the_first():
    samples: deque = deque()
    flow_tail.add_sample(samples, 5_000, {"n": 1})
    flow_tail.add_sample(samples, 5_000, {"n": 7})
    flow_tail.add_sample(samples, 15_000, {"n": 67})
    assert len(samples) == 2
    rates, ready = flow_tail.counter_rates(samples, 15_000)
    assert ready
    assert rates["n"] == pytest.approx(360.0)


# --- binding buckets -----------------------------------------------------


def test_binding_buckets_count_direct_picks_but_only_resolutions_are_routed():
    buckets: dict = {}
    agents: dict = {}
    kept = flow_tail.fold(
        buckets,
        [
            _event(1, NOW_MS - 1000, key_id="3"),
            _event(2, NOW_MS - 500, key_id="5", requested="gpt-5", tier=None, decided=None),
        ],
        NOW_MS,
        "janus-auto",
        agents,
    )
    # The direct call feeds the recent list and the binding buckets — a
    # binding's rate is the traffic it served, whatever name was asked for.
    assert [ev["idx"] for ev in kept] == [1, 2]
    # Both picks land in the same second bucket (NOW_MS is second-aligned).
    sec = NOW_MS // 1000 - 1
    assert buckets == {sec: {KEY: 2}}
    # Only the resolutions-only agent scope keeps the by_resolution rule.
    assert agents[sec] == {("any", "3"): 1, ("routed", "3"): 1, ("any", "5"): 1}


def test_stale_and_future_events_never_enter_a_window():
    buckets: dict = {}
    kept = flow_tail.fold(
        buckets,
        [
            _event(1, NOW_MS - flow_tail.STALE_MS - 1),
            _event(2, NOW_MS - flow_tail.STALE_MS),
            _event(3, NOW_MS + flow_tail.SKEW_MS),
            _event(4, NOW_MS + flow_tail.SKEW_MS + 1),
            "not an event",
            {"idx": 6},
        ],
        NOW_MS,
        "janus-auto",
    )
    assert [ev["idx"] for ev in kept] == [2, 3]
    assert sum(table[KEY] for table in buckets.values()) == 2


def test_without_a_gateway_clock_nothing_is_aged_out():
    buckets: dict = {}
    kept = flow_tail.fold(buckets, [_event(1, 1)], None, "janus-auto")
    assert len(kept) == 1 and buckets


def test_trim_drops_the_seconds_beyond_retention():
    ref = 1_000_000
    edge = ref // 1000 - flow_tail.KEEP_SEC
    buckets = {edge - 1: {KEY: 1}, edge: {KEY: 2}, ref // 1000 - 1: {KEY: 4}}
    flow_tail.trim(buckets, ref)
    # The boundary second is still inside retention; only older ones go.
    assert list(buckets) == [edge, ref // 1000 - 1]


def test_a_binding_rate_is_prorated_by_the_seconds_covered():
    sec = NOW_MS // 1000
    buckets = {sec - 1: {KEY: 3}}
    rates, covered = flow_tail.binding_rates(buckets, NOW_MS, NOW_MS - 10_000)
    assert covered == 10.0
    assert rates == {KEY: pytest.approx(18.0)}
    rates, covered = flow_tail.binding_rates(buckets, NOW_MS, NOW_MS - 120_000)
    assert covered == 30.0
    assert rates == {KEY: pytest.approx(6.0)}


def test_a_binding_rate_is_unknown_until_the_window_is_covered():
    sec = NOW_MS // 1000
    buckets = {sec - 1: {KEY: 3}}
    rates, covered = flow_tail.binding_rates(buckets, NOW_MS, NOW_MS - 2_000)
    assert covered == 2.0
    assert rates == {KEY: None}
    assert flow_tail.binding_rates(buckets, NOW_MS, None) == ({KEY: None}, 0.0)


def test_seconds_before_the_window_are_not_counted():
    sec = NOW_MS // 1000
    edge = sec - flow_tail.WINDOW_SEC
    buckets = {edge - 1: {KEY: 5}, edge: {KEY: 2}}
    rates, _ = flow_tail.binding_rates(buckets, NOW_MS, NOW_MS - 60_000)
    # The boundary second is the window's first whole second.
    assert rates == {KEY: pytest.approx(4.0)}


# --- per calling token ----------------------------------------------------


def test_every_pick_is_counted_for_its_token_and_a_resolution_twice():
    buckets: dict = {}
    agents: dict = {}
    kept = flow_tail.fold(
        buckets,
        [
            _event(1, NOW_MS - 3000, key_id="3"),
            _event(2, NOW_MS - 2000, key_id="3"),
            _event(3, NOW_MS - 1000, key_id="5", requested="gpt-5", tier=None, decided=None),
            _event(4, NOW_MS - 500),  # an image that predates the field
            _event(5, 1, key_id="3"),  # too old for a window
        ],
        NOW_MS,
        "janus-auto",
        agents,
    )
    assert [ev["idx"] for ev in kept] == [1, 2, 3, 4]
    counts: dict = {}
    for table in agents.values():
        for key, n in table.items():
            counts[key] = counts.get(key, 0) + n
    # "any" is every pick the fleet served, the key named by its row id;
    # "routed" is the auto router's resolutions only. A pick without a
    # token is counted under None, so it is never lost from a total.
    assert counts == {
        ("any", "3"): 2,
        ("routed", "3"): 2,
        ("any", "5"): 1,
        ("any", None): 1,
        ("routed", None): 1,
    }


# --- flattening the gateway's counters -----------------------------------


def _sched() -> dict:
    return {
        "dispatch_worker_total": {"janus@w1/3": 30, "janus@w2/3": 12, "janus@w1/9": 3},
        "dispatch_local_total": {"capacity": 4, "empty_pool": 0},
        "workers": [
            {"node": "janus@w1", "dispatched_total": 33},
            {"node": "janus@w2", "dispatched_total": 12},
            {"node": "janus@bad", "dispatched_total": "many"},
            "not a worker",
        ],
    }


def _auto_stats() -> dict:
    return {
        "routed_fast": 100,
        "routed_big": 20,
        "poscache_hit": 50,
        "negcache_hit": 5,
        "judge_ok": 30,
        "no_route": 2,
        "too_large": 0,
        "default_tier_used": 7,
    }


def test_counters_flatten_every_graph_input():
    stats = {"auto": {"stats": _auto_stats()}}
    out = flow._counters(stats, _sched())
    assert out["tier:fast"] == 100
    assert out["tier:big"] == 20
    assert "tier:flagship" not in out  # an old beam without the counter
    assert out["zone:cache"] == 55
    assert out["zone:judge"] == 30
    assert out["zone:default"] == 7
    assert out["refused:no_route"] == 2
    assert out["provnode:3|janus@w1"] == 30
    assert out["provnode:3|janus@w2"] == 12
    assert out["provnode:9|janus@w1"] == 3
    assert out["local:capacity"] == 4
    assert out["node:janus@w1"] == 33
    assert "node:janus@bad" not in out


def test_counters_tolerate_a_node_without_them():
    assert flow._counters({}, {}) == {}


def test_route_health_merges_both_windows():
    health = {
        "rates": [
            {
                "entity": {"kind": "route", "id": "3", "provider_id": "3", "model_id": "7"},
                "window": "5m",
                "attempts": 900,
                "failures": 100,
                "degraded": True,
                "cooling": False,
            },
            {
                "entity": {"kind": "route", "id": "3", "provider_id": "3", "model_id": "7"},
                "window": "1m",
                "attempts": 40,
                "failures": 1,
                "degraded": False,
                "cooling": True,
            },
            {
                "entity": {"kind": "provider", "id": "3", "provider_id": "3", "model_id": None},
                "window": "1m",
                "attempts": 99,
            },
        ]
    }
    state = flow._route_health(health)
    assert state == {
        ("7", "3"): {
            "attempts_1m": 40,
            "failures_1m": 1,
            "cooling": True,
            "degraded": True,
        }
    }
    assert flow._route_health(None) == {}


# --- draining the ring ---------------------------------------------------


class _Ring:
    """Stands in for nodes.poll_path: answers /stats/flow from a script and
    remembers every cursor it was asked for."""

    def __init__(self, pages: list[dict | None]):
        self.pages = pages
        self.queries: list[str] = []
        self.calls = 0

    async def __call__(self, host, port, path, token=None):
        self.calls += 1
        self.queries.append(path)
        page = self.pages.pop(0) if len(self.pages) > 1 else self.pages[0]
        if page is None:
            return {"ok": False, "status": 404, "error": "http 404"}
        return {"ok": True, "body": page}


def _page(events: list[dict], **flags) -> dict:
    page = {
        "boot_id": "boot-1",
        "events": events,
        "oldest_idx": 1,
        "next_idx": len(events) + 1,
        "overflow_count": 0,
        "reset": False,
        "gap": False,
    }
    page.update(flags)
    return page


async def _sample(node_id: int, ring, stats: dict | None = None) -> dict:
    return await flow_tail.sample(
        node_id,
        "127.0.0.1",
        8090,
        None,
        stats=stats or _stats(flow={"enabled": True}),
        counters={},
    )


@pytest.mark.asyncio
async def test_a_page_of_stale_events_is_left_behind(monkeypatch):
    """The knob turned on again, or a page reopened after a quiet spell:
    the ring still holds old events. They must be skipped once — not
    re-read on every poll, and not counted."""
    stale = [
        _event(i, NOW_MS - flow_tail.STALE_MS - 5_000) for i in range(1, flow_tail.PAGE_LIMIT + 1)
    ]
    ring = _Ring([_page(stale, oldest_idx=1, next_idx=flow_tail.PAGE_LIMIT + 1), _page([])])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(7)
    try:
        out = await _sample(7, ring)
        assert out["bindings"] == {}
        assert out["recent"] == []
        # A full page is followed to the head; the head page is empty.
        assert ring.calls == 2
        assert f"after_idx={flow_tail.PAGE_LIMIT}" in ring.queries[1]
        await _sample(7, ring)
        # Still parked at the same cursor: nothing came back twice.
        assert f"after_idx={flow_tail.PAGE_LIMIT}" in ring.queries[2]
    finally:
        flow_tail.forget_node(7)


@pytest.mark.asyncio
async def test_events_fold_into_bindings_and_the_recent_list(monkeypatch):
    live = [_event(1, NOW_MS - 20_000), _event(2, NOW_MS - 10_000), _event(3, NOW_MS - 1_000)]
    ring = _Ring([_page(live, next_idx=4)])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(8)
    try:
        out = await _sample(8, ring)
        # Coverage starts at the oldest surviving event: 20 s for 3 attempts.
        assert out["covered_sec"] == pytest.approx(20.0)
        assert out["bindings"] == {KEY: pytest.approx(9.0)}
        assert [ev["idx"] for ev in out["recent"]] == [1, 2, 3]
        assert out["ring"]["next_idx"] == 4
        assert out["partial"] is False
    finally:
        flow_tail.forget_node(8)


@pytest.mark.asyncio
async def test_a_gap_restarts_coverage_and_flags_the_window_partial(monkeypatch):
    ring = _Ring([_page([_event(900, NOW_MS - 4_000)], gap=True, oldest_idx=900, next_idx=901)])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(9)
    try:
        out = await _sample(9, ring)
        assert out["partial"] is True
        assert out["gaps"] == 1
        # Too little has been covered since the gap to quote a rate.
        assert out["bindings"] == {KEY: None}
        assert "after_idx=0" in ring.queries[0]
    finally:
        flow_tail.forget_node(9)


@pytest.mark.asyncio
async def test_the_ring_is_not_read_while_the_knob_is_off(monkeypatch):
    ring = _Ring([None])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(10)
    try:
        out = await _sample(10, ring, stats=_stats())
        assert ring.calls == 0
        assert out["ring"] is None
        assert out["recent"] == []
    finally:
        flow_tail.forget_node(10)


@pytest.mark.asyncio
async def test_a_404_with_the_knob_on_reads_as_off(monkeypatch):
    """A gateway that reports `flow` but answers 404: the image predates
    the route, or the knob was just turned off."""
    ring = _Ring([None])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(11)
    try:
        out = await _sample(11, ring)
        assert out["ring"] is None and out["ring_error"] is None
    finally:
        flow_tail.forget_node(11)


@pytest.mark.asyncio
async def test_a_pick_is_rated_per_calling_token(monkeypatch):
    live = [
        _event(1, NOW_MS - 20_000, key_id="3"),
        _event(2, NOW_MS - 10_000, key_id="3"),
        _event(3, NOW_MS - 1_000, key_id="5", requested="gpt-5", tier=None, decided=None),
    ]
    ring = _Ring([_page(live, next_idx=4)])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(13)
    try:
        out = await _sample(13, ring)
        # 20 s covered. Key 3 resolved twice; key 5 called a model directly,
        # which the fleet served and the auto router never saw. The binding
        # buckets count all three picks: the route served them either way.
        assert out["agents"] == {
            ("any", "3"): pytest.approx(6.0),
            ("routed", "3"): pytest.approx(6.0),
            ("any", "5"): pytest.approx(3.0),
        }
        assert out["bindings"] == {KEY: pytest.approx(9.0)}
    finally:
        flow_tail.forget_node(13)


@pytest.mark.asyncio
async def test_a_restart_clears_the_counter_samples(monkeypatch):
    ring = _Ring([_page([])])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(12)
    try:
        base = _stats(flow={"enabled": True})
        await flow_tail.sample(12, "h", 1, None, stats=base, counters={"n": 100})
        rebooted = dict(base, started_at=STARTED_AT + 30, uptime_sec=5)
        out = await flow_tail.sample(12, "h", 1, None, stats=rebooted, counters={"n": 3})
        # One sample after the restart: no rate spans it. The counter is
        # named, with no value.
        assert out["counters"] == {"n": None} and out["ready"] is False
    finally:
        flow_tail.forget_node(12)


@pytest.mark.asyncio
async def test_the_ring_off_yields_no_tokens(monkeypatch):
    ring = _Ring([None])
    monkeypatch.setattr(flow_tail.nodes, "poll_path", ring)
    flow_tail.forget_node(14)
    try:
        out = await _sample(14, ring, stats=_stats())
        assert out["agents"] == {}
    finally:
        flow_tail.forget_node(14)


def test_a_pick_without_a_binding_identity_never_enters_the_buckets():
    """A malformed or pre-binding event (no model/provider ids) must not
    create a phantom ('None', 'None', None) binding row: the Model routing
    card lists every key the buckets hold, and a null-id row would render
    as a ghost binding no catalog route backs."""
    buckets: dict = {}
    kept = flow_tail.fold(
        buckets,
        [
            _event(1, NOW_MS - 1000),
            _event(2, NOW_MS - 500, model_id=None, provider_id=None, upstream=None),
        ],
        NOW_MS,
        "janus-auto",
    )
    assert [ev["idx"] for ev in kept] == [1, 2]  # recent list keeps both
    sec = NOW_MS // 1000 - 1
    assert buckets == {sec: {KEY: 1}}
