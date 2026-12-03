#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"
CURRENT_USER="${USER:-$(id -un)}"
if [[ -z "${SSL_CERT_FILE:-}" && -f /etc/ssl/certs/ca-certificates.crt ]]; then
    export SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"
fi
if [[ -z "${REQUESTS_CA_BUNDLE:-}" && -f /etc/ssl/certs/ca-certificates.crt ]]; then
    export REQUESTS_CA_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
fi

# XDG Standard Base Directories
DATA_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/local-ai"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/local-ai"

MODELS_DIR="$DATA_DIR/models"
BIN_DIR="$DATA_DIR/bin/llama-vulkan/llama-b10679"
SERVER_BIN="$BIN_DIR/llama-server"

POLY_REPO_URL="https://github.com/VecSzn/PolyStrata.git"
POLY_DIR="$DATA_DIR/polystrata"
POLY_DATA_DIR="$DATA_DIR/polystrata-data"
POLY_DEFAULT_QUANT_QWEN36="${POLY_QUANT:-UD-Q4_K_M}"
POLY_DEFAULT_QUANT_TIEL="${POLY_QUANT:-UD-Q4_K_XL}"
POLY_DEFAULT_QUANT_INKLING="${POLY_QUANT:-UD-Q4_K_XL}"
POLY_DEFAULT_QUANT_CODER="${POLY_QUANT:-IQ1_M}"
POLY_DEFAULT_QUANT_GYRO="${POLY_QUANT:-Gyro-M}"
POLY_CTX="${POLY_CTX:-65536}"
POLY_VRAM_RESERVE_MIB="${POLY_VRAM_RESERVE_MIB:-768}"
POLY_START_TIMEOUT="180"

NINFER_BASE_DIR="$DATA_DIR/ninfer-all"
NINFER_MODELS_DIR="$NINFER_BASE_DIR/models"
NINFER_LOG_FILE="$STATE_DIR/ninfer.log"
NINFER_REQ_LOG_FILE="$STATE_DIR/ninfer-requests.jsonl"
NINFER_START_TIMEOUT="90"

PID_FILE="$STATE_DIR/server.pid"
LEGACY_PID_FILE="$STATE_DIR/llama_server.pid"
LLAMA_LOG_FILE="$STATE_DIR/llama_server.log"
POLY_LOG_FILE="$STATE_DIR/polystrata.log"
CURRENT_MODE_FILE="$STATE_DIR/current_mode"
CURRENT_ENGINE_FILE="$STATE_DIR/current_engine"
OPENCODE_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.json"

DEFAULT_MODEL="Qwen3.8-27B-UD-Q4_K_M.gguf"
MODEL_PATH="$MODELS_DIR/$DEFAULT_MODEL"

# Server parameters
HOST="127.0.0.1"
PORT="18080"
PARALLEL_SLOTS="1"
CACHE_TYPE_K="q4_0"
CACHE_TYPE_V="q4_0"
THREADS="6"
THREADS_BATCH="10"
MODEL_ALIAS="qwen3.8-27b,qwen3.8-27b-short,qwen3.8-27b-long"
LLAMA_START_TIMEOUT="90"

# Qwen 3.8 Sampling Parameters
TEMP="${LLAMA_TEMP:-0.7}"
TOP_P="0.95"
TOP_K="20"
MIN_P="0.0"
PRESENCE_PENALTY="${LLAMA_PRESENCE_PENALTY:-0.5}"
REASONING_BUDGET="${LLAMA_REASONING_BUDGET:-4096}"

mkdir -p "$DATA_DIR" "$MODELS_DIR" "$STATE_DIR"

ensure_llama_binary() {
    if [[ "${LLAMA_FORCE_VULKAN:-0}" != "1" ]] && command -v llama-server >/dev/null 2>&1; then
        SERVER_BIN=$(command -v llama-server)
        return 0
    fi
    if [[ ! -f "$SERVER_BIN" ]]; then
        echo "📦 llama-server binary not found. Downloading optimized Vulkan release (b10679)..."
        mkdir -p "$DATA_DIR/bin/llama-vulkan"
        curl -sLf "https://github.com/ggml-org/llama.cpp/releases/download/b10679/llama-b10679-bin-ubuntu-vulkan-x64.tar.gz" | tar -xz -C "$DATA_DIR/bin/llama-vulkan"
        chmod +x "$SERVER_BIN"
        echo "✅ Binary ready at $SERVER_BIN"
    fi
}

download_llama_model() {
    local repo="${1:-unsloth/Qwen3.8-27B-GGUF}"
    local file="${2:-$DEFAULT_MODEL}"
    echo "============================================================"
    echo "📥 Downloading Model: $repo"
    echo "📄 File:             $file"
    echo "📂 Destination:      $MODELS_DIR/$file"
    echo "============================================================"

    mkdir -p "$MODELS_DIR"
    if command -v uv >/dev/null 2>&1; then
        uv run --with huggingface_hub python -c "
import sys
from huggingface_hub import hf_hub_download
hf_hub_download(repo_id=sys.argv[1], filename=sys.argv[2], local_dir=sys.argv[3])
print('\n✅ Model downloaded successfully!')
" "$repo" "$file" "$MODELS_DIR"
    else
        echo "⚠️ 'uv' not found, using curl to download model..."
        local url="https://huggingface.co/$repo/resolve/main/$file"
        curl -L -C - "$url" -o "$MODELS_DIR/$file"
    fi
}

polystrata_root() {
    if [[ -d "$POLY_DIR/terminal" ]]; then
        echo "$POLY_DIR/terminal"
    else
        echo "$POLY_DIR"
    fi
}

find_polystrata_python() {
    local root
    root=$(polystrata_root)
    if [[ -x "$root/.venv/bin/python" ]]; then
        echo "$root/.venv/bin/python"
        return 0
    fi
    if [[ -x "$POLY_DIR/.venv/bin/python" ]]; then
        echo "$POLY_DIR/.venv/bin/python"
        return 0
    fi
    return 1
}

find_polystrata_config() {
    local family="${1:-tiel}"
    local root
    root=$(polystrata_root)
    local cfg=""
    cfg=$(ls -t "$root"/strata-"$family"-*.json "$POLY_DIR"/strata-"$family"-*.json 2>/dev/null | head -n 1 || true)
    if [[ -n "$cfg" && -f "$cfg" ]]; then
        echo "$cfg"
        return 0
    fi
    return 1
}

setup_polystrata() {
    local family="$1"
    local default_quant="$2"
    local quant="${3:-$default_quant}"
    local ctx="${4:-$POLY_CTX}"
    local vision="${5:-no}"

    if ! command -v git >/dev/null 2>&1; then
        echo "❌ Error: 'git' is required to install PolyStrata."
        exit 1
    fi
    if ! command -v uv >/dev/null 2>&1; then
        echo "❌ Error: 'uv' is required on NixOS to create the PolyStrata environment."
        exit 1
    fi

    echo "============================================================"
    echo "🚀 Setting up PolyStrata ($family)"
    echo "📦 Quant:        $quant"
    echo "🧠 Context:      $ctx tokens"
    echo "👁️  Vision:       $vision"
    echo "🎮 VRAM Reserve: ${POLY_VRAM_RESERVE_MIB} MiB"
    echo "📂 Install Dir:  $POLY_DIR"
    echo "💾 Data Dir:     $POLY_DATA_DIR"
    echo "============================================================"

    if [[ ! -d "$POLY_DIR/.git" ]]; then
        echo "📥 Cloning VecSzn/PolyStrata..."
        git clone --depth 1 "$POLY_REPO_URL" "$POLY_DIR"
    else
        echo "🔄 Updating PolyStrata repository..."
        git -C "$POLY_DIR" pull --ff-only || true
    fi

    mkdir -p "$POLY_DATA_DIR"
    (
        cd "$POLY_DIR"
        LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ./setup.sh \
            --setup \
            --family "$family" \
            --model "$quant" \
            --context "$ctx" \
            --vision "$vision" \
            --port "$PORT" \
            --vram-reserve-mib "$POLY_VRAM_RESERVE_MIB" \
            --data-dir "$POLY_DATA_DIR" \
            --no-browser \
            --yes \
            --no-start
    )

    local user_mode
    user_mode=$(polystrata_user_mode "$family")
    echo ""
    echo "✅ PolyStrata setup complete! Start it with: ai-local $user_mode"
}

polystrata_user_mode() {
    case "$1" in
        coder) echo "flash-coder" ;;
        gyro)  echo "flash-gyro" ;;
        *)     echo "$1" ;;
    esac
}

update_opencode_config() {
    local active_model_id="$1"
    local ctx="$2"
    local mode_name="$3"

    if [[ ! -f "$OPENCODE_CONFIG" ]]; then
        return 0
    fi

    if command -v jq >/dev/null 2>&1; then
        local tmp_file
        tmp_file=$(mktemp "${OPENCODE_CONFIG}.XXXXXX")
        if jq --arg active_id "$active_model_id" \
           --arg ctx "$ctx" \
           --arg name "$mode_name" \
           --arg baseURL "http://$HOST:$PORT/v1" \
           'if .provider["local-llama"] then
              del(.provider["local-llama"].api) |
              .provider["local-llama"].npm = (.provider["local-llama"].npm // "@ai-sdk/openai-compatible") |
              .provider["local-llama"].options.baseURL = $baseURL |
              .provider["local-llama"].options.timeout = false |
              .provider["local-llama"].models[$active_id] = (
                ((.provider["local-llama"].models[$active_id] // {}) * {
                  "name": $name,
                  "reasoning": true,
                  "tool_call": true,
                  "limit": {
                    "context": ($ctx | tonumber? // 65536),
                    "output": ((.provider["local-llama"].models[$active_id].limit.output // 32768))
                  }
                }) | del(.contextLength, .maxTokens)
              ) |
              .model = ("local-llama/" + $active_id) |
              .small_model = ("local-llama/" + $active_id)
            else . end' \
           "$OPENCODE_CONFIG" > "$tmp_file"; then
            mv "$tmp_file" "$OPENCODE_CONFIG"
        else
            rm -f "$tmp_file"
            echo "⚠️ Warning: failed to update $OPENCODE_CONFIG (skipping)" >&2
            return 0
        fi
    fi
}

find_server_pids() {
    local pids=""
    local f pid cmdline comm
    for f in "$PID_FILE" "$LEGACY_PID_FILE"; do
        if [[ -f "$f" ]]; then
            pid=$(cat "$f" 2>/dev/null || true)
            if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && [[ -r "/proc/$pid/cmdline" ]]; then
                cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
                if [[ "$cmdline" =~ (llama-server|ninfer-serve|serve/server\.py|strata) ]]; then
                    pids+="$pid "
                fi
            fi
        fi
    done

    local matched
    matched=$(pgrep -u "$CURRENT_USER" -f "(llama-server|ninfer-serve|serve/server\.py|strata.*--serve).*--port[= ]$PORT" 2>/dev/null || true)
    for pid in $matched; do
        [[ "$pid" == "$$" || "$pid" == "$PPID" ]] && continue
        comm=$(cat "/proc/$pid/comm" 2>/dev/null || true)
        case "$comm" in
            bash|sh|dash|zsh|fish|timeout) continue ;;
        esac
        pids+="$pid "
    done

    echo "$pids" | tr ' ' '\n' | awk 'NF && !seen[$0]++'
}

is_server_running() {
    [[ -n "$(find_server_pids)" ]]
}

is_health_ready() {
    local health
    health=$(curl -fsS --max-time 2 "http://$HOST:$PORT/health" 2>/dev/null || true)
    if [[ -z "$health" ]]; then
        return 1
    fi
    if command -v jq >/dev/null 2>&1; then
        jq -e '.status == "ok" and (if has("loaded") then .loaded == true else true end)' >/dev/null 2>&1 <<< "$health"
    else
        grep -q '"status":[[:space:]]*"ok"' <<< "$health" && { ! grep -q '"loaded":[[:space:]]*false' <<< "$health"; }
    fi
}

stop_server() {
    local pids pid_list
    pids=$(find_server_pids)
    if [[ -n "$pids" ]]; then
        pid_list=$(echo "$pids" | paste -sd' ' -)
        echo "🛑 Stopping local AI server (PIDs: $pid_list)..."
        for pid in $pids; do
            kill "$pid" 2>/dev/null || true
        done

        for _ in {1..30}; do
            if ! is_server_running; then
                break
            fi
            sleep 0.5
        done

        local remaining
        remaining=$(find_server_pids)
        if [[ -n "$remaining" ]]; then
            echo "⚠️ Force killing remaining server process(es)..."
            for pid in $remaining; do
                kill -9 -- -"$pid" 2>/dev/null || kill -9 "$pid" 2>/dev/null || true
            done
        fi
    fi

    rm -f "$PID_FILE" "$LEGACY_PID_FILE"
    echo "✅ Server stopped."
}

capture_daemon_pid() {
    local pattern="$1"
    local log_file="$2"
    local label="$3"
    local srv_pid=""

    for _ in {1..10}; do
        srv_pid=$(pgrep -u "$CURRENT_USER" -f "$pattern" | head -n 1 || true)
        if [[ -n "$srv_pid" ]]; then
            echo "$srv_pid" > "$PID_FILE"
            echo "$srv_pid"
            return 0
        fi
        sleep 0.2
    done

    echo "❌ Error: $label failed to stay alive after launch. Logs:" >&2
    tail -n 30 "$log_file" >&2 || true
    rm -f "$PID_FILE"
    return 1
}

wait_for_ready() {
    local srv_pid="$1"
    local timeout="$2"
    local log_file="$3"
    local label="$4"

    echo "⏳ $label daemon launched (PID: ${srv_pid:-unknown})... Waiting for readiness (timeout: ${timeout}s)..."

    local ready=0
    for ((i=1; i<=timeout; i++)); do
        if [[ -n "$srv_pid" ]] && ! kill -0 "$srv_pid" 2>/dev/null; then
            echo "❌ Error: $label process exited unexpectedly. Logs:"
            tail -n 30 "$log_file" || true
            rm -f "$PID_FILE"
            exit 1
        fi

        if is_health_ready; then
            ready=1
            break
        fi
        sleep 1
    done

    if [[ $ready -eq 1 ]]; then
        echo "✅ $label is READY on http://$HOST:$PORT/v1"
    else
        echo "❌ Timeout waiting for $label to be ready."
        tail -n 25 "$log_file" || true
        if [[ -n "$srv_pid" ]]; then
            kill -9 -- -"$srv_pid" 2>/dev/null || kill -9 "$srv_pid" 2>/dev/null || true
        fi
        rm -f "$PID_FILE"
        exit 1
    fi
}

start_llama_server() {
    local ctx_size="$1"
    local gpu_layers="$2"

    ensure_llama_binary

    if [[ ! -f "$MODEL_PATH" ]]; then
        echo "❌ Error: Model file not found at $MODEL_PATH"
        echo "💡 Run 'ai-local download' to download the default model."
        exit 1
    fi

    if is_server_running; then
        local pid
        pid=$(find_server_pids | head -n 1)
        echo "⚠️ Local AI server is already running with PID $pid"
        return 0
    fi

    echo "============================================================"
    echo "🚀 Starting llama-server (Qwen 3.8 27B)"
    echo "============================================================"
    echo "📦 Model:          $DEFAULT_MODEL"
    echo "🔧 Binary:         $SERVER_BIN"
    echo "🌐 Endpoint:       http://$HOST:$PORT/v1"
    echo "🧠 Context:        $ctx_size tokens"
    local llama_ld="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    if [[ "$SERVER_BIN" == "$BIN_DIR/"* ]]; then
        llama_ld="$BIN_DIR:$llama_ld"
    fi

    local help_text
    help_text=$(env LD_LIBRARY_PATH="$llama_ld" "$SERVER_BIN" --help 2>&1 || true)
    local -a extra_args=()
    if grep -qE -- '--fit([[:space:]]|$)' <<< "$help_text"; then
        extra_args+=(--fit on --fit-target 1024 --fit-ctx "$ctx_size")
        echo "🎮 GPU Offload:    $gpu_layers layers (fit=on)"
    else
        if [[ "$gpu_layers" == "auto" ]]; then
            gpu_layers="42"
        fi
        echo "🎮 GPU Offload:    $gpu_layers layers"
    fi
    echo "🗄️ KV Cache:       $CACHE_TYPE_K / $CACHE_TYPE_V"
    echo "📝 Logs:           $LLAMA_LOG_FILE"
    echo "============================================================"

    if [[ "${LLAMA_MTP:-1}" == "1" ]] && grep -q -- 'draft-mtp' <<< "$help_text"; then
        extra_args+=(--spec-type draft-mtp --spec-draft-n-max "${LLAMA_MTP_MAX:-2}")
    fi
    if grep -q -- '--presence-penalty' <<< "$help_text"; then
        extra_args+=(--presence-penalty "$PRESENCE_PENALTY")
    fi
    if [[ "$REASONING_BUDGET" != "-1" ]] && grep -q -- '--reasoning-budget' <<< "$help_text"; then
        extra_args+=(--reasoning-budget "$REASONING_BUDGET")
        if grep -q -- '--reasoning-budget-message' <<< "$help_text"; then
            extra_args+=(--reasoning-budget-message $'\nTime to stop thinking and call tools or answer concisely.')
        fi
    fi

    env LD_LIBRARY_PATH="$llama_ld" setsid -f "$SERVER_BIN" \
        --model "$MODEL_PATH" \
        --alias "$MODEL_ALIAS" \
        --host "$HOST" \
        --port "$PORT" \
        --ctx-size "$ctx_size" \
        --parallel "$PARALLEL_SLOTS" \
        --n-gpu-layers "$gpu_layers" \
        --flash-attn on \
        --cache-type-k "$CACHE_TYPE_K" \
        --cache-type-v "$CACHE_TYPE_V" \
        --temp "$TEMP" \
        --top-p "$TOP_P" \
        --top-k "$TOP_K" \
        --min-p "$MIN_P" \
        --threads "$THREADS" \
        --threads-batch "$THREADS_BATCH" \
        --metrics \
        "${extra_args[@]}" \
        < /dev/null > "$LLAMA_LOG_FILE" 2>&1

    local srv_pid
    srv_pid=$(capture_daemon_pid "llama-server.*--port[= ]$PORT" "$LLAMA_LOG_FILE" "llama-server")

    echo "llama" > "$CURRENT_ENGINE_FILE"
    wait_for_ready "$srv_pid" "$LLAMA_START_TIMEOUT" "$LLAMA_LOG_FILE" "llama-server"
}

polystrata_config_ctx() {
    local cfg="$1"
    local fallback="${2:-$POLY_CTX}"
    if [[ -f "$cfg" ]] && command -v jq >/dev/null 2>&1; then
        local parsed
        parsed=$(jq -r '
          (.args // []) as $a |
          ([
            range(0; ($a | length)) |
            if ($a[.] == "--max-context" or $a[.] == "--context") and (. + 1) < ($a | length) then
              $a[. + 1]
            elif ($a[.] | startswith("--max-context=")) then
              ($a[.] | sub("^--max-context="; ""))
            elif ($a[.] | startswith("--context=")) then
              ($a[.] | sub("^--context="; ""))
            else
              empty
            end
          ] | last)
          // .max_context // .context // ""
        ' "$cfg" 2>/dev/null || true)
        if [[ -n "$parsed" && "$parsed" != "null" ]]; then
            echo "$parsed"
            return 0
        fi
    fi
    echo "$fallback"
}

prepare_polystrata_config() {
    local poly_cfg="$1"
    local family="$2"
    local req_ctx="${3:-}"
    if [[ -z "$req_ctx" ]] || ! command -v jq >/dev/null 2>&1; then
        echo "$poly_cfg"
        return 0
    fi
    local base_ctx
    base_ctx=$(polystrata_config_ctx "$poly_cfg" "")
    if [[ "$base_ctx" == "$req_ctx" ]]; then
        echo "$poly_cfg"
        return 0
    fi
    local runtime_cfg="$STATE_DIR/strata-${family}-${req_ctx}.json"
    local tmp_cfg
    tmp_cfg=$(mktemp "${runtime_cfg}.XXXXXX")
    if jq --arg ctx "$req_ctx" '
      .args = (
        reduce (.args // [])[] as $item (
          {out: [], skip: false};
          if .skip then
            .skip = false
          elif ($item == "--max-context" or $item == "--context") then
            .skip = true
          elif ($item | startswith("--max-context=") or startswith("--context=")) then
            .
          else
            .out += [$item]
          end
        ) | .out + ["--max-context", $ctx]
      ) |
      (if has("max_context") then .max_context = ($ctx | tonumber? // .max_context) else . end) |
      (if has("context") then .context = ($ctx | tonumber? // .context) else . end)
    ' "$poly_cfg" > "$tmp_cfg"; then
        mv "$tmp_cfg" "$runtime_cfg"
        echo "$runtime_cfg"
    else
        rm -f "$tmp_cfg"
        echo "⚠️ Warning: failed to prepare $runtime_cfg; falling back to $poly_cfg" >&2
        echo "$poly_cfg"
    fi
}

start_polystrata_server() {
    local family="${1:-tiel}"
    local requested_ctx="${2:-}"
    local poly_root poly_py poly_cfg server_py launch_cfg
    poly_root=$(polystrata_root)
    poly_py=$(find_polystrata_python || true)
    poly_cfg=$(find_polystrata_config "$family" || true)
    server_py="$poly_root/serve/server.py"

    if [[ -z "$poly_py" || -z "$poly_cfg" || ! -f "$server_py" ]]; then
        local user_mode
        user_mode=$(polystrata_user_mode "$family")
        echo "❌ PolyStrata ($family) is not installed yet."
        echo "💡 Run 'ai-local setup-$user_mode' to install it."
        exit 1
    fi

    if is_server_running; then
        local pid
        pid=$(find_server_pids | head -n 1)
        echo "⚠️ Local AI server is already running with PID $pid"
        return 0
    fi

    launch_cfg=$(prepare_polystrata_config "$poly_cfg" "$family" "$requested_ctx")
    local cfg_name cfg_ctx
    cfg_name=$(basename "$launch_cfg")
    cfg_ctx=$(polystrata_config_ctx "$launch_cfg" "${requested_ctx:-$POLY_CTX}")

    echo "============================================================"
    echo "🚀 Starting PolyStrata ($family)"
    echo "============================================================"
    echo "⚙️  Config:         $cfg_name"
    echo "🌐 Endpoint:       http://$HOST:$PORT/v1"
    echo "🧠 Context:        $cfg_ctx tokens"
    echo "📝 Logs:           $POLY_LOG_FILE"
    echo "============================================================"

    (
        cd "$poly_root"
        LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
            setsid -f "$poly_py" "$server_py" \
            --engine strata \
            --config "$launch_cfg" \
            --port "$PORT" \
            < /dev/null > "$POLY_LOG_FILE" 2>&1
    )

    local srv_pid
    srv_pid=$(capture_daemon_pid "serve/server\.py.*--port[= ]$PORT" "$POLY_LOG_FILE" "PolyStrata")

    echo "polystrata" > "$CURRENT_ENGINE_FILE"
    wait_for_ready "$srv_pid" "$POLY_START_TIMEOUT" "$POLY_LOG_FILE" "PolyStrata"
}

find_ninfer_serve() {
    local bin
    bin=$(ls -dt "$NINFER_BASE_DIR"/ninfer-*/ninfer-serve 2>/dev/null | head -n 1 || true)
    if [[ -n "$bin" && -x "$bin" ]]; then
        echo "$bin"
        return 0
    fi
    return 1
}

ninfer_profile_spec() {
    local name="$1"
    case "$name" in
        bonsai25)
            echo "WaveCut/Ternary-Bonsai-2.5-27B-PQ2_0-NInfer-v3|Ternary-Bonsai-2.5-27B-PQ2_0-ninfer-v3.ninfer||||--kv-dtype rk4v4 --gdn-state-fp16 --spec mtp --draft-tokens 3"
            ;;
        looped-bonsai25)
            echo "WaveCut/Ternary-Bonsai-2.5-27B-PQ2_0-NInfer-v3|Ternary-Bonsai-2.5-27B-PQ2_0-ninfer-v3.ninfer|WaveCut/Looped-Qwen3.8-27B-Adapter-NInfer-v3|Looped-Qwen3.8-27B-v3.1.2-adapter-ninfer-v3.ninfer||--kv-dtype rk4v4 --gdn-state-fp16 --spec mtp --draft-tokens 3"
            ;;
        inkling)
            echo "WaveCut/Inkling-2-Mini-UD-IQ4_XS-NInfer-v3|Inkling-2-Mini-UD-IQ4_XS-ninfer-v3.ninfer||||--expert-residency host"
            ;;
        inkling-rk4)
            echo "WaveCut/Inkling-2-Mini-UD-IQ4_XS-NInfer-v3|Inkling-2-Mini-UD-IQ4_XS-ninfer-v3.ninfer||||--expert-residency host --kv-dtype rk4v4"
            ;;
        flash-q2)
            # Flash-Next host residency (>27 GiB mlock) causes OOM on 31 GiB RAM; keep disk residency.
            echo "WaveCut/Qwen3.8-Flash-Next-GSQ-RCO-Q2_0-NInfer-v3|Qwen3.8-Flash-Next-GSQ-RCO-Q2_0-ninfer-v3.ninfer|||WaveCut/Qwen3.8-Flash-Next-ngram-table-NInfer-v3:Qwen3.8-Flash-Next-ngram-table-IQ4_NL-ninfer-v3.ninfer|--expert-residency disk --kv-dtype int8 --spec dflash2 --draft-tokens 4 --draft-min-p 0.7"
            ;;
        *)
            return 1
            ;;
    esac
}

ninfer_setup_cmd() {
    case "$1" in
        bonsai25)        echo "setup-ninfer-bonsai" ;;
        looped-bonsai25) echo "setup-ninfer-looped" ;;
        inkling|inkling-rk4) echo "setup-ninfer-inkling" ;;
        *)               echo "setup-ninfer-$1" ;;
    esac
}

require_ninfer_artifact() {
    local label="$1"
    local path="$2"
    local setup_cmd="$3"
    if [[ ! -f "$path" || -f "$path.aria2" || -f "$path.part" ]]; then
        echo "❌ $label artifact missing or incomplete: $path"
        echo "💡 Run 'ai-local $setup_cmd' first."
        exit 1
    fi
}

download_ninfer_artifact() {
    local repo="$1"
    local file="$2"
    local target="$NINFER_MODELS_DIR/$file"
    local url="https://huggingface.co/$repo/resolve/main/$file"
    local -a aria_opts=(-x16 -s16 -k1M -c --file-allocation=none --console-log-level=notice --summary-interval=15)

    mkdir -p "$NINFER_MODELS_DIR"
    if [[ -f "$target" && ! -f "$target.aria2" && ! -f "$target.part" ]]; then
        echo "✅ Already downloaded: $target"
        return 0
    fi

    echo "📥 Downloading NInfer artifact: $repo / $file"
    if command -v aria2c >/dev/null 2>&1; then
        aria2c "${aria_opts[@]}" -d "$NINFER_MODELS_DIR" -o "$file" "$url"
    elif command -v nix >/dev/null 2>&1; then
        nix --extra-experimental-features 'nix-command flakes' shell nixpkgs#aria2 -c \
            aria2c "${aria_opts[@]}" -d "$NINFER_MODELS_DIR" -o "$file" "$url"
    else
        curl -fL -C - "$url" -o "$target.part" && mv "$target.part" "$target"
    fi
}

setup_ninfer() {
    local profile="$1"
    local ninfer_bin
    ninfer_bin=$(find_ninfer_serve || true)
    if [[ -z "$ninfer_bin" ]]; then
        echo "❌ Error: NInfer-all is not installed in $NINFER_BASE_DIR"
        exit 1
    fi

    local spec
    if ! spec=$(ninfer_profile_spec "$profile"); then
        echo "❌ Error: Unknown NInfer profile: $profile"
        exit 1
    fi

    local m_repo m_file a_repo a_file ng_pair _extra
    IFS='|' read -r m_repo m_file a_repo a_file ng_pair _extra <<< "$spec"
    download_ninfer_artifact "$m_repo" "$m_file"
    if [[ -n "$a_repo" && -n "$a_file" ]]; then
        download_ninfer_artifact "$a_repo" "$a_file"
    fi
    if [[ -n "$ng_pair" ]]; then
        download_ninfer_artifact "${ng_pair%%:*}" "${ng_pair#*:}"
    fi
    echo "✅ NInfer artifacts ready for '$profile'."
}

start_ninfer_server() {
    local profile="$1"
    local model_id="$2"
    local ctx_size="$3"

    local ninfer_bin
    ninfer_bin=$(find_ninfer_serve || true)
    if [[ -z "$ninfer_bin" ]]; then
        echo "❌ NInfer-all binary not found under $NINFER_BASE_DIR"
        exit 1
    fi

    local spec
    if ! spec=$(ninfer_profile_spec "$profile"); then
        echo "❌ Unknown NInfer profile: $profile"
        exit 1
    fi

    local m_repo m_file a_repo a_file ng_pair extra_flags setup_cmd
    IFS='|' read -r m_repo m_file a_repo a_file ng_pair extra_flags <<< "$spec"
    setup_cmd=$(ninfer_setup_cmd "$profile")
    local model_path="$NINFER_MODELS_DIR/$m_file"
    require_ninfer_artifact "Model" "$model_path" "$setup_cmd"

    local -a cmd_args=(
        "$model_path"
        --host "$HOST"
        --port "$PORT"
        --model-id "$model_id"
        --max-context "$ctx_size"
        --kv-capacity "$ctx_size"
        --request-log-jsonl "$NINFER_REQ_LOG_FILE"
    )
    if [[ -n "$a_file" ]]; then
        local adapter_path="$NINFER_MODELS_DIR/$a_file"
        require_ninfer_artifact "Loop adapter" "$adapter_path" "$setup_cmd"
        cmd_args+=(--loop-adapter "$adapter_path")
    fi
    if [[ -n "$ng_pair" ]]; then
        local ng_file="${ng_pair#*:}"
        local ng_path="$NINFER_MODELS_DIR/$ng_file"
        require_ninfer_artifact "N-gram table" "$ng_path" "$setup_cmd"
        cmd_args+=(--ngram-table "$ng_path")
    fi
    if [[ -n "$extra_flags" ]]; then
        local -a parsed_flags
        read -r -a parsed_flags <<< "$extra_flags"
        cmd_args+=("${parsed_flags[@]}")
    fi

    if is_server_running; then
        local pid
        pid=$(find_server_pids | head -n 1)
        echo "⚠️ Local AI server is already running with PID $pid"
        return 0
    fi

    echo "============================================================"
    echo "🚀 Starting NInfer-all ($profile)"
    echo "============================================================"
    echo "📦 Model:          $m_file"
    echo "🌐 Endpoint:       http://$HOST:$PORT/v1"
    echo "🧠 Context:        $ctx_size tokens"
    echo "📝 Logs:           $NINFER_LOG_FILE"
    echo "============================================================"

    env LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        setsid -f "$ninfer_bin" "${cmd_args[@]}" < /dev/null > "$NINFER_LOG_FILE" 2>&1

    local srv_pid
    srv_pid=$(capture_daemon_pid "ninfer-serve.*--port[= ]$PORT" "$NINFER_LOG_FILE" "NInfer-all")

    echo "ninfer" > "$CURRENT_ENGINE_FILE"
    wait_for_ready "$srv_pid" "$NINFER_START_TIMEOUT" "$NINFER_LOG_FILE" "NInfer-all"
}

get_profile_params() {
    local mode="$1"
    case "$mode" in
        tiel|tiel-coder|coder)
            echo "polystrata:tiel|tiel-coder-35b-a3b|$POLY_CTX|0|Tiel Coder 35B-A3B (PolyStrata)|MoE 35B-A3B Coding Agent (Ornith 1.5)|tiel"
            ;;
        qwen|qwen-32|qwen32|32k|32|short|min|task|27b)
            echo "llama|qwen3.8-27b|32768|auto|Qwen 3.8 27B (32k)|32k Context · Dense 27B · Auto Fit VRAM|qwen-32"
            ;;
        qwen-64|qwen64|64k|64|medium)
            echo "llama|qwen3.8-27b|65536|auto|Qwen 3.8 27B (64k)|64k Context · Dense 27B · Auto Fit VRAM|qwen-64"
            ;;
        qwen-128|qwen128|128k|128|long|deep|max|repo|project)
            echo "llama|qwen3.8-27b|131072|auto|Qwen 3.8 27B (128k)|128k Context · Deep Context · Auto Fit VRAM|qwen-128"
            ;;
        inkling|inkling-2|inkling-2-mini|ink)
            echo "polystrata:inkling|inkling-2-mini|$POLY_CTX|0|Inkling 2 Mini (PolyStrata)|Looped MoE 26.4B-A3.4B · Deep Reasoning|inkling"
            ;;
        flash-coder|qwen38-coder)
            echo "polystrata:coder|qwen3.8-flash-next-coder|$POLY_CTX|0|Qwen3.8-Flash-Next Coder (PolyStrata)|Pruned 256-Expert MoE 64k · ~44.5-50.5 tok/s|flash-coder"
            ;;
        flash-coder-128|qwen38-coder-128|smart)
            echo "polystrata:coder|qwen3.8-flash-next-coder|131072|0|Qwen3.8-Flash-Next Coder 128k (PolyStrata)|Pruned 256-Expert MoE 128k · ~37-41 tok/s|flash-coder-128"
            ;;
        flash-gyro|gyro|qwen38-gyro)
            echo "polystrata:gyro|qwen3.8-flash-next-gyro|$POLY_CTX|0|Qwen3.8-Flash-Next Gyro (PolyStrata)|Full 512-Expert MoE (Trellis Quant)|flash-gyro"
            ;;
        qwen36|qwen3.6|35b|poly|polystrata)
            echo "polystrata:qwen36|qwen3.6-35b-a3b|$POLY_CTX|0|Qwen 3.6 35B-A3B (PolyStrata)|MoE 35B-A3B · Fast Hybrid Offload|qwen36"
            ;;
        ninfer-bonsai|bonsai|bonsai25)
            echo "ninfer:bonsai25|bonsai2.5-27b|65536|0|Ternary Bonsai 2.5 27B (NInfer)|PQ2_0 64k rk4v4 + MTP · ~144 tok/s|ninfer-bonsai"
            ;;
        ninfer-looped|looped-bonsai|looped)
            echo "ninfer:looped-bonsai25|looped-bonsai2.5-27b|65536|0|Looped Bonsai 2.5 27B (NInfer)|PQ2_0 + Loop v3.1.2 64k rk4v4 + MTP · ~82 tok/s|ninfer-looped"
            ;;
        ninfer-inkling|ninfer-inkling-128|ink-ninfer|fast)
            echo "ninfer:inkling|inkling-2-mini-ninfer|131072|0|Inkling 2 Mini IQ4_XS 128k (NInfer)|MoE 26.4B Host + Elastic mxfp8 128k · ~45.5-97.7 tok/s|ninfer-inkling"
            ;;
        ninfer-inkling-rk4|ink-ninfer-rk4)
            echo "ninfer:inkling-rk4|inkling-2-mini-ninfer|131072|0|Inkling 2 Mini IQ4_XS 128k rk4v4 (NInfer)|MoE 26.4B Host + Elastic rk4v4 128k · ~54.7-80.2 tok/s|ninfer-inkling-rk4"
            ;;
        ninfer-flash-q2|flash-q2)
            echo "ninfer:flash-q2|qwen3.8-flash-next|49152|0|Qwen3.8-Flash-Next Q2_0 (NInfer)|125B MoE Disk + DFlash2 48k int8 · ~22 tok/s|ninfer-flash-q2"
            ;;
        *)
            echo "unknown"
            ;;
    esac
}

apply_mode() {
    local target_mode="$1"
    local params
    params=$(get_profile_params "$target_mode")

    if [[ "$params" == "unknown" ]]; then
        echo "❌ Unknown mode: $target_mode"
        echo "Quick aliases:   fast -> ninfer-inkling, smart -> flash-coder-128"
        echo "Available modes: fast, smart, flash-coder, flash-coder-128, ninfer-inkling, ninfer-inkling-rk4, qwen-32, qwen-64, qwen-128, tiel, inkling, flash-gyro, qwen36, ninfer-bonsai, ninfer-looped, ninfer-flash-q2"
        exit 1
    fi

    local engine model_id ctx_size gpu_layers title desc norm_mode
    IFS='|' read -r engine model_id ctx_size gpu_layers title desc norm_mode <<< "$params"

    echo "============================================================"
    echo "🔄 Switching Local AI Mode to: $title"
    echo "📜 $desc"
    echo "============================================================"

    stop_server
    if [[ "$engine" == polystrata:* ]]; then
        local poly_family="${engine#polystrata:}"
        start_polystrata_server "$poly_family" "$ctx_size"
        local runtime_cfg="$STATE_DIR/strata-${poly_family}-${ctx_size}.json"
        if [[ -f "$runtime_cfg" ]]; then
            ctx_size=$(polystrata_config_ctx "$runtime_cfg" "$ctx_size")
        else
            local cfg
            cfg=$(find_polystrata_config "$poly_family" || true)
            if [[ -n "$cfg" ]]; then
                ctx_size=$(polystrata_config_ctx "$cfg" "$ctx_size")
            fi
        fi
    elif [[ "$engine" == ninfer:* ]]; then
        local ninfer_profile="${engine#ninfer:}"
        start_ninfer_server "$ninfer_profile" "$model_id" "$ctx_size"
    else
        start_llama_server "$ctx_size" "$gpu_layers"
    fi

    echo "$norm_mode" > "$CURRENT_MODE_FILE"
    update_opencode_config "$model_id" "$ctx_size" "$title"

    if command -v notify-send >/dev/null 2>&1; then
        notify-send "Local AI" "Режим: $title\n$desc" \
            -i dialog-information \
            -h string:x-canonical-private-synchronous:ai-local 2>/dev/null || true
    fi

    echo ""
    echo "🎉 Mode switch complete! Active mode: $norm_mode ($ctx_size tokens)"
}

default_mode() {
    if find_ninfer_serve >/dev/null 2>&1 && [[ -f "$NINFER_MODELS_DIR/Inkling-2-Mini-UD-IQ4_XS-ninfer-v3.ninfer" ]]; then
        echo "ninfer-inkling"
    elif find_polystrata_config "coder" >/dev/null 2>&1; then
        echo "flash-coder"
    elif find_polystrata_config "tiel" >/dev/null 2>&1; then
        echo "tiel"
    elif find_polystrata_config "qwen36" >/dev/null 2>&1; then
        echo "qwen36"
    else
        echo "qwen-32"
    fi
}

read_current_mode() {
    local mode=""
    if [[ -s "$CURRENT_MODE_FILE" ]]; then
        mode=$(tr -d '[:space:]' < "$CURRENT_MODE_FILE" 2>/dev/null || true)
    fi
    if [[ -n "$mode" && "$mode" != "unknown" ]]; then
        echo "$mode"
    else
        default_mode
    fi
}

cmd_start() {
    local requested_mode="${1:-}"
    local current_mode
    current_mode=$(read_current_mode)

    if is_server_running; then
        if [[ -z "$requested_mode" ]]; then
            local pid
            pid=$(find_server_pids | head -n 1 || echo "unknown")
            echo "⚠️ Local AI server is already running in '$current_mode' mode (PID: $pid)"
            return 0
        fi
        local req_params req_norm
        req_params=$(get_profile_params "$requested_mode")
        if [[ "$req_params" != "unknown" ]]; then
            req_norm="${req_params##*|}"
            if [[ "$req_norm" == "$current_mode" ]]; then
                local pid
                pid=$(find_server_pids | head -n 1 || echo "unknown")
                echo "⚠️ Local AI server is already running in '$current_mode' mode (PID: $pid)"
                return 0
            fi
        fi
    fi

    if [[ -z "$requested_mode" ]]; then
        requested_mode="$current_mode"
    fi
    apply_mode "$requested_mode"
}

cmd_mode() {
    local subcmd="${1:-}"
    case "$subcmd" in
        toggle)
            local cur cur_params cur_norm
            cur=$(read_current_mode)
            cur_params=$(get_profile_params "$cur")
            if [[ "$cur_params" != "unknown" ]]; then
                cur_norm="${cur_params##*|}"
            else
                cur_norm="$cur"
            fi
            case "$cur_norm" in
                tiel|inkling|flash-coder|flash-coder-128|flash-gyro|qwen36|ninfer-bonsai|ninfer-looped|ninfer-inkling|ninfer-inkling-rk4|ninfer-flash-q2)
                    apply_mode "qwen-32"
                    ;;
                qwen-32)
                    apply_mode "qwen-64"
                    ;;
                qwen-64)
                    apply_mode "qwen-128"
                    ;;
                *)
                    apply_mode "$(default_mode)"
                    ;;
            esac
            ;;
        "")
            echo "Usage: ai-local mode [fast|smart|tiel|inkling|flash-coder|flash-coder-128|flash-gyro|qwen36|ninfer-bonsai|ninfer-looped|ninfer-inkling|ninfer-inkling-rk4|ninfer-flash-q2|qwen-32|qwen-64|qwen-128|toggle]"
            exit 1
            ;;
        *)
            apply_mode "$subcmd"
            ;;
    esac
}

show_status() {
    echo "============================================================"
    echo "📊 Local AI Engine Status"
    echo "============================================================"
    local current_mode="unknown"
    local current_engine="unknown"
    if [[ -f "$CURRENT_MODE_FILE" ]]; then
        current_mode=$(cat "$CURRENT_MODE_FILE")
    fi
    if [[ -f "$CURRENT_ENGINE_FILE" ]]; then
        current_engine=$(cat "$CURRENT_ENGINE_FILE")
    fi
    echo "🏷️  Profile State:    $current_mode ($current_engine)"

    local health
    health=$(curl -fsS --max-time 2 "http://$HOST:$PORT/health" 2>/dev/null || true)
    if [[ -n "$health" ]]; then
        local status_ok=0
        if command -v jq >/dev/null 2>&1; then
            jq -e '.status == "ok"' >/dev/null 2>&1 <<< "$health" && status_ok=1
        else
            grep -q '"status":[[:space:]]*"ok"' <<< "$health" && status_ok=1
        fi

        if [[ $status_ok -eq 1 ]]; then
            local service="unknown" loaded="true" model_name="unknown" loaded_ctx="unknown"
            if command -v jq >/dev/null 2>&1; then
                service=$(jq -r 'if .service then .service elif has("version") then "ninfer" else "llama.cpp" end' <<< "$health" 2>/dev/null || echo "unknown")
                loaded=$(jq -r 'if has("loaded") then .loaded else true end' <<< "$health" 2>/dev/null || echo "true")
                if [[ "$service" == "strata" ]]; then
                    model_name=$(jq -r '.model // "unknown"' <<< "$health" 2>/dev/null || echo "unknown")
                    loaded_ctx=$(jq -r '.max_context // "unknown"' <<< "$health" 2>/dev/null || echo "unknown")
                else
                    local model_info
                    model_info=$(curl -fsS --max-time 2 "http://$HOST:$PORT/v1/models" 2>/dev/null || true)
                    if [[ -n "$model_info" ]]; then
                        model_name=$(jq -r '.data[0].id // "unknown"' <<< "$model_info" 2>/dev/null || echo "unknown")
                        loaded_ctx=$(jq -r '.data[0].meta.n_ctx // "unknown"' <<< "$model_info" 2>/dev/null || echo "unknown")
                    fi
                fi
                service="${service:-unknown}"
                loaded="${loaded:-true}"
                model_name="${model_name:-unknown}"
                loaded_ctx="${loaded_ctx:-unknown}"
            else
                service="$current_engine"
            fi

            if [[ "$loaded" == "true" ]]; then
                echo "🟢 Server Health:    Online [$service] (http://$HOST:$PORT/v1)"
            else
                echo "🟡 Server Health:    Loading [$service] (http://$HOST:$PORT/v1)"
            fi
            echo "🤖 Active Model:     $model_name"
            echo "🧠 Active Context:   $loaded_ctx tokens"
        else
            echo "🟠 Server Health:    Unhealthy response on http://$HOST:$PORT/health"
        fi
    else
        echo "🔴 Server Health:    Offline (Stopped)"
    fi

    local poly_entry poly_label poly_family poly_cfg poly_found=0
    for poly_entry in "Tiel:tiel" "Ink:inkling" "Coder:coder" "Gyro:gyro" "Qwen:qwen36"; do
        poly_label="${poly_entry%%:*}"
        poly_family="${poly_entry#*:}"
        poly_cfg=$(find_polystrata_config "$poly_family" || true)
        if [[ -n "$poly_cfg" ]]; then
            printf '⚡ %-17s %s\n' "PolyStrata ${poly_label}:" "$(basename "$poly_cfg")"
            poly_found=1
        fi
    done
    if [[ $poly_found -eq 0 ]]; then
        echo "⚡ PolyStrata:       Not installed (run 'ai-local setup-flash-coder')"
    fi

    local ninfer_bin
    ninfer_bin=$(find_ninfer_serve || true)
    if [[ -n "$ninfer_bin" ]]; then
        local ninfer_models="" f
        for f in "$NINFER_MODELS_DIR"/*.ninfer; do
            [[ -e "$f" ]] || continue
            ninfer_models+="${ninfer_models:+ }$(basename "$f")"
        done
        echo "⚙️  NInfer-all:       Installed (${ninfer_models:-no models yet})"
    else
        echo "⚙️  NInfer-all:       Not installed"
    fi

    if [[ -f "$MODEL_PATH" ]]; then
        local model_size
        model_size=$(du -h "$MODEL_PATH" | cut -f1)
        echo "📦 Dense 27B File:   $DEFAULT_MODEL ($model_size)"
    else
        echo "⚠️  Dense 27B File:   Not found (run 'ai-local download')"
    fi

    if command -v nvidia-smi >/dev/null 2>&1; then
        local vram
        vram=$(nvidia-smi --query-gpu=memory.used,memory.total --format=csv,noheader 2>/dev/null || echo "N/A")
        echo "🎮 GPU VRAM:         $vram"
    fi

    local ram_line swap_line
    ram_line=$(LC_ALL=C free -h | awk '/^Mem:/ {printf "%s used / %s total (%s avail)", $3, $2, $7}')
    swap_line=$(LC_ALL=C free -h | awk '/^Swap:/ {printf "%s used / %s total", $3, $2}')
    echo "🧠 System RAM:       $ram_line"
    echo "💾 Swap / zram:      $swap_line"
    echo "📂 Data Directory:   $DATA_DIR"
    echo "💡 Quick Switch:     ai-local fast (ninfer-inkling) | ai-local smart (flash-coder-128)"
    echo "============================================================"
}

tail_log() {
    local engine="llama"
    if [[ -f "$CURRENT_ENGINE_FILE" ]]; then
        engine=$(cat "$CURRENT_ENGINE_FILE")
    fi

    if [[ "$engine" == "polystrata" ]]; then
        if [[ ! -f "$POLY_LOG_FILE" ]]; then
            echo "Log file does not exist yet at $POLY_LOG_FILE"
            exit 1
        fi
        echo "Tailing PolyStrata log from $POLY_LOG_FILE (Ctrl+C to exit)..."
        tail -f "$POLY_LOG_FILE"
    elif [[ "$engine" == "ninfer" ]]; then
        if [[ ! -f "$NINFER_LOG_FILE" ]]; then
            echo "Log file does not exist yet at $NINFER_LOG_FILE"
            exit 1
        fi
        echo "Tailing NInfer-all log from $NINFER_LOG_FILE (Ctrl+C to exit)..."
        tail -f "$NINFER_LOG_FILE"
    else
        if [[ ! -f "$LLAMA_LOG_FILE" ]]; then
            echo "Log file does not exist yet at $LLAMA_LOG_FILE"
            exit 1
        fi
        echo "Tailing live token generation speed from $LLAMA_LOG_FILE (Ctrl+C to exit)..."
        tail -f "$LLAMA_LOG_FILE" | grep --line-buffered -E "print_timing|launch_slot|stop processing"
    fi
}

main() {
    local cmd="${1:-status}"
    case "$cmd" in
        start)
            shift
            cmd_start "${1:-}"
            ;;
        stop)
            stop_server
            ;;
        restart)
            stop_server
            cmd_start ""
            ;;
        mode)
            shift
            cmd_mode "${1:-}"
            ;;
        toggle)
            cmd_mode "toggle"
            ;;
        setup-tiel|install-tiel)
            shift
            setup_polystrata "tiel" "$POLY_DEFAULT_QUANT_TIEL" "$@"
            ;;
        setup-inkling|install-inkling)
            shift
            setup_polystrata "inkling" "$POLY_DEFAULT_QUANT_INKLING" "$@"
            ;;
        setup-flash-coder|install-flash-coder)
            shift
            setup_polystrata "coder" "$POLY_DEFAULT_QUANT_CODER" "$@"
            ;;
        setup-flash-gyro|install-flash-gyro)
            shift
            setup_polystrata "gyro" "$POLY_DEFAULT_QUANT_GYRO" "$@"
            ;;
        setup-qwen36|install-qwen36)
            shift
            setup_polystrata "qwen36" "$POLY_DEFAULT_QUANT_QWEN36" "$@"
            ;;
        setup-ninfer-bonsai|install-ninfer-bonsai)
            setup_ninfer "bonsai25"
            ;;
        setup-ninfer-looped|install-ninfer-looped)
            setup_ninfer "looped-bonsai25"
            ;;
        setup-ninfer-inkling|install-ninfer-inkling)
            setup_ninfer "inkling"
            ;;
        setup-ninfer-flash-q2|install-ninfer-flash-q2)
            setup_ninfer "flash-q2"
            ;;
        status)
            show_status
            ;;
        download)
            shift
            download_llama_model "$@"
            ;;
        log|logs)
            tail_log
            ;;
        -h|--help|help)
            echo "Local AI CLI & Daemon Controller (Tiel Coder 35B-A3B + Inkling 2 Mini + NInfer-all + Qwen 3.8 27B)"
            echo "Usage: ai-local [COMMAND] [ARGS]"
            echo ""
            echo "Quick Aliases (Recommended):"
            echo "  fast                        -> ninfer-inkling (Inkling 2 Mini IQ4_XS 128k, ~45.5-97.7 tok/s)"
            echo "  smart                       -> flash-coder-128 (Qwen3.8-Flash-Next Coder 128k, ~37-41 tok/s)"
            echo "  flash-coder                 Fastest smart mode (Qwen3.8-Flash-Next Coder 64k, ~44.5-50.5 tok/s)"
            echo "  qwen-32 / qwen-64           Fallback dense Qwen 3.8 27B (llama.cpp)"
            echo ""
            echo "Commands:"
            echo "  status                      Show server health, context, VRAM, RAM and active mode"
            echo "  setup-tiel [QUANT] [CTX]    Install PolyStrata + Tiel Coder 35B-A3B (default: UD-Q4_K_XL, 65536)"
            echo "  setup-inkling [QUANT] [CTX] Install PolyStrata + Inkling 2 Mini (default: UD-Q4_K_XL, 65536)"
            echo "  setup-flash-coder [Q] [CTX] Install PolyStrata + Qwen3.8-Flash-Next Coder (default: IQ1_M, 65536)"
            echo "  setup-flash-gyro [Q] [CTX]  Install PolyStrata + Qwen3.8-Flash-Next Gyro (default: Gyro-M, 65536)"
            echo "  setup-qwen36 [QUANT] [CTX]  Install PolyStrata + Qwen 3.6 35B-A3B (default: UD-Q4_K_M, 65536)"
            echo "  setup-ninfer-bonsai         Download Ternary Bonsai 2.5 27B PQ2_0 for NInfer-all"
            echo "  setup-ninfer-looped         Download Bonsai 2.5 + Looped Qwen3.8 v3.1.2 adapter for NInfer-all"
            echo "  setup-ninfer-inkling        Download Inkling 2 Mini UD-IQ4_XS for NInfer-all"
            echo "  setup-ninfer-flash-q2       Download Qwen3.8-Flash-Next Q2_0 + ngram table for NInfer-all"
            echo "  start [mode]                Start local AI server (default: last mode, else default_mode)"
            echo "  stop                        Stop local AI server daemon"
            echo "  restart                     Restart local AI server daemon"
            echo "  tiel                        Tiel Coder 35B-A3B · 64k (fast MoE via PolyStrata)"
            echo "  inkling                     Inkling 2 Mini · 64k (looped MoE via PolyStrata)"
            echo "  flash-coder                 Qwen3.8-Flash-Next Coder · 64k (256-expert IQ1_M via PolyStrata, ~44.5-50.5 tok/s)"
            echo "  flash-coder-128             Qwen3.8-Flash-Next Coder · 128k (alias: smart · ~37-41 tok/s)"
            echo "  flash-gyro                  Qwen3.8-Flash-Next Gyro-M · 64k (512-expert TQ2_0 via PolyStrata)"
            echo "  qwen36                      Qwen 3.6 35B-A3B · 64k (MoE via PolyStrata)"
            echo "  ninfer-bonsai               Ternary Bonsai 2.5 27B PQ2_0 · 64k (NInfer-all, ~144 tok/s)"
            echo "  ninfer-looped               Looped Bonsai 2.5 27B · 64k (NInfer-all, ~82 tok/s)"
            echo "  ninfer-inkling              Inkling 2 Mini IQ4_XS · 128k (alias: fast · NInfer-all host mxfp8, ~45.5-97.7 tok/s)"
            echo "  ninfer-inkling-rk4          Inkling 2 Mini IQ4_XS · 128k (NInfer-all host rk4v4, ~54.7-80.2 tok/s)"
            echo "  ninfer-flash-q2             Qwen3.8-Flash-Next Q2_0 · 48k (NInfer-all disk, ~22 tok/s)"
            echo "  qwen-32                     Qwen 3.8 27B · 32k (dense, max VRAM fit)"
            echo "  qwen-64                     Qwen 3.8 27B · 64k (dense, medium context)"
            echo "  qwen-128                    Qwen 3.8 27B · 128k (dense, deep context)"
            echo "  mode [mode|toggle]"
            echo "  toggle                      Cycle modes (default_mode -> qwen-32 -> qwen-64 -> qwen-128 -> default_mode)"
            echo "  log                         Tail active server log in real time"
            echo "  download                    Download Qwen3.8-27B GGUF from HuggingFace"
            ;;
        *)
            if [[ "$(get_profile_params "$cmd")" != "unknown" ]]; then
                apply_mode "$cmd"
            else
                echo "❌ Unknown command: $cmd"
                echo "Run 'ai-local --help' for usage."
                exit 1
            fi
            ;;
    esac
}

main "$@"
