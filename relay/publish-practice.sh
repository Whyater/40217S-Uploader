#!/usr/bin/env bash
# Puts the practice page (one .html file) in the relay's private store, where only a signed-in team member can open it.
# The file itself is private: it never goes into this repository, a release or a log. Run it again with a newer file to
# replace the page; nothing has to be deployed and open browsers get the new one the next time the tab is opened.
#
#   relay/publish-practice.sh <page.html>            needs the computer with the wrangler login
#   relay/publish-practice.sh <page.html> --local    into wrangler's local store, for "wrangler dev"
set -euo pipefail
page="${1:-}"
where="${2:---remote}"
if [ ! -f "$page" ] || { [ "$where" != --remote ] && [ "$where" != --local ]; }; then
  echo "usage: relay/publish-practice.sh <page.html> [--local]" >&2
  exit 2
fi
relay="$(cd "$(dirname "$0")" && pwd -P)"
page="$(cd "$(dirname "$page")" && pwd -P)/$(basename "$page")"
case "$page" in
  "$(dirname "$relay")"/*) echo "Keep the page outside this repository: the repository is public." >&2; exit 1 ;;
esac
size=$(wc -c < "$page" | tr -d ' ')
if [ "$size" -gt 25000000 ]; then echo "The page is $size bytes; the store takes 25 MB at most." >&2; exit 1; fi
if ! head -c 300 "$page" | grep -qi '<!doctype html'; then echo "That is not a web page." >&2; exit 1; fi
sha=$(shasum -a 256 "$page" | cut -d' ' -f1)
cd "$relay"
export WRANGLER_SEND_METRICS=false
npx --yes wrangler@4.162.0 kv key put "practice/page" --binding MAP "$where" --path "$page" \
  --metadata "{\"sha256\":\"$sha\",\"updated\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\"}" > /dev/null
npx --yes wrangler@4.162.0 kv key list --binding MAP "$where" --prefix "practice/" | grep -q "$sha" \
  || { echo "The store does not show the new page. Run this again." >&2; exit 1; }
echo "Published: $size bytes, fingerprint ${sha:0:12}. The tab shows it within a minute or so."
