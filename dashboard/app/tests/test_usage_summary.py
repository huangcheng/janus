"""Usage summary cache-token and error aggregates.

NULL cache is unreported, not a miss: a window that never heard from the
provider has no hit rate, and those prompt tokens stay out of the uncached
bucket. Missing gateway columns degrade to NULL rather than a 500.
"""

from __future__ import annotations

from typing import Any

import pytest

from app.routers import usage


class _DB:
    def __init__(
        self, columns: set[str], totals: dict[str, Any], series=None, breakdown=None, errors=None
    ):
        self.columns = columns
        self.totals = totals
        self.series = series or []
        self.breakdown = breakdown or []
        self.errors = errors or []
        self.queries: list[str] = []

    async def fetchval(self, sql: str, *args):
        self.queries.append(sql)
        if "information_schema.columns" in sql:
            if "column_name = $1" in sql:
                return 1 if args and args[0] in self.columns else None
            if "is_terminal" in sql:
                return 1 if "is_terminal" in self.columns else None
            return None
        if "percentile_disc" in sql:
            return 10
        return None

    async def fetchrow(self, sql: str, *args):
        self.queries.append(sql)
        return self.totals

    async def fetch(self, sql: str, *args):
        self.queries.append(sql)
        if "GROUP BY 1, 2, 3" in sql:
            return self.errors
        if "GROUP BY" in sql and "AS b" in sql:
            return self.series
        return self.breakdown


def _totals_row(**overrides: Any) -> dict[str, Any]:
    row = {
        "requests": 10,
        "pin": 1000,
        "pout": 50,
        "errors": 3,
        "e4": 2,
        "e5": 1,
        "avg_ns": 12.2,
        "avg_s": 40.8,
        "unreported": 0,
        "cache_read": 800,
        "cache_write": 50,
        "uncached": 150,
        "cache_prompt": 1000,
        "cache_unreported_prompt": 0,
        "cache_unreported": 0,
    }
    row.update(overrides)
    return row


@pytest.fixture(autouse=True)
def _reset_probes():
    usage._terminal_clause = None
    usage._optional_selects.clear()
    yield
    usage._terminal_clause = None
    usage._optional_selects.clear()


def _patch(monkeypatch: pytest.MonkeyPatch, db: _DB) -> None:
    monkeypatch.setattr(usage.database, "fetchval", db.fetchval)
    monkeypatch.setattr(usage.database, "fetchrow", db.fetchrow)
    monkeypatch.setattr(usage.database, "fetch", db.fetch)


@pytest.mark.asyncio
async def test_totals_split_cache_and_http_errors(monkeypatch: pytest.MonkeyPatch):
    db = _DB(
        columns={"is_terminal", "cache_read_input_tokens", "cache_write_input_tokens"},
        totals=_totals_row(),
    )
    _patch(monkeypatch, db)
    got = await usage._totals(1, 2)
    assert got["errors_4xx"] == 2
    assert got["errors_5xx"] == 1
    assert got["cache_read_tokens"] == 800
    assert got["cache_write_tokens"] == 50
    assert got["uncached_prompt_tokens"] == 150
    assert got["cache_hit_rate"] == 0.8
    assert any("GREATEST(0" in q for q in db.queries)


@pytest.mark.asyncio
async def test_null_cache_is_unreported_not_a_miss(monkeypatch: pytest.MonkeyPatch):
    db = _DB(
        columns={"is_terminal", "cache_read_input_tokens", "cache_write_input_tokens"},
        totals=_totals_row(
            cache_read=None,
            cache_write=None,
            uncached=0,
            cache_prompt=0,
            cache_unreported_prompt=1000,
            cache_unreported=10,
        ),
    )
    _patch(monkeypatch, db)
    got = await usage._totals(1, 2)
    assert got["cache_read_tokens"] is None
    assert got["uncached_prompt_tokens"] == 0
    assert got["cache_unreported"] == 10
    assert got["cache_unreported_prompt"] == 1000
    assert got["cache_hit_rate"] is None


@pytest.mark.asyncio
async def test_missing_cache_columns_degrade_to_null(monkeypatch: pytest.MonkeyPatch):
    db = _DB(columns={"is_terminal"}, totals=_totals_row(cache_read=None, cache_write=None))
    _patch(monkeypatch, db)
    got = await usage._totals(1, 2)
    assert got["cache_read_tokens"] is None
    assert got["cache_write_tokens"] is None
    assert got["uncached_prompt_tokens"] is None
    assert got["cache_hit_rate"] is None
    assert any("SUM(NULL) AS cache_read" in q for q in db.queries)


@pytest.mark.asyncio
async def test_reported_zero_cache_is_a_real_miss(monkeypatch: pytest.MonkeyPatch):
    db = _DB(
        columns={"is_terminal", "cache_read_input_tokens", "cache_write_input_tokens"},
        totals=_totals_row(cache_read=0, cache_write=0, uncached=1000, cache_prompt=1000),
    )
    _patch(monkeypatch, db)
    got = await usage._totals(1, 2)
    assert got["cache_read_tokens"] == 0
    assert got["cache_hit_rate"] == 0.0
    assert got["uncached_prompt_tokens"] == 1000


@pytest.mark.asyncio
async def test_series_and_breakdown_carry_cache_and_errors(monkeypatch: pytest.MonkeyPatch):
    db = _DB(
        columns={"is_terminal", "cache_read_input_tokens", "cache_write_input_tokens"},
        totals=_totals_row(),
        series=[
            {
                "b": "2026-12-22T00:00",
                "r": 4,
                "e": 1,
                "p": 400,
                "c": 20,
                "cr": 300,
                "cw": 10,
                "u": 90,
                "cu": 0,
            }
        ],
        breakdown=[
            {
                "id": 7,
                "name": "glm",
                "r": 4,
                "p": 400,
                "c": 20,
                "e": 1,
                "cr": 300,
                "cw": 10,
                "last_ts": 9,
            }
        ],
    )
    _patch(monkeypatch, db)
    series = await usage._series(1, 2, "hour")
    assert series[0]["errors"] == 1
    assert series[0]["cache_read_tokens"] == 300
    assert series[0]["uncached_prompt_tokens"] == 90
    rows = await usage._breakdown("by_model", 1, 2)
    assert rows[0]["errors"] == 1
    assert rows[0]["cache_read_tokens"] == 300
    assert rows[0]["cache_write_tokens"] == 10


@pytest.mark.asyncio
async def test_by_error_groups_status_code_and_reason(monkeypatch: pytest.MonkeyPatch):
    db = _DB(
        columns={"is_terminal", "error_code", "failover_reason"},
        totals=_totals_row(),
        errors=[{"status": 429, "code": "rate_limit", "reason": "quota", "n": 4, "last_ts": 11}],
    )
    _patch(monkeypatch, db)
    rows = await usage._by_error(1, 2)
    assert rows == [
        {"status": 429, "code": "rate_limit", "reason": "quota", "count": 4, "last_ts": 11}
    ]
    assert any("ue.error_code" in q and "ue.failover_reason" in q for q in db.queries)


@pytest.mark.asyncio
async def test_by_error_without_optional_columns(monkeypatch: pytest.MonkeyPatch):
    db = _DB(
        columns={"is_terminal"},
        totals=_totals_row(),
        errors=[{"status": 502, "code": None, "reason": None, "n": 1, "last_ts": 3}],
    )
    _patch(monkeypatch, db)
    rows = await usage._by_error(1, 2)
    assert rows[0]["code"] is None
    assert any("NULL::text AS code" in q for q in db.queries)


def test_hit_rate_helpers():
    assert usage._hit_rate(None, 100) is None
    assert usage._hit_rate(10, 0) is None
    assert usage._hit_rate(0, 100) == 0.0
    assert usage._hit_rate(998, 1000) == 0.998
