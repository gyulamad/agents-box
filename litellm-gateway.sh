#!/usr/bin/env bash
set -Eeuo pipefail

INSTALL_DIR="$HOME/litellm-gateway"
VENV_DIR="$INSTALL_DIR/.venv"
ENV_FILE="$INSTALL_DIR/.env"
CONFIG_FILE="$INSTALL_DIR/config.yaml"
HOST="127.0.0.1"
PORT="4000"
PID_FILE="$INSTALL_DIR/litellm.pid"
LOG_FILE="$INSTALL_DIR/litellm.log"

die() {
    echo "ERROR: $*" >&2
    exit 1
}

check_installation() {
    [[ -d "$INSTALL_DIR" ]] || die "Gateway is not installed. Run: $0 install"
    [[ -x "$VENV_DIR/bin/litellm" ]] || die "LiteLLM is missing. Run: $0 install"
    [[ -f "$ENV_FILE" ]] || die ".env file is missing. Run: $0 install"
    [[ -f "$CONFIG_FILE" ]] || die "config.yaml is missing. Run: $0 install"
}

valid_model_id() {
    [[ "$1" =~ ^[a-zA-Z0-9._:/-]+$ ]]
}

PROVIDERS_FILE="$INSTALL_DIR/providers.list"
# One "<provider> <key-id>" line per disabled API key (kept in providers.list, left out of config.yaml).
DISABLED_FILE="$INSTALL_DIR/disabled.list"
PROVIDER_IDS=(groq gemini openrouter)

provider_label() {
    case "$1" in
        groq) echo "Groq" ;;
        gemini) echo "Google Gemini" ;;
        openrouter) echo "OpenRouter" ;;
    esac
}

provider_env() {
    case "$1" in
        groq) echo "GROQ_API_KEY" ;;
        gemini) echo "GEMINI_API_KEY" ;;
        openrouter) echo "OPENROUTER_API_KEY" ;;
    esac
}

set_env_value() {
    local tmp
    tmp="$(mktemp)"
    grep -v "^$1=" "$ENV_FILE" > "$tmp" || true
    printf '%s=%q\n' "$1" "$2" >> "$tmp"
    cat "$tmp" > "$ENV_FILE"
    rm -f "$tmp"
}

unset_env_value() {
    local tmp
    tmp="$(mktemp)"
    grep -v "^$1=" "$ENV_FILE" > "$tmp" || true
    cat "$tmp" > "$ENV_FILE"
    rm -f "$tmp"
}

get_env_value() {
    ( set +u; set -a; source "$ENV_FILE"; printf '%s' "${!1:-}" )
}

mask_key() {
    local k="$1"
    if (( ${#k} <= 8 )); then
        echo "****"
    else
        echo "${k:0:4}...${k: -4}"
    fi
}

# Env var holding the key with id $2 of provider $1. The "legacy" id is the
# pre-multi-key variable (e.g. GROQ_API_KEY); other ids are GROQ_API_KEY_k1, _k2, ...
key_env() {
    local base
    base="$(provider_env "$1")"
    if [[ "$2" == legacy ]]; then echo "$base"; else echo "${base}_$2"; fi
}

# providers.list line format: "<provider> <key-id> <model>", one line per key+model.
# Convert old "<provider> <model>" lines to "<provider> legacy <model>" (no re-entry needed).
migrate_providers() {
    [[ -s "$PROVIDERS_FILE" ]] || return 0
    awk 'NF==2{f=1} END{exit !f}' "$PROVIDERS_FILE" || return 0
    local tmp
    tmp="$(mktemp)"
    awk 'NF==2{print $1, "legacy", $2; next} NF{print}' "$PROVIDERS_FILE" > "$tmp"
    cat "$tmp" > "$PROVIDERS_FILE"
    rm -f "$tmp"
}

is_disabled() {
    grep -qxF "$1 $2" "$DISABLED_FILE" 2>/dev/null
}

next_key_id() {
    local n=1
    while grep -q "^$1 k$n " "$PROVIDERS_FILE" 2>/dev/null; do n=$((n + 1)); done
    echo "k$n"
}

# Offer a gateway restart (config changes only apply after one).
offer_restart() {
    if is_running; then
        local r
        read -rp "Restart gateway now to apply changes? [y/N]: " r || return 0
        if [[ "$r" =~ ^[Yy]$ ]]; then
            stop_gateway
            ( start_gateway ) || true
        else
            echo "Changes apply after the next gateway restart."
        fi
    else
        echo "Gateway is not running; changes apply on next start."
    fi
}

# Regenerate config.yaml from providers.list
write_config() {
    migrate_providers
    {
        local p id m entries=""
        if [[ -s "$PROVIDERS_FILE" ]]; then
            while read -r p id m; do
                [[ -n "$m" ]] || continue
                ! is_disabled "$p" "$id" || continue
                entries+="  - model_name: free-smart
    litellm_params:
      model: $p/$m
      api_key: os.environ/$(key_env "$p" "$id")
"
            done < "$PROVIDERS_FILE"
        fi
        if [[ -n "$entries" ]]; then
            echo "model_list:"
            printf '%s' "$entries"
        else
            echo "model_list: []"
        fi
        echo
        echo "router_settings:"
        echo "  routing_strategy: simple-shuffle"
        echo "  num_retries: 5"
        echo "  cooldown_time: 60"
        echo "  enable_weighted_failover: true"
        echo
        echo "general_settings:"
        echo "  master_key: os.environ/LITELLM_MASTER_KEY"
    } > "$CONFIG_FILE"
    chmod 600 "$CONFIG_FILE"
}

# Print free, tool-calling-capable models for a provider, one per line: "<id><TAB><details>".
# Key is read from $API_KEY. Agents need tool calls, so models without them are dropped:
#   openrouter: uses the "tools" entry in supported_parameters (reliable)
#   groq/gemini: the API has no capability flag, so non-tool model families are skipped by name
fetch_models() {
    python3 - "$1" <<'PY'
import json, os, sys, urllib.request

provider, key = sys.argv[1], os.environ["API_KEY"]

def k(n):
    try:
        n = int(n)
    except (TypeError, ValueError):
        return None
    return "%dk" % round(n / 1000) if n >= 1000 else str(n)

def info(**kw):
    return ", ".join(b if a == "name" else "%s %s" % (a, b) for a, b in kw.items() if b)

def get(url, headers):
    headers["User-Agent"] = "agents-box/1.0"
    with urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=20) as r:
        return json.load(r)

try:
    if provider == "groq":
        # Every Groq model is available on the free tier (rate-limited). Skip non-chat models and
        # compound (server-side tools only, no local function calling).
        d = get("https://api.groq.com/openai/v1/models", {"Authorization": "Bearer " + key})
        skip = ("whisper", "tts", "guard", "orpheus", "compound")
        ids = {m["id"]: info(ctx=k(m.get("context_window")), out=k(m.get("max_completion_tokens")),
                             by=m.get("owned_by"))
               for m in d["data"]
               if m.get("active", True) and not any(x in m["id"] for x in skip)}
    elif provider == "gemini":
        d = get("https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000",
                {"x-goog-api-key": key})
        ids = {m["name"].split("/", 1)[-1]: info(name=m.get("displayName"), ctx=k(m.get("inputTokenLimit")),
                                                 out=k(m.get("outputTokenLimit")))
               for m in d.get("models", [])
               if "generateContent" in m.get("supportedGenerationMethods", [])}
        # Gemma and media/embedding models do not support function calling.
        skip = ("gemma", "tts", "image", "audio", "embedding", "aqa", "imagen", "veo", "learnlm", "robotics")
        ids = {i: v for i, v in ids.items() if not any(x in i for x in skip)}
    elif provider == "openrouter":
        d = get("https://openrouter.ai/api/v1/models", {"Authorization": "Bearer " + key})
        def free(m):
            if m["id"].endswith(":free"):
                return True
            p = m.get("pricing", {})
            try:
                return float(p["prompt"]) == 0 and float(p["completion"]) == 0
            except (KeyError, ValueError, TypeError):
                return False
        ids = {m["id"]: info(name=m.get("name"), ctx=k(m.get("context_length")),
                             out=k((m.get("top_provider") or {}).get("max_completion_tokens")))
               for m in d["data"]
               if free(m) and "tools" in m.get("supported_parameters", [])
               and "text" in m.get("architecture", {}).get("output_modalities", ["text"])}
    else:
        sys.exit("Unknown provider")
except Exception as e:
    sys.exit("Request failed: %s" % e)

for i in sorted(ids):
    print(i + "\t" + ids[i].replace("\t", " ").replace("\n", " "))
PY
}

install_gateway() {
    echo "=== LiteLLM Gateway Installer ==="
    echo

    if ! command -v python3 >/dev/null 2>&1; then
        die "Python 3 is required."
    fi

    if ! python3 -m venv --help >/dev/null 2>&1; then
        echo "Python venv support is missing."
        echo "On Debian/Ubuntu, run:"
        echo "sudo apt update && sudo apt install python3-venv python3-full"
        exit 1
    fi

    mkdir -p "$INSTALL_DIR"

    echo "Creating Python virtual environment..."
    python3 -m venv "$VENV_DIR"

    echo "Installing LiteLLM..."
    "$VENV_DIR/bin/python" -m pip install --upgrade pip
    "$VENV_DIR/bin/python" -m pip install --upgrade 'litellm[proxy]'

    if [[ ! -f "$ENV_FILE" ]]; then
        echo "Generating LiteLLM master key..."
        : > "$ENV_FILE"
        chmod 600 "$ENV_FILE"
        set_env_value "LITELLM_MASTER_KEY" "sk-$(python3 -c 'import secrets; print(secrets.token_hex(32))')"
    fi

    [[ -f "$PROVIDERS_FILE" ]] || : > "$PROVIDERS_FILE"
    chmod 600 "$PROVIDERS_FILE"
    write_config

    echo
    echo "Installation completed."
    echo "Install directory: $INSTALL_DIR"
    echo
    echo "Your master key is:"
    echo "$(get_env_value LITELLM_MASTER_KEY)"
    echo
    echo "Keep this key private."
    echo
    echo "Next, add a provider:   $0 config"
    echo "Then start the gateway: $0 start"
}

list_apis() {
    echo
    if [[ ! -s "$PROVIDERS_FILE" ]]; then
        echo "No APIs configured."
        return
    fi
    local p id m n=0 last=""
    while read -r p id m; do
        if [[ "$p $id" != "$last" ]]; then
            n=$((n + 1))
            last="$p $id"
            echo "$n. $(provider_label "$p")  API key: $(mask_key "$(get_env_value "$(key_env "$p" "$id")")")$(is_disabled "$p" "$id" && echo "  [disabled]" || true)"
        fi
        echo "   Model: $m"
    done < "$PROVIDERS_FILE"
}

# Let the user pick models for provider $1 using key $2. Result in PICKED[]; returns 1 if nothing was picked.
pick_models() {
    local provider="$1" key="$2" i
    echo "Fetching available free models with tool-call support..."
    local models_out
    if ! models_out="$(API_KEY="$key" fetch_models "$provider")"; then
        echo "Failed to fetch models (check the API key and network)."
        return 1
    fi
    if [[ -z "$models_out" ]]; then
        echo "No free models with tool-call support found."
        return 1
    fi
    local models=() details=() line
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        models+=("${line%%$'\t'*}")
        details+=("${line#*$'\t'}")
    done <<< "$models_out"

    echo
    for i in "${!models[@]}"; do
        if [[ -n "${details[$i]}" && "${details[$i]}" != "${models[$i]}" ]]; then
            echo "$((i + 1)). ${models[$i]}  (${details[$i]})"
        else
            echo "$((i + 1)). ${models[$i]}"
        fi
    done
    echo "0. Cancel"

    local sel picked=() n
    read -rp "Select models (numbers separated by spaces): " sel
    [[ "$sel" == "0" ]] && return 1
    for n in $sel; do
        if ! [[ "$n" =~ ^[0-9]+$ ]] || (( n < 1 || n > ${#models[@]} )); then
            echo "Invalid choice: $n"
            return 1
        fi
        valid_model_id "${models[$((n - 1))]}" || { echo "Unsupported model ID: ${models[$((n - 1))]}"; return 1; }
        picked+=("${models[$((n - 1))]}")
    done
    (( ${#picked[@]} > 0 )) || { echo "No models selected."; return 1; }
    PICKED=("${picked[@]}")
    return 0
}

# Replace the model lines of key $2 of provider $1 with PICKED[].
save_models() {
    local tmp m
    tmp="$(mktemp)"
    grep -v "^$1 $2 " "$PROVIDERS_FILE" > "$tmp" || true
    for m in $(printf '%s\n' "${PICKED[@]}" | sort -u); do
        echo "$1 $2 $m" >> "$tmp"
    done
    cat "$tmp" > "$PROVIDERS_FILE"
    rm -f "$tmp"
}

add_api() {
    echo
    echo "Select provider:"
    local i
    for i in "${!PROVIDER_IDS[@]}"; do
        echo "$((i + 1)). $(provider_label "${PROVIDER_IDS[$i]}")"
    done
    echo "0. Cancel"

    local choice
    read -rp "> " choice
    [[ "$choice" == "0" ]] && return
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > ${#PROVIDER_IDS[@]} )); then
        echo "Invalid choice."
        return
    fi
    local provider="${PROVIDER_IDS[$((choice - 1))]}"

    local key
    read -rsp "$(provider_label "$provider") API key: " key
    echo
    [[ -n "$key" ]] || { echo "API key cannot be empty."; return; }

    pick_models "$provider" "$key" || return

    # Same key already stored for this provider? Update its models instead of adding a second entry.
    local id="" p kid
    while read -r p kid _; do
        [[ "$p" == "$provider" ]] || continue
        if [[ "$(get_env_value "$(key_env "$provider" "$kid")")" == "$key" ]]; then
            id="$kid"
            break
        fi
    done < "$PROVIDERS_FILE"
    if [[ -n "$id" ]]; then
        echo "This key is already configured; updating its models."
    else
        id="$(next_key_id "$provider")"
    fi

    set_env_value "$(key_env "$provider" "$id")" "$key"
    save_models "$provider" "$id"
    write_config

    echo "Saved: $(provider_label "$provider") key $(mask_key "$key") -> ${PICKED[*]}"
    offer_restart
}

# Prompt for a configured API key; sets SEL_P / SEL_ID. $1 = prompt text. Returns 1 on cancel.
select_key() {
    if [[ ! -s "$PROVIDERS_FILE" ]]; then
        echo
        echo "No APIs configured."
        return 1
    fi

    echo
    echo "$1"
    local ps=() ids=() p id n=0 st choice
    while read -r p id; do
        ps+=("$p")
        ids+=("$id")
        n=$((n + 1))
        st=""
        if is_disabled "$p" "$id"; then st="  [disabled]"; fi
        echo "$n. $(provider_label "$p")  API key: $(mask_key "$(get_env_value "$(key_env "$p" "$id")")")  ($(grep -c "^$p $id " "$PROVIDERS_FILE") models)$st"
    done < <(awk 'NF>=3 && !s[$1" "$2]++ {print $1, $2}' "$PROVIDERS_FILE")
    echo "0. Cancel"

    read -rp "> " choice || return 1
    [[ "$choice" == "0" ]] && return 1
    if ! [[ "$choice" =~ ^[0-9]+$ ]] || (( choice < 1 || choice > n )); then
        echo "Invalid choice."
        return 1
    fi
    SEL_P="${ps[$((choice - 1))]}"
    SEL_ID="${ids[$((choice - 1))]}"
}

modify_api() {
    select_key "Select API key to modify:" || return
    local provider="$SEL_P" kid="$SEL_ID" choice key
    echo
    echo "1. Change API key"
    echo "2. Change models"
    echo "0. Cancel"
    read -rp "> " choice || return 0
    case "$choice" in
        1)
            read -rsp "New $(provider_label "$provider") API key: " key
            echo
            [[ -n "$key" ]] || { echo "API key cannot be empty."; return; }
            set_env_value "$(key_env "$provider" "$kid")" "$key"
            echo "API key updated."
            ;;
        2)
            pick_models "$provider" "$(get_env_value "$(key_env "$provider" "$kid")")" || return
            save_models "$provider" "$kid"
            write_config
            echo "Models updated: ${PICKED[*]}"
            ;;
        *) return ;;
    esac
    offer_restart
}

toggle_api() {
    select_key "Select API key to enable/disable:" || return
    local tmp
    if is_disabled "$SEL_P" "$SEL_ID"; then
        tmp="$(mktemp)"
        grep -vxF "$SEL_P $SEL_ID" "$DISABLED_FILE" > "$tmp" || true
        cat "$tmp" > "$DISABLED_FILE"
        rm -f "$tmp"
        echo "Enabled."
    else
        echo "$SEL_P $SEL_ID" >> "$DISABLED_FILE"
        echo "Disabled."
    fi
    write_config
    offer_restart
}

remove_api() {
    select_key "Select API key to remove:" || return
    local provider="$SEL_P" kid="$SEL_ID"

    local confirm
    read -rp "Remove this $(provider_label "$provider") key and all its models? [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "Cancelled."
        return
    fi

    unset_env_value "$(key_env "$provider" "$kid")"
    local tmp
    tmp="$(mktemp)"
    grep -v "^$provider $kid " "$PROVIDERS_FILE" > "$tmp" || true
    cat "$tmp" > "$PROVIDERS_FILE"
    grep -vxF "$provider $kid" "$DISABLED_FILE" > "$tmp" 2>/dev/null || true
    [[ ! -f "$DISABLED_FILE" ]] || cat "$tmp" > "$DISABLED_FILE"
    rm -f "$tmp"
    write_config

    echo "Removed $(provider_label "$provider") key."
    offer_restart
}

# ---------------------------------------------------------------- autostart
# Autostart on host boot = a user crontab "@reboot <this script> start" entry.
AUTOSTART_TAG="# litellm-gateway-autostart"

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
    [[ -f "$PROVIDERS_FILE" ]] || : > "$PROVIDERS_FILE"
    migrate_providers

    local choice
    while true; do
        echo
        echo "=== LiteLLM Gateway Configuration ==="
        echo
        echo "1. List APIs"
        echo "2. Add API"
        echo "3. Modify API"
        echo "4. Enable/disable API"
        echo "5. Remove API"
        echo "6. Autostart on host boot (now: $(autostart_state))"
        echo "7. Exit"
        read -rp "> " choice || return 0
        case "$choice" in
            1) list_apis ;;
            2) add_api ;;
            3) modify_api ;;
            4) toggle_api ;;
            5) remove_api ;;
            6) toggle_autostart ;;
            7) return 0 ;;
            *) echo "Invalid choice." ;;
        esac
    done
}

# Is the process in the PID file ours and alive?
is_running() {
    local pid
    pid="$(cat "$PID_FILE" 2>/dev/null)" || return 1
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1
    tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null | grep -q "$INSTALL_DIR"
}

# Foreground launch.
run_gateway() {
    check_installation

    [[ -s "$PROVIDERS_FILE" ]] || echo "Warning: no APIs configured. Run: $0 config"

    echo "Running LiteLLM gateway in the foreground (Ctrl+C to stop)..."
    cd "$INSTALL_DIR"

    set -a
    source "$ENV_FILE"
    set +a

    exec "$VENV_DIR/bin/litellm" \
        --config "$CONFIG_FILE" \
        --host "$HOST" \
        --port "$PORT"
}

start_gateway() {
    check_installation

    if is_running; then
        echo "Gateway is already running (pid $(cat "$PID_FILE")) at http://$HOST:$PORT"
        return
    fi

    [[ -s "$PROVIDERS_FILE" ]] || echo "Warning: no APIs configured. Run: $0 config"

    echo "Starting LiteLLM gateway..."
    (
        cd "$INSTALL_DIR"
        set -a
        source "$ENV_FILE"
        set +a
        # shellcheck disable=SC2016
        nohup setsid bash -c 'echo $$ > "$0"; exec "$@"' "$PID_FILE" \
            "$VENV_DIR/bin/litellm" --config "$CONFIG_FILE" --host "$HOST" --port "$PORT" \
            >> "$LOG_FILE" 2>&1 < /dev/null &
    )

    local i
    for i in $(seq 1 120); do
        if curl -sS -o /dev/null "http://$HOST:$PORT/health/liveliness" 2>/dev/null; then
            echo "Gateway is running at http://$HOST:$PORT (log: $LOG_FILE)"
            return
        fi
        is_running || break
        sleep 0.5
    done
    echo "Gateway did not come up. Check: $LOG_FILE" >&2
    exit 1
}

stop_gateway() {
    if ! is_running; then
        echo "Gateway is not running."
        rm -f "$PID_FILE"
        return
    fi

    local pid i
    pid="$(cat "$PID_FILE")"
    echo "Stopping LiteLLM gateway (pid $pid)..."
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

    echo "Checking LiteLLM gateway..."

    if is_running; then
        echo "Gateway is running (pid $(cat "$PID_FILE"))."
    fi

    # Any HTTP answer (even 401) means the server is up.
    if curl -sS -o /dev/null "http://$HOST:$PORT/health/liveliness" 2>/dev/null; then
        echo "Gateway is responding at http://$HOST:$PORT"
    else
        echo "Gateway is not responding."
        echo "Start it with: $0 start"
    fi
}

uninstall_gateway() {
    echo "=== LiteLLM Gateway Uninstaller ==="
    echo
    echo "This will permanently delete:"
    echo "  $INSTALL_DIR"
    echo
    echo "This includes the virtual environment, configuration,"
    echo "provider API keys, and LiteLLM master key."
    echo
    echo "The installer script itself will NOT be deleted."
    echo
    read -rp "Are you sure you want to uninstall? Type YES to confirm: " CONFIRM

    if [[ "$CONFIRM" != "YES" ]]; then
        echo "Uninstall cancelled."
        return
    fi

    # Safety checks: only remove the expected installation directory.
    [[ "$INSTALL_DIR" == "$HOME/litellm-gateway" ]] || die "Unexpected installation path."
    [[ "$INSTALL_DIR" != "/" && "$INSTALL_DIR" != "$HOME" ]] || die "Refusing to delete unsafe path."

    if [[ ! -d "$INSTALL_DIR" ]]; then
        echo "Gateway is already uninstalled."
        return
    fi

    stop_gateway
    autostart_off
    rm -rf -- "$INSTALL_DIR"

    echo
    echo "LiteLLM gateway successfully uninstalled."
    echo "You can now perform a fresh installation with:"
    echo "$0 install"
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
