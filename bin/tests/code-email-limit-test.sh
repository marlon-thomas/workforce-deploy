#!/usr/bin/env bash
# Self-test for the sign-in server's limit on code emails (Workforce issue 347, ADR-0039): the decision, and the
# blueprint's policies run as authentik runs them against stand-ins. Hermetic: python3 only.
#   ./bin/tests/code-email-limit-test.sh      exit 0 = all pass
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 -I -B "$HERE/code-email-limit-test.py"
