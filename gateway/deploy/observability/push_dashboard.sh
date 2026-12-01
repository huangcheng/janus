#!/usr/bin/env bash
# Dashboards-as-code for gateway/deploy/observability/*.json.
#
#   push  — POST the committed JSON to Grafana (overwrite).
#   pull  — Export the live dashboard into the committed file (drops the
#           server-managed id/version), so the twin can be re-synced after
#           a UI edit.
#
# Auth: GRAFANA_AUTH="user:password" (or user:service-account-token) —
# never committed; the Grafana admin password baked in the compose no
# longer works (changed in the UI), so use your own login.
#
#   GRAFANA_AUTH=cheng:… ./push_dashboard.sh push janus-overview
#   GRAFANA_AUTH=cheng:… ./push_dashboard.sh pull janus-overview
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GRAFANA_URL="${GRAFANA_URL:-https://grafana.wuhan.dev}"
mode="${1:-}"; uid="${2:-janus-overview}"

case "$mode" in
  push)
    file="$here/$uid.json"
    python3 - "$file" > /tmp/dashboard-body.json <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d.pop("id", None); d.pop("version", None)
json.dump({"dashboard": d, "overwrite": True,
           "message": "dashboards-as-code push of " + sys.argv[1].rsplit("/", 1)[-1]},
          sys.stdout, ensure_ascii=False)
EOF
    curl -sS -m 30 -u "$GRAFANA_AUTH" -H "Content-Type: application/json" \
      -X POST --data @/tmp/dashboard-body.json "$GRAFANA_URL/api/dashboards/db"
    rm -f /tmp/dashboard-body.json
    echo
    ;;
  pull)
    curl -sS -m 30 -u "$GRAFANA_AUTH" "$GRAFANA_URL/api/dashboards/uid/$uid" |
      python3 - "$here/$uid.json" <<'EOF'
import json, sys
d = json.load(sys.stdin)["dashboard"]
d.pop("id", None); d.pop("version", None)
json.dump(d, open(sys.argv[1], "w"), ensure_ascii=False, indent=1)
print("wrote", sys.argv[1], "panels:", sum(1 for p in d["panels"] if p.get("type") != "row"))
EOF
    ;;
  *)
    sed -n '2,15p' "${BASH_SOURCE[0]}" >&2; exit 2 ;;
esac
