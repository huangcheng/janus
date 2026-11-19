#!/usr/bin/env bash
# E2E: the /v1/responses face accepts OpenAI-style BARE built-in tools.
#
# This is the end-to-end proof for the 2026-11-19 qwen-code fix. qwen's
# webSearch side-request sends `{tools:[{type:"web_search"}]}` (no
# config object) — legal OpenAI Responses shape, rejected by
# Responses-family upstreams as `tools[0].web_search 不能为空`. The
# gateway now completes the shape at the door and refuses
# cross-protocol hops loudly instead of forwarding them to a chat
# validator.
#
# Nothing is mocked except the provider (the real wire contract). The
# mock RECORDS every request it receives, so the assertions read what
# the upstream actually got — not what the gateway thinks it sent.
#
# Usage:  ./scripts/verification/responses_builtin_tools_e2e.sh
#         OUT=/some/dir ./scripts/verification/responses_builtin_tools_e2e.sh
#
# Artifacts: server.log, mock.log, mock_requests.jsonl, result.txt.
# Exit 77 when the environment cannot run it.
set -u -o pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
GW="$(cd "$HERE/../.." && pwd)"
OUT="${OUT:-${TMPDIR:-/tmp}/janus-resp-tools-e2e}"
mkdir -p "$OUT"

for tool in erl curl python3; do
  command -v "$tool" >/dev/null 2>&1 || { echo "SKIP: $tool not found"; exit 77; }
done
[ -d "$GW/_build/default/lib/janus_core/ebin" ] || {
  echo "SKIP: build absent - run 'rebar3 compile' in $GW first"; exit 77
}

EBINS=(); for d in "$GW"/_build/default/lib/*/ebin; do EBINS+=(-pa "$d"); done

PORT=18380
MOCK_PORT=18391
DB="$OUT/janus.db"
REQS="$OUT/mock_requests.jsonl"
rm -f "$DB" "$DB"-* "$REQS"

pass=0; fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1${2:+: $2}"; fail=$((fail+1)); }
check() { # name expected actual
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2] got [$3]"; fi
}

AGENT_KEY="sk-e2e-agent-key-$RANDOM"

# ---------------------------------------------------------------- fixtures
# Mock provider: records every POST (path + parsed body) to $REQS, then
# answers per dialect. The SSE shapes are the ones the gateway's stream
# machinery already parses (shared with otel_spans_e2e.sh).
cat > "$OUT/mock_provider.py" <<'PY'
import json, sys, threading
from http.server import BaseHTTPRequestHandler, HTTPServer

REQS = sys.argv[2]

class H(BaseHTTPRequestHandler):
    def do_POST(self):
        n = int(self.headers.get('content-length', 0))
        raw = self.rfile.read(n)
        try:
            body = json.loads(raw)
        except Exception:
            body = {"unparseable": True}
        auth = self.headers.get("authorization") or ""
        with open(REQS, "a") as f:
            # Full body subset: the door RE-ENCODES the request whenever
            # it completes a tool, so the assertions must be able to see
            # a dropped/overwritten model/input/store/stream — a tools-only
            # record could not (ocr review on this script). The auth header
            # is recorded as a SHAPE (scheme + masked), never the secret:
            # a missing/trimmed Authorization on any hop is exactly the
            # "No API-key provided" failure class seen live.
            f.write(json.dumps({
                "path": self.path,
                "tools": body.get("tools"),
                "model": body.get("model"),
                "input": body.get("input"),
                "store": body.get("store"),
                "stream": body.get("stream"),
                "auth": (auth.split(" ")[0] + " *" + str(len(auth)))
                    if auth else "ABSENT",
            }, sort_keys=True) + "\n")
        wants_stream = body.get("stream") is True
        if self.path.startswith("/resp"):
            if wants_stream:
                created = {"type": "response.created",
                           "response": {"id": "resp_e2e", "model": "mock-resp"}}
                delta = {"type": "response.output_text.delta",
                         "delta": "hi", "item_id": "msg_1", "output_index": 0}
                done = {"type": "response.completed",
                        "response": {"id": "resp_e2e", "model": "mock-resp",
                                     "usage": {"input_tokens": 10, "output_tokens": 2}}}
                self.send_response(200)
                self.send_header('content-type', 'text/event-stream')
                self.end_headers()
                for ev, b in (("response.created", created),
                              ("response.output_text.delta", delta),
                              ("response.completed", done)):
                    self.wfile.write(("event: " + ev + "\ndata: "
                                      + json.dumps(b) + "\n\n").encode())
                    self.wfile.flush()
                return
            self.send_response(200)
            self.send_header('content-type', 'application/json')
            payload = json.dumps({"id": "resp_e2e", "object": "response",
                                  "model": "mock-resp", "output": [],
                                  "usage": {"input_tokens": 10,
                                            "output_tokens": 2}}).encode()
            self.send_header('content-length', str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)
            return
        # /chat — openai_chat dialect
        if wants_stream:
            chunk = {"id": "chatcmpl-e2e", "object": "chat.completion.chunk",
                     "model": "mock-chat",
                     "choices": [{"index": 0, "delta": {"content": "hi"},
                                  "finish_reason": None}],
                     "usage": {"prompt_tokens": 5, "completion_tokens": 1}}
            self.send_response(200)
            self.send_header('content-type', 'text/event-stream')
            self.end_headers()
            self.wfile.write(("data: " + json.dumps(chunk) + "\n\n").encode())
            self.wfile.flush()
            self.wfile.write(b"data: [DONE]\n\n")
            self.wfile.flush()
            return
        self.send_response(200)
        self.send_header('content-type', 'application/json')
        payload = json.dumps({"id": "chatcmpl-e2e", "object": "chat.completion",
                              "model": "mock-chat",
                              "choices": [{"index": 0,
                                           "message": {"role": "assistant",
                                                       "content": "hi"},
                                           "finish_reason": "stop"}],
                              "usage": {"prompt_tokens": 5,
                                        "completion_tokens": 1}}).encode()
        self.send_header('content-length', str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)

    def log_message(self, *a):
        pass

HTTPServer(("127.0.0.1", int(sys.argv[1])), H).serve_forever()
PY
python3 "$OUT/mock_provider.py" "$MOCK_PORT" "$REQS" 2>/dev/null &
MOCK=$!

# Two providers on different protocols; `dual-model` rides BOTH so the
# route bias is observable, `mock-resp` / `mock-chat` are single-protocol.
cat > "$OUT/seed.json" <<JSON
{
  "agent_api_key": "$AGENT_KEY",
  "providers": [
    {
      "name": "respprov",
      "base_url": "http://127.0.0.1:$MOCK_PORT/resp",
      "protocol": "openai_responses",
      "keys": ["upstream-secret"],
      "models": ["mock-resp", "dual-model"]
    },
    {
      "name": "chatprov",
      "base_url": "http://127.0.0.1:$MOCK_PORT/chat",
      "protocol": "openai_chat",
      "keys": ["upstream-secret"],
      "models": ["mock-chat", "dual-model"]
    }
  ],
  "settings": {
    "translate": {
      "built_in_tools_require_native": true
    }
  }
}
JSON

SECRETS_KEY="k1:$(head -c 32 /dev/urandom | base64)"
# ONE database for BOTH boots: the seed boot must write the same
# JANUS_SQLITE_PATH the serving boot reads, or the server starts on an
# empty DB and every request 401s.
unset JANUS_DB_URL JANUS_DB_HOST
export JANUS_SQLITE_PATH="$DB"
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
grep -q SEEDED "$OUT/seed.log" || {
  echo "FAIL: seeding failed"; tail -25 "$OUT/seed.log"; kill "$MOCK" 2>/dev/null; exit 1; }

JANUS_API_KEY_PEPPER="e2e-pepper" \
JANUS_SECRETS_KEY="$SECRETS_KEY" \
erl -noshell "${EBINS[@]}" \
  -eval "
    application:set_env(janus, role, master),
    application:set_env(janus, http_port, $PORT),
    {ok,_} = application:ensure_all_started(janus_core),
    {ok,_} = application:ensure_all_started(janus_http),
    io:format(\"READY~n\"),
    timer:sleep(150000),
    halt()." > "$OUT/server.log" 2>&1 &
SRV=$!
cleanup() { kill "$SRV" "$MOCK" 2>/dev/null; wait "$SRV" "$MOCK" 2>/dev/null; }
trap cleanup EXIT INT TERM
for i in $(seq 1 60); do grep -q READY "$OUT/server.log" 2>/dev/null && break; sleep 1; done
grep -q READY "$OUT/server.log" || {
  echo "FAIL: server did not boot"; tail -30 "$OUT/server.log"; exit 1; }
sleep 2

BASE="http://127.0.0.1:$PORT"
AUTH="Authorization: Bearer $AGENT_KEY"

# The Nth recorded mock request (1-based) as pretty JSON.
mock_tools() { # n
  python3 -c "
import json,sys
lines=[json.loads(l) for l in open('$REQS')]
i=int(sys.argv[1])-1
print(json.dumps(lines[i], sort_keys=True) if 0<=i<len(lines) else 'MISSING')
" "$1"
}
mock_count() { wc -l < "$REQS" | tr -d ' '; }
# One upstream POST per case: a delta mismatch names the case that
# emitted the extra call (failover retry, probe) instead of corrupting
# the NEXT case's diff (ocr review on this script).
assert_delta() { # label before after expected
  if [ "$(( $2 + $3 ))" = "$4" ]; then ok "$1"; else bad "$1" "expected $3 new POST(s), got $(( $4 - $2 ))"; fi
}

# ---------------------------------------------------------------- B1
# qwen-code's EXACT call: streaming, bare web_search, dual-routed model.
# Must land on the responses provider with the shape completed.
N0=$(mock_count)
B1=$(curl -s -o "$OUT/b1.sse" -w "%{http_code}" -X POST "$BASE/v1/responses" \
  -H "$AUTH" -H 'content-type: application/json' \
  -d '{"model":"dual-model","input":"search for qwen code cli","stream":true,
       "store":false,"tools":[{"type":"web_search"}]}')
check "B1 qwen bare web_search streams (http)" "200" "$B1"
assert_delta "B1 exactly one upstream POST" "$N0" 1 "$(mock_count)"
check "B1 upstream got the completed shape, body intact" \
  '{"auth": "Bearer *22", "input": "search for qwen code cli", "model": "dual-model", "path": "/resp/responses", "store": false, "stream": true, "tools": [{"type": "web_search", "web_search": {}}]}' \
  "$(mock_tools 1)"

# ---------------------------------------------------------------- B2
# NON-streaming on the dual model: the built-in bias must still pick the
# responses route (the old behavior landed on chat and died at the
# upstream's function-object validator).
N1=$(mock_count)
B2=$(curl -s -o "$OUT/b2.json" -w "%{http_code}" -X POST "$BASE/v1/responses" \
  -H "$AUTH" -H 'content-type: application/json' \
  -d '{"model":"dual-model","input":"search","stream":false,"store":false,
       "tools":[{"type":"web_search"},{"type":"web_extractor"}]}')
check "B2 non-stream bare pair (http)" "200" "$B2"
assert_delta "B2 exactly one upstream POST" "$N1" 1 "$(mock_count)"
check "B2 upstream got both completed, on the responses route" \
  '{"auth": "Bearer *22", "input": "search", "model": "dual-model", "path": "/resp/responses", "store": false, "stream": false, "tools": [{"type": "web_search", "web_search": {}}, {"type": "web_extractor", "web_extractor": {}}]}' \
  "$(mock_tools 2)"

# ---------------------------------------------------------------- B3
# Chat-only model: the built-in tool cannot be served cross-protocol —
# the gateway must refuse LOCALLY (distinct code, type named in the
# message) and the provider must never see the request.
N2=$(mock_count)
B3=$(curl -s -o "$OUT/b3.json" -w "%{http_code}" -X POST "$BASE/v1/responses" \
  -H "$AUTH" -H 'content-type: application/json' \
  -d '{"model":"mock-chat","input":"search","stream":true,"store":false,
       "tools":[{"type":"web_search"}]}')
check "B3 cross-protocol refused (http)" "400" "$B3"
grep -q "built_in_tool_requires_native" "$OUT/b3.json" \
  && ok "B3 distinct error code" || bad "B3 distinct error code" "$(cat "$OUT/b3.json")"
grep -q "'web_search'" "$OUT/b3.json" \
  && ok "B3 error names the tool type" || bad "B3 error names the tool type" "$(cat "$OUT/b3.json")"
check "B3 provider never saw the request" "$N2" "$(mock_count)"

# ---------------------------------------------------------------- B4
# Already-configured form: verbatim passthrough, function tool untouched.
N3=$(mock_count)
B4=$(curl -s -o "$OUT/b4.sse" -w "%{http_code}" -X POST "$BASE/v1/responses" \
  -H "$AUTH" -H 'content-type: application/json' \
  -d '{"model":"mock-resp","input":"search","stream":true,"store":false,
       "tools":[
         {"type":"web_search","web_search":{"enable":true,"search_strategy":"standard"}},
         {"type":"function","name":"get_weather","parameters":{"type":"object"}}
       ]}')
check "B4 configured form streams (http)" "200" "$B4"
assert_delta "B4 exactly one upstream POST" "$N3" 1 "$(mock_count)"
check "B4 config preserved verbatim, function untouched" \
  '{"auth": "Bearer *22", "input": "search", "model": "mock-resp", "path": "/resp/responses", "store": false, "stream": true, "tools": [{"type": "web_search", "web_search": {"enable": true, "search_strategy": "standard"}}, {"name": "get_weather", "parameters": {"type": "object"}, "type": "function"}]}' \
  "$(mock_tools 3)"

# ---------------------------------------------------------------- summary
printf '%s\n' "--- $pass passed, $fail failed ---" | tee "$OUT/summary.txt"
echo "$pass passed, $fail failed" > "$OUT/result.txt"
[ "$fail" -eq 0 ]
