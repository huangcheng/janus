#!/usr/bin/env bash
# Turnstile roll-guard predicates. SIDE-EFFECT-FREE: defines functions
# only, assigns no configuration, sources nothing — so it is safe to
# source from any script (scripts/deploy/lib.sh for fleet.sh, and the
# deprecated dashboard/scripts/deploy_prod.sh) without clobbering the
# caller's variables. Expects ssh_node (lib.sh) to exist at CALL time.
# --- Turnstile login-gate consistency (2026-12-03 lockout) -----------------
# The dashboard image carries a PUBLIC Turnstile sitekey baked into the SPA
# at build time; the node's running dashboard carries the matching
# TURNSTILE_SECRET in its env. An image WITHOUT a sitekey ships a login page
# with no widget — rolled onto a node whose secret is set, the server gate
# then 403s every login (password AND passkey). fleet.sh refuses that roll
# using these two predicates.
#
# Both are TRI-STATE and FAIL CLOSED: exit 0 = yes, 1 = no, 2 = could not
# determine. A guard that reports "no" when it merely could not look
# (SSH hiccup, image absent, container stopped) silently disables itself,
# so callers MUST treat 2 as "refuse" — never as "no".
#
# The sitekey is read from the image's SPA bundle WITHOUT running a
# container: a throwaway container is created from the image on the node
# that will run it, the bundle is copied out, and the container is
# removed. Pattern: a Cloudflare sitekey is exactly "0x4" + 21 chars (24
# total; public, documented as safe to embed). The trailing
# [^A-Za-z0-9] anchors the END of the key (the bundle's string
# delimiter): without it the pattern would match the first 21 chars of
# any longer lookalike.
# Pull the image on the node, exactly as the roll's rewrite_image does, so
# what is inspected is the registry copy that will actually ship.
pull_node_image() {  # <node> <image> -> 0 / 2
    local host="$1" image="$2"
    ssh_node "$host" "docker pull -q '$image' >/dev/null 2>&1" 2>/dev/null && return 0 || return 2
}

image_has_turnstile_sitekey() {  # <node> <image> -> 0 yes / 1 no / 2 unknown
    local host="$1" image="$2"
    # Inspects the image AS PRESENT ON THE NODE. Callers must pull first
    # (pull_node_image) — a stale cached image under this tag would
    # otherwise stand in for the registry copy that actually ships, since
    # tags can be rebuilt and re-pushed.
    # Remote side answers with a single status: 0 found, 1 not found,
    # 2 could not look (absent, cp/tar failed).
    ssh_node "$host" "
        cid=\$(docker create '$image' 2>/dev/null) || exit 2
        trap 'docker rm -f \$cid >/dev/null 2>&1 || true' EXIT
        docker cp \$cid:/app/spa/dist/assets - 2>/dev/null | tar -xO 2>/dev/null >\$$.bundle || exit 2
        if grep -qaE '0x4[A-Za-z0-9]{21}[^A-Za-z0-9]' \$$.bundle; then rm -f \$$.bundle; exit 0; fi
        rm -f \$$.bundle; exit 1
    " 2>/dev/null
    local rc=$?
    case "$rc" in 0|1) return "$rc" ;; *) return 2 ;; esac
}

# True iff the dashboard the roll WILL CREATE on the node has
# TURNSTILE_SECRET set to a non-empty value. The roll recreates the
# container from compose + the node's .env, so the ONLY trustworthy source
# is the compose-resolved environment — the running container's env may
# predate an edit to .env (the normal way to introduce or remove the
# secret), which is exactly the stale state that must not decide this.
# No fallback to the running container: if compose cannot resolve, the
# answer is UNKNOWN and the caller refuses.
node_has_turnstile_secret() {  # <node> -> 0 yes / 1 no / 2 unknown
    local host="$1" v="" rc=0
    # compose_env.awk is shipped to the node under a private mktemp path
    # (never a predictable name in world-writable /tmp, which another user
    # could pre-create or swap) and removed afterwards. No quoting crosses
    # the ssh boundary. Both stages are checked, explicitly, POSIX-sh safe
    # (no PIPESTATUS: the remote login shell may be dash/ash). The resolved
    # config is captured in a shell VARIABLE — never a file — because it
    # carries every service's secrets in plaintext; only the one asked-for
    # value leaves the node. compose failing (broken file, absent plugin,
    # interpolation error) or awk failing (absent, unreadable program) both
    # yield exit 2 = UNKNOWN, never "no secret".
    local awk_remote=""
    awk_remote="$(ssh_node "$host" "mktemp /tmp/janus_compose_env.XXXXXX" 2>/dev/null)" || return 2
    [[ -n "$awk_remote" ]] || return 2
    ssh_node "$host" "cat > '$awk_remote'" <"${BASH_SOURCE[0]%/*}/compose_env.awk" || {
        ssh_node "$host" "rm -f '$awk_remote'" >/dev/null 2>&1
        return 2
    }
    v="$(ssh_node "$host" "
        cd '${REMOTE_STACK_DIR:-/opt/stacks/janus}' 2>/dev/null || { rm -f '$awk_remote'; exit 2; }
        cfg=\$(docker compose -f docker-compose.yml config 2>/dev/null) || { rm -f '$awk_remote'; exit 2; }
        printf '%s\n' \"\$cfg\" | awk -v svc=dashboard -v var=TURNSTILE_SECRET -f '$awk_remote'; arc=\$?
        rm -f '$awk_remote'; exit \$arc
    " 2>/dev/null)" || rc=$?
    [[ "$rc" -ne 0 ]] && return 2
    [[ -n "$v" ]] && return 0 || return 1
}
