#!/usr/bin/env bash
#
# sandbox.sh - LXD/LXC sandbox manager (Ubuntu / Lubuntu)
#
# Usage: ./sandbox.sh {install|config|start|stop|status|shell|uninstall} [name]
#
set -Eeuo pipefail

DEFAULT_NAME="sandbox"
IMAGE="ubuntu:24.04"
STATE_DIR="$HOME/.sandbox-box"
NAME_FILE="$STATE_DIR/name"
SSHD_DROPIN="/etc/ssh/sshd_config.d/50-sandbox.conf"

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
            echo "$n. $u (sudo)"
        else
            echo "$n. $u"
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

    sbx pkill -KILL -u "$user" >/dev/null 2>&1 || true
    sbx userdel -r "$user" 2>/dev/null || sbx userdel -r -f "$user"
    echo "Removed '$user'."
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
        echo "4. Exit"
        read -rp "> " choice || return 0

        case "$choice" in
            1) list_users ;;
            2) add_user ;;
            3) remove_user ;;
            4) return 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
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
Usage: $0 {install|config|start|stop|status|shell|uninstall} [name]

  install [name]   Install LXD, create the sandbox (asks for a name, default: $DEFAULT_NAME)
  config           Menu: list / add / remove users in the sandbox
  start            Start the sandbox and show its SSH address
  stop             Stop the sandbox
  status           Show whether the sandbox is running
  shell            Open a root shell inside the sandbox (no SSH needed)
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
    *)
        usage
        exit 1
        ;;
esac
