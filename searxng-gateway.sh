#!/usr/bin/env bash
#
# searxng-gateway.sh - local SearXNG search engine (host side, localhost only)
#
# Usage: ./searxng-gateway.sh {install|config|start|run|stop|status|uninstall}
#
# The web UI is at http://127.0.0.1:8888 ; JSON is enabled for scripts and
# agents (http://127.0.0.1:8888/search?q=...&format=json). sandbox.sh forwards
# this port into the sandbox.
set -Eeuo pipefail

INSTALL_DIR="$HOME/searxng-gateway"
SRC_DIR="$INSTALL_DIR/src"
VENV_DIR="$INSTALL_DIR/.venv"
SETTINGS_FILE="$INSTALL_DIR/settings.yml"
PID_FILE="$INSTALL_DIR/searxng.pid"
LOG_FILE="$INSTALL_DIR/searxng.log"
REPO="https://github.com/searxng/searxng"
HOST="127.0.0.1"
PORT="8888"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

check_installation() {
    [[ -d "$SRC_DIR" ]] || die "SearXNG is not installed. Run: $0 install"
    [[ -x "$VENV_DIR/bin/python" ]] || die "Virtual environment is missing. Run: $0 install"
    [[ -f "$SETTINGS_FILE" ]] || die "settings.yml is missing. Run: $0 install"
}

# Is the process in the PID file ours and alive?
is_running() {
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null)" || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$INSTALL_DIR"
}

write_settings() {
    local secret
    secret="$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
    cat > "$SETTINGS_FILE" <<YAML
use_default_settings: true

general:
  instance_name: "SearXNG gateway"

search:
  # HTML stays the default (web UI); JSON is only returned on ?format=json.
  formats:
    - html
    - json

server:
  bind_address: "$HOST"
  port: $PORT
  secret_key: "$secret"
  limiter: false
  image_proxy: true
YAML
    chmod 600 "$SETTINGS_FILE"
}

install_gateway() {
    echo "=== SearXNG Installer ==="
    echo

    command -v python3 >/dev/null 2>&1 || die "Python 3 is required."
    command -v git >/dev/null 2>&1 || die "git is required."

    if ! python3 -m venv --help >/dev/null 2>&1; then
        echo "Python venv support is missing."
        echo "On Debian/Ubuntu, run:"
        echo "sudo apt update && sudo apt install python3-venv python3-full"
        exit 1
    fi

    mkdir -p "$INSTALL_DIR"

    if [[ -d "$SRC_DIR/.git" ]]; then
        echo "Updating SearXNG source..."
        git -C "$SRC_DIR" pull --ff-only
    else
        echo "Downloading SearXNG..."
        git clone --depth 1 "$REPO" "$SRC_DIR"
    fi

    echo "Creating Python virtual environment..."
    python3 -m venv "$VENV_DIR"

    echo "Installing SearXNG (this can take a few minutes)..."
    "$VENV_DIR/bin/python" -m pip install --upgrade pip setuptools wheel \
        pyyaml msgspec typing-extensions pybind11
    (cd "$SRC_DIR" && "$VENV_DIR/bin/python" -m pip install --use-pep517 --no-build-isolation -e .) \
        || die "Build failed. On Debian/Ubuntu try: sudo apt install build-essential python3-dev libxslt1-dev zlib1g-dev libffi-dev libssl-dev"

    [[ -f "$SETTINGS_FILE" ]] || write_settings

    echo
    echo "Installation completed."
    echo "Install directory: $INSTALL_DIR"
    echo
    echo "Start it with: $0 start"
}

# Foreground launch (used by start and run).
exec_searxng() {
    cd "$SRC_DIR"
    export SEARXNG_SETTINGS_PATH="$SETTINGS_FILE"
    exec "$VENV_DIR/bin/python" -m searx.webapp
}

start_gateway() {
    check_installation

    if is_running; then
        echo "SearXNG is already running (pid $(cat "$PID_FILE")) at http://$HOST:$PORT"
        return
    fi

    echo "Starting SearXNG..."
    (
        # shellcheck disable=SC2016
        nohup setsid bash -c 'echo $$ > "$0"; cd "$1"; export SEARXNG_SETTINGS_PATH="$2"; exec "$3" -m searx.webapp' \
            "$PID_FILE" "$SRC_DIR" "$SETTINGS_FILE" "$VENV_DIR/bin/python" \
            >> "$LOG_FILE" 2>&1 < /dev/null &
    )
    local i
    for i in $(seq 1 60); do
        if curl -fsS "http://$HOST:$PORT/healthz" >/dev/null 2>&1; then
            echo "SearXNG is running at http://$HOST:$PORT"
            return
        fi
        is_running || break
        sleep 0.5
    done
    echo "SearXNG did not come up. Check: $LOG_FILE" >&2
    exit 1
}

run_gateway() {
    check_installation
    echo "Running SearXNG in the foreground (Ctrl+C to stop)..."
    exec_searxng
}

stop_gateway() {
    if ! is_running; then
        echo "SearXNG is not running."
        rm -f "$PID_FILE"
        return
    fi

    local pid i
    pid="$(cat "$PID_FILE")"
    echo "Stopping SearXNG (pid $pid)..."
    kill -TERM -- "-$pid" 2>/dev/null || kill -TERM "$pid" 2>/dev/null || true
    for i in $(seq 1 50); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.2
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -KILL -- "-$pid" 2>/dev/null || kill -KILL "$pid" 2>/dev/null || true
    fi
    rm -f "$PID_FILE"
    echo "Stopped."
}

show_status() {
    check_installation

    if is_running; then
        echo "SearXNG is running (pid $(cat "$PID_FILE"))."
    else
        echo "SearXNG is not running."
        echo "Start it with: $0 start"
        return
    fi

    if curl -fsS "http://$HOST:$PORT/healthz" >/dev/null 2>&1; then
        echo "Responding at http://$HOST:$PORT"
    else
        echo "Not responding yet. Check: $LOG_FILE"
    fi
}

uninstall_gateway() {
    echo "=== SearXNG Uninstaller ==="
    echo
    echo "This will permanently delete:"
    echo "  $INSTALL_DIR"
    echo
    echo "The installer script itself will NOT be deleted."
    echo

    read -rp "Are you sure you want to uninstall? Type YES to confirm: " CONFIRM

    if [[ "$CONFIRM" != "YES" ]]; then
        echo "Uninstall cancelled."
        return
    fi

    # Safety checks: only remove the expected installation directory.
    [[ "$INSTALL_DIR" == "$HOME/searxng-gateway" ]] || die "Unexpected installation path."
    [[ "$INSTALL_DIR" != "/" && "$INSTALL_DIR" != "$HOME" ]] || die "Refusing to delete unsafe path."

    if [[ ! -d "$INSTALL_DIR" ]]; then
        echo "SearXNG is already uninstalled."
        return
    fi

    stop_gateway
    autostart_off
    rm -rf -- "$INSTALL_DIR"

    echo
    echo "SearXNG successfully uninstalled."
    echo "You can now perform a fresh installation with:"
    echo "$0 install"
}

# ---------------------------------------------------------------- autostart
# Autostart on host boot = a user crontab "@reboot <this script> start" entry.
AUTOSTART_TAG="# searxng-gateway-autostart"

autostart_state() {
    if crontab -l 2>/dev/null | grep -qF "$AUTOSTART_TAG"; then echo on; else echo off; fi
}

autostart_off() {
    command -v crontab >/dev/null 2>&1 || return 0
    local rest
    rest="$(crontab -l 2>/dev/null | grep -vF "$AUTOSTART_TAG" || true)"
    if [[ -n "$rest" ]]; then printf '%s\n' "$rest" | crontab -; else crontab -r 2>/dev/null || true; fi
}

toggle_autostart() {
    command -v crontab >/dev/null 2>&1 || { echo "crontab not found (install cron)." >&2; return 0; }
    if [[ "$(autostart_state)" == on ]]; then
        autostart_off
    else
        local cur
        cur="$(crontab -l 2>/dev/null || true)"
        { [[ -z "$cur" ]] || printf '%s\n' "$cur"; echo "@reboot $(readlink -f "$0") start $AUTOSTART_TAG"; } | crontab -
    fi
    echo "Autostart on host boot: $(autostart_state)"
}

config_gateway() {
    check_installation
    local choice
    while true; do
        echo
        echo "=== SearXNG Configuration ==="
        echo
        echo "1. Autostart on host boot (now: $(autostart_state))"
        echo "2. Exit"
        read -rp "> " choice || return 0
        case "$choice" in
            1) toggle_autostart ;;
            2) return 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
}

case "${1:-}" in
    install)
        install_gateway
        ;;
    config)
        config_gateway
        ;;
    start)
        start_gateway
        ;;
    run)
        run_gateway
        ;;
    stop)
        stop_gateway
        ;;
    status)
        show_status
        ;;
    uninstall)
        uninstall_gateway
        ;;
    *)
        echo "Usage: $0 {install|config|start|run|stop|status|uninstall}"
        exit 1
        ;;
esac
