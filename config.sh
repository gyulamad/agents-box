#!/usr/bin/env bash
# Pick a component and open its configuration.
set -Eeuo pipefail
cd "$(dirname "$(readlink -f "$0")")"
while true; do
    echo
    echo "=== Configuration ==="
    echo "1. LLM gateway"
    echo "2. Search gateway"
    echo "3. Kanban gateway"
    echo "4. Sandbox"
    echo "5. Exit"
    read -rp "> " choice || exit 0
    case "$choice" in
        1) ./litellm-gateway.sh config || true ;;
        2) ./searxng-gateway.sh config || true ;;
        3) ./kanban-gateway.sh config || true ;;
        4) ./sandbox.sh config || true ;;
        5) exit 0 ;;
        *) echo "Invalid choice." ;;
    esac
done
