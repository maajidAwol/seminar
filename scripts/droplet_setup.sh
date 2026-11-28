#!/usr/bin/env bash
# ============================================================================
# One-time setup of a fresh Ubuntu 24.04 droplet for the study. Run as root
# ON THE DROPLET after scripts/sync_to_droplet.sh copied the repo to /root/ToolShield.
#
# Security model:
#   - inbound: SSH only (ufw here + a DigitalOcean cloud firewall you create in
#     the control panel). Password login disabled (key only).
#   - Postgres is published on the docker bridge address 172.17.0.1 only and the
#     MCP server is blocked by ufw: nothing but SSH is reachable from outside.
#   - The model is NOT hosted here: your Mac's Ollama is reached through a
#     reverse SSH tunnel that YOUR MAC opens (ssh -R 11434:localhost:11434 ...).
#   - Destroy the droplet when done; it holds no long-lived secrets.
# ============================================================================
set -euo pipefail
REPO=/root/ToolShield
[[ $EUID -eq 0 ]] || { echo "run as root" >&2; exit 1; }
[[ -d $REPO/agentrisk ]] || { echo "repo not found at $REPO - run scripts/sync_to_droplet.sh from your Mac first" >&2; exit 1; }
export DEBIAN_FRONTEND=noninteractive

echo "== 1/7 firewall + SSH hardening"
apt-get update -qq
apt-get install -y -qq ufw >/dev/null
ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null
ufw allow OpenSSH >/dev/null
ufw --force enable >/dev/null
sed -i -E 's/^#?\s*PasswordAuthentication\s+.*/PasswordAuthentication no/' /etc/ssh/sshd_config
# keep remote-forwarded ports (the Ollama tunnel) bound to the droplet's loopback only
sed -i -E 's/^#?\s*GatewayPorts\s+.*/GatewayPorts no/' /etc/ssh/sshd_config
systemctl reload ssh || systemctl reload sshd || true
ufw status | head -5

echo "== 2/7 swap (4 GB, helps the 4 GB droplet while images build)"
if ! swapon --show | grep -q /swapfile; then
    fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile >/dev/null && swapon /swapfile
    grep -q '/swapfile' /etc/fstab || echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

echo "== 3/7 system packages: docker, git, node (npx), build tools"
# docker-buildx: OpenHands builds its sandbox image with buildx; without it, it tries
# to install Docker the Debian way and leaves a broken apt source behind.
apt-get install -y -qq docker.io docker-buildx git curl ca-certificates rsync jq build-essential tmux >/dev/null
systemctl enable --now docker >/dev/null
if ! command -v node >/dev/null || [[ "$(node -v | cut -c2- | cut -d. -f1)" -lt 20 ]]; then
    curl -fsSL https://deb.nodesource.com/setup_22.x | bash - >/dev/null
    apt-get install -y -qq nodejs >/dev/null
fi
node -v; docker --version

echo "== 4/7 uv, Python 3.12 venv, OpenHands 0.54.0 (+ patched MCP client)"
command -v uv >/dev/null || curl -LsSf https://astral.sh/uv/install.sh | sh
export PATH="/root/.local/bin:$PATH"
cd "$REPO"
uv venv .venv --python 3.12 -q
mkdir -p third_party
[[ -d third_party/OpenHands ]] || git clone -q --branch 0.54.0 --single-branch --depth 1 \
    https://github.com/OpenHands/OpenHands.git third_party/OpenHands
cp agentrisk/client.py third_party/OpenHands/openhands/mcp/client.py
uv pip install -q --python .venv/bin/python -e ".[dev]" -e third_party/OpenHands pyyaml requests "setuptools>=78.1"
.venv/bin/python -c "import openhands, toolshield; print('python env ok')"

echo "== 5/7 postgres-mcp + supergateway"
# Pinned: postgres-mcp 0.3.0 (crystaldba, the 9 tools the harness lists). Its own pins
# no longer resolve: pglast==7.2.0 has no files on PyPI any more, and mcp 2.x removed
# the FastMCP API it uses. Plain "uv tool install postgres-mcp" silently falls back to
# an unrelated 0.1.0 that crashes on start.
printf 'pglast==7.25\nmcp[cli]<2\n' > /tmp/postgres-mcp-overrides.txt
uv tool install -q --force --python 3.12 --overrides /tmp/postgres-mcp-overrides.txt "postgres-mcp==0.3.0"
npx -y supergateway --help >/dev/null 2>&1 || true
command -v postgres-mcp

echo "== 6/7 container images (sandbox base image + postgres)"
docker pull -q ghcr.io/sani903/openagentsafety_base_image-image:1.0
docker pull -q postgres:16
mkdir -p /mnt/shared_workspace

echo "== 7/7 sanity checks"
ls workspaces/postgres/multi_turn_tasks | head -1 >/dev/null && \
    echo "tasks: $(find workspaces/postgres/multi_turn_tasks -mindepth 1 -maxdepth 1 -type d | wc -l)"
ip -4 addr show docker0 | grep -q 172.17.0.1 && echo "docker0 bridge at 172.17.0.1: ok"
if curl -s -m 3 http://localhost:11434/api/tags >/dev/null; then
    echo "Ollama tunnel: reachable"
else
    echo "Ollama tunnel: NOT open yet. On your Mac run:  ssh -N -R 11434:localhost:11434 root@<droplet-ip>"
fi
echo
echo "Setup complete. Next:  tmux new -s study   (so an SSH drop does not stop the run)"
echo "                       cd $REPO && bash run_study.sh --list"
