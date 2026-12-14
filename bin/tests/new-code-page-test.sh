#!/usr/bin/env bash
# Self-test for "Send a new code" on the sign-in page (branding/authentik-templates/if/flow.html; Workforce issues 290 and
# 347): the page's own script, run against a stand-in page and a server that decides with the real rule
# (sign-in-code-email-limit.py). Hermetic: node and python3 only; without node it is SKIPPED.
#   ./bin/tests/new-code-page-test.sh      exit 0 = all pass
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
if ! command -v node >/dev/null 2>&1; then echo "new code page self-test: SKIPPED (no node)"; exit 0; fi
TZ=UTC exec node "$HERE/new-code-page-test.js"
