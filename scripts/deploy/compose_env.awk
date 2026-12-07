# Print the value of one environment variable for one compose service, from
# `docker compose config` output. Invoked on the node as:
#   docker compose -f docker-compose.yml config | awk -v svc=dashboard -v var=TURNSTILE_SECRET -f compose_env.awk
# Shipped as a file (like set_image.awk) so no quoting crosses the ssh
# boundary. Compose renders env values as `KEY: value` (or quoted); the
# surrounding quotes, if any, are stripped.
$0 ~ "^  " svc ":" { in_svc = 1; next }
/^[^ ]/ { in_svc = 0 }
# env entries sit at 4+ spaces (under `environment:`), so match the indent
# by length rather than literally.
in_svc && match($0, /^ */) && RLENGTH >= 4 && substr($0, RLENGTH + 1, length(var) + 1) == var ":" {
    v = substr($0, RLENGTH + length(var) + 2)
    sub(/^ */, "", v)
    gsub(/^["']|["']$/, "", v)
    print v
    exit
}
