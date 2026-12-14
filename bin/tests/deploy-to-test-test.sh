#!/usr/bin/env bash
# Self-test for bin/deploy_to_test.py (Workforce issues 612 and 613): which options go together, what --blank asks
# and does, in what order, when it stops without touching the guest, that nothing replaces the blank snapshot, and
# what STEP 2 says about the bridge's NAT. With a fake `incus` on PATH: no Incus, no network, no guest. Hermetic.
#   ./bin/tests/deploy-to-test-test.sh      exit 0 = all pass
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
exec python3 -I -B "$HERE/deploy-to-test-test.py"
