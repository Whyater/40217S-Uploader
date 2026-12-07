#!/usr/bin/env bash
# Retired. The web uploader no longer goes to GitHub Pages (the gh-pages branch). The Cloudflare Worker
# in relay/ hosts web/ behind the team password, and .github/workflows/deploy-relay.yml deploys it.
# This script stays only so old notes that mention it fail loudly instead of publishing anything.
#
#   scripts/publish-web.sh      prints this and exits without changing anything
set -euo pipefail
echo "scripts/publish-web.sh is retired: the web uploader is hosted by the relay Worker (see relay/ and .github/workflows/deploy-relay.yml). Nothing was published." >&2
exit 0
