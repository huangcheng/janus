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
        self.paths.append(path)
        assert path == "/stats/health", f"the ring is off, yet {path} was read"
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
