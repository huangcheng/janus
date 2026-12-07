#!/usr/bin/env bash
# The Turnstile login gate has two halves that must agree: the dashboard
# image carries a PUBLIC sitekey baked into the SPA at build time, and the
# node's env carries the matching TURNSTILE_SECRET. An image with NO
# sitekey ships a login page without the widget; rolled onto a node whose
# secret is set, the server gate then 403s every login (password AND
# passkey). That is how the console was locked out on 2026-12-03.
#
# fleet.sh refuses that roll. This script pins the two pure predicates the
# refusal rests on, against images built from THIS tree:
#
#   image_has_turnstile_sitekey <image>   -> exit 0 iff the SPA bundle carries a sitekey
#   node_has_turnstile_secret  <ssh-host> -> exit 0 iff the running dashboard has TURNSTILE_SECRET
#
# Usage (from the repo root; needs docker, and ssh for the node half):
#   scripts/verification/turnstile_roll_guard.sh [--node <ssh-alias>]
#
# Exit 77 = skipped (docker missing / no images to test), 1 = FAIL, 0 = PASS.
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../.." && pwd)"
# shellcheck source=../deploy/lib.sh
source "$REPO_ROOT/scripts/deploy/lib.sh"

command -v docker >/dev/null 2>&1 || { echo "SKIP: docker not found"; exit 77; }
for f in image_has_turnstile_sitekey node_has_turnstile_secret; do
  type "$f" >/dev/null 2>&1 || { echo "FAIL: $f is not defined in scripts/deploy/lib.sh"; exit 1; }
done

fail=0
ok()   { echo "ok    $*"; }
bad()  { echo "FAIL  $*"; fail=1; }

# --- image predicate, against a fixture image built here (no network) -----
# The predicate inspects the image ON A NODE via ssh_node. The fixtures
# live on the local daemon, so stand in for ssh_node with a local runner
# for this section only (restored before the node section).
ssh_node() { local host="$1"; shift; bash -c "$*"; }

# Two tiny images that differ only in the SPA bundle: one carries a sitekey,
# one does not. Pattern-only fixtures: the real key is never used.
CTX="$(mktemp -d)"
trap 'rm -rf "$CTX"' EXIT
mk_fixture() {  # mk_fixture <name> <bundle-body>
  mkdir -p "$CTX/$1/app/spa/dist/assets"
  printf '%s' "$2" >"$CTX/$1/app/spa/dist/assets/login-TESTTEST.js"
  printf 'FROM busybox\nCOPY app /app\n' >"$CTX/$1/Dockerfile"
  docker build -q -t "turnstile-guard-fixture:$1" "$CTX/$1" >/dev/null 2>&1
}
# Cloudflare sitekeys are exactly 24 chars: "0x4" + 21 (verified against a
# live key and the 1x…/3x… test keys). A 25-char lookalike must NOT match —
# an off-by-one here silently disables the guard for every real image.
mk_fixture withkey 'const k="0x4AAAAAfixture000000000";size:"flexible";'
mk_fixture nokey   'const k="";needsHumanCheck=false;'
mk_fixture offby1  'const k="0x4AAAAAfixture0000000000";size:"flexible";'
if ! docker image inspect turnstile-guard-fixture:withkey >/dev/null 2>&1 \
   || ! docker image inspect turnstile-guard-fixture:nokey >/dev/null 2>&1 \
   || ! docker image inspect turnstile-guard-fixture:offby1 >/dev/null 2>&1; then
  echo "SKIP: could not build fixture images (busybox pull failed?)"; exit 77
fi

tri() {  # tri <want:0|1|2> <image> <label>
  local want="$1" image="$2" label="$3" got
  image_has_turnstile_sitekey local "$image"; got=$?
  if [[ "$got" -eq "$want" ]]; then ok "$label -> $want"; else bad "$label: wanted $want, got $got"; fi
}
tri 0 turnstile-guard-fixture:withkey "image WITH a sitekey -> yes"
tri 1 turnstile-guard-fixture:nokey   "image WITHOUT a sitekey -> no"
tri 1 turnstile-guard-fixture:offby1  "25-char lookalike -> no (pattern is exactly 0x4 + 21)"
tri 2 turnstile-guard-fixture:no-such-image "image that cannot be created -> UNKNOWN (never 'no')"
# restore the real ssh_node for the node section
unset -f ssh_node
# shellcheck source=../deploy/lib.sh
source "$REPO_ROOT/scripts/deploy/lib.sh"

# --- node predicate (optional; needs an ssh alias) -------------------------
NODE=""
[[ "${1:-}" == "--node" && -n "${2:-}" ]] && NODE="$2"
if [[ -n "$NODE" ]]; then
  # Tri-state, and the script must not report a node it could not read as
  # "safe to roll" (that is the fail-open the guard exists to prevent).
  node_has_turnstile_secret "$NODE"; nrc=$?
  case "$nrc" in
    0) ok "node $NODE: running dashboard HAS TURNSTILE_SECRET (a sitekey-less image must be refused there)" ;;
    1) ok "node $NODE: running dashboard has NO TURNSTILE_SECRET (a sitekey-less image is safe to roll)" ;;
    *) bad "node $NODE: could not determine TURNSTILE_SECRET (rc=$nrc) — fleet.sh would refuse the roll" ;;
  esac
else
  echo "skip  node predicate (pass --node <ssh-alias> to exercise it)"
fi
# Full sequence as fleet.sh runs it, against a real registry tag:
#   --image <node-alias> <image:tag>   (pull, then inspect)
NNODE=""; NIMG=""
i=1
while [[ $i -le $# ]]; do
  if [[ "${!i:-}" == "--image" ]]; then
    j=$((i+1)); k=$((i+2)); NNODE="${!j:-}"; NIMG="${!k:-}"
  fi
  i=$((i+1))
done
if [[ -n "$NNODE" && -n "$NIMG" ]]; then
  pull_node_image "$NNODE" "$NIMG"; prc=$?
  image_has_turnstile_sitekey "$NNODE" "$NIMG"; irc=$?
  # A tag that exists neither in the registry nor on the node is UNKNOWN
  # (never "sitekey-less"): that is the fail-closed answer, so it is a pass.
  case "$prc:$irc" in
    0:0) ok "pull+inspect -> has sitekey" ;;
    0:1) ok "pull+inspect -> sitekey-less (fleet.sh would refuse on a node with the secret)" ;;
    2:2) ok "pull+inspect -> UNKNOWN for an unobtainable tag (fleet.sh refuses; fail-closed)" ;;
    *)   bad "pull+inspect -> pull rc=$prc inspect rc=$irc (inconsistent tri-state)" ;;
  esac
fi

# --- compose_env.awk against a local fixture of `docker compose config` ----
# Env entries sit at 6 spaces under `environment:`; the service header at 2.
AWK="$REPO_ROOT/scripts/deploy/compose_env.awk"
fixture_cfg() {
  printf '%s\n' \
    'services:' \
    '  janus:' \
    '    environment:' \
    '      TURNSTILE_SECRET: "belongsto-other-service"' \
    '  dashboard:' \
    '    environment:' \
    '      JANUS_ZDBBL: "8192"' \
    '      TURNSTILE_SECRET: "s3cret-value"' \
    '      TURNSTILE_HOSTNAMES: janus.example.test' \
    '    extra_hosts:' \
    '      - janus=127.0.0.1' \
    'networks:' \
    '  default:'
}
got="$(fixture_cfg | awk -v svc=dashboard -v var=TURNSTILE_SECRET -f "$AWK")"
[[ "$got" == "s3cret-value" ]] && ok "compose_env.awk: dashboard's TURNSTILE_SECRET found (6-space env, quotes stripped)" || bad "compose_env.awk: got '$got'"
got="$(fixture_cfg | awk -v svc=janus -v var=TURNSTILE_SECRET -f "$AWK")"
[[ "$got" == "belongsto-other-service" ]] && ok "compose_env.awk: scoped to the named service (not the first match in the file)" || bad "compose_env.awk: service scoping wrong, got '$got'"
got="$(fixture_cfg | awk -v svc=dashboard -v var=TURNSTILE_HOSTNAMES -f "$AWK")"
[[ "$got" == "janus.example.test" ]] && ok "compose_env.awk: unquoted value, after a quoted one" || bad "compose_env.awk: unquoted value, got '$got'"
got="$(fixture_cfg | awk -v svc=dashboard -v var=ABSENT -f "$AWK")"
[[ -z "$got" ]] && ok "compose_env.awk: absent var -> empty" || bad "compose_env.awk: absent var returned '$got'"

# Production's dashboard service sources its env via `env_file:` (not an
# inline `environment:` block). Pin that \`docker compose config\` RESOLVES
# env_file entries into the rendered config — the predicate depends on it,
# and a compose version that stopped doing so would flip the guard to "no
# secret" on every real node. Skipped (77) when docker compose is absent.
if docker compose version >/dev/null 2>&1; then
  ECTX="$(mktemp -d)"; trap 'rm -rf "$CTX" "$ECTX"' EXIT
  printf 'TURNSTILE_SECRET=from-envfile\n' >"$ECTX/.env.dash"
  cat >"$ECTX/docker-compose.yml" <<'YML'
services:
  janus:
    image: busybox
    env_file: .env
  dashboard:
    image: busybox
    env_file: .env.dash
YML
  printf 'X=1\n' >"$ECTX/.env"
  got="$(cd "$ECTX" && docker compose -f docker-compose.yml config 2>/dev/null | awk -v svc=dashboard -v var=TURNSTILE_SECRET -f "$AWK")"
  [[ "$got" == "from-envfile" ]] && ok "docker compose config resolves env_file into the rendered env (production shape)" \
    || bad "env_file NOT resolved by docker compose config: got '$got' — the guard would read 'no secret' on every real node"
  got="$(cd "$ECTX" && docker compose -f docker-compose.yml config 2>/dev/null | awk -v svc=janus -v var=TURNSTILE_SECRET -f "$AWK")"
  [[ -z "$got" ]] && ok "env_file stays scoped to its service" || bad "env_file leaked across services: got '$got'"
else
  echo "skip  env_file resolution (docker compose not available here)"
fi

# node_has_turnstile_secret must be UNKNOWN (never "no") when compose
# cannot resolve — a broken compose file must read as "refuse the roll".
# Runs in the CURRENT shell so `fail` is set (a subshell could only print).
_saved_ssh_node="$(declare -f ssh_node)"
ssh_node() { local h="$1"; shift; bash -c "$*"; }
_saved_stack="${REMOTE_STACK_DIR:-}"; REMOTE_STACK_DIR="/nonexistent-$(basename "$0")"
node_has_turnstile_secret x-nonexistent 2>/dev/null </dev/null; nrc=$?
[[ -n "$_saved_stack" ]] && REMOTE_STACK_DIR="$_saved_stack" || unset REMOTE_STACK_DIR
eval "$_saved_ssh_node"
[[ "$nrc" -eq 2 ]] && ok "node predicate: unresolvable compose -> UNKNOWN (fail-closed)" \
  || bad "node predicate: unresolvable compose gave rc=$nrc (must be 2)"

docker image rm -f turnstile-guard-fixture:withkey turnstile-guard-fixture:nokey turnstile-guard-fixture:offby1 >/dev/null 2>&1 || true
[[ "$fail" -eq 0 ]] && echo "PASS: turnstile roll-guard predicates" || echo "FAIL: turnstile roll-guard predicates"
exit "$fail"
