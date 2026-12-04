#!/usr/bin/env bash
# Wire-level proof for the /stats/logs `workers` section (fleet log
# visibility plan, Task 2): knob off => the JSON has NO `workers` key
# (byte-identical to the pre-relay contract); knob on => the key is
# present and empty on a single-node fleet (no workers to relay).
#
# Boots the gateway on SQLite with no upstream, exactly like
# video_relay_e2e.sh does; read-only against the admin plane.
set -euo pipefail

GW="$(cd "$(dirname "$0")/../.." && pwd)"
# Same preflight as the sibling verification scripts (exit 77 = skip).
for c in erl curl python3; do
  command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c not found (exit 77)"; exit 77; }
done
if ! ls "$GW"/_build/default/lib/*/ebin >/dev/null 2>&1; then
  echo "SKIP: gateway not built (run: rebar3 compile in gateway/)"; exit 77
fi
# The ebins are loaded directly (no release), so a stale default-profile
# build (e.g. after a test-profile-only run) would boot OLD code or fail
# with undef. Let the compiler decide: `rebar3 compile` is a no-op when
# the default build is current and refreshes it otherwise.
if [ "${JANUS_E2E_NO_BUILD:-}" != "1" ]; then
  # A broken build is a FAILURE of the thing under test, never a skip.
  (cd "$GW" && rebar3 compile >/dev/null) || {
    echo "FAIL: rebar3 compile failed (set JANUS_E2E_NO_BUILD=1 to test the ebins as-is)"; exit 1; }
fi
OUT="$(mktemp -d)"
cleanup() {
  kill "${SRV:-}" 2>/dev/null || true
  wait "${SRV:-}" 2>/dev/null || true
  rm -rf "$OUT"
}
trap cleanup EXIT

PORT=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
ADMIN=$(python3 -c 'import socket;s=socket.socket();s.bind(("127.0.0.1",0));print(s.getsockname()[1])')
DB="$OUT/janus.db"
export JANUS_SQLITE_PATH="$DB"
unset JANUS_DB_URL JANUS_DB_HOST
unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_TRACES_ENDPOINT \
      OTEL_EXPORTER_OTLP_METRICS_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT \
      OTEL_EXPORTER_OTLP_HEADERS OTEL_TRACES_EXPORTER \
      OTEL_METRICS_EXPORTER OTEL_LOGS_EXPORTER OTEL_SDK_DISABLED

EBINS=()
for d in "$GW"/_build/default/lib/*/ebin; do EBINS+=(-pa "$d"); done

echo "AGENTKEY" > "$OUT/agent_key.txt"
cat > "$OUT/seed.json" <<JSON
{"agent_api_key": "e2e-logs-agent-key", "providers": [], "settings": {}}
JSON

migrate() {
  erl -noshell "${EBINS[@]}" -eval "
    application:set_env(janus, role, master),
    {ok,_} = application:ensure_all_started(janus_core),
    init:stop()." > "$OUT/migrate.log" 2>&1 || {
    echo "FAIL: migration step exited non-zero"; tail -20 "$OUT/migrate.log"; exit 1; }
}
seed() {
  JANUS_SEED_PATH="$OUT/seed.json" JANUS_API_KEY_PEPPER="e2e-pepper" \
  JANUS_SECRETS_KEY="k1:$(head -c 32 /dev/urandom | base64)" \
  erl -noshell "${EBINS[@]}" -eval "
    application:set_env(janus, role, master),
    {ok,_} = application:ensure_all_started(janus_core),
    ok = janus_seed:from_file(\"$OUT/seed.json\"),
    init:stop()." > "$OUT/seed.log" 2>&1 || {
    echo "FAIL: seed step exited non-zero"; tail -20 "$OUT/seed.log"; exit 1; }
}
migrate
seed
[ -f "$DB" ] || { echo "FAIL: migrations produced no database"; exit 1; }

boot_with_knob() {
  local knob="$1"
  JANUS_WORKER_LOG_RELAY="$knob" \
  JANUS_STATS_TOKEN="e2e-stats-token" \
  erl -noshell "${EBINS[@]}" -eval "
    application:set_env(janus, role, master),
    application:set_env(janus, http_port, $PORT),
    application:set_env(janus, admin_port, $ADMIN),
    {ok,_} = application:ensure_all_started(janus),
    %% Keep the node alive; cleanup() and the loop's explicit kill tear it down.
    receive after 60000 -> ok end,
    init:stop()." > "$OUT/boot-$knob.log" 2>&1 &
  SRV=$!
  for _ in $(seq 1 40); do
    if curl -fsS -o /dev/null -s -H "Authorization: Bearer e2e-stats-token" "http://127.0.0.1:$ADMIN/stats" 2>/dev/null; then
      return 0
    fi
    sleep 0.25
  done
  echo "FAIL: gateway did not come up (knob=$knob)"; tail -20 "$OUT/boot-$knob.log"; exit 1
}

fetch_logs() {
  curl -fsS -H "Authorization: Bearer e2e-stats-token" "http://127.0.0.1:$ADMIN/stats/logs?limit=5"
}

fail=0
for knob in "" "1"; do
  boot_with_knob "$knob"
  if ! body="$(fetch_logs)"; then
    echo "FAIL: /stats/logs unreachable (knob='$knob')"; tail -20 "$OUT/boot-$knob.log"
    fail=1; kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true; continue
  fi
  has_workers="$(printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("workers" in d)')"
  has_events="$(printf '%s' "$body" | python3 -c 'import json,sys; d=json.load(sys.stdin); print("events" in d and "total" in d)')"
  if [ -z "$knob" ]; then
    [ "$has_workers" = "False" ] || { echo "FAIL: knob off but workers key present: $body"; fail=1; }
    [ "$has_events" = "True" ] || { echo "FAIL: knob off lost events/total"; fail=1; }
    echo "knob off : has(workers)=$has_workers keys=$(printf '%s' "$body" | python3 -c 'import json,sys; print(sorted(json.load(sys.stdin)))')"
  else
    [ "$has_workers" = "True" ] || { echo "FAIL: knob on but workers key absent: $body"; fail=1; }
    n="$(printf '%s' "$body" | python3 -c 'import json,sys; print(len(json.load(sys.stdin)["workers"]))')"
    [ "$n" = "0" ] || { echo "FAIL: single-node fleet should relay 0 pages, got $n"; fail=1; }
    echo "knob on  : has(workers)=$has_workers workers=$n"
  fi
  kill "$SRV" 2>/dev/null || true; wait "$SRV" 2>/dev/null || true
done

[ "$fail" = "0" ] && echo "PASS: /stats/logs workers section honours JANUS_WORKER_LOG_RELAY"
exit "$fail"
