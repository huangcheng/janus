"""Fleet log visibility: the dashboard log puller ingests relayed WORKER
rings from the master's /stats/logs response as pseudo-nodes.

The gateway (master) fans out to each up worker's ring and attaches the
pages under `workers`. The puller must store those events under the
worker's host name, keep each worker's high-water mark independent, and
treat an old master (no `workers` key) as a plain no-op.
"""

from __future__ import annotations

import json
from typing import Any

import pytest

from app import nodes


class _FakeResp:
    def __init__(self, payload: dict[str, Any]) -> None:
        self.status_code = 200
        self._body = json.dumps(payload).encode()

    async def aread(self) -> bytes:
        return self._body


class _FakeClient:
    """Stands in for egress.pinned_async_client(...): one streamed GET."""

    def __init__(self, payload: dict[str, Any]) -> None:
        self._payload = payload

    async def __aenter__(self) -> _FakeClient:
        return self

    async def __aexit__(self, *exc: Any) -> None:
        return None

    def stream(self, method: str, url: str, headers: dict[str, str] = {}) -> Any:
        class _Ctx:
            async def __aenter__(_self: Any) -> _FakeResp:
                return _FakeResp(self._payload)

            async def __aexit__(_self: Any, *e: Any) -> None:
                return None

        return _Ctx()


class _FakeTx:
    """Captures executemany rows instead of touching Postgres."""

    inserted: list[list[tuple]] = []

    async def __aenter__(self) -> _FakeTx:
        return self

    async def __aexit__(self, *exc: Any) -> None:
        return None

    async def execute(self, sql: str, *args: Any) -> None:
        return None

    async def executemany(self, sql: str, rows: list[tuple]) -> None:
        _FakeTx.inserted.append(list(rows))


def _ev(idx: int, what: str = "x") -> dict[str, Any]:
    return {"idx": idx, "ts": "2026-12-04T10:00:00Z", "level": "info", "fields": {"what": what}}


def _wire(
    workers: list[dict[str, Any]] | None, master: list[dict[str, Any]] | None = None
) -> dict[str, Any]:
    body: dict[str, Any] = {"events": master or [], "total": len(master or [])}
    if workers is not None:
        body["workers"] = workers
    return body


async def _pull(nid: int, name: str, body: dict[str, Any], started_at: Any = 100) -> None:
    _FakeTx.inserted.clear()
    nodes._log_pull_in_flight.add(nid)
    orig_client = nodes.egress.pinned_async_client
    orig_read = nodes.egress.read_body_capped
    orig_tx = nodes.database.transaction
    nodes.egress.pinned_async_client = lambda *_a, **_k: _FakeClient(body)  # type: ignore[assignment]
    nodes.egress.read_body_capped = lambda resp: resp.aread()  # type: ignore[assignment]
    nodes.database.transaction = lambda: _FakeTx()  # type: ignore[assignment]
    try:
        await nodes._log_pull_task(nid, name, "h", 8090, "tok", started_at)
    finally:
        nodes.egress.pinned_async_client = orig_client  # type: ignore[assignment]
        nodes.egress.read_body_capped = orig_read  # type: ignore[assignment]
        nodes.database.transaction = orig_tx  # type: ignore[assignment]


@pytest.fixture(autouse=True)
def _clean_marks():
    for d in (nodes._log_high_water, nodes._log_started_at, nodes._log_pull_in_flight):
        d.clear()
    _FakeTx.inserted.clear()
    yield
    for d in (nodes._log_high_water, nodes._log_started_at, nodes._log_pull_in_flight):
        d.clear()


@pytest.mark.asyncio
async def test_pseudo_nid_negative_and_stable() -> None:
    a = nodes.worker_pseudo_nid("w1")
    assert a < 0
    assert a == nodes.worker_pseudo_nid("w1")
    assert a != nodes.worker_pseudo_nid("w2")


@pytest.mark.asyncio
async def test_worker_pages_become_pseudo_nodes() -> None:
    await _pull(
        1,
        "master",
        _wire(
            workers=[
                {"node": "w1", "started_at": 50, "events": [_ev(1), _ev(2)], "total": 2},
                {"node": "w2", "started_at": 60, "events": [_ev(1)], "total": 1},
            ],
            master=[_ev(7)],
        ),
    )
    inserted = [row for batch in _FakeTx.inserted for row in batch]
    by_node: dict[str, list[int]] = {}
    for node, idx, _ts, _lvl, _f in inserted:
        by_node.setdefault(node, []).append(idx)
    assert sorted(by_node["master"]) == [7]
    assert sorted(by_node["w1"]) == [1, 2]
    assert sorted(by_node["w2"]) == [1]
    # Marks: master by real id, workers by pseudo id — all advanced.
    assert nodes._log_high_water[1] == 7
    assert nodes._log_high_water[nodes.worker_pseudo_nid("w1")] == 2
    assert nodes._log_high_water[nodes.worker_pseudo_nid("w2")] == 1
    assert nodes._log_started_at[nodes.worker_pseudo_nid("w1")] == 50


@pytest.mark.asyncio
async def test_absent_workers_key_is_noop() -> None:
    await _pull(1, "master", _wire(workers=None, master=[_ev(3)]))
    inserted = [row for batch in _FakeTx.inserted for row in batch]
    assert [r[0] for r in inserted] == ["master"]
    assert nodes._log_high_water[1] == 3
    assert len(nodes._log_high_water) == 1


@pytest.mark.asyncio
async def test_worker_restart_resets_only_its_mark() -> None:
    body1 = _wire(
        workers=[
            {"node": "w1", "started_at": 50, "events": [_ev(5)], "total": 1},
            {"node": "w2", "started_at": 60, "events": [_ev(5)], "total": 1},
        ]
    )
    await _pull(1, "master", body1)
    w1, w2 = nodes.worker_pseudo_nid("w1"), nodes.worker_pseudo_nid("w2")
    assert nodes._log_high_water[w1] == 5 and nodes._log_high_water[w2] == 5

    # w1 restarts: idx restarts low AND started_at changes. w2 unchanged.
    body2 = _wire(
        workers=[
            {"node": "w1", "started_at": 99, "events": [_ev(1)], "total": 1},
            {"node": "w2", "started_at": 60, "events": [_ev(6)], "total": 1},
        ]
    )
    await _pull(1, "master", body2)
    inserted = [row for batch in _FakeTx.inserted for row in batch]
    # w1's low idx was re-inserted (mark reset), w2 only got its new idx.
    assert sorted((r[0], r[1]) for r in inserted) == [("w1", 1), ("w2", 6)]
    assert nodes._log_high_water[w1] == 1
    assert nodes._log_high_water[w2] == 6
    assert nodes._log_started_at[w1] == 99


@pytest.mark.asyncio
async def test_worker_absent_from_page_keeps_mark() -> None:
    await _pull(
        1,
        "master",
        _wire(workers=[{"node": "w1", "started_at": 50, "events": [_ev(5)], "total": 1}]),
    )
    w1 = nodes.worker_pseudo_nid("w1")
    assert nodes._log_high_water[w1] == 5
    # Next cycle: w1 is down, the master relays nothing for it.
    await _pull(1, "master", _wire(workers=[], master=[_ev(8)]))
    assert nodes._log_high_water[w1] == 5
    assert nodes._log_started_at[w1] == 50


@pytest.mark.asyncio
async def test_malformed_worker_page_does_not_poison_master() -> None:
    before = nodes._log_pull_stats["events_dropped"]
    await _pull(
        1,
        "master",
        _wire(workers=[{"node": "", "events": [_ev(1)]}, {"node": "w9"}, "junk"], master=[_ev(4)]),
    )
    assert nodes._log_pull_stats["events_dropped"] == before + 3
    inserted = [row for batch in _FakeTx.inserted for row in batch]
    assert [r[0] for r in inserted] == ["master"]
    assert nodes._log_high_water[1] == 4


@pytest.mark.asyncio
async def test_non_list_workers_value_is_ignored() -> None:
    # A node answering with a non-list `workers` must not raise.
    body = _wire(workers=None, master=[_ev(4)])
    body["workers"] = "garbage"
    await _pull(1, "master", body)
    assert [r[0] for b in _FakeTx.inserted for r in b] == ["master"]


@pytest.mark.asyncio
async def test_empty_host_after_fold_is_dropped() -> None:
    # "janus@" and "@" fold to "" — they must be dropped, never stored
    # under node='' (which would collapse every such page into one bucket).
    before = nodes._log_pull_stats["events_dropped"]
    await _pull(
        1,
        "master",
        _wire(
            workers=[{"node": "janus@", "events": [_ev(1)]}, {"node": "@", "events": [_ev(1)]}],
            master=[_ev(4)],
        ),
    )
    assert nodes._log_pull_stats["events_dropped"] == before + 2
    assert [r[0] for b in _FakeTx.inserted for r in b] == ["master"]


@pytest.mark.asyncio
async def test_worker_pages_skipped_when_budget_spent() -> None:
    # Each worker page opens its own (up to 2s) transaction; after a slow
    # master fetch the remaining budget must be checked, or K workers x 2s
    # can stretch one pull far past its deadline.
    body = _wire(
        workers=[{"node": "w1", "started_at": 50, "events": [_ev(1)], "total": 1}], master=[_ev(4)]
    )
    orig = nodes.time.monotonic
    # t0=0 (deadline 4s), master check t1=3 (inside budget), worker-loop
    # check t2=99 (spent).
    ticks = iter([0.0, 3.0, 99.0, 99.0])
    nodes.time.monotonic = lambda: next(ticks, 99.0)  # type: ignore[assignment]
    try:
        await _pull(1, "master", body)
    finally:
        nodes.time.monotonic = orig  # type: ignore[assignment]
    # Master page landed (fetched before the deadline check passed)...
    assert nodes._log_high_water[1] == 4
    # ...but the worker page was skipped: budget spent after the fetch.
    assert nodes.worker_pseudo_nid("w1") not in nodes._log_high_water


@pytest.mark.asyncio
async def test_full_node_name_folds_to_host() -> None:
    await _pull(
        1,
        "master",
        _wire(workers=[{"node": "janus@w1", "started_at": 50, "events": [_ev(1)], "total": 1}]),
    )
    inserted = [row for batch in _FakeTx.inserted for row in batch]
    assert [r[0] for r in inserted] == ["w1"]
    assert nodes._log_high_water[nodes.worker_pseudo_nid("w1")] == 1
