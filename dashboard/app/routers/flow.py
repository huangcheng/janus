"""Flow page: auto-router resolution and fleet dispatch as rolling rates.

GET /api/flow            one snapshot for both graphs (the first healthy master)
GET /api/flow/settings   the gateway's flow_tail knob (the per-pick ring)
PUT /api/flow/settings   {"enabled": bool} — settings row + generation bump

Every rate is per minute over the last flow_tail.WINDOW_SEC seconds and is
None until that window is covered enough to trust. The graphs read the
cumulative counters the gateway already exposes, so they work on any image;
with the knob on, the per-pick ring adds binding rates on the same window,
the calling token behind each pick (named by its public prefix, never by
the key) and the newest events behind them.
"""

import asyncio
import json
import logging
import time
from typing import Any

from fastapi import APIRouter, Depends, HTTPException, Request

from .. import audit, database, egress, flow_tail, nodes
from ..auth import require_auth
from ..config import config

router = APIRouter()
logger = logging.getLogger("janus.dashboard.flow")

TIERS = ("fast", "big", "flagship")
# How the tier was settled, grouped for the card header. A zone is the sum
# of its janus_auto counters; per-minute rates add, so summing the rates is
# the rate of the sum.
ZONES = {
    "cache": ("poscache_hit", "negcache_hit"),
    "judge": ("judge_ok", "judge_fail", "judge_timeout"),
    "local": ("local_ok", "local_fail"),
    "breaker": ("breaker_skip", "inflight_skip", "inflight_full"),
    "default": (
        "default_tier_used",
        "fallback_default",
        "fallback_online",
        "fallback_online_fail",
    ),
}
# Requests the auto router refused before any pick — so they are not in the
# ring and are read from the counters instead.
REFUSED = ("no_route", "too_large", "disabled_refused")
# /stats/health costs the master two serialized LB calls; at the page's 2s
# cadence that is more often than cooling state needs to refresh. A failed
# poll keeps serving the last good snapshot for a short while only.
HEALTH_TTL_SEC = 5.0
HEALTH_MAX_AGE_SEC = 30.0

FLOW_DEFAULTS = {"enabled": False}

_health_cache: dict[int, tuple[float, dict[str, Any]]] = {}


def _err(status: int, code: str, message: str) -> HTTPException:
    return HTTPException(status, detail={"error": {"code": code, "message": message}})


def _int(value: Any) -> int | None:
    """A plain int — bool is an int in Python and is never a counter."""
    if isinstance(value, bool) or not isinstance(value, int):
        return None
    return value


def _counters(stats: dict[str, Any], sched: dict[str, Any]) -> dict[str, int]:
    """Flatten the cumulative counters both graphs diff, as `name: value`.

    Every value counts since the gateway booted. A name that leaves the
    snapshot (a worker leaving the pool) reads as a decrease downstream and
    yields no rate rather than a wrong one.
    """
    out: dict[str, int] = {}
    auto = stats.get("auto") if isinstance(stats.get("auto"), dict) else {}
    st = auto.get("stats") if isinstance(auto.get("stats"), dict) else {}
    for tier in TIERS:
        value = _int(st.get(f"routed_{tier}"))
        if value is not None:
            out[f"tier:{tier}"] = value
    for zone, names in ZONES.items():
        parts = [_int(st.get(name)) for name in names]
        if any(part is not None for part in parts):
            out[f"zone:{zone}"] = sum(part or 0 for part in parts)
    for name in REFUSED:
        value = _int(st.get(name))
        if value is not None:
            out[f"refused:{name}"] = value
    # "<node>/<provider>": an Erlang node name carries no slash.
    for key, value in (sched.get("dispatch_worker_total") or {}).items():
        node, _, provider = str(key).rpartition("/")
        if node and _int(value) is not None:
            out[f"provnode:{provider}|{node}"] = value
    for reason, value in (sched.get("dispatch_local_total") or {}).items():
        if _int(value) is not None:
            out[f"local:{reason}"] = value
    for worker in sched.get("workers") or []:
        if isinstance(worker, dict) and _int(worker.get("dispatched_total")) is not None:
            out[f"node:{worker.get('node')}"] = worker["dispatched_total"]
    return out


def _route_health(health: dict[str, Any] | None) -> dict[tuple[str, str], dict[str, Any]]:
    """/stats/health rates[] keyed the way a binding is identified:
    (model id, provider id) as strings; an unbound listing has no model id.

    The 1m window carries attempts, failures and cooling (its attempt count
    already is a per-minute rate); `degraded` is only decided on the 5m one.
    """
    out: dict[tuple[str, str], dict[str, Any]] = {}
    for row in (health or {}).get("rates") or []:
        if not isinstance(row, dict):
            continue
        entity = row.get("entity")
        if not isinstance(entity, dict) or entity.get("kind") != "route":
            continue
        model_id = entity.get("model_id")
        key = (str(model_id) if model_id is not None else "", str(entity.get("provider_id")))
        state = out.setdefault(key, {})
        if row.get("window") == "1m":
            state["attempts_1m"] = _int(row.get("attempts"))
            state["failures_1m"] = _int(row.get("failures"))
            state["cooling"] = row.get("cooling") is True
        elif row.get("window") == "5m":
            state["degraded"] = row.get("degraded") is True
    return out


def _binding(
    key: tuple,
    upstream: Any,
    provider: str,
    sample: dict[str, Any],
    cool: dict[tuple[str, str], dict[str, Any]],
    **row: Any,
) -> dict[str, Any]:
    """One route of one tier member, with its live rate and health.

    With the ring on the rate is the binding's attempts over the page
    window; with it off (or on an image that predates the ring) it is the
    1m window /stats/health already keeps per route.
    """
    model_id, provider_id, _ = key
    state = cool.get((model_id or "", provider_id), {})
    ring_on = sample["ring"] is not None
    if ring_on:
        rate = sample["bindings"].get(
            key, 0.0 if sample["covered_sec"] >= flow_tail.MIN_COVER_SEC else None
        )
        source = "events"
    else:
        rate = state.get("attempts_1m")
        source = "health"
    return {
        "model_id": model_id,
        "provider_id": provider_id,
        "provider": provider,
        "upstream": upstream,
        "weight": row.get("weight"),
        "priority": row.get("priority"),
        "enabled": row.get("enabled"),
        "rate": rate,
        "source": source,
        "attempts_1m": state.get("attempts_1m"),
        "failures_1m": state.get("failures_1m"),
        "cooling": state.get("cooling") is True,
        "degraded": state.get("degraded") is True,
    }


def _router_view(
    auto: dict[str, Any],
    rates: dict[str, float | None],
    sample: dict[str, Any],
    catalog: tuple[dict[str, dict], dict[int, list[dict]], dict[str, str]],
    health: dict[str, Any] | None,
) -> dict[str, Any]:
    """The auto-router card: tiers on the left, the bindings of the tier
    members on the right."""
    models, routes, providers = catalog
    tiers = {
        tier: [n for n in (auto.get("tiers") or {}).get(tier) or [] if isinstance(n, str)]
        for tier in TIERS
    }
    event_rates = sample["bindings"]
    cool = _route_health(health)
    members: list[dict[str, Any]] = []
    listed: set[tuple] = set()
    for tier in TIERS:
        for name in tiers[tier]:
            model = models.get(name)
            bindings: list[dict[str, Any]] = []
            for route in routes.get(model["id"], []) if model else []:
                provider_id = str(route["provider_id"])
                key = (str(model["id"]), provider_id, route["upstream_model_id"])
                listed.add(key)
                bindings.append(
                    _binding(
                        key,
                        route["upstream_model_id"],
                        providers.get(provider_id, provider_id),
                        sample,
                        cool,
                        weight=route["weight"],
                        priority=route["priority"],
                        enabled=bool(route["enabled"]),
                    )
                )
            # A binding the ring saw for this member that the catalog does
            # not list: an unbound provider listing, or a route bound since
            # the catalog was read.
            for key in sorted(
                (k for k in event_rates if k[2] == name and k not in listed), key=str
            ):
                bindings.append(_binding(key, key[2], providers.get(key[1], key[1]), sample, cool))
            members.append(
                {
                    "name": name,
                    "tier": tier,
                    "model_id": model["id"] if model else None,
                    "enabled": bool(model["enabled"]) if model else None,
                    "bindings": bindings,
                }
            )
    return {
        "model": auto.get("model"),
        "enabled": auto.get("enabled") is True,
        "routable": auto.get("routable") is True,
        "judge_backend": auto.get("judge_backend"),
        "judge_model": auto.get("judge_model"),
        "default_tier": auto.get("default_tier"),
        "decision_log": auto.get("decision_log") is True,
        "tiers": tiers,
        "tier_rates": {tier: rates.get(f"tier:{tier}") for tier in TIERS},
        "zone_rates": {zone: rates.get(f"zone:{zone}") for zone in ZONES},
        "refused_rates": {name: rates.get(f"refused:{name}") for name in REFUSED},
        "members": members,
    }


def _binding_rate(b: dict[str, Any]) -> float | None:
    """The rate a row shows: a positive event rate, else the 1m health
    attempts (they include direct calls), else whatever is known."""
    if b["rate"] is not None and b["rate"] > 0:
        return b["rate"]
    if b["attempts_1m"] is not None and b["attempts_1m"] > 0:
        return float(b["attempts_1m"])
    return b["rate"] if b["rate"] is not None else b["attempts_1m"]


def _models_view(
    sample: dict[str, Any],
    catalog: tuple[dict[str, dict], dict[int, list[dict]], dict[str, str]],
    health: dict[str, Any] | None,
) -> list[dict[str, Any]]:
    """Every bound model with its routes, for the Model routing card.
    Catalog order; the page ranks by rate. Same binding rows as the
    router view, so ring/health sourcing matches."""
    models, routes, providers = catalog
    cool = _route_health(health)
    out: list[dict[str, Any]] = []
    for name, model in models.items():
        bindings: list[dict[str, Any]] = []
        for route in routes.get(model["id"], []):
            provider_id = str(route["provider_id"])
            key = (str(model["id"]), provider_id, route["upstream_model_id"])
            bindings.append(
                _binding(
                    key,
                    route["upstream_model_id"],
                    providers.get(provider_id, provider_id),
                    sample,
                    cool,
                    weight=route["weight"],
                    priority=route["priority"],
                    enabled=bool(route["enabled"]),
                )
            )
        if not bindings:
            continue
        parts = [_binding_rate(b) for b in bindings]
        rate = None if any(p is None for p in parts) else sum(p or 0.0 for p in parts)
        out.append(
            {
                "name": name,
                "model_id": model["id"],
                "enabled": bool(model["enabled"]),
                "rate": rate,
                "bindings": bindings,
            }
        )
    return out


def _fleet_view(
    sched: dict[str, Any], rates: dict[str, float | None], providers: dict[str, str]
) -> dict[str, Any]:
    """The dispatch card: demand by provider on the left, workers on the
    right, the master's own executions as the fallback row."""
    workers = []
    for worker in sched.get("workers") or []:
        if not isinstance(worker, dict):
            continue
        node = worker.get("node")
        workers.append(
            {
                "node": node,
                "status": worker.get("status"),
                "inflight": _int(worker.get("inflight")),
                "capacity": _int(worker.get("capacity")),
                "effective_capacity": _int(worker.get("effective_capacity")),
                "dispatchable": worker.get("dispatchable") is True,
                "draining": worker.get("draining") is True,
                "would_demote": worker.get("would_demote") is True,
                "health_ewma_ms": worker.get("health_ewma_ms"),
                "region": worker.get("region"),
                "dispatched_total": _int(worker.get("dispatched_total")),
                "rate": rates.get(f"node:{node}"),
            }
        )
    demand: dict[str, dict[str, float | None]] = {}
    for name, rate in rates.items():
        if name.startswith("provnode:"):
            provider, _, node = name[len("provnode:") :].partition("|")
            demand.setdefault(provider, {})[node] = rate
    by_provider = []
    for provider_id, by_node in demand.items():
        values = list(by_node.values())
        by_provider.append(
            {
                "id": provider_id,
                "name": providers.get(provider_id, provider_id),
                "rate": None if any(v is None for v in values) else sum(values),
                "nodes": by_node,
            }
        )
    by_provider.sort(key=lambda p: -(p["rate"] or 0.0))
    local = {
        name[len("local:") :]: rate for name, rate in rates.items() if name.startswith("local:")
    }
    local_total = (
        None if any(v is None for v in local.values()) else sum(local.values()) if local else None
    )
    return {
        "workers": workers,
        "providers": by_provider,
        "local_rates": local,
        "local_rate": local_total,
        "affinity_total": sched.get("affinity_total"),
        "geo_match_total": sched.get("geo_match_total"),
        "capacity_exhausted_total": _int(sched.get("capacity_exhausted_total")),
        "health_demote_total": _int(sched.get("health_demote_total")),
    }


async def _catalog() -> tuple[dict[str, dict], dict[int, list[dict]], dict[str, str]]:
    """Models by name, routes by model id, provider names by id. Small and
    curated tables (binding happens on the Router page), read whole."""
    model_rows, route_rows, provider_rows = await asyncio.gather(
        database.fetch("SELECT id, name, enabled FROM models ORDER BY id"),
        database.fetch(
            "SELECT model_id, provider_id, upstream_model_id, weight, priority, enabled "
            "FROM model_routes ORDER BY model_id, priority, provider_id"
        ),
        database.fetch("SELECT id, name FROM providers ORDER BY id"),
    )
    models = {r["name"]: dict(r) for r in model_rows if r["name"] is not None}
    routes: dict[int, list[dict]] = {}
    for route in route_rows:
        routes.setdefault(route["model_id"], []).append(dict(route))
    providers = {str(r["id"]): r["name"] for r in provider_rows}
    return models, routes, providers


async def _key_labels() -> dict[int, dict[str, Any]]:
    """The agent keys by row id, as the Flow page may name one: its public
    prefix and its comment. Nothing that could authenticate a request is
    read for this page."""
    rows = await database.fetch("SELECT id, prefix, comment FROM api_keys ORDER BY id")
    return {int(r["id"]): {"label": f"{r['prefix']}…", "comment": r["comment"]} for r in rows}


def _token(key_id: Any, labels: dict[int, dict[str, Any]]) -> dict[str, Any]:
    """How the page names a pick's calling token: its public prefix and its
    comment — the key itself is neither read nor returned.

    A pick the gateway recorded without a token says so (an image that
    predates the field). One whose key was deleted since is named by its id
    rather than dropped, so the card's totals still add up.
    """
    if key_id is None:
        return {"id": None, "label": "No token", "comment": None}
    text = str(key_id)
    try:
        known = labels.get(int(key_id))
    except (TypeError, ValueError):
        known = None
    if known is None:
        return {"id": text, "label": f"deleted key #{text}", "comment": None}
    return {"id": text, "label": known["label"], "comment": known["comment"]}


def _agents_view(
    sample: dict[str, Any], labels: dict[int, dict[str, Any]]
) -> dict[str, list[dict[str, Any]]]:
    """The calling tokens of the window, busiest first, one list per graph:
    `any` is every pick (the fleet serves them all), `routed` only what the
    auto router resolved. Both are empty while the ring is off — nothing is
    recorded then, and the page shows tiers and providers instead."""
    out: dict[str, list[dict[str, Any]]] = {}
    for scope in ("any", "routed"):
        rows = [
            {**_token(key_id, labels), "rate": rate}
            for (name, key_id), rate in sample["agents"].items()
            if name == scope
        ]
        rows.sort(key=lambda row: (-(row["rate"] or 0.0), row["label"]))
        out[scope] = rows
    return out


async def _stored_enabled() -> bool | None:
    """The settings row's value — None when no row is stored (the gateway
    then resolves its boot env, or off)."""
    row = await database.fetchrow("SELECT value FROM settings WHERE key = 'flow_tail'")
    if not row:
        return None
    try:
        stored = json.loads(row["value"])
    except (json.JSONDecodeError, TypeError):
        return None
    if isinstance(stored, dict) and isinstance(stored.get("enabled"), bool):
        return stored["enabled"]
    return None


async def _master() -> tuple[dict, str | None] | None:
    """The lowest-id gateway the node monitor last saw as a healthy master,
    with its egress-resolved token — or None when there is none.

    The cached health orders the choice; /stats is then read live, so a
    master that just went down is reported as unreachable rather than
    skipped silently for a different node.
    """
    rows = await database.fetch(
        "SELECT id, name, stats_host, stats_port, stats_token_ciphertext "
        "FROM gateway_nodes WHERE enabled = true ORDER BY id"
    )
    health = nodes.health_data()
    policy_on = await egress.egress_policy_on()
    for row in rows:
        seen = health.get(int(row["id"])) or {}
        if seen.get("status") != "healthy" or seen.get("role") != "master":
            continue
        token = egress.stats_token_for(
            row["stats_host"],
            row["stats_token_ciphertext"],
            config.stats_token,
            policy_on=policy_on,
        )
        if token is None and policy_on:
            continue
        return dict(row), token
    return None


async def _health(node_id: int, row: dict, token: str | None) -> dict[str, Any] | None:
    """/stats/health for one node, cached for HEALTH_TTL_SEC."""
    cached = _health_cache.get(node_id)
    now = time.monotonic()
    if cached and now - cached[0] < HEALTH_TTL_SEC:
        return cached[1]
    res = await nodes.poll_path(row["stats_host"], row["stats_port"], "/stats/health", token)
    if res.get("ok") and isinstance(res.get("body"), dict):
        _health_cache[node_id] = (now, res["body"])
        return res["body"]
    if cached and now - cached[0] < HEALTH_MAX_AGE_SEC:
        return cached[1]
    return None


def forget_node(node_id: int) -> None:
    """Drop everything remembered for a node that left the registry."""
    _health_cache.pop(node_id, None)
    flow_tail.forget_node(node_id)


@router.get("")
async def flow_snapshot(user: dict = Depends(require_auth)):
    """GET /api/flow — one snapshot of both graphs for the first healthy
    master. `available: false` with a `reason` when there is none."""
    picked = await _master()
    stored = await _stored_enabled()
    if picked is None:
        return {"available": False, "reason": "no_healthy_master", "stored_enabled": stored}
    row, token = picked
    node_id = int(row["id"])
    stats, sched, health, catalog, labels = await asyncio.gather(
        nodes.poll_node(node_id, row["stats_host"], row["stats_port"], token),
        nodes.poll_sched(row["stats_host"], row["stats_port"], token),
        _health(node_id, row, token),
        _catalog(),
        _key_labels(),
    )
    if stats.get("status") != "healthy" or not isinstance(stats.get("auto"), dict):
        return {
            "available": False,
            "reason": "master_unreachable",
            "master": {"id": node_id, "name": row["name"]},
            "error": stats.get("error") or f"http {stats.get('http_status')}",
            "stored_enabled": stored,
        }
    sched_body = (
        sched.get("body") if sched.get("ok") and isinstance(sched.get("body"), dict) else {}
    )
    sample = await flow_tail.sample(
        node_id,
        row["stats_host"],
        row["stats_port"],
        token,
        stats=stats,
        counters=_counters(stats, sched_body),
    )
    rates = sample["counters"]
    return {
        "available": True,
        "ts": int(time.time() * 1000),
        "master": {"id": node_id, "name": row["name"]},
        "window_sec": flow_tail.WINDOW_SEC,
        "ready": sample["ready"],
        "partial": sample["partial"],
        "ring": (
            {**sample["ring"], "covered_sec": sample["covered_sec"]} if sample["ring"] else None
        ),
        "ring_error": sample["ring_error"],
        "stored_enabled": stored,
        "sched_error": None if sched.get("ok") else sched.get("error"),
        "router": _router_view(stats["auto"], rates, sample, catalog, health),
        "models": _models_view(sample, catalog, health),
        "fleet": _fleet_view(sched_body, rates, catalog[2]),
        "agents": _agents_view(sample, labels),
        "recent": [
            {**ev, "token": _token(ev.get("key_id"), labels)} for ev in reversed(sample["recent"])
        ],
    }


@router.get("/settings")
async def get_flow_settings(user: dict = Depends(require_auth)):
    """GET /api/flow/settings — the knob as stored; whether the ring is
    actually recording is the gateway's answer (`ring` on the snapshot)."""
    stored = await _stored_enabled()
    return {
        "source": "db" if stored is not None else "default",
        "config": {**FLOW_DEFAULTS, **({"enabled": stored} if stored is not None else {})},
    }


@router.put("/settings")
async def put_flow_settings(request: Request, user: dict = Depends(require_auth)):
    """PUT /api/flow/settings {"enabled": bool} — same flow as every other
    gateway knob: settings row + generation bump. The gateway re-reads its
    settings on its own poll, so the ring starts or stops without a
    restart."""
    body = await request.json()
    if not isinstance(body, dict):
        raise _err(400, "invalid", "body must be an object")
    unknown = set(body) - set(FLOW_DEFAULTS)
    if unknown:
        raise _err(400, "invalid", f"unknown flow settings: {sorted(unknown)}")
    if "enabled" in body and not isinstance(body["enabled"], bool):
        raise _err(400, "invalid", "enabled must be a boolean")
    async with database.transaction() as tx:
        row = await tx.fetchrow("SELECT value FROM settings WHERE key = 'flow_tail' FOR UPDATE")
        current = None
        if row:
            try:
                parsed = json.loads(row["value"])
            except (json.JSONDecodeError, TypeError):
                parsed = None
            current = parsed if isinstance(parsed, dict) else None
        cfg = {**FLOW_DEFAULTS, **(current or {}), **body}
        await tx.execute(
            "INSERT INTO settings (key, value) VALUES ('flow_tail', $1) "
            "ON CONFLICT (key) DO UPDATE SET value = EXCLUDED.value",
            json.dumps(cfg),
        )
        gen = await database.bump_generation(tx)
    audit.log("settings.flow_tail", "flow_tail", f"gen={gen} {body}")
    return {"config": cfg, "generation": gen}
