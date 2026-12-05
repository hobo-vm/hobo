#!/bin/bash
# The hobo.gsquared.app docs site: an Astro Starlight project in site/, whose pages are the
# Markdown in docs/site/ and docs/features/. Its Worker, domain and certificate are all in
# site/wrangler.jsonc, so the first deploy makes them; this Mac must be signed in to Cloudflare
# once, with `npx wrangler login` in site/.
#
# Usage: site.sh build      check the pages and build the site into site/dist
#        site.sh preview    serve it with live reload from docs/, and open it in the browser
#        site.sh deploy     build it, then publish it to hobo.gsquared.app
#
# `make release` runs deploy once a release is out, so the site describes the hobo people have
# installed; `make site-deploy` runs it for a fix to the pages between releases.

set -euo pipefail
cd "$(dirname "$0")/../site"
self="../scripts/$(basename "$0")" # this script, from site/

die() { echo "site.sh: $*" >&2; exit 1; }
command -v npm >/dev/null || die "npm is not installed (brew install node)"

case "${1:-}" in
    build) npm ci --silent && npm run build ;;
    preview) npm ci --silent && npm run dev -- --open ;;
    deploy) npm ci --silent && npm run build && npx wrangler deploy ;;
    *) sed -n '/^# Usage/,/^$/p' "$self" | sed -e '$d' -e 's/^# \{0,1\}//' >&2; exit 64 ;;
esac
