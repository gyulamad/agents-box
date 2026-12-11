#!/usr/bin/env bash
#
# sandbox.sh - LXD/LXC sandbox manager (Ubuntu / Lubuntu)
#
# Usage: ./sandbox.sh {install|config|start|stop|status|shell|logs|agent|forward|unforward|uninstall} [name]
#
set -Eeuo pipefail

DEFAULT_NAME="sandbox"
IMAGE="ubuntu:24.04"
STATE_DIR="$HOME/.sandbox-box"
NAME_FILE="$STATE_DIR/name"
SSHD_DROPIN="/etc/ssh/sshd_config.d/50-sandbox.conf"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
GATEWAY_ENV="$HOME/litellm-gateway/.env"
GATEWAY_PORT="4000"
SEARXNG_PORT="8888"
KANBAN_PORT="80"
AGENT_MODEL="free-smart"

export PATH="$PATH:/snap/bin"

NAME=""
LXC=(lxc)

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# ---------------------------------------------------------------- helpers

valid_container_name() {
    [[ "$1" =~ ^[a-zA-Z]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]
}

valid_user_name() {
    [[ "$1" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]
}

# Use plain `lxc` when our group membership is active, otherwise fall back to sudo.
setup_lxc_cmd() {
    if lxc list >/dev/null 2>&1; then
        LXC=(lxc)
    else
        LXC=(sudo lxc)
    fi
}

# Run a command inside the sandbox.
sbx() {
    "${LXC[@]}" exec "$NAME" -- "$@"
}

container_exists() {
    "${LXC[@]}" info "$NAME" >/dev/null 2>&1
}

container_running() {
    [[ "$("${LXC[@]}" list "^${NAME}\$" -c s --format csv 2>/dev/null)" == "RUNNING" ]]
}

container_ip() {
    "${LXC[@]}" list "^${NAME}\$" -c 4 --format csv 2>/dev/null \
        | grep -oE '[0-9]+(\.[0-9]+){3}' | head -n1 || true
}

wait_for_ip() {
    local i ip
    for i in $(seq 1 60); do
        ip="$(container_ip)"
        if [[ -n "$ip" ]]; then
            echo "$ip"
            return 0
        fi
        sleep 1
    done
    return 1
}

find_pubkey() {
    local f
    for f in "$HOME/.ssh/id_ed25519.pub" "$HOME/.ssh/id_ecdsa.pub" "$HOME/.ssh/id_rsa.pub"; do
        if [[ -f "$f" ]]; then
            echo "$f"
            return 0
        fi
    done
    return 1
}

# Install a public key for a user inside the sandbox.
install_pubkey() {
    local user="$1" keyfile="$2"
    sbx sh -c "install -d -m 700 -o '$user' -g '$user' '/home/$user/.ssh' \
        && cat >> '/home/$user/.ssh/authorized_keys' \
        && chown '$user:$user' '/home/$user/.ssh/authorized_keys' \
        && chmod 600 '/home/$user/.ssh/authorized_keys'" < "$keyfile"
}

# Load the sandbox name: CLI arg > env > saved > default.
resolve_name() {
    local arg="${1:-}"
    if [[ -n "$arg" ]]; then
        NAME="$arg"
    elif [[ -n "${SANDBOX_NAME:-}" ]]; then
        NAME="$SANDBOX_NAME"
    elif [[ -f "$NAME_FILE" ]]; then
        NAME="$(< "$NAME_FILE")"
    else
        NAME="$DEFAULT_NAME"
    fi
    valid_container_name "$NAME" \
        || die "Invalid name '$NAME' (letters, digits and hyphens; must start with a letter)."
}

check_installation() {
    command -v lxc >/dev/null 2>&1 || die "LXD is not installed. Run: $0 install"
    setup_lxc_cmd
    container_exists || die "Sandbox '$NAME' does not exist. Run: $0 install $NAME"
}

print_connection_info() {
    local ip
    ip="$(container_ip)"
    echo
    echo "Sandbox:  $NAME"
    if [[ -n "$ip" ]]; then
        echo "IP:       $ip"
        echo "SSH:      ssh <user>@$ip"
    else
        echo "IP:       (not assigned yet)"
    fi
    echo "Shell:    $0 shell"
}

# ---------------------------------------------------------------- install

install_sandbox() {
    echo "=== Sandbox Installer ==="
    echo

    [[ "$EUID" -ne 0 ]] || die "Run this as your normal user (it uses sudo when needed)."

    # Ask for a name unless one was given on the command line / env.
    if [[ -z "${1:-}" && -z "${SANDBOX_NAME:-}" ]]; then
        local input=""
        read -rp "Sandbox name [$DEFAULT_NAME]: " input || true
        NAME="${input:-$DEFAULT_NAME}"
        valid_container_name "$NAME" \
            || die "Invalid name '$NAME' (letters, digits and hyphens; must start with a letter)."
    else
        resolve_name "${1:-}"
    fi
    echo "Using sandbox name: $NAME"
    echo

    # --- LXD
    if ! command -v lxc >/dev/null 2>&1; then
        echo "Installing LXD..."
        if ! command -v snap >/dev/null 2>&1; then
            sudo apt-get update
            sudo apt-get install -y snapd
        fi
        sudo snap install lxd
    else
        echo "LXD already installed."
    fi

    if ! id -nG "$USER" | tr ' ' '\n' | grep -qx lxd; then
        echo "Adding $USER to the 'lxd' group (takes effect on next login)..."
        sudo usermod -aG lxd "$USER"
    fi

    sudo lxd waitready
    setup_lxc_cmd

    if [[ -z "$("${LXC[@]}" storage list --format csv 2>/dev/null)" ]]; then
        echo "Initializing LXD..."
        sudo lxd init --minimal
    fi

    # --- Container
    if container_exists; then
        echo "Sandbox '$NAME' already exists, reusing it."
        container_running || "${LXC[@]}" start "$NAME"
    else
        echo "Launching $IMAGE as '$NAME' (first run downloads the image)..."
        "${LXC[@]}" launch "$IMAGE" "$NAME"
    fi

    mkdir -p "$STATE_DIR"
    printf '%s\n' "$NAME" > "$NAME_FILE"

    echo "Waiting for network..."
    wait_for_ip >/dev/null || die "Container did not get an IP address."
    sbx cloud-init status --wait >/dev/null 2>&1 || true

    # --- SSH
    if ! sbx dpkg -s openssh-server >/dev/null 2>&1; then
        echo "Installing openssh-server..."
        sbx apt-get update
        sbx apt-get install -y openssh-server
    fi

    echo "Enabling SSH password logins (sandbox only)..."
    sbx sh -c "printf 'PasswordAuthentication yes\n' > '$SSHD_DROPIN' && systemctl restart ssh"

    # --- Default 'ubuntu' user: key login from this host
    local key=""
    if ! key="$(find_pubkey)"; then
        local gen=""
        read -rp "No SSH key found. Generate one now? [Y/n]: " gen || true
        if [[ ! "$gen" =~ ^[Nn]$ ]]; then
            mkdir -p "$HOME/.ssh"
            chmod 700 "$HOME/.ssh"
            ssh-keygen -t ed25519 -N "" -f "$HOME/.ssh/id_ed25519"
            key="$HOME/.ssh/id_ed25519.pub"
        fi
    fi
    if [[ -n "$key" ]]; then
        echo "Installing $key for user 'ubuntu'..."
        install_pubkey ubuntu "$key"
    fi

    echo "Installing agent runtime..."
    setup_agent_runtime

    if ! "${LXC[@]}" info "$NAME" 2>/dev/null | grep -qE '^\s+clean\b'; then
        echo "Creating 'clean' snapshot..."
        "${LXC[@]}" snapshot "$NAME" clean || true
    fi

    echo
    echo "Installation completed."
    print_connection_info
    echo
    echo "Add test users:         $0 config"
    echo "Reset to fresh state:   lxc restore $NAME clean"
    if ! lxc list >/dev/null 2>&1; then
        echo
        echo "Note: log out and back in so 'lxc' works without sudo."
    fi
}

# ---------------------------------------------------------------- users

# Prints "name" lines for regular users (uid 1000..65533).
sandbox_users() {
    sbx getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 {print $1}'
}

is_sudo_user() {
    sbx id -nG "$1" 2>/dev/null | tr ' ' '\n' | grep -qx sudo
}

list_users() {
    echo
    local users=() u n=0
    mapfile -t users < <(sandbox_users)
    if (( ${#users[@]} == 0 )); then
        echo "No users configured."
        return
    fi
    for u in "${users[@]}"; do
        n=$((n + 1))
        if is_sudo_user "$u"; then
            echo "$n. $u (sudo)$(agent_info "$u")"
        else
            echo "$n. $u$(agent_info "$u")"
        fi
    done
}

add_user() {
    echo
    local user
    read -rp "New username (empty to cancel): " user || return 0
    [[ -n "$user" ]] || return 0
    valid_user_name "$user" || { echo "Invalid username (lowercase letters, digits, _ and -)."; return; }
    if sbx id -u "$user" >/dev/null 2>&1; then
        echo "User '$user' already exists."
        return
    fi

    local pass1 pass2
    read -rsp "Password (empty = key-only login): " pass1 || return 0
    echo
    if [[ -n "$pass1" ]]; then
        read -rsp "Repeat password: " pass2 || return 0
        echo
        [[ "$pass1" == "$pass2" ]] || { echo "Passwords do not match."; return; }
    fi

    local want_sudo=""
    read -rp "Give '$user' sudo rights? [y/N]: " want_sudo || true

    local want_agent=""
    read -rp "Run '$user' as an agent? [y/N]: " want_agent || true
    if [[ "$want_agent" =~ ^[Yy]$ ]]; then
        if [[ "$want_sudo" =~ ^[Yy]$ ]]; then
            echo "Warning: with sudo the agent can read its prompt, logs and gateway key."
        fi
        read_prompt || return 0
        read_loop || return 0
        read_limits || return 0
    fi

    local key="" want_key=""
    if key="$(find_pubkey)"; then
        read -rp "Install your public key ($key) for '$user'? [Y/n]: " want_key || true
        [[ "$want_key" =~ ^[Nn]$ ]] && key=""
    fi

    sbx useradd -m -s /bin/bash "$user"
    if [[ -n "$pass1" ]]; then
        printf '%s:%s\n' "$user" "$pass1" | sbx chpasswd
    fi
    if [[ "$want_sudo" =~ ^[Yy]$ ]]; then
        sbx usermod -aG sudo "$user"
    fi
    if [[ -n "$key" ]]; then
        install_pubkey "$user" "$key"
    fi

    echo "User '$user' created."
    if [[ "$want_agent" =~ ^[Yy]$ ]]; then
        agent_setup "$user" "$PROMPT_TEXT" "$LOOP_SECONDS" "$MAX_STEPS" "$CMD_TIMEOUT"
        echo "Agent started. Monitor it with: $0 logs $user"
    fi
    local ip
    ip="$(container_ip)"
    [[ -z "$ip" ]] || echo "Connect with: ssh $user@$ip"
}

remove_user() {
    local users=() u n=0
    mapfile -t users < <(sandbox_users)
    if (( ${#users[@]} == 0 )); then
        echo
        echo "No users configured."
        return
    fi

    echo
    echo "Select user to remove:"
    for u in "${users[@]}"; do
        n=$((n + 1))
        echo "$n. $u"
    done
    echo "0. Cancel"

    local choice
    read -rp "> " choice || return 0
    [[ "$choice" == "0" ]] && return
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > n )); then
        echo "Invalid choice."
        return
    fi

    local user="${users[$((choice - 1))]}" confirm
    read -rp "Remove '$user' and their home directory? [y/N]: " confirm || return 0
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        return
    fi

    if agent_exists "$user"; then
        sbx systemctl disable --now "agent@$user" >/dev/null 2>&1 || true
        sbx rm -rf "/etc/agents/$user" "/var/log/agents/$user" "/var/lib/agents/$user"
    fi
    sbx pkill -KILL -u "$user" >/dev/null 2>&1 || true
    sbx userdel -r "$user" 2>/dev/null || sbx userdel -r -f "$user"
    echo "Removed '$user'."
}

autostart_state() {
    [[ "$("${LXC[@]}" config get "$NAME" boot.autostart)" == "true" ]] && echo on || echo off
}

toggle_autostart() {
    if [[ "$(autostart_state)" == on ]]; then
        "${LXC[@]}" config set "$NAME" boot.autostart false
    else
        "${LXC[@]}" config set "$NAME" boot.autostart true
    fi
    echo "Sandbox autostart on host boot: $(autostart_state)"
}

config_sandbox() {
    check_installation
    container_running || die "Sandbox '$NAME' is not running. Run: $0 start"

    local choice
    while true; do
        echo
        echo "=== Sandbox Configuration ($NAME) ==="
        echo
        echo "1. List users"
        echo "2. Add user"
        echo "3. Remove user"
        echo "4. Set agent prompt (starts the agent)"
        echo "5. Set agent loop mode"
        echo "6. Set agent limits (steps, command timeout)"
        echo "7. Set agent plugins (inbox, datetime, ...)"
        echo "8. Monitor agent"
        echo "9. Monitor agent live (token-by-token API stream)"
        echo "10. Start / stop / pause / resume agent"
        echo "11. Sandbox autostart on host boot (now: $(autostart_state))"
        echo "12. Exit"
        read -rp "> " choice || return 0

        case "$choice" in
            1) list_users ;;
            2) add_user ;;
            3) remove_user ;;
            4) set_agent_prompt ;;
            5) set_agent_loop ;;
            6) set_agent_limits ;;
            7) set_agent_plugins ;;
            8) pick_user && monitor_agent "$PICKED" || true ;;
            9) pick_user && stream_agent "$PICKED" || true ;;
            10) control_agent ;;
            11) toggle_autostart ;;
            12) return 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
}

# ---------------------------------------------------------------- agents
#
# Each agent is a sandbox user. Its loop (agent.py) runs as root under
# systemd (agent@<user>); only the commands it executes run as the user.
# Prompt, gateway key, logs and state are root-only, so the agent cannot
# read or change them (unless it is given sudo).
#   /etc/agents/<user>/{env,prompt.txt,loop,plugins}   /var/log/agents/<user>/log.jsonl
#   /var/lib/agents/<user>/{result.md,results.log,done,inbox,replies}

AGENT_UNIT="$(cat <<'EOF'
[Unit]
Description=Agent %i
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 /opt/agent/agent.py %i
EnvironmentFile=/etc/agents/%i/env
Restart=on-failure
RestartSec=10

[Install]
WantedBy=multi-user.target
EOF
)"

LOG_FORMATTER="$(cat <<'EOF'
import sys, json
for line in sys.stdin:
    try:
        e = json.loads(line)
    except ValueError:
        print(line.rstrip(), flush=True)
        continue
    print("%s [run %s] %-11s %s" % (str(e.get("ts", ""))[11:19], e.get("run") or "-",
          e.get("event", ""), str(e.get("content", "")).rstrip()), flush=True)
EOF
)"

# Live view of the API stream: tokens are printed as they arrive, tool calls while their
# arguments stream in, tool results when the tool has run.
STREAM_FORMATTER="$(cat <<'EOF'
import sys, json
cur = None      # what the unfinished output line is showing
named = set()
def out(s):
    sys.stdout.write(s)
    sys.stdout.flush()
def end():
    global cur
    if cur is not None:
        out("\n")
        cur = None
for line in sys.stdin:
    try:
        e = json.loads(line)
    except ValueError:
        end()
        out(line)
        continue
    ev, c = e.get("event", ""), str(e.get("content", ""))
    head = "%s [run %s] " % (str(e.get("ts", ""))[11:19], e.get("run") or "-")
    if ev in ("token", "reasoning"):
        if cur != ev:
            end()
            out(head + ("%-11s " % ("assistant" if ev == "token" else "thinking")))
            cur = ev
        out(c)
    elif ev == "tool_delta":
        key = ("tool", e.get("index"))
        if cur != key:
            end()
            out(head + "%-11s " % "tool_call")
            cur = key
        if e.get("name") and key not in named:
            named.add(key)
            out(e["name"] + " ")
        out(c)
    elif ev == "assistant":
        continue    # already shown token by token
    else:
        end()
        if ev == "request":
            named.clear()
        print(head + "%-11s %s" % (ev, c.rstrip()), flush=True)
EOF
)"

# Tools for agents (idempotent; re-checked on every install/start/agent restart).
# Bump AGENT_TOOLS_VERSION to force a reinstall.
AGENT_TOOLS_SCRIPT="$(cat <<'EOF'
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive
VERSION=2
STAMP=/var/lib/agents-tools.version
NODE_MAJOR=22
NODE_DIST="${NODE_DIST:-https://nodejs.org/dist/latest-v$NODE_MAJOR.x}"
NODE_PREFIX="${NODE_PREFIX:-/usr/local}"
export PATH="$NODE_PREFIX/bin:$PATH"
export PLAYWRIGHT_BROWSERS_PATH=/opt/playwright

node_ok() {
    local v
    v="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
    (( v >= NODE_MAJOR ))
}

# Ubuntu's nodejs is too old (agent-browser needs >= 22): use the official tarball.
install_node() {
    local arch tmp file
    case "$(dpkg --print-architecture)" in
        amd64) arch=x64 ;;
        arm64) arch=arm64 ;;
        *) echo "Unsupported architecture for Node.js" >&2; return 1 ;;
    esac
    tmp="$(mktemp -d)"
    curl -fsSL "$NODE_DIST/SHASUMS256.txt" -o "$tmp/SHASUMS256.txt"
    file="$(grep -o "node-v[0-9.]*-linux-$arch\.tar\.xz" "$tmp/SHASUMS256.txt" | head -n1)"
    [[ -n "$file" ]] || { echo "No Node.js build found for $arch" >&2; return 1; }
    curl -fsSL "$NODE_DIST/$file" -o "$tmp/$file"
    (cd "$tmp" && grep " $file\$" SHASUMS256.txt | sha256sum -c -)
    apt-get purge -y nodejs npm >/dev/null 2>&1 || true
    tar -xJf "$tmp/$file" -C "$NODE_PREFIX" --strip-components=1 --no-same-owner \
        --exclude=CHANGELOG.md --exclude=README.md --exclude=LICENSE
    rm -rf "$tmp"
    hash -r
}

healthy() {
    [[ "$(cat "$STAMP" 2>/dev/null)" == "$VERSION" ]] \
        && command -v tor torsocks curl git node npm pip3 agent-browser playwright >/dev/null 2>&1 \
        && node_ok \
        && [[ -x /usr/local/bin/chromium ]]
}

if ! healthy; then
    apt-get update
    apt-get install -y --no-install-recommends \
        ca-certificates curl wget git jq ripgrep unzip xz-utils build-essential \
        netcat-openbsd dnsutils socat \
        python3 python3-pip python3-venv \
        tor torsocks proxychains4
    node_ok || install_node
    pip3 install --break-system-packages --upgrade playwright
    playwright install --with-deps chromium
    chmod -R a+rX /opt/playwright
    npm install -g agent-browser
    chrome="$(find /opt/playwright -path '*chromium-*' -type f -name chrome | head -n1)"
    [[ -n "$chrome" ]] || { echo "Chromium not found after install" >&2; exit 1; }
    # Wrapper: Chromium's own sandbox does not work inside an LXC container.
    printf '#!/bin/sh\nexec "%s" --no-sandbox "$@"\n' "$chrome" > /usr/local/bin/chromium
    chmod 755 /usr/local/bin/chromium
    cat > /etc/profile.d/agent-tools.sh <<'ENV'
export PLAYWRIGHT_BROWSERS_PATH=/opt/playwright
export AGENT_BROWSER_EXECUTABLE_PATH=/usr/local/bin/chromium
export TOR_SOCKS=socks5h://127.0.0.1:9050
ENV
    mkdir -p /var/lib
    echo "$VERSION" > "$STAMP"
fi
systemctl enable --now tor >/dev/null 2>&1 || true
EOF
)"

setup_agent_tools() {
    echo "Checking agent tools (tor, browsers, playwright, python, node)..."
    sbx bash -s <<< "$AGENT_TOOLS_SCRIPT" \
        || echo "Warning: could not set up agent tools (needs network in the sandbox). Retry: $0 start" >&2
}

# Gateway proxy + agent.py + systemd unit (idempotent).
setup_agent_runtime() {
    setup_agent_tools
    # Default: do not start the sandbox on host boot (change in: config -> autostart).
    [[ -n "$("${LXC[@]}" config get "$NAME" boot.autostart)" ]] \
        || "${LXC[@]}" config set "$NAME" boot.autostart false
    [[ -f "$SCRIPT_DIR/agent.py" ]] || die "agent.py not found next to $0"
    # Container's 127.0.0.1:PORT -> host's 127.0.0.1:PORT (gateway stays bound to localhost).
    if ! "${LXC[@]}" config device show "$NAME" | grep -q '^gateway:'; then
        "${LXC[@]}" config device add "$NAME" gateway proxy bind=instance \
            listen="tcp:127.0.0.1:$GATEWAY_PORT" connect="tcp:127.0.0.1:$GATEWAY_PORT"
    fi
    # Same for the host's SearXNG (searxng-gateway.sh).
    if ! "${LXC[@]}" config device show "$NAME" | grep -q '^searxng:'; then
        "${LXC[@]}" config device add "$NAME" searxng proxy bind=instance \
            listen="tcp:127.0.0.1:$SEARXNG_PORT" connect="tcp:127.0.0.1:$SEARXNG_PORT"
    fi
    # Same for the host's Task Board (kanban-gateway.sh, http://127.0.0.1/kanban).
    if ! "${LXC[@]}" config device show "$NAME" | grep -q '^kanban:'; then
        "${LXC[@]}" config device add "$NAME" kanban proxy bind=instance \
            listen="tcp:127.0.0.1:$KANBAN_PORT" connect="tcp:127.0.0.1:$KANBAN_PORT"
    fi
    "${LXC[@]}" file push "$SCRIPT_DIR/agent.py" "$NAME/opt/agent/agent.py" \
        --create-dirs --uid 0 --gid 0 --mode 0755
    sbx sh -c 'cat > /etc/systemd/system/agent@.service' <<< "$AGENT_UNIT"
    sbx systemctl daemon-reload
    sbx install -d -m 700 /etc/agents /var/log/agents /var/lib/agents
}

agent_exists() {
    sbx test -d "/etc/agents/$1" 2>/dev/null
}

# agent_write <user> <file>   (content on stdin, root-only)
agent_write() {
    sbx sh -c "umask 077; cat > '/etc/agents/$1/$2'"
}

gateway_key() {
    [[ -f "$GATEWAY_ENV" ]] || die "Gateway not installed ($GATEWAY_ENV). Run litellm-gateway.sh install first."
    local key
    key="$( set +u; set -a; source "$GATEWAY_ENV"; printf '%s' "${LITELLM_MASTER_KEY:-}" )"
    [[ -n "$key" ]] || die "LITELLM_MASTER_KEY not found in $GATEWAY_ENV"
    printf '%s' "$key"
}

# Clear the finished marker and (re)start the agent from its main prompt.
agent_restart() {
    setup_agent_runtime   # makes sure the unit and the latest agent.py are in place
    agent_unpause "$1"
    sbx rm -f "/var/lib/agents/$1/done"
    sbx systemctl enable --quiet "agent@$1" \
        || die "Could not enable agent@$1 in the sandbox."
    sbx systemctl restart "agent@$1" \
        || die "Could not start agent@$1. See: sudo lxc exec $NAME -- journalctl -u agent@$1"
}

# agent_setup <user> <prompt> <loop-seconds> <max-steps> <cmd-timeout>
agent_setup() {
    local user="$1" prompt="$2" loop="$3" steps="$4" timeout="$5" key
    key="$(gateway_key)"
    sbx install -d -m 700 "/etc/agents/$user" "/var/log/agents/$user" "/var/lib/agents/$user"
    printf 'GATEWAY_URL=http://127.0.0.1:%s\nMODEL=%s\nAPI_KEY=%s\n' \
        "$GATEWAY_PORT" "$AGENT_MODEL" "$key" | agent_write "$user" env
    printf '%s\n' "$prompt" | agent_write "$user" prompt.txt
    printf '%s\n' "$loop" | agent_write "$user" loop
    printf '%s\n' "$steps" | agent_write "$user" max_steps
    printf '%s\n' "$timeout" | agent_write "$user" cmd_timeout
    agent_restart "$user"
}

# Short status suffix for the user list.
agent_info() {
    agent_exists "$1" || return 0
    local state loop
    if sbx test -f "/var/lib/agents/$1/done"; then
        state="finished"
    elif [[ "$(sbx systemctl is-active "agent@$1" 2>/dev/null || true)" == "active" ]]; then
        if sbx test -f "/run/agent-paused-$1"; then state="paused"; else state="running"; fi
    else
        state="stopped"
    fi
    loop="$(sbx cat "/etc/agents/$1/loop" 2>/dev/null || echo 0)"
    if [[ "${loop:-0}" -gt 0 ]]; then
        echo " [agent: $state, loop ${loop}s]"
    else
        echo " [agent: $state, once]"
    fi
}

# Sets PROMPT_TEXT.
read_prompt() {
    local p
    read -rp "Prompt (one line, or @/path/to/file on this host): " p || return 1
    if [[ "$p" == @* ]]; then
        [[ -f "${p#@}" ]] || { echo "File not found: ${p#@}"; return 1; }
        p="$(< "${p#@}")"
    fi
    [[ -n "$p" ]] || { echo "Prompt cannot be empty."; return 1; }
    PROMPT_TEXT="$p"
}

# Sets LOOP_SECONDS.
read_loop() {
    local n
    read -rp "Loop: seconds to wait between runs (0 = run once) [0]: " n || return 1
    n="${n:-0}"
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "Enter a whole number."; return 1; }
    LOOP_SECONDS="$n"
}

# Sets MAX_STEPS and CMD_TIMEOUT.
read_limits() {
    local n t
    read -rp "Max steps per run (0 = unlimited) [40]: " n || return 1
    n="${n:-40}"
    [[ "$n" =~ ^[0-9]+$ ]] || { echo "Enter a whole number."; return 1; }
    read -rp "Command timeout in seconds [120]: " t || return 1
    t="${t:-120}"
    [[ "$t" =~ ^[0-9]+$ ]] && (( 10#$t >= 1 )) || { echo "Enter a whole number, 1 or more."; return 1; }
    MAX_STEPS=$((10#$n))
    CMD_TIMEOUT=$((10#$t))
}

# Sets PICKED.
pick_user() {
    local users=() u n=0 choice
    mapfile -t users < <(sandbox_users)
    if (( ${#users[@]} == 0 )); then
        echo "No users configured."
        return 1
    fi
    echo
    echo "Select user:"
    for u in "${users[@]}"; do
        n=$((n + 1))
        echo "$n. $u$(agent_info "$u")"
    done
    echo "0. Cancel"
    read -rp "> " choice || return 1
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > n )); then
        [[ "$choice" == "0" ]] || echo "Invalid choice."
        return 1
    fi
    PICKED="${users[$((choice - 1))]}"
}

set_agent_prompt() {
    pick_user || return 0
    local user="$PICKED"
    if is_sudo_user "$user"; then
        echo "Warning: '$user' has sudo; it can read its prompt, logs and gateway key."
    fi
    read_prompt || return 0
    if agent_exists "$user"; then
        printf '%s\n' "$PROMPT_TEXT" | agent_write "$user" prompt.txt
        agent_restart "$user"
    else
        read_loop || return 0
        read_limits || return 0
        agent_setup "$user" "$PROMPT_TEXT" "$LOOP_SECONDS" "$MAX_STEPS" "$CMD_TIMEOUT"
    fi
    echo "Agent '$user' started with the new prompt."
}

set_agent_loop() {
    pick_user || return 0
    local user="$PICKED"
    agent_exists "$user" || { echo "'$user' is not an agent. Use 'Set agent prompt' first."; return 0; }
    read_loop || return 0
    printf '%s\n' "$LOOP_SECONDS" | agent_write "$user" loop
    agent_restart "$user"
    echo "Agent '$user' restarted (loop: ${LOOP_SECONDS}s, 0 = once)."
}

set_agent_limits() {
    pick_user || return 0
    local user="$PICKED"
    agent_exists "$user" || { echo "'$user' is not an agent. Use 'Set agent prompt' first."; return 0; }
    echo "Current: $(sbx cat "/etc/agents/$user/max_steps" 2>/dev/null || echo 40) steps (0 = unlimited)," \
         "$(sbx cat "/etc/agents/$user/cmd_timeout" 2>/dev/null || echo 120)s command timeout"
    read_limits || return 0
    printf '%s\n' "$MAX_STEPS" | agent_write "$user" max_steps
    printf '%s\n' "$CMD_TIMEOUT" | agent_write "$user" cmd_timeout
    agent_restart "$user"
    echo "Agent '$user' restarted (steps: $MAX_STEPS, 0 = unlimited; command timeout: ${CMD_TIMEOUT}s)."
}

# Context plugins of an agent (live: agent.py re-reads the file on every step, no restart needed).
# Lists/toggles them; the list comes from agent.py itself, which also adds missing plugins (self-heal).
set_agent_plugins() {
    pick_user || return 0
    local user="$PICKED"
    agent_exists "$user" || { echo "'$user' is not an agent. Use 'Set agent prompt' first."; return 0; }
    "${LXC[@]}" file push "$SCRIPT_DIR/agent.py" "$NAME/opt/agent/agent.py" \
        --create-dirs --uid 0 --gid 0 --mode 0755 >/dev/null || die "Could not update agent.py."
    local lines names states descs name state desc n choice i
    while true; do
        mapfile -t lines < <(sbx sh -c 'set -a; . "/etc/agents/$1/env"; exec python3 /opt/agent/agent.py "$1" --plugins' _ "$user")
        names=() states=() descs=()
        for i in "${!lines[@]}"; do
            IFS=$'\t' read -r name state desc <<< "${lines[$i]}"
            names+=("$name") states+=("$state") descs+=("$desc")
        done
        echo
        echo "Plugins of '$user' (their output is added to the end of the context on every step):"
        for i in "${!names[@]}"; do
            echo "$((i + 1)). ${names[$i]} [${states[$i]}] - ${descs[$i]}"
        done
        echo "0. Back"
        read -rp "Toggle number: " choice || return 0
        [[ "$choice" == "0" ]] && return 0
        if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#names[@]} )); then
            echo "Invalid choice."
            continue
        fi
        n=$((choice - 1))
        if [[ "${states[$n]}" == on ]]; then states[$n]=off; else states[$n]=on; fi
        for i in "${!names[@]}"; do echo "${names[$i]} ${states[$i]}"; done | agent_write "$user" plugins
    done
}

# Resume frozen processes and clear the pause marker (the marker lives in /run, so a reboot clears it).
agent_unpause() {
    sbx systemctl kill --signal=SIGCONT "agent@$1" >/dev/null 2>&1 || true
    sbx rm -f "/run/agent-paused-$1"
}

# Add a line to the agent's log so control actions show up in the monitor.
agent_note() {
    sbx sh -c 'printf "{\"ts\": \"%s\", \"run\": null, \"event\": \"control\", \"content\": \"%s\"}\n" "$(date -u +%Y-%m-%dT%H:%M:%S+00:00)" "$2" >> "/var/log/agents/$1/log.jsonl"' _ "$1" "$2"
}

# agent_action <start|stop|pause|resume> <user>
#   start  - enable + start from the main prompt (a finished run-once agent runs again)
#   stop   - stop + disable, so it also stays down when the sandbox starts
#   pause  - freeze the agent and everything it runs (SIGSTOP); keeps its state
#   resume - continue a paused agent (SIGCONT)
agent_action() {
    local action="$1" user="$2" active
    valid_user_name "$user" || die "Invalid username '$user'."
    agent_exists "$user" || { echo "'$user' is not an agent."; return 0; }
    active="$(sbx systemctl is-active "agent@$user" 2>/dev/null || true)"
    case "$action" in
        start)
            # A finished agent can be active only to answer messages; start reruns it.
            if [[ "$active" == "active" ]] && ! sbx test -f "/run/agent-paused-$user" \
                    && ! sbx test -f "/var/lib/agents/$user/done"; then
                echo "Agent '$user' is already running."
                return 0
            fi
            agent_restart "$user"
            agent_note "$user" "started"
            echo "Agent '$user' started."
            ;;
        stop)
            agent_unpause "$user"
            agent_note "$user" "stopped"
            sbx systemctl disable --now --quiet "agent@$user" >/dev/null 2>&1 || true
            echo "Agent '$user' stopped (it stays stopped until you start it)."
            ;;
        pause)
            if [[ "$active" != "active" ]]; then
                echo "Agent '$user' is not running."
                return 0
            fi
            if sbx test -f "/run/agent-paused-$user"; then
                echo "Agent '$user' is already paused."
                return 0
            fi
            agent_note "$user" "paused"
            sbx systemctl kill --signal=SIGSTOP "agent@$user"
            sbx touch "/run/agent-paused-$user"
            echo "Agent '$user' paused."
            ;;
        resume)
            if ! sbx test -f "/run/agent-paused-$user"; then
                echo "Agent '$user' is not paused."
                return 0
            fi
            agent_unpause "$user"
            agent_note "$user" "resumed"
            echo "Agent '$user' resumed."
            ;;
        *) die "Unknown action '$action'." ;;
    esac
}

control_agent() {
    pick_user || return 0
    local user="$PICKED" choice
    agent_exists "$user" || { echo "'$user' is not an agent."; return 0; }
    echo
    echo "Agent '$user'$(agent_info "$user"):"
    echo "1. Start"
    echo "2. Stop"
    echo "3. Pause"
    echo "4. Resume"
    echo "0. Cancel"
    read -rp "> " choice || return 0
    case "$choice" in
        1) agent_action start "$user" ;;
        2) agent_action stop "$user" ;;
        3) agent_action pause "$user" ;;
        4) agent_action resume "$user" ;;
        *) ;;
    esac
}

# send_message <user> <text>: queue it, wait for the reply and print it.
send_message() {
    local user="$1" text="$2" id reply active i=0
    (( ${#text} <= 4000 )) || { echo "Message too long (max 4000 characters)."; return 1; }
    id="$(date +%s%N)-$$"
    printf '%s\n' "$text" | sbx sh -c 'umask 077; d="/var/lib/agents/$1/inbox"
        mkdir -p "$d" && cat > "$d/.$2" && mv "$d/.$2" "$d/$2"' _ "$user" "$id" \
        || die "Could not queue the message."

    active="$(sbx systemctl is-active "agent@$user" 2>/dev/null || true)"
    if sbx test -f "/run/agent-paused-$user"; then
        echo "Agent '$user' is paused. It will answer after: $0 agent resume $user"
    elif [[ "$active" != "active" && "$active" != "activating" ]] \
            && ! sbx test -f "/var/lib/agents/$user/done"; then
        echo "Agent '$user' is stopped. It will answer after: $0 agent start $user"
    fi
    echo "Waiting for the reply (Ctrl-C to stop waiting)..."

    trap 'echo; echo "Stopped waiting. The message stays queued; see: $0 logs $user"; exit 130' INT
    until reply="$(sbx sh -c 'f="/var/lib/agents/$1/replies/$2"; [ -f "$f" ] && cat "$f" && rm -f "$f"' \
            _ "$user" "$id")"; do
        # Wake a finished agent. Only at first, so a later "agent stop" is respected.
        if (( i++ < 5 )) && sbx test -f "/var/lib/agents/$user/done"; then
            sbx systemctl start "agent@$user" || die "Could not start agent@$user."
        fi
        sleep 1
    done
    trap - INT
    printf '\n%s: %s\n' "$user" "$(printf '%s' "$reply" | tr -d '\000-\010\013-\037\177')"
}

# message_agent <user> <text> <chat: 0|1>
message_agent() {
    local user="$1" text="$2" chat="$3"
    valid_user_name "$user" || die "Invalid username '$user'."
    agent_exists "$user" || die "'$user' is not an agent."
    # A finished agent is woken with the installed agent.py, so keep that current.
    "${LXC[@]}" file push "$SCRIPT_DIR/agent.py" "$NAME/opt/agent/agent.py" \
        --create-dirs --uid 0 --gid 0 --mode 0755 >/dev/null || die "Could not update agent.py."
    if (( chat )); then
        echo "Chat with '$user'. Type /exit or press Ctrl-C to quit."
    fi
    while true; do
        if [[ -z "${text//[[:space:]]/}" ]]; then
            echo
            read -erp "you> " text || { echo; return 0; }
            [[ -n "${text//[[:space:]]/}" ]] || continue
        fi
        [[ "$text" == "/exit" ]] && return 0
        send_message "$user" "$text" || return 1
        (( chat )) || return 0
        text=""
    done
}

# CLI: ./sandbox.sh agent {start|stop|pause|resume} [user]
#      ./sandbox.sh agent [user] message [text] [--chat]
agent_cmd() {
    check_installation
    container_running || die "Sandbox '$NAME' is not running. Run: $0 start"
    local args=() a chat=0
    for a in "$@"; do
        if [[ "$a" == "--chat" ]]; then chat=1; else args+=("$a"); fi
    done
    set -- "${args[@]}"
    local action="${1:-}" user="${2:-}" text=""
    local usage="Usage: $0 agent {start|stop|pause|resume} [user]
       $0 agent [user] message [text] [--chat]"
    case "$action" in
        start | stop | pause | resume) ;;
        message) user="" text="${2:-}"; (( $# <= 2 )) || die "$usage" ;;
        *)
            [[ "${2:-}" == "message" ]] && (( $# <= 3 )) || die "$usage"
            user="$1" action="message" text="${3:-}"
            ;;
    esac
    if [[ -z "$user" ]]; then
        pick_user || return 0
        user="$PICKED"
    fi
    if [[ "$action" == "message" ]]; then
        message_agent "$user" "$text" "$chat"
    else
        agent_action "$action" "$user"
    fi
}

monitor_agent() {
    local user="$1"
    valid_user_name "$user" || die "Invalid username '$user'."
    agent_exists "$user" || { echo "'$user' is not an agent."; return 0; }
    echo "Monitoring '$user'$(agent_info "$user") (Ctrl-C to stop)..."
    trap : INT
    sbx sh -c "touch '/var/log/agents/$user/log.jsonl'; exec tail -n 50 -F '/var/log/agents/$user/log.jsonl'" \
        | python3 -u -c "$LOG_FORMATTER" || true
    trap - INT
}

# Like monitor_agent, but token by token (needs an agent started with this version of agent.py).
stream_agent() {
    local user="$1"
    valid_user_name "$user" || die "Invalid username '$user'."
    agent_exists "$user" || { echo "'$user' is not an agent."; return 0; }
    echo "Streaming '$user'$(agent_info "$user") (Ctrl-C to stop)..."
    trap : INT
    sbx sh -c "touch '/var/log/agents/$user/stream.jsonl'; exec tail -n 30 -F '/var/log/agents/$user/stream.jsonl'" \
        | python3 -u -c "$STREAM_FORMATTER" || true
    trap - INT
}

logs_agent() {
    check_installation
    container_running || die "Sandbox '$NAME' is not running. Run: $0 start"
    local user="${1:-}" mode="${2:-}"
    if [[ "$user" == "--stream" ]]; then user="" mode="--stream"; fi
    if [[ -z "$user" ]]; then
        pick_user || return 0
        user="$PICKED"
    fi
    if [[ "$mode" == "--stream" ]]; then stream_agent "$user"; else monitor_agent "$user"; fi
}

# ---------------------------------------------------------------- port forwarding
#
# forward <port>: make the host's 127.0.0.1:<port> reachable as 127.0.0.1:<port>
# inside the sandbox (an LXC proxy device; persists across restarts).

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

forward_exists() {
    "${LXC[@]}" config device list "$NAME" 2>/dev/null | grep -qx "fwd-$1"
}

list_forwards() {
    local found="" dev
    while read -r dev; do
        [[ "$dev" == fwd-* ]] || continue
        echo "  host 127.0.0.1:${dev#fwd-}  ->  sandbox 127.0.0.1:${dev#fwd-}"
        found=1
    done < <("${LXC[@]}" config device list "$NAME" 2>/dev/null)
    [[ -n "$found" ]] || echo "  (no forwarded ports)"
}

forward_port() {
    check_installation
    local port="${1:-}"
    if [[ -z "$port" ]]; then
        echo "Forwarded ports of sandbox '$NAME':"
        list_forwards
        return
    fi
    valid_port "$port" || die "Invalid port '$port'."
    port=$((10#$port))
    if [[ "$port" == "$GATEWAY_PORT" || "$port" == "$SEARXNG_PORT" || "$port" == "$KANBAN_PORT" ]]; then
        die "Port $port is already used for the LiteLLM/SearXNG/Kanban gateways."
    fi
    if forward_exists "$port"; then
        echo "Port $port is already forwarded."
        return
    fi
    "${LXC[@]}" config device add "$NAME" "fwd-$port" proxy bind=instance \
        listen="tcp:127.0.0.1:$port" connect="tcp:127.0.0.1:$port" >/dev/null \
        || die "Could not forward port $port."
    echo "Forwarded: agents in '$NAME' can now use http://127.0.0.1:$port"
    (exec 3<>"/dev/tcp/127.0.0.1/$port") 2>/dev/null \
        || echo "Note: nothing is listening on the host's 127.0.0.1:$port yet."
    echo "Warning: every agent in the sandbox can reach this service."
}

unforward_port() {
    check_installation
    local port="${1:-}"
    valid_port "$port" || die "Usage: $0 unforward <port>"
    port=$((10#$port))
    forward_exists "$port" || die "Port $port is not forwarded."
    "${LXC[@]}" config device remove "$NAME" "fwd-$port" >/dev/null \
        || die "Could not remove the forward for port $port."
    echo "Removed forward for port $port."
}

# ---------------------------------------------------------------- lifecycle

start_sandbox() {
    check_installation
    if container_running; then
        echo "Sandbox '$NAME' is already running."
    else
        echo "Starting sandbox '$NAME'..."
        "${LXC[@]}" start "$NAME"
        wait_for_ip >/dev/null || echo "Warning: no IP address yet."
    fi
    setup_agent_runtime
    print_connection_info
}

stop_sandbox() {
    check_installation
    if ! container_running; then
        echo "Sandbox '$NAME' is not running."
        return
    fi
    echo "Stopping sandbox '$NAME'..."
    "${LXC[@]}" stop "$NAME"
    echo "Stopped."
}

show_status() {
    check_installation
    if container_running; then
        echo "Sandbox '$NAME' is running."
        print_connection_info
    else
        echo "Sandbox '$NAME' is stopped."
        echo "Start it with: $0 start"
    fi
}

shell_sandbox() {
    check_installation
    container_running || die "Sandbox '$NAME' is not running. Run: $0 start"
    exec "${LXC[@]}" exec "$NAME" -- bash -l
}

uninstall_sandbox() {
    echo "=== Sandbox Uninstaller ==="
    echo

    if ! command -v lxc >/dev/null 2>&1; then
        echo "LXD is not installed, nothing to do."
        rm -rf -- "$STATE_DIR"
        return
    fi
    setup_lxc_cmd

    echo "This will permanently delete:"
    echo "  sandbox container '$NAME' (all its users, files and snapshots)"
    echo "  $STATE_DIR"
    echo
    echo "The sandbox script itself will NOT be deleted."
    echo

    local confirm
    read -rp "Are you sure you want to uninstall? Type YES to confirm: " confirm || true
    if [[ "$confirm" != "YES" ]]; then
        echo "Uninstall cancelled."
        return
    fi

    if container_exists; then
        "${LXC[@]}" delete "$NAME" --force
        echo "Deleted container '$NAME'."
    fi

    # Safety checks: only remove the expected state directory.
    [[ "$STATE_DIR" == "$HOME/.sandbox-box" ]] || die "Unexpected state path."
    rm -rf -- "$STATE_DIR"

    local remove_lxd=""
    read -rp "Also remove LXD itself (snap) and all its other containers/images? [y/N]: " remove_lxd || true
    if [[ "$remove_lxd" =~ ^[Yy]$ ]]; then
        sudo snap remove --purge lxd
        echo "LXD removed."
    fi

    echo
    echo "Sandbox successfully uninstalled."
    echo "You can now perform a fresh installation with:"
    echo "$0 install"
}

# ---------------------------------------------------------------- main

usage() {
    cat <<EOF
Usage: $0 {install|config|start|stop|status|shell|logs|agent|forward|unforward|uninstall} [name]

  install [name]   Install LXD, create the sandbox (asks for a name, default: $DEFAULT_NAME)
  config           Menu: list / add / remove users in the sandbox
  start            Start the sandbox and show its SSH address
  stop             Stop the sandbox
  status           Show whether the sandbox is running
  shell            Open a root shell inside the sandbox (no SSH needed)
  agent <action> [user]
                   action = start|stop|pause|resume one agent (no user = pick from a list)
  agent [user] message [text] [--chat]
                   Send a message to an agent and wait for its reply (no text = type it;
                   --chat = keep talking until /exit or Ctrl-C)
  forward [port]   Make the host's 127.0.0.1:<port> reachable inside the sandbox (no port = list)
  unforward <port> Remove a forwarded port
  logs [user] [--stream]
                   Live-monitor an agent's conversation (name = the user, not the sandbox);
                   --stream = token by token, as the API returns it, with tool calls and results
  uninstall        Delete the sandbox (and optionally LXD)

The name can also be given with the SANDBOX_NAME environment variable.
EOF
}

cmd="${1:-}"
case "$cmd" in
    install)
        install_sandbox "${2:-}"
        ;;
    config | start | stop | status | shell | uninstall)
        resolve_name "${2:-}"
        case "$cmd" in
            config)    config_sandbox ;;
            start)     start_sandbox ;;
            stop)      stop_sandbox ;;
            status)    show_status ;;
            shell)     shell_sandbox ;;
            uninstall) uninstall_sandbox ;;
        esac
        ;;
    logs)
        resolve_name ""
        logs_agent "${2:-}" "${3:-}"
        ;;
    agent)
        resolve_name ""
        agent_cmd "${@:2}"
        ;;
    forward)
        resolve_name ""
        forward_port "${2:-}"
        ;;
    unforward)
        resolve_name ""
        unforward_port "${2:-}"
        ;;
    *)
        usage
        exit 1
        ;;
esac
