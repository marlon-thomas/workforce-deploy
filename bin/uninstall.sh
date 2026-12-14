#!/usr/bin/env bash
# uninstall.sh — stop and remove the stack (deployment-spec §B3).
# Refuses to delete data without the final backup it makes first + typed confirmation.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] || { echo "No .env here. Run ./bin/install.sh first."; exit 1; }
# shellcheck disable=SC1091
. ./.env

# Docker daemon selection (rootless-aware) lives in ONE place: bin/lib/common.sh.
# shellcheck source=lib/common.sh
. ./bin/lib/common.sh
use_docker_socket

echo "This will stop the Workforce system on this machine."
echo "Data (database, evidence, configuration) is KEPT unless you choose removal below."
echo ""
echo "Step 1 — making a final backup…"
BACKED_UP=1
backup_before_change final || BACKED_UP=0
[ "$BACKED_UP" -eq 1 ] || echo "The final backup FAILED (the reason is just above). The system is stopped anyway, and its data stays."

echo ""
echo "Step 2 — stopping the system…"
docker compose down

echo ""
echo "Everything is stopped. Data volumes (database, evidence, branding) remain on disk."
echo "To start again later: docker compose up -d"
echo ""
# No backup, no deleting: the volumes are then the only copy of the data.
if [ "$BACKED_UP" -eq 0 ]; then
  echo "The final backup failed, so the data can't be deleted from here: what is on the disk may be the only copy."
  echo "To delete it, start the system again, put right what stopped the backup, then run ./bin/uninstall.sh again."
  echo "If nothing on this server is worth keeping, this deletes it for good, with no backup: docker compose down -v"
  exit 1
fi
printf 'Do you also want to DELETE all data (final dump is in ./backups)? Type DELETE-DATA to continue: '
read -r CONFIRM
if [ "$CONFIRM" != "DELETE-DATA" ]; then
  echo "Data kept. Nothing more to do."
  exit 0
fi

echo "Deleting data volumes…"
docker compose down -v
echo "Volumes removed. The backup archive remains in ./backups — keep it somewhere safe."
