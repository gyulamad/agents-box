#!/usr/bin/env bash
# Uninstall the sandbox, the kanban, search and LLM gateways.
# Each uninstaller asks for its own YES confirmation.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./sandbox.sh uninstall
./kanban-gateway.sh uninstall
./searxng-gateway.sh uninstall
./litellm-gateway.sh uninstall
