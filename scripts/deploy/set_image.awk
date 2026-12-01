# Rewrite ONLY the image line of the given compose service.
# Usage: awk -v img=NEW -v svc=janus -f set_image.awk docker-compose.yml
#
# The compose files pin the image as a literal on the service block (they
# do not read an image variable), and the master's compose carries several
# services — so the rewrite is SCOPED to that block, never a global sed.
/^  [a-zA-Z0-9_-]+:$/ {
    s = $1
    sub(/:$/, "", s)
    cur = s
}
cur == svc && /^    image:/ {
    print "    image: " img
    next
}
{ print }
