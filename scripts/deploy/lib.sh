#!/usr/bin/env bash
# Shared by scripts/deploy/*.sh — configuration with NO site defaults.
#
# Every value comes from the environment, or from the inventory file named
# by JANUS_DEPLOY_INVENTORY (default ~/.janus/deploy/inventory.local, which
# is gitignored on the operator's machine — see inventory.example). The
# legacy variable names the operator file already uses (MASTER_HOST, …) are
# accepted as aliases so that file keeps working unchanged.
set -uo pipefail

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

INVENTORY="${JANUS_DEPLOY_INVENTORY:-$HOME/.janus/deploy/inventory.local}"
if [[ -n "${JANUS_DEPLOY_INVENTORY:-}" ]]; then
    [[ -f "$INVENTORY" ]] || die "JANUS_DEPLOY_INVENTORY points at a missing file: $INVENTORY"
    # shellcheck source=/dev/null
    . "$INVENTORY"
elif [[ -f "$INVENTORY" ]]; then
    # shellcheck source=/dev/null
    . "$INVENTORY"
fi

# New names win; the legacy inventory names are the fallback.
MASTER_HOST="${JANUS_MASTER_HOST:-${MASTER_HOST:-}}"
WORKER_HOSTS="${JANUS_WORKER_HOSTS:-${WORKER_HOSTS:-}}"
GW_IMAGE="${JANUS_GW_IMAGE:-${GW_IMAGE:-}}"
DASH_IMAGE="${JANUS_DASH_IMAGE:-${DASH_IMAGE:-}}"
REMOTE_STACK_DIR="${JANUS_REMOTE_STACK_DIR:-${REMOTE_STACK_DIR:-/opt/stacks/janus}}"
STATE_DIR="${JANUS_STATE_DIR:-${STATE_DIR:-$HOME/.janus/state}}"
KNOWN_BAD_TAGS="${JANUS_KNOWN_BAD_TAGS:-${KNOWN_BAD_TAGS:-}}"
mkdir -p "$STATE_DIR"

# require <var>… — fail with the exact names that are missing.
require() {
    local missing=() v
    for v in "$@"; do
        [[ -n "${!v:-}" ]] || missing+=("$v")
    done
    if (( ${#missing[@]} )); then
        die "missing configuration: ${missing[*]} — set them in the environment or in $INVENTORY (see scripts/deploy/inventory.example)"
    fi
}
fleet_config() { require MASTER_HOST WORKER_HOSTS GW_IMAGE; }

ssh_node() {
    local host="$1"; shift
    timeout "${SSH_TIMEOUT:-300}" ssh -o ConnectTimeout=10 -o BatchMode=yes "$host" "$@"
}

# Turnstile roll-guard predicates (side-effect-free; also sourced by the
# deprecated dashboard/scripts/deploy_prod.sh): scripts/deploy/turnstile_guard.sh
# shellcheck source=turnstile_guard.sh
. "${BASH_SOURCE[0]%/*}/turnstile_guard.sh"
