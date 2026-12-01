# Observability stack (example)

A minimal Prometheus + Tempo + Grafana stack for a Janus deployment.
Nothing here is specific to any one fleet: the files are templates, and
the real values live in the operator's own environment.

## What is here

| File | Purpose |
|---|---|
| `docker-compose.yml.example` | Prometheus + Tempo + Grafana, all bound to `127.0.0.1` on high ports |
| `prometheus.yml.example` | Scrape config; the gateway target arrives over a tunnel |
| `tempo.yaml.example` | OTLP/HTTP receiver + local trace storage |
| `janus-overview.json` | Grafana dashboard, provisions from this file |

## Why the gateway target is a localhost port

The gateway's admin plane (`/metrics`, `/stats`) binds only to docker
bridge addresses on its own host — never to a public interface. So the
scrape target is a **tunnel endpoint**, not the gateway's address:

```
gateway host: 127.0.0.1:8090  --ssh -L-->  observability host: <bridge>:38945
```

An outbound-initiated tunnel means no inbound port is opened on the
gateway, and the admin bearer token never crosses the public internet in
clear. `prometheus.yml.example` points at `<docker-bridge-gateway>:38945`
because Prometheus runs in a container and cannot reach the *host's*
loopback; publish the tunnel on the docker bridge gateway address instead.

## Dashboard

Provision `janus-overview.json` or import it through the UI. Its panels
depend on:

- gateway series (`janus_requests_total`, `janus_request_duration_seconds`,
  `janus_upstream_requests_total`, scheduler and LB series)
- the OTLP exporter series (`janus_otel_export_*`), which are absent until
  the exporter has actually run

A panel showing "No data" for an exporter series is meaningful: it means
nothing has been exported yet. The exporter deliberately omits
`last_success_age_seconds` and `last_error` until they have a real value,
rather than reporting a fabricated 0.

The one exception is the 导出开关 stat: it reads
`janus_otel_export_enabled or on() vector(-1)`, so **-1 = the whole family
is absent** — a build from a lineage without the exporter modules shows red
("导出器缺失") instead of an ambiguous "No data", 0 = exporter present but
switched off, 1 = exporting. A bare `sum(...) or vector(0)` panel cannot
make that distinction: it renders a healthy-looking 0 while the emitter is
missing.

## Dashboards as code

`janus-overview.json` is the source of truth and is kept byte-equal to the
live dashboard (it is a plain export, not hand-formatted). Edit the JSON,
then `GRAFANA_AUTH=user:password ./push_dashboard.sh push janus-overview`;
after a UI edit, `… pull janus-overview` re-exports live into the file.
Grafana's own admin password baked into the compose no longer works (it was
changed in the UI), so `GRAFANA_AUTH` is your own login and is never stored.

## Build provenance

The bottom row answers "what is actually running": `当前构建 (commit)` and
`构建时间 (built_at)` read `janus_build_info{commit,built_at}` — the
`JANUS_GIT_SHA` / `JANUS_BUILD_AT` the build command stamped (every build
path does: the CI `docker` workflow, the operator build script and
`deploy_prod.sh`) — and `Fleet 构建` lists `janus_worker_build_info`, the
sha each pool member reported in its hello. Differing commits in that table
mean a mixed-image fleet; a commit that is not on `main` means production
runs something the repository does not have (how the 2026-11-30 lineage gap
was found — the hard way, by escripting the release's beams).
