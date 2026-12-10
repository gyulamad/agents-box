#!/usr/bin/env bash
# Stop the sandbox, then the kanban, search and LLM gateways.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./sandbox.sh stop
if ./kanban-gateway.sh installed; then ./kanban-gateway.sh stop; fi
./searxng-gateway.sh stop
./litellm-gateway.sh stop
