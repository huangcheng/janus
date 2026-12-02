# Deploying Janus

One ship path for the fleet: `scripts/deploy/fleet.sh`. It talks to the
nodes over the operator's ssh aliases, reads the topology from an
inventory file that never enters git, and carries no site defaults.

```
scripts/deploy/fleet.sh status                       # every node's running tag + the dashboard roles
scripts/deploy/fleet.sh deploy <tag> [--master|--workers|--all] [--dry-run]
scripts/deploy/fleet.sh dashboard <tag> [--dry-run]  # web console + Temporal worker, together
scripts/deploy/fleet.sh rollback [<tag>] [--master|--workers] [--dry-run]
```

## Configuration

Copy `inventory.example` to `~/.janus/deploy/inventory.local` (or point
`JANUS_DEPLOY_INVENTORY` at it) and fill in the ssh aliases, the image
repositories and the remote stack directory. A missing variable is an
error naming exactly what is missing. The legacy variable names of an
older `inventory.local` (`MASTER_HOST`, `WORKER_HOSTS`, `GW_IMAGE`,
`DASH_IMAGE`, `REMOTE_STACK_DIR`, `KNOWN_BAD_TAGS`) still work as aliases.

## What a roll guarantees

- The image tag must exist (registry manifest, or on the master for a
  locally built dashboard image) **before** any node is touched; a tag in
  `JANUS_KNOWN_BAD_TAGS` is refused outright.
- The previous tag is written to `$JANUS_STATE_DIR/previous-tag` before the
  first replacement, so `rollback` always has somewhere to go, even after
  an interrupted roll.
- Master first, then workers one at a time; each node is health-gated
  (`/healthz` on the master's agent port, the worker's loopback admin plane).
  The gate also rejects a container that is restarting, unhealthy, or running
  an image whose architecture the node cannot execute — a locally built
  `arm64` image on an `amd64` host dies with `exec format error` while the
  port can still be answered for a moment, and a failure stops the rollout
  with the remaining nodes untouched.
- Re-running a roll for a tag the node already runs is a convergence check,
  not a no-op: a crash-looping container is re-pulled and recreated.
- Only the `image:` line of the target compose service is rewritten (an awk
  program shipped as a file), with a timestamped copy of the compose file
  beside it.
- `dashboard` rolls the web console and the Temporal worker (which ships
  inside the same image) in one go, because they drift silently otherwise.

## Building

`fleet.sh` deploys; it does not build. Build with the gateway `Dockerfile`
(`--build-arg JANUS_GIT_SHA=<sha> --build-arg JANUS_BUILD_AT=<rfc3339>`) and
push under the full commit sha, or let the CI `docker` workflow publish to
GHCR. Provenance of whatever runs is one Prometheus query away:
`janus_build_info{commit, built_at}` per node, `janus_worker_build_info` for
the pool as the master sees it.
