# Rewrite ONLY the image line of the given compose service.
# Usage: awk -v img=NEW -v svc=janus -f set_image.awk docker-compose.yml
#
# The compose files pin the image as a literal on the service block (they
# do not read an image variable), and the master's compose carries several
# services — so the rewrite is SCOPED to that block, never a global sed.
#
# CRLF tolerated: one overlay (deploy/docker-compose.temporal.yml) was
# written on a Mac with CRLF endings, and a header regex anchored on `$`
# silently matched nothing there — the rewrite then failed its own
# "target applied" check instead of moving the wrong service. The CR is
# stripped from $0 itself so `$1` keeps its field semantics (the service
# name without the leading indent), and re-added on output.
{
    crl = ($0 ~ /\r$/)
    sub(/\r$/, "")
    if ($0 ~ /^  [a-zA-Z0-9_-]+:$/) {
        s = $1
        sub(/:$/, "", s)
        cur = s
    }
    if (cur == svc && $0 ~ /^    image:/) {
        print "    image: " img (crl ? "\r" : "")
        next
    }
    print $0 (crl ? "\r" : "")
}
