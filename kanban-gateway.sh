#!/usr/bin/env bash
#
# kanban-gateway.sh - local Task Board (Apache + PHP + MariaDB), host side
#
# Usage: ./kanban-gateway.sh {install|config|start|stop|status|uninstall}
#
# Serves https://github.com/gyulamad/task-board at http://localhost/kanban
# (local clients only). sandbox.sh forwards port 80 into the sandbox.
# Needs a Debian/Ubuntu host (apt) and sudo.
set -Eeuo pipefail

INSTALL_DIR="$HOME/kanban-gateway"
STATE_FILE="$INSTALL_DIR/state"     # apache_ours / db_ours (1 = installed by this script)
DB_ENV="$INSTALL_DIR/db.env"
WEB_DIR="/var/www/kanban"
CONF_NAME="kanban"
CONF_FILE="/etc/apache2/conf-available/$CONF_NAME.conf"
URL="http://localhost/kanban"
RAW="https://raw.githubusercontent.com/gyulamad/task-board/master"
DB_NAME="taskboard"
DB_USER="taskboard"

SUDO=()
[[ $EUID -eq 0 ]] || SUDO=(sudo)

die() {
    echo "ERROR: $*" >&2
    exit 1
}

as_root() { "${SUDO[@]}" "$@"; }

pkg_installed() {
    dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q "install ok installed"
}

db_service() {
    local s
    for s in mariadb mysql; do
        if [[ -e "/lib/systemd/system/$s.service" || -e "/usr/lib/systemd/system/$s.service" ]]; then
            echo "$s"
            return
        fi
    done
    echo mariadb
}

svc_active() { as_root systemctl is-active --quiet "$1"; }

svc_start() { svc_active "$1" || as_root systemctl start "$1"; }

apache_reload() {
    if svc_active apache2; then as_root systemctl reload apache2; else as_root systemctl start apache2; fi
}

# Installed by this script, or set up separately (a /var/www/kanban dir or an
# Apache config mentioning kanban).
is_installed() {
    [[ -f "$STATE_FILE" ]] && return 0
    pkg_installed apache2 || return 1
    [[ -d "$WEB_DIR" ]] || grep -rqsi kanban /etc/apache2/sites-available /etc/apache2/conf-available
}

check_installation() {
    if [[ ! -f "$STATE_FILE" ]]; then
        # Board set up outside this script: adopt the existing Apache.
        is_installed || die "Kanban gateway is not installed. Run: $0 install"
        mkdir -p "$INSTALL_DIR"
        printf 'apache_ours=1\ndb_ours=1\n' > "$STATE_FILE"
        echo "Adopted existing Apache setup (stop/start will manage Apache and the database)."
    fi
    # shellcheck disable=SC1090
    source "$STATE_FILE"
}

has_conf() { [[ -f "$CONF_FILE" ]]; }

is_board_installed() {
    [[ -f "$WEB_DIR/config.php" ]] || curl -fsS -o /dev/null "$URL/?page=login" 2>/dev/null
}

load_db_env() {
    [[ -f "$DB_ENV" ]] || return 1
    # shellcheck disable=SC1090
    source "$DB_ENV"
}

show_db() {
    load_db_env || { echo "No credentials stored by this script (the board was set up separately)."; return 0; }
    echo "  Database host:     localhost"
    echo "  Database name:     $DB_NAME"
    echo "  Database user:     $DB_USER"
    echo "  Database password: $DB_PASS"
}

# ---------------------------------------------------------------- install

setup_database() {
    local db_svc
    db_svc="$(db_service)"
    svc_start "$db_svc"
    if [[ ! -f "$DB_ENV" ]]; then
        (
            umask 077
            printf 'DB_PASS=%s\n' "$(openssl rand -hex 12)" > "$DB_ENV"
        )
    fi
    load_db_env || die "Could not read $DB_ENV."
    as_root mysql <<SQL || die "Could not run SQL as the database admin. Create database '$DB_NAME' and user '$DB_USER' manually."
CREATE DATABASE IF NOT EXISTS \`$DB_NAME\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci;
CREATE USER IF NOT EXISTS '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
ALTER USER '$DB_USER'@'localhost' IDENTIFIED BY '$DB_PASS';
GRANT ALL PRIVILEGES ON \`$DB_NAME\`.* TO '$DB_USER'@'localhost';
FLUSH PRIVILEGES;
SQL
}

install_gateway() {
    echo "=== Kanban Gateway Installer ==="
    command -v apt-get >/dev/null 2>&1 || die "apt-get not found; this installer supports Debian/Ubuntu only."
    mkdir -p "$INSTALL_DIR"

    # Remember what this script installs (first run only), so stop/uninstall
    # never touch an Apache or database that was already there.
    if [[ ! -f "$STATE_FILE" ]]; then
        local a=1 d=1
        pkg_installed apache2 && a=0
        { pkg_installed mariadb-server || pkg_installed mysql-server; } && d=0
        printf 'apache_ours=%s\ndb_ours=%s\n' "$a" "$d" > "$STATE_FILE"
    fi
    # shellcheck disable=SC1090
    source "$STATE_FILE"

    local pkgs=(apache2 libapache2-mod-php php php-mysql php-curl php-mbstring php-xml php-zip curl openssl)
    [[ "$db_ours" == 1 ]] && pkgs+=(mariadb-server)
    echo "Installing packages: ${pkgs[*]}"
    as_root apt-get update
    as_root env DEBIAN_FRONTEND=noninteractive apt-get install -y "${pkgs[@]}"

    php -r 'exit(PHP_VERSION_ID >= 80200 ? 0 : 1);' \
        || die "PHP 8.2 or newer is required (found $(php -r 'echo PHP_VERSION;'))."

    # Packages start their services; keep them off at boot if we installed them.
    [[ "$apache_ours" == 1 ]] && as_root systemctl disable apache2 >/dev/null 2>&1 || true
    [[ "$db_ours" == 1 ]] && as_root systemctl disable "$(db_service)" >/dev/null 2>&1 || true

    # An existing /kanban site that is not ours is left alone.
    local code own_site=1
    code="$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1/kanban/ || true)"
    if [[ ! -f "$CONF_FILE" && "$code" != 404 && "$code" != 000 ]]; then
        own_site=0
        echo "$URL/ already responds (HTTP $code); keeping the existing site."
    fi

    # Web root: only the installers; install.php fetches the application itself.
    [[ "$own_site" == 1 ]] || { setup_database; echo; echo "Kanban gateway installed."; return; }
    as_root install -d -o www-data -g www-data -m 755 "$WEB_DIR"
    if ! is_board_installed && [[ ! -f "$WEB_DIR/install.php" ]]; then
        local f tmp
        tmp="$(mktemp -d)"
        for f in install.php updater.php; do
            curl -fsSL "$RAW/$f" -o "$tmp/$f" || die "Could not download $f."
            as_root install -o www-data -g www-data -m 644 "$tmp/$f" "$WEB_DIR/$f"
        done
        rm -rf -- "$tmp"
    fi

    # /kanban -> web root, local clients only.
    as_root tee "$CONF_FILE" >/dev/null <<CONF
Alias /kanban $WEB_DIR
<Directory $WEB_DIR>
    Options -Indexes
    AllowOverride None
    Require local
</Directory>
CONF
    as_root a2enconf "$CONF_NAME" >/dev/null
    as_root apache2ctl configtest
    apache_reload

    setup_database

    echo
    if is_board_installed; then
        echo "Task Board is already set up: $URL/"
    else
        echo "Open this page in your browser and follow the installer:"
        echo "  $URL/install.php"
        echo
        echo "Step 1: install the application files (latest release is fine)."
        echo "Step 2: enter these database settings and create the first administrator:"
        show_db
        echo
        read -rp "Press Enter when the installation is finished... " _ || true
        if is_board_installed; then
            echo "Task Board is installed: $URL/"
        else
            echo "Setup not finished yet. Open $URL/install.php, or run: $0 install"
        fi
    fi
    echo
    echo "Kanban gateway installed."
}

# ---------------------------------------------------------------- run

start_gateway() {
    check_installation
    svc_start "$(db_service)"
    ! has_conf || as_root a2enconf "$CONF_NAME" >/dev/null
    apache_reload
    echo "Task Board is running at $URL/"
}

stop_gateway() {
    check_installation
    # Hide the site; stop services only if this script installed them.
    ! has_conf || as_root a2disconf "$CONF_NAME" >/dev/null 2>&1 || true
    if svc_active apache2; then
        if [[ "$apache_ours" == 1 ]]; then as_root systemctl stop apache2; else as_root systemctl reload apache2; fi
    fi
    if [[ "$db_ours" == 1 ]] && svc_active "$(db_service)"; then
        as_root systemctl stop "$(db_service)"
    fi
    echo "Task Board stopped."
}

show_status() {
    check_installation
    echo "Apache:     $(svc_active apache2 && echo running || echo stopped)"
    echo "Database:   $(svc_active "$(db_service)" && echo running || echo stopped)"
    echo "Site:       $URL/ ($(has_conf && { [[ -e /etc/apache2/conf-enabled/$CONF_NAME.conf ]] && echo enabled || echo disabled; } || echo "existing setup"))"
    echo "Board:      $(is_board_installed && echo installed || echo "not set up - open $URL/install.php")"
    echo "Autostart:  $(autostart_state)"
}

# ---------------------------------------------------------------- config

autostart_state() {
    if as_root systemctl is-enabled --quiet apache2 2>/dev/null \
        && as_root systemctl is-enabled --quiet "$(db_service)" 2>/dev/null; then
        echo on
    else
        echo off
    fi
}

toggle_autostart() {
    if [[ "$(autostart_state)" == on ]]; then
        as_root systemctl disable apache2 "$(db_service)" >/dev/null 2>&1 || true
    else
        as_root systemctl enable apache2 "$(db_service)" >/dev/null 2>&1 || true
    fi
    echo "Autostart on host boot: $(autostart_state)"
}

config_gateway() {
    check_installation
    local choice
    while true; do
        echo
        echo "=== Kanban Gateway Configuration ==="
        echo
        echo "1. Show database credentials"
        echo "2. Autostart on host boot (now: $(autostart_state))"
        echo "3. Exit"
        read -rp "> " choice || return 0
        case "$choice" in
            1) show_db ;;
            2) toggle_autostart ;;
            3) return 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
}

# ---------------------------------------------------------------- uninstall

uninstall_gateway() {
    echo "=== Kanban Gateway Uninstaller ==="
    echo
    echo "This will permanently delete:"
    echo "  $WEB_DIR (the board's files and uploads)"
    echo "  database '$DB_NAME' and user '$DB_USER' (all tasks and messages)"
    echo "  $CONF_FILE"
    echo "  $INSTALL_DIR"
    echo
    echo "The installer script itself will NOT be deleted."
    echo
    local confirm=""
    read -rp "Are you sure you want to uninstall? Type YES to confirm: " confirm || true
    if [[ "$confirm" != "YES" ]]; then
        echo "Uninstall cancelled."
        return
    fi
    if [[ ! -f "$STATE_FILE" ]]; then
        echo "Kanban gateway is already uninstalled."
        return
    fi
    # shellcheck disable=SC1090
    source "$STATE_FILE"

    as_root a2disconf "$CONF_NAME" >/dev/null 2>&1 || true
    as_root rm -f -- "$CONF_FILE"

    local db_svc
    db_svc="$(db_service)"
    if command -v mysql >/dev/null 2>&1; then
        svc_start "$db_svc" || true
        as_root mysql -e "DROP DATABASE IF EXISTS \`$DB_NAME\`; DROP USER IF EXISTS '$DB_USER'@'localhost';" \
            || echo "Warning: could not drop database '$DB_NAME' / user '$DB_USER'; remove them manually."
    fi

    [[ "$WEB_DIR" == "/var/www/kanban" ]] || die "Unexpected web path."
    as_root rm -rf -- "$WEB_DIR"

    if [[ "$apache_ours" == 1 || "$db_ours" == 1 ]]; then
        local purge=""
        read -rp "Also remove Apache/PHP/MariaDB packages installed by this script? [y/N]: " purge || true
        if [[ "$purge" =~ ^[Yy]$ ]]; then
            [[ "$apache_ours" == 1 ]] && as_root apt-get purge -y apache2 libapache2-mod-php 'php*' || true
            [[ "$db_ours" == 1 ]] && as_root apt-get purge -y mariadb-server || true
            as_root apt-get autoremove -y
        else
            [[ "$apache_ours" == 1 ]] && as_root systemctl stop apache2 || true
            [[ "$db_ours" == 1 ]] && as_root systemctl stop "$db_svc" || true
        fi
    else
        apache_reload || true
    fi

    [[ "$INSTALL_DIR" == "$HOME/kanban-gateway" ]] || die "Unexpected installation path."
    rm -rf -- "$INSTALL_DIR"

    echo
    echo "Kanban gateway successfully uninstalled."
    echo "You can now perform a fresh installation with:"
    echo "$0 install"
}

case "${1:-}" in
    install)   install_gateway ;;
    config)    config_gateway ;;
    start)     start_gateway ;;
    stop)      stop_gateway ;;
    status)    show_status ;;
    installed) is_installed ;;
    uninstall) uninstall_gateway ;;
    *)
        echo "Usage: $0 {install|config|start|stop|status|installed|uninstall}"
        exit 1
        ;;
esac
