#!/usr/bin/env bash
# Install the LLM gateway, the search gateway, the kanban gateway and the sandbox.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./litellm-gateway.sh install
./searxng-gateway.sh install
# The kanban board is optional and works without agents or the sandbox.
read -rp "Install the Kanban board (Apache + PHP + MariaDB)? [y/N]: " ans || ans=""
if [[ "$ans" =~ ^[Yy]$ ]]; then ./kanban-gateway.sh install; fi
./sandbox.sh install
