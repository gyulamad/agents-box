#!/usr/bin/env bash
# Pick a component and open its configuration.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
while true; do
    echo
    echo "=== Configuration ==="
    echo "1. LLM gateway"
    echo "2. Search gateway"
    echo "3. Sandbox"
    echo "4. Exit"
    read -rp "> " choice || exit 0
    case "$choice" in
        1) ./litellm-gateway.sh config || true ;;
        2) echo "The search gateway has no settings."; ./searxng-gateway.sh status || true ;;
        3) ./sandbox.sh config || true ;;
        4) exit 0 ;;
        *) echo "Invalid choice." ;;
    esac
done
