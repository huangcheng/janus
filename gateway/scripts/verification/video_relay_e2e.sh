#!/usr/bin/env bash
# Video relay e2e — the full local-file path for video input (v0.4):
#
#   1. a `purpose=video` upload answers a SIGNED public content URL;
#   2. that URL serves the bytes with no bearer (and honours Range);
#   3. a tampered signature is refused like a missing file;
#   4. a chat `video_url` pointing at that URL passes through
#      byte-identical to a chat-protocol provider whose binding is
#      flagged `video_input` (the mock records the body);
#   5. the same request against an UNflagged binding is refused before
#      dispatch (400 video_input_unavailable) and never reaches the
#      provider; a text-only request to it still succeeds;
#   6. purpose=video with a non-video MIME is refused at upload.
#
# Boots the gateway from _build on SQLite, seeds through the documented
# JSON seed path, flags one route through sqlite3 (the seed predates the
# column), points a mock upstream at the recorded bodies. Artifacts land
# in $OUT (default /tmp/janus-video-e2e). Exit 77 skips when no build.
set -uo pipefail
GW="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
OUT="${OUT:-/tmp/janus-video-e2e}"
mkdir -p "$OUT"
[ -d "$GW/_build/default/lib/janus_core/ebin" ] || {
  echo "SKIP: build absent - run 'rebar3 compile' in $GW first"; exit 77
}
PORT=18180
ADMIN=18190
MOCK_PORT=18191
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
            f.write(json.dumps({"path": self.path, "body": json.loads(raw)}) + "\n")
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

unset JANUS_DB_URL JANUS_DB_HOST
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

# Two bound names on the same mock provider; only `video-model` gets the
# leg flag (set below, after the seed — the seed predates the column).
# Fixed so a failing run can be replayed by hand; deliberately NOT
# `sk-`-prefixed — gitleaks treats that shape as a live provider key.
AGENT_KEY="e2e-videorelay-agent-key"
echo "$AGENT_KEY" > "$OUT/agent_key.txt"
cat > "$OUT/seed.json" <<JSON
{
  "agent_api_key": "$AGENT_KEY",
  "providers": [
    {
      "name": "mockprov",
      "base_url": "http://127.0.0.1:$MOCK_PORT",
      "protocol": "openai_chat",
      "keys": ["upstream-secret"],
      "models": ["video-model", "plain-model"]
    }
  ],
  "settings": {
    "files": {"enabled": true, "video_url_ttl_s": 300, "retention_days": 1}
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
sqlite3 "$DB" "UPDATE model_routes SET video_input = 1 WHERE model_id = (SELECT id FROM models WHERE name = 'video-model')"
[ "$(sqlite3 "$DB" "SELECT count(*) FROM model_routes WHERE video_input = 1")" = "1" ] || {
  echo "FAIL: could not flag the video route"; exit 1
}

mkdir -p "$OUT/files"
JANUS_FILES_FS_ROOT="$OUT/files" \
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
    timer:sleep(120000),
    halt()." > "$OUT/server.log" 2>&1 &
SRV=$!
for i in $(seq 1 60); do grep -q READY "$OUT/server.log" 2>/dev/null && break; sleep 1; done
if ! grep -q READY "$OUT/server.log"; then
  echo "FAIL: server did not boot"; tail -30 "$OUT/server.log"; exit 1
fi
sleep 2

pass=0; fail=0
ok()  { echo "PASS $1"; pass=$((pass+1)); }
bad() { echo "FAIL $1${2:+: $2}"; fail=$((fail+1)); }
BASE="http://127.0.0.1:$PORT"
AUTH="Authorization: Bearer $AGENT_KEY"

# ---- 1. upload --------------------------------------------------------
# 64 "frames" of deterministic bytes; not a real mp4 — the relay never
# decodes, so the content only has to round-trip.
head -c 4096 /dev/urandom > "$OUT/video.bin"
printf -- '--b\r\nContent-Disposition: form-data; name="purpose"\r\n\r\nvideo\r\n' > "$OUT/mp.bin"
printf -- '--b\r\nContent-Disposition: form-data; name="file"; filename="clip.mp4"\r\nContent-Type: video/mp4\r\n\r\n' >> "$OUT/mp.bin"
cat "$OUT/video.bin" >> "$OUT/mp.bin"
printf -- '\r\n--b--\r\n' >> "$OUT/mp.bin"
code=$(curl -s -o "$OUT/upload.json" -w '%{http_code}' -H "$AUTH" -H 'Content-Type: multipart/form-data; boundary=b' --data-binary @"$OUT/mp.bin" "$BASE/v1/files")
[ "$code" = "200" ] && ok "upload purpose=video -> 200" || bad "upload purpose=video" "HTTP $code $(head -c 200 "$OUT/upload.json")"
URL=$(python3 -c "import json; print(json.load(open('$OUT/upload.json')).get('url',''))")
FID=$(python3 -c "import json; print(json.load(open('$OUT/upload.json')).get('id',''))")
case "$URL" in
  *"/v1/files/$FID/content?exp="*"&sig="*) ok "upload answer carries a signed url bound to the file id" ;;
  *) bad "signed url in upload answer" "$URL" ;;
esac
[ "$(python3 -c "import json; print(json.load(open('$OUT/upload.json')).get('purpose',''))")" = "video" ] && ok "file object purpose=video" || bad "file object purpose"

# ---- 2. public fetch + Range -------------------------------------------
code=$(curl -s -o "$OUT/fetched.bin" -D "$OUT/fetch.hdr" -w '%{http_code}' "$URL")
[ "$code" = "200" ] && cmp -s "$OUT/video.bin" "$OUT/fetched.bin" && ok "signed url serves the exact bytes with no bearer" || bad "signed fetch" "HTTP $code"
grep -qi '^content-type: video/mp4' "$OUT/fetch.hdr" && ok "content-type video/mp4" || bad "content-type" "$(grep -i content-type "$OUT/fetch.hdr")"
grep -qi '^accept-ranges: bytes' "$OUT/fetch.hdr" && ok "accept-ranges: bytes advertised" || bad "accept-ranges"
code=$(curl -s -o "$OUT/range.bin" -D "$OUT/range.hdr" -w '%{http_code}' -H 'Range: bytes=10-19' "$URL")
want=$(python3 -c "print(open('$OUT/video.bin','rb').read()[10:20].hex())")
got=$(python3 -c "print(open('$OUT/range.bin','rb').read().hex())")
[ "$code" = "206" ] && [ "$want" = "$got" ] && ok "Range bytes=10-19 -> 206 with the exact slice" || bad "range request" "HTTP $code"
grep -qi "^content-range: bytes 10-19/4096" "$OUT/range.hdr" && ok "content-range names the full size" || bad "content-range" "$(grep -i content-range "$OUT/range.hdr")"
code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Range: bytes=5000-' "$URL")
[ "$code" = "416" ] && ok "unsatisfiable range -> 416" || bad "unsatisfiable range" "HTTP $code"
code=$(curl -s -o /dev/null -w '%{http_code}' -H "$AUTH" "$BASE/v1/files/$FID/content")
[ "$code" = "200" ] && ok "bearer path still serves the owner" || bad "bearer fetch" "HTTP $code"

# ---- 3. tampered / wrong-id signatures ---------------------------------
badurl=$(python3 -c "
u='$URL'; s=u.split('&sig=')[1]; print(u.replace(s, ('0' if s[0]!='0' else '1') + s[1:]))")
code=$(curl -s -o /dev/null -w '%{http_code}' "$badurl")
[ "$code" = "404" ] && ok "tampered signature -> 404 (same as missing)" || bad "tampered signature" "HTTP $code"
code=$(curl -s -o /dev/null -w '%{http_code}' -H "$AUTH" "$BASE/v1/files/file-does-not-exist/content?exp=9999999999&sig=00")
[ "$code" = "404" ] && ok "unknown id -> 404" || bad "unknown id" "HTTP $code"

# ---- 4. chat video_url passes through to a flagged binding -------------
BODY=$(python3 -c "import json; print(json.dumps({'model':'video-model','messages':[{'role':'user','content':[{'type':'text','text':'what is in this video?'},{'type':'video_url','video_url':{'url':'$URL'}}]}],'max_tokens':20}))")
code=$(curl -s -o "$OUT/chat.json" -w '%{http_code}' -H "$AUTH" -H 'Content-Type: application/json' -d "$BODY" "$BASE/v1/chat/completions")
[ "$code" = "200" ] && ok "chat with video_url -> 200 on the flagged binding" || bad "chat video_url" "HTTP $code $(head -c 200 "$OUT/chat.json")"
python3 - "$MOCK_REQS" "$URL" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
hit = [r for r in reqs if r["path"].endswith("/chat/completions") and
       any(p.get("type") == "video_url" for m in r["body"].get("messages", []) for p in (m.get("content") or []) if isinstance(p, dict))]
same = [r for r in hit if r["body"]["messages"][0]["content"][1]["video_url"]["url"] == sys.argv[2]]
print("PASS provider received the video_url part byte-identical" if same and len(hit) == 1
      else f"FAIL video_url passthrough: {len(hit)} hit(s), {len(same)} identical")
PY
grep -q '^PASS' <(python3 - "$MOCK_REQS" "$URL" <<'PY'
import json, sys
reqs = [json.loads(l) for l in open(sys.argv[1]) if l.strip()]
hit = [r for r in reqs if any(p.get("type") == "video_url" for m in r["body"].get("messages", []) for p in (m.get("content") or []) if isinstance(p, dict))]
same = [r for r in hit if r["body"]["messages"][0]["content"][1]["video_url"]["url"] == sys.argv[2]]
print("PASS" if same and len(hit) == 1 else "FAIL")
PY
) && pass=$((pass+1)) || { fail=$((fail+1)); }

# ---- 5. unflagged binding refuses before dispatch ----------------------
before=$(wc -l < "$MOCK_REQS")
BODY2=$(python3 -c "import json; print(json.dumps({'model':'plain-model','messages':[{'role':'user','content':[{'type':'text','text':'hi'},{'type':'video_url','video_url':{'url':'$URL'}}]}],'max_tokens':5}))")
code=$(curl -s -o "$OUT/plain.json" -w '%{http_code}' -H "$AUTH" -H 'Content-Type: application/json' -d "$BODY2" "$BASE/v1/chat/completions")
[ "$code" = "400" ] && grep -q 'video_input_unavailable' "$OUT/plain.json" && ok "video to an unflagged binding -> 400 video_input_unavailable" || bad "unflagged binding" "HTTP $code $(head -c 200 "$OUT/plain.json")"
[ "$(wc -l < "$MOCK_REQS")" = "$before" ] && ok "the refused request never reached the provider" || bad "refused request leaked to the provider"
code=$(curl -s -o /dev/null -w '%{http_code}' -H "$AUTH" -H 'Content-Type: application/json' -d '{"model":"plain-model","messages":[{"role":"user","content":"hi"}],"max_tokens":5}' "$BASE/v1/chat/completions")
[ "$code" = "200" ] && ok "text-only to the unflagged binding still -> 200" || bad "text-only on unflagged" "HTTP $code"

# ---- 6. MIME allowlist --------------------------------------------------
printf -- '--b\r\nContent-Disposition: form-data; name="purpose"\r\n\r\nvideo\r\n--b\r\nContent-Disposition: form-data; name="file"; filename="x.png"\r\nContent-Type: image/png\r\n\r\nnotapng\r\n--b--\r\n' > "$OUT/png.bin"
code=$(curl -s -o "$OUT/png.json" -w '%{http_code}' -H "$AUTH" -H 'Content-Type: multipart/form-data; boundary=b' --data-binary @"$OUT/png.bin" "$BASE/v1/files")
[ "$code" = "400" ] && grep -q 'unsupported_video_type' "$OUT/png.json" && ok "purpose=video with image/png -> 400 unsupported_video_type" || bad "mime allowlist" "HTTP $code $(head -c 200 "$OUT/png.json")"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
