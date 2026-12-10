#!/usr/bin/env bash
# Stop the sandbox, then the search gateway and the LLM gateway.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
./sandbox.sh stop
./searxng-gateway.sh stop
./litellm-gateway.sh stop
