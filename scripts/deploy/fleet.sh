#!/usr/bin/env bash
# Janus fleet deploy — the ONE ship path for the gateway fleet.
#
#   scripts/deploy/fleet.sh deploy <tag> [--master|--workers|--all] [--dry-run]
#   scripts/deploy/fleet.sh dashboard <tag> [--dry-run]
#   scripts/deploy/fleet.sh rollback [<tag>] [--master|--workers] [--dry-run]
#   scripts/deploy/fleet.sh status
#
# `deploy` rolls a pinned gateway image tag across the nodes, master first,
# one node at a time, health-gating each one; the previous tag is recorded
# BEFORE anything is replaced so `rollback` always has somewhere to go.
# `dashboard` rolls the web console and the Temporal worker (which ships
# inside the same image) together on the master, so the two roles never
# drift a release apart again.
#
# Configuration comes from the environment or from an inventory file
# (JANUS_DEPLOY_INVENTORY, default ~/.janus/deploy/inventory.local) — the
# fleet topology never lives in this repository. See inventory.example.
# A missing variable is an error: there are no site-specific defaults.
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
. "$HERE/lib.sh"

usage() { sed -n '2,15p' "${BASH_SOURCE[0]}" >&2; exit 2; }
CMD="${1:-}"; shift || true

DRY_RUN=0; SCOPE="all"
for arg in "$@"; do
    case "$arg" in
    --workers) SCOPE="workers" ;;
    --master) SCOPE="master" ;;
    --dry-run) DRY_RUN=1 ;;
    --*) die "unknown flag: $arg" ;;
    esac
done

fleet_config

current_tag() {
    ssh_node "$1" "docker inspect janus --format '{{.Config.Image}}'" 2>/dev/null | sed 's/.*://'
}

health_ok() {
    local host="$1" role="$2" url
    if [[ "$role" == "master" ]]; then
        url="http://127.0.0.1:8080/healthz"
    else
        # Workers have no public agent port; their loopback admin plane
        # (JANUS_ADMIN_BIND=127.0.0.1) answers /healthz unauthenticated.
        url="http://127.0.0.1:8090/healthz"
    fi
    ssh_node "$host" "
        docker exec janus wget -qO- $url >/dev/null 2>&1 || exit 1
        got=\$(docker image inspect \"\$(docker inspect janus --format '{{.Image}}')\" --format '{{.Architecture}}')
        want=\$(uname -m); case \"\$want\" in x86_64) want=amd64;; aarch64|arm64) want=arm64;; esac
        [ \"\$got\" = \"\$want\" ] || { echo \"image arch \$got cannot run on a \$want node\" >&2; exit 1; }
    " >/dev/null 2>&1
}

node_arch() {
    # Docker's own naming, so it compares with image metadata.
    local m
    m="$(ssh_node "$1" uname -m 2>/dev/null)"
    case "$m" in x86_64) echo amd64 ;; aarch64 | arm64) echo arm64 ;; *) echo "$m" ;; esac
}

container_healthy() {
    # A container can be "up" in a restart loop (wrong-platform image, exec
    # format error) — and a stale docker-proxy can still answer its port
    # for a moment. Trust only: running, healthcheck healthy when one is
    # defined, and an image architecture the node can actually execute.
    local host="$1" c="$2" info image got want
    info="$(ssh_node "$host" "docker inspect '$c' --format '{{.State.Status}}|{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{.Image}}'" 2>/dev/null)" || return 1
    [[ "$info" == "running|healthy|"* || "$info" == "running||"* ]] || return 1
    image="${info##*|}"
    got="$(ssh_node "$host" "docker image inspect '$image' --format '{{.Architecture}}'" 2>/dev/null)"
    want="$(node_arch "$host")"
    [[ -n "$got" && "$got" == "$want" ]]
}

rewrite_image() {
    # Rewrite ONLY the image line of one compose service, on the node, from
    # an awk program shipped as a file (inlining it through ssh recreates
    # the quoting bugs that once silently rewrote nothing).
    local host="$1" image="$2" svc="$3" file="$4" compose_args="$5"
    ssh_node "$host" "cat > /tmp/janus_set_image.awk" <"$HERE/set_image.awk" || return 1
    ssh_node "$host" "
        set -e
        cd '$REMOTE_STACK_DIR'
        docker pull '$image' >/dev/null
        cp -n $file $file.bak-\$(date +%Y%m%d-%H%M%S)
        awk -v img='$image' -v svc='$svc' -f /tmp/janus_set_image.awk $file > $file.new
        [ -s $file.new ] || { echo 'empty rewrite'; exit 1; }
        grep -q 'image: $image' $file.new || { echo 'rewrite did not apply the target image'; exit 1; }
        mv $file.new $file
        docker compose $compose_args up -d --no-deps '$svc'
    " 2>&1 | grep -vE "orphan containers|^$" || return 1
    # The compose service name is not the container name (the project
    # prefixes it: service `dashboard` runs as `janus-dashboard`), so the
    # running image is read through compose on the node that was just
    # rolled (`$host`, which is a worker for `deploy --workers`), never
    # by the bare service name and never by the master.
    ssh_node "$host" "
        cd '$REMOTE_STACK_DIR'
        cid=\$(docker compose $compose_args ps -q '$svc')
        docker inspect \"\$cid\" --format '   running={{.Config.Image}}'
    "
}

record_state() {
    local prev="$1" tag="$2" node="$3"
    echo "$prev" >"$STATE_DIR/previous-tag"
    echo "$tag" >"$STATE_DIR/current-tag"
    echo "$node" >"$STATE_DIR/last-node"
}

refuse_known_bad() {
    local tag="$1"
    for bad in ${KNOWN_BAD_TAGS:-}; do
        [[ "$tag" == "$bad" ]] && die "refusing tag $tag: it is in KNOWN_BAD_TAGS (crash-loops the master at boot); deploy a fixed build"
    done
}

image_exists() {
    local image="$1"
    docker manifest inspect "$image" >/dev/null 2>&1 && return 0
    # The operator's docker may not be logged in: probe from the master.
    ssh_node "$MASTER_HOST" "docker manifest inspect '$image'" >/dev/null 2>&1 && return 0
    # A tag that exists only on the master (built there, never pushed) is
    # acceptable for the dashboard roll, not for the gateway fleet.
    ssh_node "$MASTER_HOST" "docker image inspect '$image'" >/dev/null 2>&1
}

deploy_node() {
    local host="$1" image="$2" tag="$3"
    local role="worker"; [[ "$host" == "$MASTER_HOST" ]] && role="master"
    local prev; prev="$(current_tag "$host")"
    say ""; say "== $host ($role)"
    say "   current: ${prev:-<none>}"
    say "   target : $tag"
    if [[ "$prev" == "$tag" ]] && health_ok "$host" "$role"; then say "   already on target — healthy, skipping"; return 0; fi
    if [[ "$DRY_RUN" -eq 1 ]]; then say "   (dry-run) would pull $image and recreate janus"; return 0; fi
    record_state "$prev" "$tag" "$host"
    if ! rewrite_image "$host" "$image" janus docker-compose.yml ""; then
        die "$host: pull/recreate FAILED — node may be on a partial state; run: fleet.sh rollback"
    fi
    printf '   health: '
    local ok=0
    for _ in $(seq 1 12); do
        if health_ok "$host" "$role"; then ok=1; break; fi
        sleep 5
    done
    if [[ "$ok" -eq 1 ]]; then say "OK"; return 0; fi
    say "FAILED"
    echo "$prev" >"$STATE_DIR/previous-tag"
    die "$host: health check failed after deploy — STOPPING rollout. Roll back with: fleet.sh rollback"
}

case "$CMD" in
deploy)
    TAG="${1:-}"; [[ -n "$TAG" ]] || usage
    refuse_known_bad "$TAG"
    IMAGE="$GW_IMAGE:$TAG"
    say "== deploy $TAG"; say "== image $IMAGE"; say "== fleet  master=$MASTER_HOST workers=[$WORKER_HOSTS]"
    say ""; say "== verifying the image exists"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        say "   (dry-run) registry check skipped"
    else
        image_exists "$IMAGE" || die "image not found on registry or master: $IMAGE (build and push first)"
        say "   ok"
    fi
    case "$SCOPE" in
    master) deploy_node "$MASTER_HOST" "$IMAGE" "$TAG" ;;
    workers) for h in $WORKER_HOSTS; do deploy_node "$h" "$IMAGE" "$TAG"; done ;;
    all)
        deploy_node "$MASTER_HOST" "$IMAGE" "$TAG"
        for h in $WORKER_HOSTS; do deploy_node "$h" "$IMAGE" "$TAG"; done ;;
    esac
    say ""; say "== deploy complete: $TAG"; say "   rollback with: $0 rollback"
    ;;
dashboard)
    TAG="${1:-}"; [[ -n "$TAG" ]] || usage
    refuse_known_bad "$TAG"
    IMAGE="$DASH_IMAGE:$TAG"
    say "== dashboard + temporal worker -> $IMAGE (master only)"
    web_prev="$(ssh_node "$MASTER_HOST" "docker inspect janus-dashboard --format '{{.Config.Image}}'" 2>/dev/null | sed 's/.*://')"
    worker_prev="$(ssh_node "$MASTER_HOST" "docker inspect janus-worker --format '{{.Config.Image}}'" 2>/dev/null | sed 's/.*://')"
    say "   web console: ${web_prev:-<none>}  temporal worker: ${worker_prev:-<none>}  target: $TAG"
    if [[ "$DRY_RUN" -eq 1 ]]; then
        say "   (dry-run) would roll whichever role is not on target"
    else
        image_exists "$IMAGE" || die "image not found (registry or master): $IMAGE"
        # Turnstile consistency (2026-12-03 lockout): an image with NO
        # sitekey ships a login page without the widget; on a node whose
        # running dashboard has TURNSTILE_SECRET, the server gate would then
        # 403 every login (password AND passkey). Refuse BEFORE anything is
        # replaced. Both halves are read from where they actually live (the
        # image bundle on the node that will run it; the node's running
        # container env) and both are tri-state: UNKNOWN refuses too — a
        # guard that treats "could not look" as "fine" disables itself on
        # the first SSH hiccup and is never overridden. The override below
        # covers only the KNOWN mismatch (secret yes, image no key).
        node_has_turnstile_secret "$MASTER_HOST"; ts_secret=$?
        pull_node_image "$MASTER_HOST" "$IMAGE"; ts_pull=$?
        if [[ "$ts_pull" -eq 0 ]]; then
            image_has_turnstile_sitekey "$MASTER_HOST" "$IMAGE"; ts_sitekey=$?
        else
            ts_sitekey=2
        fi
        if [[ "$ts_secret" -eq 2 ]]; then
            die "refused: could not determine whether the dashboard on $MASTER_HOST has TURNSTILE_SECRET (compose failed to resolve? ssh failed?) — fix the node; UNKNOWN is never overridden"
        fi
        if [[ "$ts_sitekey" -eq 2 ]]; then
            die "refused: could not pull/inspect $IMAGE for a Turnstile sitekey on $MASTER_HOST — fix the pull or the image; UNKNOWN is never overridden"
        fi
        if [[ "$ts_secret" -eq 0 && "$ts_sitekey" -eq 1 ]]; then
            # Literal "1" only: ALLOW_TURNSTILE_MISMATCH=0 must mean OFF.
            if [[ "${ALLOW_TURNSTILE_MISMATCH:-0}" != "1" ]]; then
                die "refused: $IMAGE carries NO Turnstile sitekey but the dashboard on $MASTER_HOST has TURNSTILE_SECRET set — every login would 403. Rebuild with --build-arg VITE_TURNSTILE_SITEKEY=<public sitekey>, or unset TURNSTILE_SECRET on the node first (ALLOW_TURNSTILE_MISMATCH=1 overrides)."
            fi
            say "   WARN: rolling a sitekey-less dashboard onto a node with TURNSTILE_SECRET (ALLOW_TURNSTILE_MISMATCH=1)"
        fi
        mkdir -p "$STATE_DIR"; echo "${web_prev:-none}" >"$STATE_DIR/previous-dashboard-tag"; echo "$TAG" >"$STATE_DIR/current-dashboard-tag"
        # Each role rolls on its own: a half-finished roll (web done, worker
        # not) must be resumable by re-running this command, and the worker
        # must not depend on the web console having been off-target.
        # Same tag is not proof of a converged roll: a wrong-platform image
        # crash-loops under the tag it was built for, and a re-run must heal
        # it rather than report "already on target". Re-pull the manifest in
        # that case — the registry copy may have been rebuilt under the tag.
        if [[ "$web_prev" != "$TAG" ]] || ! container_healthy "$MASTER_HOST" janus-dashboard; then
            rewrite_image "$MASTER_HOST" "$IMAGE" dashboard docker-compose.yml "" || die "dashboard roll FAILED (previous tag recorded: ${web_prev:-none})"
        else
            say "   web console already on target"
        fi
        if [[ "$worker_prev" != "$TAG" ]] || ! container_healthy "$MASTER_HOST" janus-worker; then
            rewrite_image "$MASTER_HOST" "$IMAGE" janus-worker deploy/docker-compose.temporal.yml "-f docker-compose.yml -f deploy/docker-compose.temporal.yml" || die "temporal worker roll FAILED — web is on $TAG, worker is not; re-run: $0 dashboard $TAG"
        else
            say "   temporal worker already on target"
        fi
        printf '   web health: '
        ok=0; for _ in $(seq 1 12); do
            container_healthy "$MASTER_HOST" janus-dashboard && { ok=1; break; }
            sleep 5
        done
        [[ "$ok" -eq 1 ]] && say "OK" || die "web console did not become healthy after the roll"
    fi
    ;;
rollback)
    TAG="${1:-}"
    # Only a leading non-flag argument is the tag; `rollback --master` means
    # "previous tag, master only".
    if [[ -n "$TAG" && "$TAG" != --* ]]; then shift; else TAG=""; fi
    [[ -n "$TAG" ]] || TAG="$(cat "$STATE_DIR/previous-tag" 2>/dev/null || true)"
    [[ -n "$TAG" && "$TAG" != "none" ]] || die "no previous-tag recorded and no tag given"
    refuse_known_bad "$TAG"
    IMAGE="$GW_IMAGE:$TAG"
    say "== rollback to $TAG ($SCOPE)"
    case "$SCOPE" in
    master) deploy_node "$MASTER_HOST" "$IMAGE" "$TAG" ;;
    workers) for h in $WORKER_HOSTS; do deploy_node "$h" "$IMAGE" "$TAG"; done ;;
    all) deploy_node "$MASTER_HOST" "$IMAGE" "$TAG"; for h in $WORKER_HOSTS; do deploy_node "$h" "$IMAGE" "$TAG"; done ;;
    esac
    say "== rollback complete: $TAG"
    ;;
status)
    say "== fleet (ssh)"
    for h in $MASTER_HOST $WORKER_HOSTS; do
        role="worker"; [[ "$h" == "$MASTER_HOST" ]] && role="master"
        printf '   %-10s %-7s tag=%s running=%s\n' "$h" "$role" "$(current_tag "$h")" "$(ssh_node "$h" "docker inspect janus --format '{{.State.Status}}'" 2>/dev/null)"
    done
    say "== dashboard (master)"
    ssh_node "$MASTER_HOST" "docker inspect janus-dashboard janus-worker --format '{{.Name}} {{.Config.Image}}'" 2>/dev/null |
        sed -E 's#^/##; s#/[^/ ]*:#: #' | sed 's/^/   /'
    ;;
*) usage ;;
esac
