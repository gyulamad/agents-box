#!/usr/bin/env bash
# Uninstall the sandbox, the kanban, search and LLM gateways.
# Each uninstaller asks for its own YES confirmation.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./sandbox.sh uninstall
if ./kanban-gateway.sh installed; then
    read -rp "Also uninstall the Kanban board (its database and data will be deleted)? [y/N]: " ans || ans=""
    if [[ "$ans" =~ ^[Yy]$ ]]; then ./kanban-gateway.sh uninstall; fi
fi
./searxng-gateway.sh uninstall
./litellm-gateway.sh uninstall
