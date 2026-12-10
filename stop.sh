#!/usr/bin/env bash
# Stop the sandbox, then the kanban, search and LLM gateways.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./sandbox.sh stop
./kanban-gateway.sh stop
./searxng-gateway.sh stop
./litellm-gateway.sh stop
