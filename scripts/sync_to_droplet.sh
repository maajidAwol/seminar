#!/usr/bin/env bash
# Run on YOUR MAC. Copies this repo (code + downloaded tasks) to the droplet over
# SSH, so the droplet never needs GitHub or HuggingFace credentials.
#
#   bash scripts/sync_to_droplet.sh <droplet-ip>            # copy code + tasks
#   bash scripts/sync_to_droplet.sh <droplet-ip> --results  # copy results back
set -euo pipefail
IP="${1:?usage: sync_to_droplet.sh <droplet-ip> [--results]}"
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="/root/ToolShield"

if [[ "${2:-}" == "--results" ]]; then
    mkdir -p "$REPO/output"
    rsync -az "root@${IP}:${DEST}/output/study/" "$REPO/output/study/"
    echo "Results copied to $REPO/output/study/"
    exit 0
fi

rsync -az --delete \
    --exclude '.git/' --exclude '.venv/' --exclude 'third_party/' \
    --exclude 'output/' --exclude '.env' --exclude '__pycache__/' --exclude '.ruff_cache/' \
    "$REPO/" "root@${IP}:${DEST}/"
echo "Synced to root@${IP}:${DEST}"
echo "First time only:  ssh root@${IP} 'bash ${DEST}/scripts/droplet_setup.sh'"
