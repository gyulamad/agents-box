#!/usr/bin/env bash
set -Eeuo pipefail

INSTALL_DIR="$HOME/litellm-gateway"
VENV_DIR="$INSTALL_DIR/.venv"
ENV_FILE="$INSTALL_DIR/.env"
CONFIG_FILE="$INSTALL_DIR/config.yaml"
HOST="127.0.0.1"
PORT="4000"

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

save_env_value() {
    local name="$1"
    local value="$2"
    printf '%s=%q\n' "$name" "$value" >> "$ENV_FILE"
}

valid_model_id() {
    [[ "$1" =~ ^[a-zA-Z0-9._:/-]+$ ]]
}

install_gateway() {
    echo "=== LiteLLM Gateway Installer ==="
    echo

    mkdir -p "$INSTALL_DIR"

    if ! command -v python3 >/dev/null 2>&1; then
        die "Python 3 is required."
    fi

    if ! python3 -m venv --help >/dev/null 2>&1; then
        echo "Python venv support is missing."
        echo "On Debian/Ubuntu, run:"
        echo "sudo apt update && sudo apt install python3-venv python3-full"
        exit 1
    fi

    echo "Creating Python virtual environment..."
    python3 -m venv "$VENV_DIR"

    echo "Installing LiteLLM..."
    "$VENV_DIR/bin/python" -m pip install --upgrade pip
    "$VENV_DIR/bin/python" -m pip install --upgrade 'litellm[proxy]'

    echo
    echo "Enter the API keys for the providers you want to use."
    echo "Leave a key empty to skip that provider."
    echo

    read -rsp "Groq API key: " GROQ_KEY
    echo
    read -rsp "OpenRouter API key: " OPENROUTER_KEY
    echo
    read -rsp "Google Gemini API key: " GEMINI_KEY
    echo

    if [[ -z "$GROQ_KEY" && -z "$OPENROUTER_KEY" && -z "$GEMINI_KEY" ]]; then
        die "You must configure at least one provider."
    fi

    GROQ_MODEL=""
    OPENROUTER_MODEL=""
    GEMINI_MODEL=""

    if [[ -n "$GROQ_KEY" ]]; then
        read -rp "Groq model ID: " GROQ_MODEL
        valid_model_id "$GROQ_MODEL" || die "Invalid Groq model ID."
    fi

    if [[ -n "$OPENROUTER_KEY" ]]; then
        read -rp "OpenRouter model ID (use a model ending in :free for free models): " OPENROUTER_MODEL
        valid_model_id "$OPENROUTER_MODEL" || die "Invalid OpenRouter model ID."
    fi

    if [[ -n "$GEMINI_KEY" ]]; then
        read -rp "Gemini model ID: " GEMINI_MODEL
        valid_model_id "$GEMINI_MODEL" || die "Invalid Gemini model ID."
    fi

    echo
    echo "Generating LiteLLM master key..."

    MASTER_KEY="sk-$(python3 -c 'import secrets; print(secrets.token_hex(32))')"

    : > "$ENV_FILE"
    chmod 600 "$ENV_FILE"

    save_env_value "LITELLM_MASTER_KEY" "$MASTER_KEY"

    if [[ -n "$GROQ_KEY" ]]; then
        save_env_value "GROQ_API_KEY" "$GROQ_KEY"
    fi

    if [[ -n "$OPENROUTER_KEY" ]]; then
        save_env_value "OPENROUTER_API_KEY" "$OPENROUTER_KEY"
    fi

    if [[ -n "$GEMINI_KEY" ]]; then
        save_env_value "GEMINI_API_KEY" "$GEMINI_KEY"
    fi

    echo "Writing LiteLLM configuration..."

    cat > "$CONFIG_FILE" <<'YAML'
model_list:
YAML

    if [[ -n "$GROQ_KEY" ]]; then
        cat >> "$CONFIG_FILE" <<YAML
  - model_name: free-smart
    litellm_params:
      model: groq/$GROQ_MODEL
      api_key: os.environ/GROQ_API_KEY
YAML
    fi

    if [[ -n "$OPENROUTER_KEY" ]]; then
        cat >> "$CONFIG_FILE" <<YAML
  - model_name: free-smart
    litellm_params:
      model: openrouter/$OPENROUTER_MODEL
      api_key: os.environ/OPENROUTER_API_KEY
YAML
    fi

    if [[ -n "$GEMINI_KEY" ]]; then
        cat >> "$CONFIG_FILE" <<YAML
  - model_name: free-smart
    litellm_params:
      model: gemini/$GEMINI_MODEL
      api_key: os.environ/GEMINI_API_KEY
YAML
    fi

    cat >> "$CONFIG_FILE" <<'YAML'

general_settings:
  master_key: os.environ/LITELLM_MASTER_KEY
YAML

    chmod 600 "$ENV_FILE" "$CONFIG_FILE"

    echo
    echo "Installation completed."
    echo "Install directory: $INSTALL_DIR"
    echo
    echo "Your master key is:"
    echo "$MASTER_KEY"
    echo
    echo "Keep this key private."
    echo
    echo "Start the gateway with:"
    echo "$0 start"
}

start_gateway() {
    check_installation

    echo "Starting LiteLLM gateway..."
    cd "$INSTALL_DIR"

    set -a
    source "$ENV_FILE"
    set +a

    exec "$VENV_DIR/bin/litellm" \
        --config "$CONFIG_FILE" \
        --host "$HOST" \
        --port "$PORT"
}

show_status() {
    check_installation

    echo "Checking LiteLLM gateway..."

    if curl -fsS "http://$HOST:$PORT/health" >/dev/null 2>&1; then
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
    start)
        start_gateway
        ;;
    status)
        show_status
        ;;
    uninstall)
        uninstall_gateway
        ;;
    *)
        echo "Usage: $0 {install|start|status|uninstall}"
        exit 1
        ;;
esac
