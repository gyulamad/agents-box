#!/usr/bin/env bash
# Start the LLM, search and kanban gateways, then the sandbox.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./litellm-gateway.sh start
./searxng-gateway.sh start
if ./kanban-gateway.sh installed; then ./kanban-gateway.sh start; fi
./sandbox.sh start
