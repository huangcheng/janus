#!/usr/bin/env bash
# Flow ring e2e — the per-pick ring behind the dashboard's Flow page:
#
#   1. knob off (the shipped default): /stats carries no `flow` block,
#      /stats/flow answers 404, and requests are served as before;
#   2. the knob flips ON through the settings row with NO restart (the
#      gateway re-reads settings on its own poll);
#   3. every upstream attempt since then is in the ring with its verdict,
#      binding and node outcome; a direct member call carries no verdict;
#      the provider receives exactly the names the picks carry;
#   4. the cursor only ever returns what is newer than its position;
#   5. the knob flips OFF again and the route goes back to 404.
#
# Boots the gateway from _build on SQLite, seeds through the documented
# JSON seed path, points a mock upstream at the recorded bodies, and
# reads the admin plane with no stats token configured (loopback only).
# The knob is flipped the way the dashboard does it: the settings row and
# a config generation bump (there is no dashboard here, so sqlite is written
# directly). Artifacts land in $OUT (default /tmp/janus-flow-e2e). Exit 77
# skips when no build.
set -uo pipefail
GW="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="${OUT:-/tmp/janus-flow-e2e}"
mkdir -p "$OUT"
[ -d "$GW/_build/default/lib/janus_core/ebin" ] || {
  echo "SKIP: build absent - run 'rebar3 compile' in $GW first"; exit 77
}
PORT=18181
ADMIN=18192
MOCK_PORT=18193
DB="$OUT/janus.db"
MOCK_REQS="$OUT/mock_requests.jsonl"
rm -f "$DB" "$DB"-* "$MOCK_REQS"

cat > "$OUT/mock_provider.py" <<'PY'
import json, sys
from http.server import BaseHTTPRequestHandler, HTTPServer
OUT = sys.argv[2]
class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get('content-length', 0))
        raw = self.rfile.read(n)
        with open(OUT, 'a') as f:
            f.write(json.dumps({"path": self.path, "model": json.loads(raw).get("model")}) + "\n")
        body = {"id": "chatcmpl-mock", "object": "chat.completion", "created": 1,
                "model": "mock", "choices": [{"index": 0, "finish_reason": "stop",
                "message": {"role": "assistant", "content": "a white rabbit"}}],
                "usage": {"prompt_tokens": 100, "completion_tokens": 3, "total_tokens": 103}}
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        self.send_header('content-length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
    def log_message(self, *a):
        pass
open(OUT, 'w').close()
HTTPServer(('127.0.0.1', int(sys.argv[1])), H).serve_forever()
PY
python3 "$OUT/mock_provider.py" "$MOCK_PORT" "$MOCK_REQS" 2>/dev/null &
PROVIDER=$!
cleanup() {
  kill "${PROVIDER:-}" "${SRV:-}" 2>/dev/null
  wait "${PROVIDER:-}" "${SRV:-}" 2>/dev/null
}
trap cleanup EXIT

unset JANUS_DB_URL JANUS_DB_HOST JANUS_FLOW_TAIL JANUS_STATS_TOKEN
unset OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_TRACES_ENDPOINT \
      OTEL_EXPORTER_OTLP_METRICS_ENDPOINT OTEL_EXPORTER_OTLP_LOGS_ENDPOINT \
      OTEL_EXPORTER_OTLP_HEADERS OTEL_TRACES_EXPORTER \
      OTEL_METRICS_EXPORTER OTEL_LOGS_EXPORTER OTEL_SDK_DISABLED
export JANUS_SQLITE_PATH="$DB"
EBINS=()
for d in "$GW"/_build/default/lib/*/ebin; do EBINS+=(-pa "$d"); done
erl -noshell "${EBINS[@]}" \
  -eval "
    application:set_env(janus, role, master),
    {ok,_} = application:ensure_all_started(janus_core),
    init:stop()." > "$OUT/migrate.log" 2>&1
if [ ! -f "$DB" ]; then
  echo "FAIL: migrations produced no database"; tail -20 "$OUT/migrate.log"; exit 1
fi

# A no-judge auto router: with `judge_backend: off` every request to the
# virtual name lands in `default_tier`, so the tier a pick carries is known.
# Fixed key so a failing run can be replayed by hand; deliberately NOT
# `sk-`-prefixed — gitleaks treats that shape as a live provider key.
AGENT_KEY="e2e-flowring-agent-key"
cat > "$OUT/seed.json" <<JSON
{
  "agent_api_key": "$AGENT_KEY",
  "providers": [
    {
      "name": "mockprov",
      "base_url": "http://127.0.0.1:$MOCK_PORT",
      "protocol": "openai_chat",
      "keys": ["upstream-secret"],
      "models": ["flow-a", "flow-b"]
    }
  ],
  "settings": {
    "auto_router": {
      "enabled": true,
      "model": "janus-auto",
      "default_tier": "fast",
      "judge_backend": "off",
      "tiers": {"fast": ["flow-a"], "big": ["flow-b"], "flagship": []}
    }
  }
}
JSON
SECRETS_KEY="k1:$(head -c 32 /dev/urandom | base64)"
JANUS_SEED_PATH="$OUT/seed.json" \
JANUS_API_KEY_PEPPER="e2e-pepper" \
JANUS_SECRETS_KEY="$SECRETS_KEY" \
erl -noshell "${EBINS[@]}" \
  -eval "
    application:set_env(janus, role, master),
    {ok,_} = application:ensure_all_started(janus_core),
    case janus_seed:from_file(\"$OUT/seed.json\") of
        ok -> io:format(\"SEEDED~n\");
        Err -> io:format(\"SEED_FAILED ~p~n\", [Err])
    end,
    init:stop()." > "$OUT/seed.log" 2>&1
if ! grep -q SEEDED "$OUT/seed.log"; then
  echo "FAIL: seeding failed"; tail -25 "$OUT/seed.log"; exit 1
fi

# The seed leaves upstream_model_id empty on every route (the public name
# is what goes upstream). Give one binding an explicit id so both cases are
# seen: its picks must name that id, and it is what the provider receives.
python3 - "$DB" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1])
conn.execute(
    "UPDATE model_routes SET upstream_model_id = 'flow-b-upstream' "
    "WHERE model_id = (SELECT id FROM models WHERE name = 'flow-b')"
)
conn.commit()
PY

JANUS_API_KEY_PEPPER="e2e-pepper" \
JANUS_SECRETS_KEY="$SECRETS_KEY" \
erl -noshell "${EBINS[@]}" \
  -eval "
    application:set_env(janus, role, master),
    application:set_env(janus, http_port, $PORT),
    application:set_env(janus, admin_port, $ADMIN),
    {ok,_} = application:ensure_all_started(janus_core),
    {ok,_} = application:ensure_all_started(janus_http),
    io:format(\"READY~n\"),
    timer:sleep(180000),
    halt()." > "$OUT/server.log" 2>&1 < /dev/null &
SRV=$!
for i in $(seq 1 60); do grep -q READY "$OUT/server.log" 2>/dev/null && break; sleep 1; done
if ! grep -q READY "$OUT/server.log"; then
  echo "FAIL: server did not boot"; tail -30 "$OUT/server.log"; exit 1
fi

pass=0; fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1${2:+: $2}"; fail=$((fail+1)); }
BASE="http://127.0.0.1:$PORT"
STATS="http://127.0.0.1:$ADMIN/stats"
AUTH="Authorization: Bearer $AGENT_KEY"
CHAT='{"model":"MODEL","messages":[{"role":"user","content":"hi"}],"max_tokens":5}'

code() { curl -s -o "$1" -w '%{http_code}' "${@:2}"; }
# Says a fact about a JSON file as PASS/FAIL, and counts it.
check() {  # <label> <json-file> <python expression over d>
  local out
  out=$(python3 - "$2" "$3" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
print("PASS" if eval(sys.argv[2]) else "FAIL")
PY
)
  [ "$out" = "PASS" ] && ok "$1" || bad "$1"
}

# The admin plane must be THIS boot's before anything is asserted. A
# leftover gateway from an earlier run on these ports would answer for it
# (this one's listener then fails with eaddrinuse while the data plane
# binds), so wait for a real answer instead of trusting READY. No token
# is configured, so that answer is also the proof that a loopback reader
# is admitted without one.
up=""
for _ in $(seq 1 40); do
  c=$(code "$OUT/stats.json" "$STATS")
  [ "$c" = "200" ] && { up=yes; break; }
  sleep 0.25
done
[ -n "$up" ] || {
  echo "FAIL: admin plane did not answer on :$ADMIN (another instance on these ports?)"
  grep -o 'eaddrinuse' "$OUT/server.log" | head -1
  exit 1
}
ok "no stats token configured: a loopback reader gets the admin plane"
sleep 1

# ---- 1. the shipped default is off --------------------------------------
check "knob off: /stats carries no flow block" "$OUT/stats.json" "'flow' not in d"
c=$(code "$OUT/flow.json" "$STATS/flow?boot_id=&after_idx=0&limit=10")
[ "$c" = "404" ] && check "knob off: /stats/flow answers 404 flow_tail_disabled" "$OUT/flow.json" \
  "d.get('error', {}).get('code') == 'flow_tail_disabled'" || bad "knob off: /stats/flow" "HTTP $c"
for _ in 1 2; do
  c=$(code "$OUT/chat.json" -H "$AUTH" -H 'Content-Type: application/json' \
    -d "${CHAT/MODEL/janus-auto}" "$BASE/v1/chat/completions")
  [ "$c" = "200" ] || bad "request while the knob is off" "HTTP $c $(head -c 200 "$OUT/chat.json")"
done
ok "two auto-router requests served with the knob off"

# ---- 2. flip ON without a restart ---------------------------------------
# The dashboard writes the settings row and bumps the config generation in
# one transaction; do the same here, directly in sqlite.
set_knob() {  # <true|false>
python3 - "$DB" "$1" <<'PY'
import sqlite3, sys
conn = sqlite3.connect(sys.argv[1], timeout=10)
conn.execute(
    "INSERT INTO settings (key, value) VALUES ('flow_tail', ?) "
    "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
    ['{"enabled": %s}' % sys.argv[2]],
)
conn.execute("UPDATE config_meta SET config_generation = config_generation + 1 WHERE id = 1")
conn.commit()
PY
}
BOOT_AT=$(python3 -c "import json; print(json.load(open('$OUT/stats.json'))['started_at'])")
set_knob true
on=""
for _ in $(seq 1 20); do
  code "$OUT/stats.json" "$STATS" > /dev/null
  if python3 -c "import json,sys; d=json.load(open('$OUT/stats.json')); sys.exit(0 if d.get('flow', {}).get('enabled') is True else 1)"; then
    on=yes; break
  fi
  sleep 0.5
done
[ -n "$on" ] && ok "knob on: /stats reports the flow ring within seconds of the settings write" \
  || bad "knob on: /stats never reported the flow block"
check "knob on: the gateway did not restart to pick the setting up" "$OUT/stats.json" \
  "d['started_at'] == $BOOT_AT"
check "knob on: the flow block names the ring bounds" "$OUT/stats.json" \
  "d['flow']['capacity'] == 4000 and d['flow']['next_idx'] == 1"

# ---- 3. every attempt since is in the ring ------------------------------
for _ in 1 2 3; do
  c=$(code "$OUT/chat.json" -H "$AUTH" -H 'Content-Type: application/json' \
    -d "${CHAT/MODEL/janus-auto}" "$BASE/v1/chat/completions")
  [ "$c" = "200" ] || bad "auto-router request" "HTTP $c"
done
ok "three auto-router requests served"
c=$(code "$OUT/chat.json" -H "$AUTH" -H 'Content-Type: application/json' \
  -d "${CHAT/MODEL/flow-b}" "$BASE/v1/chat/completions")
[ "$c" = "200" ] && ok "one direct request served" || bad "direct request" "HTTP $c"
sleep 1
c=$(code "$OUT/flow.json" "$STATS/flow?boot_id=&after_idx=0&limit=500")
[ "$c" = "200" ] || bad "knob on: /stats/flow answers" "HTTP $c"
check "first drain from an unknown boot is a reset that serves from the start" "$OUT/flow.json" \
  "d['reset'] is True and d['gap'] is False and d['oldest_idx'] == 1"
check "the ring holds exactly the four picks, oldest first" "$OUT/flow.json" \
  "[e['idx'] for e in d['events']] == [1, 2, 3, 4] and d['next_idx'] == 5"
expr="all(e['requested'] == 'janus-auto' and e['tier'] == 'fast' and e['decided'] == 'no_judge'"
expr+=" and e['upstream'] is None and e['attempt'] == 1 for e in d['events'][:3])"
check "each auto-router pick carries its tier and binding" "$OUT/flow.json" "$expr"
expr="d['events'][3]['requested'] == 'flow-b' and d['events'][3]['decided'] is None"
expr+=" and d['events'][3]['tier'] == 'big' and d['events'][3]['upstream'] == 'flow-b-upstream'"
check "a direct member call carries no verdict and names its explicit upstream id" "$OUT/flow.json" "$expr"
check "with no workers every pick is a local execution" "$OUT/flow.json" \
  "all(e['outcome'] == 'local' and e['node'] is None for e in d['events'])"
expr="all(isinstance(e['model_id'], str) and isinstance(e['provider_id'], str)"
expr+=" and isinstance(e['ts_ms'], int) and len(e['boot_id']) == 36 for e in d['events'])"
check "a pick carries ids and names as text, and its ring identity" "$OUT/flow.json" "$expr"
# The seeded agent key is the catalog's only key, so its row id is 1: the
# token is named by its id, never by the key that was sent.
check "every pick names the calling token by its key id" "$OUT/flow.json" \
  "all(e['key_id'] == '1' for e in d['events'])"
# What the provider received is the ground truth for a pick's `upstream`.
python3 - "$MOCK_REQS" <<'PY' && ok "the picks named exactly what the provider received" || bad "the picks named what the provider received"
import json, sys
models = [json.loads(line)["model"] for line in open(sys.argv[1])]
raise SystemExit(0 if models == ["flow-a"] * 5 + ["flow-b-upstream"] else 1)
PY

# ---- 4. the cursor ------------------------------------------------------
BOOT=$(python3 -c "import json; print(json.load(open('$OUT/flow.json'))['boot_id'])")
c=$(code "$OUT/flow2.json" "$STATS/flow?boot_id=$BOOT&after_idx=4&limit=500")
check "a reader at the head gets an empty page, no reset and no gap" "$OUT/flow2.json" \
  "d['events'] == [] and d['reset'] is False and d['gap'] is False"
c=$(code "$OUT/flow3.json" "$STATS/flow?boot_id=$BOOT&after_idx=1&limit=500")
check "a reader behind the head gets only the newer picks" "$OUT/flow3.json" \
  "[e['idx'] for e in d['events']] == [2, 3, 4]"
c=$(code "$OUT/flow4.json" "$STATS/flow?boot_id=not-this-boot&after_idx=999&limit=500")
check "a reader from another boot is told to reseed" "$OUT/flow4.json" "d['reset'] is True"

# ---- 5. flip OFF again --------------------------------------------------
set_knob false
off=""
for _ in $(seq 1 20); do
  c=$(code "$OUT/flow5.json" "$STATS/flow?boot_id=$BOOT&after_idx=4&limit=10")
  [ "$c" = "404" ] && { off=yes; break; }
  sleep 0.5
done
[ -n "$off" ] && ok "knob off again: /stats/flow is back to 404" || bad "knob off again: /stats/flow" "HTTP $c"
code "$OUT/stats.json" "$STATS" > /dev/null
check "knob off again: /stats has no flow block" "$OUT/stats.json" "'flow' not in d"
check "the gateway still serves, and still did not restart" "$OUT/stats.json" \
  "d['started_at'] == $BOOT_AT and d['requests_total'] == 6"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
