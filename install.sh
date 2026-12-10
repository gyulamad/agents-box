#!/usr/bin/env bash
# Install the LLM gateway, the search gateway, the kanban gateway and the sandbox.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./litellm-gateway.sh install
./searxng-gateway.sh install
./kanban-gateway.sh install
./sandbox.sh install
