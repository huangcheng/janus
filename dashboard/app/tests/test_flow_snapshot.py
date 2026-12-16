"""The Flow page's snapshot and knob, end to end: GET /api/flow as one call,
with the database and the gateway stood in for.

The rate maths has its own suite (test_flow_rates). This one pins the
wiring around it: the master is picked from the cached node health with a
token resolved through the egress policy, the gateway reads and the
catalog become one snapshot, and the knob is written like every other
gateway knob. A wiring fault here is a 500 on the page, and none of it is
visible to the pure maths: reading `stats_token` off the config MODULE
instead of its settings object shipped exactly that way once.
"""

from __future__ import annotations

import json
from typing import Any

import pytest
from fastapi import HTTPException

from app import flow_tail
from app.routers import flow

MASTER = {
    "id": 1,
    "name": "master-1",
    "stats_host": "master-1.internal",
    "stats_port": 8090,
    "stats_token_ciphertext": "enc-1",
}
MODEL_ROWS = [
    {"id": 7, "name": "model-a", "enabled": 1},
    {"id": 9, "name": "model-b", "enabled": 1},
    {"id": 12, "name": "model-c", "enabled": 1},
]
ROUTE_ROWS = [
    {
        "model_id": 7,
        "provider_id": 3,
        "upstream_model_id": "upstream-a",
        "weight": 1,
        "priority": 0,
        "enabled": 1,
    },
    {
        "model_id": 7,
        "provider_id": 5,
        "upstream_model_id": None,
        "weight": 1,
        "priority": 1,
        "enabled": 0,
    },
    {
        "model_id": 9,
        "provider_id": 3,
        "upstream_model_id": None,
        "weight": 1,
        "priority": 0,
        "enabled": 1,
    },
    {
        "model_id": 12,
        "provider_id": 5,
        "upstream_model_id": None,
        "weight": 1,
        "priority": 0,
        "enabled": 1,
    },
]
PROVIDER_ROWS = [{"id": 3, "name": "prov-a"}, {"id": 5, "name": "prov-b"}]
# What /api/flow reads of a key: the public prefix and the comment. The
# hash and the encrypted secret stay in their columns.
KEY_ROWS = [
    {"id": 3, "prefix": "sk-Qw4xZ", "comment": "claude-code"},
    {"id": 5, "prefix": "sk-Jk3Qa", "comment": None},
]


def _stats() -> dict:
    """What nodes.poll_node returns: its own keys, then the /stats body."""
    return {
        "status": "healthy",
        "checked_at": 61.0,
        "role": "master",
        "backend": "postgres",
        "started_at": 1_000,
        "uptime_sec": 60,
        "requests_total": 128,
        "auto": {
            "model": "janus-auto",
            "enabled": True,
            "routable": True,
            "judge_backend": "online",
            "judge_model": "judge-1",
            "default_tier": "fast",
            "decision_log": False,
            "tiers": {"fast": ["model-a", "model-b"], "big": ["model-c"], "flagship": []},
            # The gateway lists only the counters that exist; today that
            # can be nothing at all.
            "stats": {"routed_fast": 12, "no_route": 1},
        },
    }


def _sched() -> dict:
    return {
        "git_sha": "abc",
        "dispatch_worker_total": {"janus@w1/3": 30, "janus@w2/3": 12},
        "dispatch_local_total": {"capacity": 4, "empty_pool": 0},
        "workers": [
            {
                "node": "janus@w1",
                "status": "up",
                "inflight": 1,
                "capacity": 96,
                "effective_capacity": 96,
                "dispatchable": True,
                "draining": False,
                "would_demote": False,
                "health_ewma_ms": 12,
                "region": "r-1",
                "dispatched_total": 30,
            },
            {
                "node": "janus@w2",
                "status": "up",
                "inflight": 0,
                "capacity": 48,
                "dispatched_total": 12,
            },
        ],
        "affinity_total": {"a": 1},
        "geo_match_total": {"g": 1},
        "capacity_exhausted_total": 0,
        "health_demote_total": 0,
    }


def _health() -> dict:
    route = {"kind": "route", "id": "11", "provider_id": "3", "model_id": "7"}
    return {
        "rates": [
            {"window": "1m", "entity": route, "attempts": 20, "failures": 2, "cooling": False},
            {"window": "5m", "entity": route, "attempts": 100, "failures": 5, "degraded": True},
            {
                "window": "1m",
                "entity": {
                    "kind": "provider_key",
                    "id": "24",
                    "provider_id": "3",
                    "model_id": None,
                },
                "attempts": 3,
                "failures": 3,
                "cooling": True,
            },
        ]
    }


def _pick(idx: int, key_id: str | None, requested: str = "janus-auto") -> dict:
    """A ring event as the gateway emits it: the calling token by key row
    id, stamped on the gateway clock (_stats: 1_060 s). The first pick is
    20 s old, so the window is covered enough to quote a rate."""
    return {
        "boot_id": "boot-1",
        "idx": idx,
        "ts_ms": 1_060_000 - 20_000 + (idx - 1) * 1_000,
        "requested": requested,
        "key_id": key_id,
        "tier": "fast" if requested == "janus-auto" else None,
        "decided": "cache",
        "attempt": 1,
        "model_id": "7",
        "provider_id": "3",
        "upstream": "upstream-a",
        "outcome": "dispatched",
        "node": "janus@w1",
    }


def _ring_page(events: list[dict]) -> dict:
    return {
        "boot_id": "boot-1",
        "events": events,
        "oldest_idx": 1,
        "next_idx": len(events) + 1,
        "overflow_count": 0,
        "reset": True,
        "gap": False,
    }


class _World:
    """Stands in for the database and the gateway, and remembers what was
    asked of them."""

    def __init__(self) -> None:
        self.token_args: tuple | None = None
        self.policy_on = False
        self.health_data: dict[int, dict[str, Any]] = {1: {"status": "healthy", "role": "master"}}
        self.stats: dict[str, Any] | None = _stats()
        self.sched: dict[str, Any] = {"ok": True, "workers": [], "fleet": {}, "body": _sched()}
        self.paths: list[str] = []
        # None: the ring is off and /stats/flow is not to be read.
        self.ring: list[dict] | None = None
        self.ring_queries: list[str] = []
        self.stored: str | None = None
        self.tx_row: str | None = None
        self.executed: list[tuple[str, tuple]] = []
        self.bumped_with: list[Any] = []
        self.audit: list[tuple] = []

    async def fetch(self, sql: str, *args: Any) -> list[dict]:
        if "FROM gateway_nodes" in sql:
            return [MASTER]
        if "FROM models" in sql:
            return MODEL_ROWS
        if "FROM model_routes" in sql:
            return ROUTE_ROWS
        if "FROM providers" in sql:
            return PROVIDER_ROWS
        if "FROM api_keys" in sql:
            assert "prefix, comment" in sql and "key_hash" not in sql, sql
            return KEY_ROWS
        raise AssertionError(f"unexpected query: {sql}")

    async def fetchrow(self, sql: str, *args: Any) -> dict | None:
        assert "FROM settings" in sql, sql
        return {"value": self.stored} if self.stored is not None else None

    async def egress_policy_on(self) -> bool:
        return self.policy_on

    def stats_token_for(
        self, host: str, ciphertext: str | None, global_token: str | None, **kw: Any
    ) -> str:
        self.token_args = (host, ciphertext, global_token, kw)
        return "node-token"

    async def poll_node(self, node_id: int, host: str, port: int, token: str | None = None) -> dict:
        return self.stats if self.stats is not None else {"status": "unreachable", "error": "boom"}

    async def poll_sched(self, host: str, port: int, token: str | None = None) -> dict:
        return self.sched

    async def poll_path(self, host: str, port: int, path: str, token: str | None = None) -> dict:
        if path.startswith("/stats/flow?"):
            self.ring_queries.append(path)
            assert self.ring, f"the ring is off, yet {path} was read"
            page = self.ring.pop(0) if len(self.ring) > 1 else self.ring[0]
            return {"ok": True, "body": page}
        self.paths.append(path)
        assert path == "/stats/health", f"unexpected read: {path}"
        return {"ok": True, "body": _health()}

    def transaction(self) -> Any:
        world = self

        class _Tx:
            async def fetchrow(self, sql: str, *args: Any) -> dict | None:
                assert "FOR UPDATE" in sql, sql
                return {"value": world.tx_row} if world.tx_row is not None else None

            async def execute(self, sql: str, *args: Any) -> str:
                world.executed.append((sql, args))
                return "INSERT 0 1"

        class _Ctx:
            async def __aenter__(self) -> _Tx:
                return _Tx()

            async def __aexit__(self, *exc: Any) -> None:
                return None

        return _Ctx()

    async def bump_generation(self, conn: Any = None) -> int:
        self.bumped_with.append(conn)
        return 7


@pytest.fixture
def world(monkeypatch: pytest.MonkeyPatch) -> _World:
    w = _World()
    monkeypatch.setattr(flow.database, "fetch", w.fetch)
    monkeypatch.setattr(flow.database, "fetchrow", w.fetchrow)
    monkeypatch.setattr(flow.database, "transaction", w.transaction)
    monkeypatch.setattr(flow.database, "bump_generation", w.bump_generation)
    monkeypatch.setattr(flow.egress, "egress_policy_on", w.egress_policy_on)
    monkeypatch.setattr(flow.egress, "stats_token_for", w.stats_token_for)
    monkeypatch.setattr(flow.nodes, "health_data", lambda: dict(w.health_data))
    monkeypatch.setattr(flow.nodes, "poll_node", w.poll_node)
    monkeypatch.setattr(flow.nodes, "poll_sched", w.poll_sched)
    monkeypatch.setattr(flow.nodes, "poll_path", w.poll_path)
    monkeypatch.setattr(flow.audit, "log", lambda *a: w.audit.append(a))
    monkeypatch.setattr(flow, "_health_cache", {})
    monkeypatch.setattr(flow_tail, "_masters", {})
    return w


@pytest.mark.asyncio
async def test_the_snapshot_joins_health_gateway_and_catalog(world: _World):
    snap = await flow.flow_snapshot(user={})

    assert snap["available"] is True
    assert snap["master"] == {"id": 1, "name": "master-1"}
    assert snap["window_sec"] == flow_tail.WINDOW_SEC
    assert snap["ring"] is None and snap["ring_error"] is None  # the knob is off
    assert snap["sched_error"] is None and snap["stored_enabled"] is None
    # One sample is not a rate yet; the page says so instead of guessing.
    assert snap["ready"] is False and snap["partial"] is False

    router = snap["router"]
    assert (router["model"], router["enabled"], router["routable"]) == ("janus-auto", True, True)
    assert router["tiers"] == {"fast": ["model-a", "model-b"], "big": ["model-c"], "flagship": []}
    assert [m["name"] for m in router["members"]] == ["model-a", "model-b", "model-c"]
    a, b, c = router["members"]
    assert [(x["provider"], x["upstream"]) for x in a["bindings"]] == [
        ("prov-a", "upstream-a"),
        ("prov-b", None),
    ]
    assert a["bindings"][0]["source"] == "health"  # the ring is off: /stats/health rates
    assert a["bindings"][0]["attempts_1m"] == 20 and a["bindings"][0]["degraded"] is True
    assert a["bindings"][1]["enabled"] is False and a["bindings"][1]["priority"] == 1
    assert [(x["provider"], x["upstream"]) for x in b["bindings"]] == [("prov-a", None)]
    assert [(x["provider"], x["upstream"]) for x in c["bindings"]] == [("prov-b", None)]
    assert set(router["tier_rates"]) == {"fast", "big", "flagship"}
    assert set(router["refused_rates"]) == {"no_route", "too_large", "disabled_refused"}

    fleet = snap["fleet"]
    assert [(x["node"], x["status"], x["inflight"], x["capacity"]) for x in fleet["workers"]] == [
        ("janus@w1", "up", 1, 96),
        ("janus@w2", "up", 0, 48),
    ]
    assert [(p["name"], p["nodes"]) for p in fleet["providers"]] == [
        ("prov-a", {"janus@w1": None, "janus@w2": None})
    ]
    assert set(fleet["local_rates"]) == {"capacity", "empty_pool"}
    assert snap["recent"] == []
    # Nothing is recorded per pick while the knob is off.
    assert snap["agents"] == {"any": [], "routed": []}
    assert world.ring_queries == []


@pytest.mark.asyncio
async def test_with_the_ring_on_the_calling_tokens_are_named_never_the_key(world: _World):
    world.stats = {**_stats(), "flow": {"enabled": True, "capacity": 4000, "next_idx": 6}}
    # Two resolutions from key 3, one direct call from key 5, one resolution
    # from a key that no longer exists, one pick with no token recorded.
    world.ring = [
        _ring_page(
            [
                _pick(1, "3"),
                _pick(2, "3"),
                _pick(3, "5", requested="model-c"),
                _pick(4, "77"),
                _pick(5, None),
            ]
        )
    ]
    snap = await flow.flow_snapshot(user={})

    assert snap["available"] is True and snap["ring"]["boot_id"] == "boot-1"
    # The oldest pick is 20 s old: two picks in 20 s is 6 a minute.
    agents = snap["agents"]
    assert [(a["id"], a["label"], a["comment"], a["rate"]) for a in agents["any"]] == [
        ("3", "sk-Qw4xZ…", "claude-code", pytest.approx(6.0)),
        (None, "No token", None, pytest.approx(3.0)),
        ("77", "deleted key #77", None, pytest.approx(3.0)),
        ("5", "sk-Jk3Qa…", None, pytest.approx(3.0)),
    ]
    # The auto router resolved everything but the direct call.
    assert [a["id"] for a in agents["routed"]] == ["3", None, "77"]
    # Every recorded pick names its token too, newest first.
    assert [e["token"]["label"] for e in snap["recent"]] == [
        "No token",
        "deleted key #77",
        "sk-Jk3Qa…",
        "sk-Qw4xZ…",
        "sk-Qw4xZ…",
    ]
    assert snap["recent"][2]["token"] == {"id": "5", "label": "sk-Jk3Qa…", "comment": None}
    # What names a token is all that leaves: nothing in the snapshot is a
    # credential or could be checked against one.
    dumped = json.dumps(snap)
    assert "key_hash" not in dumped and "ciphertext" not in dumped and "secret" not in dumped


@pytest.mark.asyncio
async def test_the_master_is_polled_with_the_token_the_egress_policy_resolves(world: _World):
    await flow.flow_snapshot(user={})
    assert world.token_args == (
        "master-1.internal",
        "enc-1",
        flow.config.stats_token,
        {"policy_on": False},
    )


@pytest.mark.asyncio
async def test_with_the_policy_on_a_master_without_a_token_is_not_polled(
    world: _World, monkeypatch: pytest.MonkeyPatch
):
    world.policy_on = True
    monkeypatch.setattr(
        flow.egress, "stats_token_for", lambda *a, **kw: None
    )  # policy forbids the origin
    snap = await flow.flow_snapshot(user={})
    assert snap == {"available": False, "reason": "no_healthy_master", "stored_enabled": None}
    assert world.paths == []


@pytest.mark.asyncio
async def test_no_healthy_master_is_reported_not_raised(world: _World):
    world.health_data = {
        1: {"status": "unreachable", "role": "master"},
        2: {"status": "healthy", "role": "worker"},
    }
    snap = await flow.flow_snapshot(user={})
    assert snap["available"] is False and snap["reason"] == "no_healthy_master"
    assert world.token_args is None  # nothing was resolved, nothing was polled


@pytest.mark.asyncio
async def test_a_master_that_does_not_answer_is_reported_unreachable(world: _World):
    world.stats = None
    snap = await flow.flow_snapshot(user={})
    assert snap["available"] is False and snap["reason"] == "master_unreachable"
    assert snap["master"] == {"id": 1, "name": "master-1"} and snap["error"] == "boom"


@pytest.mark.asyncio
async def test_a_failed_sched_read_is_reported_and_the_router_card_still_builds(world: _World):
    world.sched = {"ok": False, "error": "http 503"}
    snap = await flow.flow_snapshot(user={})
    assert snap["available"] is True and snap["sched_error"] == "http 503"
    assert snap["fleet"]["workers"] == [] and snap["router"]["members"]


class _Request:
    def __init__(self, body: Any) -> None:
        self._body = body

    async def json(self) -> Any:
        return self._body


@pytest.mark.asyncio
async def test_turning_the_knob_on_writes_the_row_and_bumps_the_generation(world: _World):
    out = await flow.put_flow_settings(_Request({"enabled": True}), user={})

    assert out == {"config": {"enabled": True}, "generation": 7}
    ((sql, args),) = world.executed
    assert "INSERT INTO settings" in sql and "ON CONFLICT" in sql
    assert args == (json.dumps({"enabled": True}),)
    assert len(world.bumped_with) == 1  # on the same connection, inside the transaction
    assert world.audit == [("settings.flow_tail", "flow_tail", "gen=7 {'enabled': True}")]


@pytest.mark.asyncio
async def test_the_knob_write_merges_what_is_stored(world: _World):
    world.tx_row = json.dumps({"enabled": True, "note": "kept"})
    out = await flow.put_flow_settings(_Request({"enabled": False}), user={})
    assert out["config"] == {"enabled": False, "note": "kept"}
    assert json.loads(world.executed[0][1][0]) == {"enabled": False, "note": "kept"}


@pytest.mark.asyncio
@pytest.mark.parametrize(
    "body",
    [{"enabled": "yes"}, {"other": True}, ["enabled"], {"enabled": True, "other": 1}],
)
async def test_a_knob_write_that_is_not_a_boolean_is_refused_before_the_database(
    world: _World, body: Any
):
    with pytest.raises(HTTPException) as err:
        await flow.put_flow_settings(_Request(body), user={})
    assert err.value.status_code == 400 and err.value.detail["error"]["code"] == "invalid"
    assert world.executed == [] and world.bumped_with == []


@pytest.mark.asyncio
async def test_the_knob_reads_back_stored_or_default(world: _World):
    assert await flow.get_flow_settings(user={}) == {
        "source": "default",
        "config": {"enabled": False},
    }
    world.stored = json.dumps({"enabled": True})
    assert await flow.get_flow_settings(user={}) == {"source": "db", "config": {"enabled": True}}


@pytest.mark.asyncio
async def test_the_snapshot_lists_every_bound_model_with_health_rates(world: _World):
    snap = await flow.flow_snapshot(user={})
    entries = snap["models"]
    assert [m["name"] for m in entries] == ["model-a", "model-b", "model-c"]
    a = entries[0]
    assert a["model_id"] == 7 and a["enabled"] is True
    assert [(b["provider"], b["upstream"]) for b in a["bindings"]] == [
        ("prov-a", "upstream-a"),
        ("prov-b", None),
    ]
    # Ring off: rates come from /stats/health, same rows as the router card.
    assert a["bindings"][0]["source"] == "health"
    assert a["bindings"][0]["attempts_1m"] == 20 and a["bindings"][0]["degraded"] is True
    assert a["bindings"][1]["enabled"] is False
    # model-a's second route has no health rows, so the model total is an
    # honest null even though one binding is busy (totals-null-if-any-part-null).
    assert a["rate"] is None
    # No health rows for these routes: honest nulls, not zeros.
    assert entries[1]["rate"] is None and entries[1]["bindings"][0]["rate"] is None


@pytest.mark.asyncio
async def test_with_the_ring_on_direct_picks_feed_the_model_view(world: _World):
    world.stats = {**_stats(), "flow": {"enabled": True, "capacity": 4000, "next_idx": 4}}
    world.ring = [_ring_page([_pick(1, "3"), _pick(2, "3"), _pick(3, "5", requested="model-a")])]
    snap = await flow.flow_snapshot(user={})
    a = next(m for m in snap["models"] if m["name"] == "model-a")
    assert a["bindings"][0]["source"] == "events"
    # 3 picks of binding (7, 3, upstream-a) over 20 covered seconds = 9/min;
    # the second binding is a covered zero, so the total is 9.
    assert a["bindings"][0]["rate"] == pytest.approx(9.0)
    assert a["bindings"][1]["rate"] == pytest.approx(0.0)
    assert a["rate"] == pytest.approx(9.0)


@pytest.mark.asyncio
async def test_no_routes_means_an_empty_model_view(world: _World, monkeypatch: pytest.MonkeyPatch):
    async def fetch(sql: str, *args: Any) -> list[dict]:
        if "FROM model_routes" in sql:
            return []
        return await world.fetch(sql, *args)

    monkeypatch.setattr(flow.database, "fetch", fetch)
    snap = await flow.flow_snapshot(user={})
    assert snap["models"] == []


@pytest.mark.asyncio
async def test_ring_rates_count_direct_picks_of_every_model(world: _World):
    """The ring's binding buckets must count direct calls too: the Model
    routing card rates a directly-called model from events, and the
    router card's displayBindingRate prefers a positive event rate — a
    buckets set fed only resolutions would under-report a tier member
    that also takes direct traffic."""
    world.stats = {**_stats(), "flow": {"enabled": True, "capacity": 4000, "next_idx": 4}}
    world.ring = [_ring_page([_pick(1, "3"), _pick(2, "3"), _pick(3, "5", requested="model-a")])]
    snap = await flow.flow_snapshot(user={})
    a = next(m for m in snap["models"] if m["name"] == "model-a")
    # 3 picks of binding (7, 3, upstream-a) over 20 covered seconds = 9/min,
    # whether the request named janus-auto or model-a directly.
    assert a["bindings"][0]["rate"] == pytest.approx(9.0)
