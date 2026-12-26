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

POLY_REPO_URL="https://github.com/VecSzn/PolyStrata.git"
POLY_DIR="$DATA_DIR/polystrata"
POLY_DATA_DIR="$DATA_DIR/polystrata-data"
POLY_DEFAULT_QUANT_CODER="${POLY_QUANT:-IQ1_M}"
POLY_CTX="${POLY_CTX:-65536}"
POLY_VRAM_RESERVE_MIB="${POLY_VRAM_RESERVE_MIB:-768}"
POLY_START_TIMEOUT="180"

NINFER_BASE_DIR="$DATA_DIR/ninfer-all"
NINFER_MODELS_DIR="$NINFER_BASE_DIR/models"
NINFER_REPO="iamwavecut/ninfer-all"
NINFER_VARIANT="${NINFER_VARIANT:-linux-x64-cuda13.4-sm75-80-86-89-120a}"
POLY_REPO="VecSzn/PolyStrata"
NINFER_LOG_FILE="$STATE_DIR/ninfer.log"
NINFER_REQ_LOG_FILE="$STATE_DIR/ninfer-requests.jsonl"
NINFER_START_TIMEOUT="90"

PID_FILE="$STATE_DIR/server.pid"
LEGACY_PID_FILE="$STATE_DIR/llama_server.pid"
POLY_LOG_FILE="$STATE_DIR/polystrata.log"
CURRENT_MODE_FILE="$STATE_DIR/current_mode"
CURRENT_ENGINE_FILE="$STATE_DIR/current_engine"
OPENCODE_CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/opencode.json"
PI_AGENT_DIR="${PI_CODING_AGENT_DIR:-$HOME/.pi/agent}"
PI_MODELS_CONFIG="$PI_AGENT_DIR/models.json"
PI_SETTINGS_CONFIG="$PI_AGENT_DIR/settings.json"

HOST="127.0.0.1"
PORT="18080"

# Runtime launch overrides (CLI flags / env vars)
DESKTOP_EXPERT_CACHE_MIB=4096
OVERRIDE_CTX=""
OVERRIDE_EXPERT_CACHE_MIB="${AI_LOCAL_EXPERT_CACHE_MIB:-auto}"
OVERRIDE_VISION=""
OVERRIDE_UNCENSORED=0
MUSE_UNCENSORED_LORA_REPO="WaveCut/Muse-Glimmer-1.5-30B-OpenUncensored-LoRA-NInfer-all"
MUSE_UNCENSORED_LORA_FILE="Muse-Glimmer-1.5-30B-OpenUncensored.gguf"
LAUNCH_OVERRIDES_SET=0
POSITIONAL_ARGS=()

mkdir -p "$DATA_DIR" "$STATE_DIR"

parse_ctx_size() {
    local raw="$1"
    local val
    if [[ "$raw" =~ ^([0-9]+)[kK]$ ]]; then
        if (( ${#BASH_REMATCH[1]} > 6 )); then
            echo "❌ Invalid --ctx value: '$raw' (out of range)" >&2
            return 1
        fi
        val=$(( 10#${BASH_REMATCH[1]} * 1024 ))
    elif [[ "$raw" =~ ^[0-9]+$ ]]; then
        if (( ${#raw} > 9 )); then
            echo "❌ Invalid --ctx value: '$raw' (out of range)" >&2
            return 1
        fi
        val=$(( 10#$raw ))
    else
        echo "❌ Invalid --ctx value: '$raw' (expected e.g. 64k, 128k, 256k, or integer >= 1024)" >&2
        return 1
    fi
    if (( val < 1024 )); then
        echo "❌ Invalid --ctx value: '$raw' (must be >= 1024 tokens)" >&2
        return 1
    fi
    echo "$val"
}

parse_expert_cache_mib() {
    local raw="$1"
    local lower="${raw,,}"
    if [[ "$lower" == "auto" ]]; then
        echo "auto"
        return 0
    fi
    if [[ "$raw" =~ ^[0-9]+$ ]]; then
        echo "$(( 10#$raw ))"
        return 0
    fi
    echo "❌ Invalid --expert-cache-mib value: '$raw' (expected 'auto' or integer MiB >= 0)" >&2
    return 1
}

format_ctx_label() {
    local ctx="$1"
    if (( ctx % 1024 == 0 )); then
        echo "$(( ctx / 1024 ))k"
    else
        echo "${ctx}"
    fi
}

parse_launch_flags() {
    POSITIONAL_ARGS=()
    OVERRIDE_CTX=""
    OVERRIDE_VISION=""
    OVERRIDE_UNCENSORED=0
    LAUNCH_OVERRIDES_SET=0
    local cache_flag_set=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ctx|--context)
                if [[ $# -lt 2 ]]; then
                    echo "❌ Missing value for $1" >&2
                    exit 1
                fi
                OVERRIDE_CTX=$(parse_ctx_size "$2") || exit 1
                LAUNCH_OVERRIDES_SET=1
                shift 2
                ;;
            --ctx=*|--context=*)
                OVERRIDE_CTX=$(parse_ctx_size "${1#*=}") || exit 1
                LAUNCH_OVERRIDES_SET=1
                shift
                ;;
            --expert-cache-mib|--cache)
                if [[ $# -lt 2 ]]; then
                    echo "❌ Missing value for $1" >&2
                    exit 1
                fi
                OVERRIDE_EXPERT_CACHE_MIB=$(parse_expert_cache_mib "$2") || exit 1
                cache_flag_set=1
                LAUNCH_OVERRIDES_SET=1
                shift 2
                ;;
            --expert-cache-mib=*|--cache=*)
                OVERRIDE_EXPERT_CACHE_MIB=$(parse_expert_cache_mib "${1#*=}") || exit 1
                cache_flag_set=1
                LAUNCH_OVERRIDES_SET=1
                shift
                ;;
            --desktop|--safe-vram)
                OVERRIDE_EXPERT_CACHE_MIB="$DESKTOP_EXPERT_CACHE_MIB"
                cache_flag_set=1
                LAUNCH_OVERRIDES_SET=1
                shift
                ;;
            --vision)
                OVERRIDE_VISION="1"
                LAUNCH_OVERRIDES_SET=1
                shift
                ;;
            --no-vision)
                OVERRIDE_VISION="0"
                LAUNCH_OVERRIDES_SET=1
                shift
                ;;
            --uncensored)
                OVERRIDE_UNCENSORED=1
                LAUNCH_OVERRIDES_SET=1
                shift
                ;;
            -h|--help|help)
                print_help
                exit 0
                ;;
            --)
                shift
                POSITIONAL_ARGS+=("$@")
                break
                ;;
            --*|-?*)
                echo "❌ Unknown option: $1" >&2
                echo "Run 'ai-local --help' for usage." >&2
                exit 1
                ;;
            *)
                POSITIONAL_ARGS+=("$1")
                shift
                ;;
        esac
    done

    if (( cache_flag_set == 0 )); then
        OVERRIDE_EXPERT_CACHE_MIB=$(parse_expert_cache_mib "${AI_LOCAL_EXPERT_CACHE_MIB:-auto}") || exit 1
    fi
}

detect_running_expert_cache() {
    local pid args
    pid=$(find_server_pids | head -n 1 || true)
    if [[ -z "$pid" || ! -r "/proc/$pid/cmdline" ]]; then
        echo "unknown"
        return 0
    fi
    args=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
    if [[ -z "$args" ]]; then
        echo "unknown"
        return 0
    fi
    if [[ "$args" =~ --expert-cache-mib[=\ ]([^[:space:]]+) ]]; then
        echo "${BASH_REMATCH[1]}"
    else
        echo "auto"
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
    local family="${1:-coder}"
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

polystrata_user_mode() {
    case "$1" in
        coder) echo "flash-coder" ;;
        *)     echo "$1" ;;
    esac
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
        echo "📥 Cloning PolyStrata..."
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

atomic_jq_update() {
    local target="$1"
    local filter="$2"
    shift 2

    if ! command -v jq >/dev/null 2>&1; then
        return 0
    fi

    (
        mkdir -p "$(dirname "$target")"
        local tmp_in tmp_out
        tmp_in=$(mktemp)
        tmp_out=$(mktemp "${target}.XXXXXX")
        trap 'rm -f "$tmp_in" "$tmp_out"' EXIT

        if [[ -s "$target" ]] && jq -e 'type == "object"' "$target" >/dev/null 2>&1; then
            cp "$target" "$tmp_in"
        else
            printf '{}\n' > "$tmp_in"
        fi

        if jq "$@" "$filter" "$tmp_in" > "$tmp_out" && [[ -s "$tmp_out" ]]; then
            chmod 600 "$tmp_out" 2>/dev/null || true
            mv -f "$tmp_out" "$target"
        else
            echo "⚠️ Warning: failed to update $target (skipping)" >&2
        fi
    )
}

update_opencode_config() {
    local active_model_id="$1"
    local ctx="$2"
    local mode_name="$3"

    if [[ ! -f "$OPENCODE_CONFIG" ]]; then
        return 0
    fi

    local filter='
      if .provider["local-llama"] then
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
      else . end'

    atomic_jq_update "$OPENCODE_CONFIG" "$filter" \
        --arg active_id "$active_model_id" \
        --arg ctx "$ctx" \
        --arg name "$mode_name" \
        --arg baseURL "http://$HOST:$PORT/v1"
}

update_pi_config() {
    local active_model_id="$1"
    local ctx="$2"
    local mode_name="$3"
    local norm_mode="$4"

    local thinking_level="high"
    if [[ "$norm_mode" == *-xhigh || "$norm_mode" == ninfer-muse* ]]; then
        thinking_level="xhigh"
    fi
    local input_json='["text"]'
    if [[ "${5:-0}" == "1" ]]; then
        input_json='["text","image"]'
    fi

    local models_filter='
      (if ($active_id | startswith("qwen4") or startswith("swift-qwen4")) then
        {"off":"off","minimal":"minimal","low":"low","medium":"medium","high":"high","xhigh":"xhigh","max":"max"}
      else
        {"off":"off","minimal":"minimal","low":"low","medium":"medium","high":"high","xhigh":"xhigh"}
      end) as $tmap
      | .providers = (if (.providers | type) == "object" then .providers else {} end)
      | .providers["local-llama"] = (
          (if (.providers["local-llama"] | type) == "object" then .providers["local-llama"] else {} end) as $curp
          | ($curp * {
              "name": ($curp.name // "Local AI (ai-local)"),
              "baseUrl": $baseURL,
              "api": "openai-completions",
              "apiKey": ($curp.apiKey // "local"),
              "authHeader": true,
              "compat": ((if ($curp.compat | type) == "object" then $curp.compat else {} end) * {
                "supportsStore": false,
                "supportsDeveloperRole": false,
                "supportsReasoningEffort": true,
                "supportsUsageInStreaming": true,
                "maxTokensField": "max_tokens",
                "thinkingFormat": "openai",
                "supportsStrictMode": false
              })
            })
          | .models = (
              (if ($curp.models | type) == "array" then $curp.models else [] end) as $arr
              | ({
                  "id": $active_id,
                  "name": $name,
                  "reasoning": true,
                  "thinkingLevelMap": $tmap,
                  "input": $input_caps,
                  "contextWindow": ($ctx | tonumber? // 65536),
                  "maxTokens": 32768,
                  "cost": {"input": 0, "output": 0, "cacheRead": 0, "cacheWrite": 0}
                }) as $entry
              | if any($arr[]; (type == "object") and .id == $active_id) then
                  [$arr[] | if (type == "object") and .id == $active_id then (. * ($entry + {"maxTokens": (.maxTokens // 32768)})) else . end]
                else
                  $arr + [$entry]
                end
            )
        )'

    atomic_jq_update "$PI_MODELS_CONFIG" "$models_filter" \
        --arg active_id "$active_model_id" \
        --arg ctx "$ctx" \
        --arg name "$mode_name" \
        --arg baseURL "http://$HOST:$PORT/v1" \
        --argjson input_caps "$input_json"

    local settings_filter='
      .defaultProvider = "local-llama" |
      .defaultModel = $active_id |
      .defaultThinkingLevel = $thinking'

    atomic_jq_update "$PI_SETTINGS_CONFIG" "$settings_filter" \
        --arg active_id "$active_model_id" \
        --arg thinking "$thinking_level"
}

find_server_pids() {
    local pids=""
    local f pid cmdline comm
    for f in "$PID_FILE" "$LEGACY_PID_FILE"; do
        if [[ -f "$f" ]]; then
            pid=$(cat "$f" 2>/dev/null || true)
            if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && [[ -r "/proc/$pid/cmdline" ]]; then
                cmdline=$(tr '\0' ' ' < "/proc/$pid/cmdline" 2>/dev/null || true)
                if [[ "$cmdline" =~ (ninfer-serve|serve/server\.py|strata) ]]; then
                    pids+="$pid "
                fi
            fi
        fi
    done

    local matched
    matched=$(pgrep -u "$CURRENT_USER" -f "(ninfer-serve|serve/server\.py|strata.*--serve).*--port[= ]$PORT" 2>/dev/null || true)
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

spawn_detached() {
    local log_file="$1"
    local ld_path="$2"
    shift 2
    if command -v systemd-run >/dev/null 2>&1 && systemd-run --user --scope --quiet true >/dev/null 2>&1; then
        setsid -f systemd-run --user --scope --quiet \
            --working-directory="$PWD" \
            --description="Local AI inference daemon" \
            -- env LD_LIBRARY_PATH="$ld_path" "$@" < /dev/null > "$log_file" 2>&1
    else
        env LD_LIBRARY_PATH="$ld_path" setsid -f "$@" < /dev/null > "$log_file" 2>&1
    fi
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
          ] | first) // .max_context // .context // empty
        ' "$cfg" 2>/dev/null || true)
        if [[ "$parsed" =~ ^[0-9]+$ ]]; then
            echo "$parsed"
            return 0
        fi
    fi
    echo "$fallback"
}

prepare_polystrata_config() {
    local poly_cfg="$1"
    local family="$2"
    local target_ctx="${3:-}"
    local base_ctx
    base_ctx=$(polystrata_config_ctx "$poly_cfg" "$POLY_CTX")

    if [[ -z "$target_ctx" || "$target_ctx" == "$base_ctx" ]] || ! command -v jq >/dev/null 2>&1; then
        echo "$poly_cfg"
        return 0
    fi

    local runtime_cfg="$STATE_DIR/strata-${family}-${target_ctx}.json"
    local tmp_cfg
    tmp_cfg=$(mktemp "${runtime_cfg}.XXXXXX")
    if jq --arg ctx "$target_ctx" '
      .args = (
        reduce (.args // [])[] as $item ({"skip": false, "out": []};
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
    local family="${1:-coder}"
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
        spawn_detached "$POLY_LOG_FILE" "/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
            "$poly_py" "$server_py" \
            --engine strata \
            --config "$launch_cfg" \
            --port "$PORT"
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
    local ng_pair="WaveCut/Qwen4-35B-A3B-ngram-table-NInfer-v3:Qwen4-35B-A3B-ngram-table-Q8_0-ninfer-v3.ninfer"
    local base_args="--expert-residency host --expert-host-mib 20480 --host-cache-mib 1024 --kv-dtype sk4v4 --vision"
    local xhigh_args="--default-reasoning-effort xhigh --default-thinking-budget 6144 --post-thinking --reasoning-loop conclude"
    local m_repo m_file extra="$base_args"

    case "$name" in
        qwen4|qwen4-xhigh)
            m_repo="WaveCut/Qwen4-35B-A3B-UD-Q4_K_M-NInfer-v3"
            m_file="Qwen4-35B-A3B-UD-Q4_K_M-ninfer-v3.ninfer"
            ;;
        swift|swift-xhigh)
            m_repo="WaveCut/Swift-Qwen4-35B-A3B-IQ4_XS-NInfer-all"
            m_file="Swift-Qwen4-35B-A3B-IQ4_XS-ninfer-v3.ninfer"
            ;;
        qwen4-uncensored|qwen4-uncensored-xhigh)
            m_repo="WaveCut/Qwen4-35B-A3B-Uncensored-DealignAI-Q4_K_M-NInfer-all"
            m_file="Qwen4-35B-A3B-Uncensored-DealignAI-Q4_K_M-ninferall-v4.ninfer"
            ;;
        muse)
            m_repo="WaveCut/Muse-Glimmer-1.5-30B-GSQ-RCO-IQ3_XXS-NInfer-all"
            m_file="Muse-Glimmer-1.5-30B-GSQ-RCO-IQ3_XXS-ninferall-v4.ninfer"
            ng_pair=""
            extra="--spec none --embedding-residency host --kv-dtype sk4v4 --post-thinking --reasoning-loop conclude"
            ;;
        muse-128)
            m_repo="WaveCut/Muse-Glimmer-1.5-30B-GSQ-RCO-IQ3_XXS-NInfer-all"
            m_file="Muse-Glimmer-1.5-30B-GSQ-RCO-IQ3_XXS-ninferall-v4.ninfer"
            ng_pair=""
            extra="--spec none --embedding-residency host --kv-dtype sk4v2 --post-thinking --reasoning-loop conclude"
            ;;
        muse-iq2s)
            m_repo="WaveCut/Muse-Glimmer-1.5-30B-GSQ-RCO-IQ2_S-NInfer-all"
            m_file="Muse-Glimmer-1.5-30B-GSQ-RCO-IQ2_S-ninferall-v4.ninfer"
            ng_pair=""
            extra="--spec none --embedding-residency host --kv-dtype sk4v4 --post-thinking --reasoning-loop conclude --vision --vision-residency overlay"
            ;;
        *)
            return 1
            ;;
    esac
    if [[ "$name" == *-xhigh ]]; then
        extra="$extra $xhigh_args"
    fi
    echo "$m_repo|$m_file|$ng_pair|$extra"
}

ninfer_setup_cmd() {
    case "$1" in
        qwen4|qwen4-xhigh)                       echo "setup-ninfer-qwen4" ;;
        swift|swift-xhigh)                       echo "setup-ninfer-swift" ;;
        qwen4-uncensored|qwen4-uncensored-xhigh) echo "setup-ninfer-qwen4-uncensored" ;;
        muse|muse-128)                           echo "setup-ninfer-muse" ;;
        muse-iq2s)                               echo "setup-ninfer-muse-iq2s" ;;
        *)                                       echo "setup-ninfer-$1" ;;
    esac
}

ninfer_file_ready() {
    local path="$1"
    [[ -f "$path" && ! -f "$path.aria2" && ! -f "$path.part" ]]
}

require_ninfer_artifact() {
    local label="$1"
    local path="$2"
    local setup_cmd="$3"
    if ! ninfer_file_ready "$path"; then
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
    if ninfer_file_ready "$target"; then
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

    local m_repo m_file ng_pair _extra
    IFS='|' read -r m_repo m_file ng_pair _extra <<< "$spec"
    download_ninfer_artifact "$m_repo" "$m_file"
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

    local m_repo m_file ng_pair extra_flags setup_cmd
    IFS='|' read -r m_repo m_file ng_pair extra_flags <<< "$spec"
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
    if [[ -n "$ng_pair" ]]; then
        local ng_file="${ng_pair#*:}"
        local ng_path="$NINFER_MODELS_DIR/$ng_file"
        require_ninfer_artifact "N-gram table" "$ng_path" "$setup_cmd"
        cmd_args+=(--ngram-table "$ng_path")
    fi
    local kv_display=""
    local vision_display="off"
    local browser_hint="OK"
    LAST_VISION_ENABLED=0
    if [[ "$profile" == "muse-iq2s" ]]; then
        local use_vis=1
        if [[ "$OVERRIDE_VISION" == "0" ]]; then
            use_vis=0
        fi
        if (( use_vis == 1 )); then
            LAST_VISION_ENABLED=1
            if (( ctx_size <= 131072 )); then
                kv_display="sk4v4"
                extra_flags=$(sed -E "s/--kv-dtype [^ ]+/--kv-dtype ${kv_display}/" <<< "$extra_flags")
                vision_display="on (overlay, full 16384)"
                browser_hint="OK with video (~420-500 MiB free; add --ctx 256k for 256k)"
            else
                kv_display="sk2v2"
                extra_flags=$(sed -E "s/--kv-dtype [^ ]+/--kv-dtype ${kv_display}/" <<< "$extra_flags")
                extra_flags="$extra_flags --vision-max-merged 1024 --no-cuda-graph"
                vision_display="on (overlay, max-merged 1024, no-cuda-graph)"
                browser_hint="OK with video (~515-590 MiB free)"
            fi
        else
            extra_flags=$(sed -E 's/(^|[[:space:]])--vision-residency[[:space:]]+[^[:space:]]+([[:space:]]|$)/ /g; s/(^|[[:space:]])--vision([[:space:]]|$)/ /g' <<< "$extra_flags")
            if (( ctx_size <= 131072 )); then
                kv_display="sk4v4"
                browser_hint="OK with video (~520-600 MiB free)"
            else
                kv_display="sk4v2"
                browser_hint="OK with video (~520-600 MiB free)"
            fi
            extra_flags=$(sed -E "s/--kv-dtype [^ ]+/--kv-dtype ${kv_display}/" <<< "$extra_flags")
        fi
    elif [[ "$profile" == muse* ]]; then
        if [[ "$OVERRIDE_VISION" == "1" ]]; then
            LAST_VISION_ENABLED=1
            local mm=1024
            if (( ctx_size <= 32768 )); then
                mm=2048
            fi
            if (( ctx_size <= 49152 )); then
                kv_display="sk4v4"
            elif (( ctx_size <= 65536 )); then
                kv_display="sk4v2"
            else
                kv_display="sk2v2"
                if (( ctx_size > 131072 )); then
                    echo "⚠️  Warning: Muse IQ3_XXS with --vision above 128k likely exceeds 12 GB VRAM."
                fi
            fi
            extra_flags=$(sed -E "s/--kv-dtype [^ ]+/--kv-dtype ${kv_display}/" <<< "$extra_flags")
            extra_flags="$extra_flags --vision --vision-residency overlay --vision-max-merged $mm --no-cuda-graph"
            vision_display="on (overlay, max-merged $mm, no-cuda-graph)"
            if (( ctx_size <= 32768 )); then
                browser_hint="OK (~266-288 MiB free)"
            else
                browser_hint="CLOSE BROWSER (~226-304 MiB free without browser)"
            fi
        else
            if (( ctx_size <= 98304 )); then
                kv_display="sk4v4"
                browser_hint="OK (~350-448 MiB free)"
            elif (( ctx_size <= 163840 )); then
                kv_display="sk4v2"
                browser_hint="LIGHT BROWSING (~310-370 MiB free; close video for 160k)"
            else
                kv_display="sk2v2"
                browser_hint="CLOSE BROWSER (~292-388 MiB free without browser)"
            fi
            extra_flags=$(sed -E "s/--kv-dtype [^ ]+/--kv-dtype ${kv_display}/" <<< "$extra_flags")
            if (( ctx_size > 196608 )); then
                extra_flags="$extra_flags --no-cuda-graph"
            fi
        fi
    else
        if [[ "$OVERRIDE_VISION" == "0" ]]; then
            extra_flags=$(sed -E 's/(^|[[:space:]])--vision-residency[[:space:]]+[^[:space:]]+([[:space:]]|$)/ /g; s/(^|[[:space:]])--vision([[:space:]]|$)/ /g' <<< "$extra_flags")
            vision_display="off"
        elif [[ "$extra_flags" =~ (^|[[:space:]])--vision([[:space:]]|$) ]]; then
            vision_display="on (overlay)"
            LAST_VISION_ENABLED=1
        elif [[ "$OVERRIDE_VISION" == "1" ]]; then
            extra_flags="$extra_flags --vision"
            vision_display="on (overlay)"
            LAST_VISION_ENABLED=1
        fi
        if [[ "$extra_flags" =~ --kv-dtype[[:space:]]+([^[:space:]]+) ]]; then
            kv_display="${BASH_REMATCH[1]}"
        fi
        if [[ "$OVERRIDE_EXPERT_CACHE_MIB" != "auto" ]]; then
            browser_hint="OK with video (expert cache ${OVERRIDE_EXPERT_CACHE_MIB} MiB)"
        else
            browser_hint="CAREFUL (auto target 384 MiB; add --desktop for browser/resize)"
        fi
    fi

    local lora_display="off"
    if (( OVERRIDE_UNCENSORED == 1 )); then
        if [[ "$profile" == muse* ]]; then
            local lora_path="$NINFER_MODELS_DIR/$MUSE_UNCENSORED_LORA_FILE"
            if ! ninfer_file_ready "$lora_path"; then
                download_ninfer_artifact "$MUSE_UNCENSORED_LORA_REPO" "$MUSE_UNCENSORED_LORA_FILE"
            fi
            cmd_args+=(--lora "$lora_path")
            lora_display="OpenUncensored (disable per-request with \"lora\": [])"
        else
            echo "ℹ️  Note: --uncensored LoRA flag is Muse Glimmer-only; for Qwen4 use 'ai-local uncensored'."
        fi
    fi

    if [[ "$OVERRIDE_EXPERT_CACHE_MIB" != "auto" ]]; then
        if [[ "$profile" == muse* ]]; then
            echo "ℹ️  Note: --expert-cache-mib / --desktop is MoE-only; ignoring for dense Muse Glimmer."
        else
            cmd_args+=(--expert-cache-mib "$OVERRIDE_EXPERT_CACHE_MIB")
        fi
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

    local cache_display="$OVERRIDE_EXPERT_CACHE_MIB"
    if [[ "$profile" == muse* ]]; then
        cache_display="n/a (dense)"
    elif [[ "$cache_display" != "auto" ]]; then
        cache_display="${cache_display} MiB"
    fi

    echo "============================================================"
    echo "🚀 Starting NInfer-all ($profile)"
    echo "============================================================"
    echo "📦 Model:          $m_file"
    echo "🌐 Endpoint:       http://$HOST:$PORT/v1"
    echo "🧠 Context:        $ctx_size tokens (${kv_display:-default})"
    echo "👁️  Vision:         $vision_display"
    echo "🔓 LoRA:           $lora_display"
    echo "🖥️  Browser:        $browser_hint"
    echo "🎮 Expert Cache:   $cache_display"
    echo "📝 Logs:           $NINFER_LOG_FILE"
    echo "============================================================"

    spawn_detached "$NINFER_LOG_FILE" "/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$ninfer_bin" "${cmd_args[@]}"

    local srv_pid
    srv_pid=$(capture_daemon_pid "ninfer-serve.*--port[= ]$PORT" "$NINFER_LOG_FILE" "NInfer-all")

    echo "ninfer" > "$CURRENT_ENGINE_FILE"
    wait_for_ready "$srv_pid" "$NINFER_START_TIMEOUT" "$NINFER_LOG_FILE" "NInfer-all"
}

get_profile_params() {
    local mode="$1"
    case "$mode" in
        ninfer-qwen4|qwen4|qwen4-128|fast)
            echo "ninfer:qwen4|qwen4-35b-a3b|131072|Qwen4 35B-A3B UD-Q4_K_M 128k (NInfer)|MoE 35B-A3B Host + sk4v4 + vision 128k · ~132-141 tok/s|ninfer-qwen4"
            ;;
        ninfer-qwen4-xhigh|qwen4-xhigh|qwen4-128-xhigh|fast-xhigh|smart-xhigh)
            echo "ninfer:qwen4-xhigh|qwen4-35b-a3b-xhigh|131072|Qwen4 35B-A3B xhigh 128k (NInfer)|MoE 35B-A3B Host + sk4v4 + vision + xhigh(6k) + post-thinking|ninfer-qwen4-xhigh"
            ;;
        ninfer-qwen4-64|qwen4-64)
            echo "ninfer:qwen4|qwen4-35b-a3b|65536|Qwen4 35B-A3B UD-Q4_K_M 64k (NInfer)|MoE 35B-A3B Host + sk4v4 + vision 64k · Lighter RAM|ninfer-qwen4-64"
            ;;
        ninfer-qwen4-64-xhigh|qwen4-64-xhigh)
            echo "ninfer:qwen4-xhigh|qwen4-35b-a3b-xhigh|65536|Qwen4 35B-A3B xhigh 64k (NInfer)|MoE 35B-A3B Host + sk4v4 + vision + xhigh(6k) + post-thinking 64k|ninfer-qwen4-64-xhigh"
            ;;
        ninfer-qwen4-256|qwen4-256|fast-256)
            echo "ninfer:qwen4|qwen4-35b-a3b|262144|Qwen4 35B-A3B UD-Q4_K_M 256k (NInfer)|MoE 35B-A3B Host + sk4v4 + vision 256k · ~5.1k pp, ~127 tok/s|ninfer-qwen4-256"
            ;;
        ninfer-qwen4-256-xhigh|qwen4-256-xhigh|fast-256-xhigh)
            echo "ninfer:qwen4-xhigh|qwen4-35b-a3b-xhigh|262144|Qwen4 35B-A3B xhigh 256k (NInfer)|MoE 35B-A3B Host + sk4v4 + vision + xhigh(6k) + post-thinking 256k|ninfer-qwen4-256-xhigh"
            ;;
        ninfer-swift|swift|swift-128|turbo)
            echo "ninfer:swift|swift-qwen4-35b-a3b|131072|Swift Qwen4 35B-A3B IQ4_XS 128k (NInfer)|Token-Efficient Qwen4 Host + sk4v4 + vision 128k · ~153-168 tok/s|ninfer-swift"
            ;;
        ninfer-swift-xhigh|swift-xhigh|swift-128-xhigh|turbo-xhigh)
            echo "ninfer:swift-xhigh|swift-qwen4-35b-a3b-xhigh|131072|Swift Qwen4 35B-A3B xhigh 128k (NInfer)|Token-Efficient Qwen4 Host + sk4v4 + vision + xhigh(6k) · ~95-103 tok/s|ninfer-swift-xhigh"
            ;;
        ninfer-swift-64|swift-64)
            echo "ninfer:swift|swift-qwen4-35b-a3b|65536|Swift Qwen4 35B-A3B IQ4_XS 64k (NInfer)|Token-Efficient Qwen4 Host + sk4v4 + vision 64k · Lighter RAM|ninfer-swift-64"
            ;;
        ninfer-swift-64-xhigh|swift-64-xhigh)
            echo "ninfer:swift-xhigh|swift-qwen4-35b-a3b-xhigh|65536|Swift Qwen4 35B-A3B xhigh 64k (NInfer)|Token-Efficient Qwen4 Host + sk4v4 + vision + xhigh(6k) + post-thinking 64k|ninfer-swift-64-xhigh"
            ;;
        ninfer-qwen4-uncensored|qwen4-uncensored|uncensored)
            echo "ninfer:qwen4-uncensored|qwen4-35b-a3b-uncensored-q4_k_m|131072|Qwen4 35B-A3B Uncensored Q4_K_M 128k (NInfer)|MoE 35B-A3B DealignAI Q4_K_M Host + sk4v4 + vision 128k (v4)|ninfer-qwen4-uncensored"
            ;;
        ninfer-qwen4-uncensored-xhigh|qwen4-uncensored-xhigh|uncensored-xhigh)
            echo "ninfer:qwen4-uncensored-xhigh|qwen4-35b-a3b-uncensored-q4_k_m-xhigh|131072|Qwen4 35B-A3B Uncensored Q4_K_M xhigh 128k (NInfer)|MoE 35B-A3B DealignAI Q4_K_M Host + sk4v4 + vision + xhigh(6k) + post-thinking (v4)|ninfer-qwen4-uncensored-xhigh"
            ;;
        ninfer-qwen4-uncensored-64|qwen4-uncensored-64|uncensored-64)
            echo "ninfer:qwen4-uncensored|qwen4-35b-a3b-uncensored-q4_k_m|65536|Qwen4 35B-A3B Uncensored Q4_K_M 64k (NInfer)|MoE 35B-A3B DealignAI Q4_K_M Host + sk4v4 + vision 64k · Lighter RAM (v4)|ninfer-qwen4-uncensored-64"
            ;;
        ninfer-qwen4-uncensored-64-xhigh|qwen4-uncensored-64-xhigh|uncensored-64-xhigh)
            echo "ninfer:qwen4-uncensored-xhigh|qwen4-35b-a3b-uncensored-q4_k_m-xhigh|65536|Qwen4 35B-A3B Uncensored Q4_K_M xhigh 64k (NInfer)|MoE 35B-A3B DealignAI Q4_K_M Host + sk4v4 + vision + xhigh(6k) + post-thinking 64k (v4)|ninfer-qwen4-uncensored-64-xhigh"
            ;;
        ninfer-muse|muse|muse-64|smart)
            echo "ninfer:muse|muse-glimmer-1.5-30b|65536|Muse Glimmer 1.5 30B IQ3_XXS 64k (NInfer)|Dense 30B IQ3_XXS · max quality · 15 GiB RAM · ~39-42 tok/s|ninfer-muse"
            ;;
        ninfer-muse-96|muse-96|smart-96)
            echo "ninfer:muse|muse-glimmer-1.5-30b|98304|Muse Glimmer 1.5 30B IQ3_XXS 96k (NInfer)|Dense 30B IQ3_XXS · 96k sk4v4 · 15 GiB RAM · ~39-42 tok/s|ninfer-muse-96"
            ;;
        ninfer-muse-128|muse-128|smart-128)
            echo "ninfer:muse-128|muse-glimmer-1.5-30b|131072|Muse Glimmer 1.5 30B IQ3_XXS 128k (NInfer)|Dense 30B IQ3_XXS · 128k sk4v2 · 15 GiB RAM · ~39-42 tok/s|ninfer-muse-128"
            ;;
        ninfer-muse-iq2s|muse-iq2s|muse2|iq2s|smart-browser|smart-b)
            echo "ninfer:muse-iq2s|muse-glimmer-1.5-30b-iq2s|131072|Muse Glimmer 1.5 30B IQ2_S 128k + vision (NInfer)|Dense 30B IQ2_S · 128k sk4v4 + full vision · browser/video OK · ~42-46 tok/s|ninfer-muse-iq2s"
            ;;
        ninfer-muse-iq2s-256|muse-iq2s-256|muse2-256|smart-browser-256|smart-b-256)
            echo "ninfer:muse-iq2s|muse-glimmer-1.5-30b-iq2s|262144|Muse Glimmer 1.5 30B IQ2_S 256k + vision (NInfer)|Dense 30B IQ2_S · 256k sk2v2 + vision mm=1024 · browser/video OK · ~42-46 tok/s|ninfer-muse-iq2s-256"
            ;;
        flash-coder|qwen38-coder|flash|coder)
            echo "polystrata:coder|qwen3.8-flash-next-coder|65536|Qwen3.8-Flash-Next Coder 64k (PolyStrata)|Pruned 256-Expert MoE 64k · ~39-47 tok/s (optional install)|flash-coder"
            ;;
        flash-coder-128|qwen38-coder-128|flash-128)
            echo "polystrata:coder|qwen3.8-flash-next-coder|131072|Qwen3.8-Flash-Next Coder 128k (PolyStrata)|Pruned 256-Expert MoE 128k · ~37-41 tok/s (optional install)|flash-coder-128"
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
        echo "Run 'ai-local guide' for scenarios or 'ai-local --help' for all profiles."
        exit 1
    fi

    local engine model_id ctx_size title desc norm_mode
    IFS='|' read -r engine model_id ctx_size title desc norm_mode <<< "$params"

    if [[ -n "$OVERRIDE_CTX" && "$OVERRIDE_CTX" != "$ctx_size" ]]; then
        local ctx_label
        ctx_label=$(format_ctx_label "$OVERRIDE_CTX")
        ctx_size="$OVERRIDE_CTX"
        if [[ "$title" =~ [[:space:]][0-9]+[kK]([[:space:]]|\(|$) ]]; then
            title=$(sed -E "s/([[:space:]])[0-9]+[kK]([[:space:]]|\(|$)/\1${ctx_label}\2/" <<< "$title")
        else
            title="$title ($ctx_label)"
        fi
    fi
    if [[ "$OVERRIDE_VISION" == "0" ]]; then
        title="${title/ + vision/}"
    elif [[ "$OVERRIDE_VISION" == "1" && "$engine" == ninfer:muse* && "$title" != *"+ vision"* ]]; then
        title="${title/ (NInfer)/ + vision (NInfer)}"
    fi
    if (( OVERRIDE_UNCENSORED == 1 )) && [[ "$engine" == ninfer:muse* ]]; then
        title="${title/ (NInfer)/ uncensored (NInfer)}"
    fi
    if [[ -n "$OVERRIDE_CTX" || -n "$OVERRIDE_VISION" || "$OVERRIDE_UNCENSORED" -eq 1 ]]; then
        desc="${desc%% · *} · overrides active (see Context/KV/Vision below)"
    fi

    echo "============================================================"
    echo "🔄 Switching Local AI Mode to: $title"
    echo "📜 $desc"
    echo "============================================================"

    stop_server
    LAST_VISION_ENABLED=0
    if [[ "$engine" == polystrata:* ]]; then
        if [[ "$OVERRIDE_EXPERT_CACHE_MIB" != "auto" ]]; then
            echo "ℹ️ Note: --expert-cache-mib / --desktop is NInfer-only; ignoring for PolyStrata."
        fi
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
    else
        local ninfer_profile="${engine#ninfer:}"
        start_ninfer_server "$ninfer_profile" "$model_id" "$ctx_size"
    fi

    echo "$norm_mode" > "$CURRENT_MODE_FILE"
    update_opencode_config "$model_id" "$ctx_size" "$title"
    update_pi_config "$model_id" "$ctx_size" "$title" "$norm_mode" "$LAST_VISION_ENABLED"

    if command -v notify-send >/dev/null 2>&1; then
        notify-send "Local AI" "Режим: $title\n$desc" \
            -i dialog-information \
            -h string:x-canonical-private-synchronous:ai-local 2>/dev/null || true
    fi

    echo ""
    echo "🎉 Mode switch complete! Active mode: $norm_mode ($ctx_size tokens)"
}

default_mode() {
    if find_ninfer_serve >/dev/null 2>&1 \
        && ninfer_file_ready "$NINFER_MODELS_DIR/Qwen4-35B-A3B-UD-Q4_K_M-ninfer-v3.ninfer" \
        && ninfer_file_ready "$NINFER_MODELS_DIR/Qwen4-35B-A3B-ngram-table-Q8_0-ninfer-v3.ninfer"; then
        echo "ninfer-qwen4"
    elif find_polystrata_config "coder" >/dev/null 2>&1; then
        echo "flash-coder"
    else
        echo "ninfer-qwen4"
    fi
}

read_current_mode() {
    local mode=""
    if [[ -s "$CURRENT_MODE_FILE" ]]; then
        mode=$(tr -d '[:space:]' < "$CURRENT_MODE_FILE" 2>/dev/null || true)
    fi
    if [[ -n "$mode" && "$mode" != "unknown" && "$(get_profile_params "$mode")" != "unknown" ]]; then
        echo "$mode"
    else
        default_mode
    fi
}

cmd_start() {
    local requested_mode="${1:-}"
    local current_mode
    current_mode=$(read_current_mode)

    if is_server_running && (( LAUNCH_OVERRIDES_SET == 0 )); then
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
                ninfer-qwen4|ninfer-qwen4-64|ninfer-qwen4-256)
                    apply_mode "ninfer-qwen4-xhigh"
                    ;;
                ninfer-qwen4-xhigh|ninfer-qwen4-64-xhigh|ninfer-qwen4-256-xhigh)
                    apply_mode "ninfer-muse"
                    ;;
                ninfer-muse|ninfer-muse-96|ninfer-muse-128)
                    apply_mode "ninfer-muse-iq2s"
                    ;;
                *)
                    apply_mode "ninfer-qwen4"
                    ;;
            esac
            ;;
        "")
            print_guide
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
                service=$(jq -r 'if .service then .service elif has("version") then "ninfer" else "unknown" end' <<< "$health" 2>/dev/null || echo "unknown")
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
            if [[ "$service" == "ninfer" && "$model_name" != muse-glimmer* ]]; then
                local ec
                ec=$(detect_running_expert_cache)
                if [[ "$ec" != "auto" && "$ec" != "unknown" ]]; then
                    ec="${ec} MiB"
                fi
                echo "🎮 Expert Cache:     $ec"
            fi
        else
            echo "🟠 Server Health:    Unhealthy response on http://$HOST:$PORT/health"
        fi
    else
        echo "🔴 Server Health:    Offline (Stopped)"
    fi

    local poly_coder_cfg
    poly_coder_cfg=$(find_polystrata_config "coder" || true)
    if [[ -n "$poly_coder_cfg" ]]; then
        echo "⚡ PolyStrata Coder: $(basename "$poly_coder_cfg")"
    else
        echo "⚡ PolyStrata Coder: Not installed (run 'ai-local setup-flash-coder')"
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
    echo "💡 Quick Switch:     ai-local guide | fast-xhigh --desktop | smart | smart-browser | turbo"
    echo "============================================================"
}

print_github_compare() {
    local repo="$1"
    local old_sha="$2"
    local new_sha="$3"
    local limit=25

    if [[ -z "$old_sha" || -z "$new_sha" ]]; then
        echo "  (previous revision unknown; cannot list intermediate commits)"
        return 0
    fi
    if [[ "${old_sha:0:12}" == "${new_sha:0:12}" ]]; then
        return 0
    fi

    local cmp_json total
    cmp_json=$(curl -fsSL --max-time 15 \
        -H "Accept: application/vnd.github+json" \
        -H "User-Agent: ai-local" \
        "https://api.github.com/repos/$repo/compare/${old_sha}...${new_sha}" 2>/dev/null || true)
    if [[ -z "$cmp_json" ]] || ! jq -e '.commits | type == "array"' >/dev/null 2>&1 <<< "$cmp_json"; then
        echo "  (could not fetch commit changelog from GitHub API)"
        return 0
    fi

    total=$(jq -r '.total_commits // (.commits | length)' <<< "$cmp_json")
    echo "  Changes ($total commit(s)):"
    jq -r --argjson limit "$limit" '
        .commits | reverse | .[:$limit][] |
        "    - " + (.sha[:8]) + " " + (.commit.message | split("\n")[0])
    ' <<< "$cmp_json"
    if [[ "$total" -gt "$limit" ]]; then
        echo "    ... and $((total - limit)) more commit(s)"
    fi
}

update_ninfer() {
    local check_only="${1:-0}"
    local req_cmds=(curl jq)
    if [[ "$check_only" -eq 0 ]]; then
        req_cmds+=(tar zstd sha256sum)
    fi
    local c
    for c in "${req_cmds[@]}"; do
        if ! command -v "$c" >/dev/null 2>&1; then
            echo "❌ Error: '$c' is required to update NInfer-all."
            return 1
        fi
    done

    local old_bin old_dir="" old_ver="" old_sha=""
    old_bin=$(find_ninfer_serve || true)
    if [[ -n "$old_bin" ]]; then
        old_dir=$(dirname "$old_bin")
        if [[ -f "$old_dir/BUILD-INFO.json" ]]; then
            old_ver=$(jq -r '.version // empty' "$old_dir/BUILD-INFO.json" 2>/dev/null || true)
            old_sha=$(jq -r '.source_revision // empty' "$old_dir/BUILD-INFO.json" 2>/dev/null || true)
        fi
    fi

    local rel_json
    if ! rel_json=$(curl -fsSL --max-time 20 \
        -H "Accept: application/vnd.github+json" \
        -H "User-Agent: ai-local" \
        "https://api.github.com/repos/$NINFER_REPO/releases/latest"); then
        echo "❌ Failed to fetch latest NInfer-all release from GitHub."
        return 1
    fi

    local tag published sums_name sums_url first_part
    tag=$(jq -r '.tag_name // empty' <<< "$rel_json") || return 1
    published=$(jq -r '.published_at // empty' <<< "$rel_json") || return 1
    sums_name=$(jq -r --arg p "SHA256SUMS-ninfer-${NINFER_VARIANT}-" '
        [.assets[] | select(.name | (startswith($p) and endswith(".txt")))] | .[0].name // empty
    ' <<< "$rel_json") || return 1
    sums_url=$(jq -r --arg n "$sums_name" '
        [.assets[] | select(.name == $n)] | .[0].browser_download_url // empty
    ' <<< "$rel_json") || return 1

    local -a part_names=() part_urls=()
    local total_size=0 p_name p_url p_size
    while IFS=$'\t' read -r p_name p_url p_size; do
        [[ -n "$p_name" ]] || continue
        if [[ "$p_name" == */* || "$p_name" == *..* ]]; then
            echo "❌ Unsafe NInfer-all archive name: $p_name"
            return 1
        fi
        part_names+=("$p_name")
        part_urls+=("$p_url")
        total_size=$((total_size + p_size))
    done < <(jq -r --arg p "ninfer-${NINFER_VARIANT}-" '
        [.assets[] | select((.name | startswith($p)) and ((.name | ltrimstr($p)) | test("^[0-9a-f]+\\.tar\\.zst\\.[0-9]+$")))]
        | sort_by(.name)[]
        | [.name, .browser_download_url, (.size // 0 | tostring)]
        | @tsv
    ' <<< "$rel_json")

    if [[ -z "$tag" || ${#part_names[@]} -eq 0 || -z "$sums_name" || -z "$sums_url" ]]; then
        echo "❌ Could not locate matching NInfer-all assets for variant '$NINFER_VARIANT' in release '${tag:-unknown}'."
        return 1
    fi
    if [[ "$sums_name" == */* || "$sums_name" == *..* ]]; then
        echo "❌ Unsafe NInfer-all checksum filename: $sums_name"
        return 1
    fi

    first_part="${part_names[0]}"
    local new_sha="${first_part#ninfer-${NINFER_VARIANT}-}"
    new_sha="${new_sha%%.tar.zst.*}"
    if [[ -z "$new_sha" || "$new_sha" == "$first_part" || ! "$new_sha" =~ ^[0-9a-f]+$ ]]; then
        echo "❌ Unexpected NInfer-all archive name: $first_part"
        return 1
    fi

    local expected_part_count="${#part_names[@]}"
    local idx part_suffix
    for ((idx = 0; idx < expected_part_count; idx++)); do
        part_suffix="${part_names[idx]}"
        if [[ "$part_suffix" != "ninfer-${NINFER_VARIANT}-${new_sha}.tar.zst."* ]]; then
            echo "❌ Mixed NInfer-all archive revisions found: $first_part vs $part_suffix"
            return 1
        fi
    done

    if [[ -n "$old_sha" && "${old_sha:0:${#new_sha}}" == "$new_sha" ]]; then
        echo "✅ NInfer-all is up to date: ${old_ver:-$tag} (${old_sha:0:12})"
        return 0
    elif [[ -z "$old_sha" && -n "$old_ver" && "$old_ver" == "$tag" ]]; then
        echo "✅ NInfer-all is up to date: $old_ver"
        return 0
    fi

    local size_mb=$((total_size / 1024 / 1024))
    echo "📦 NInfer-all: ${old_ver:-not installed}${old_sha:+ (${old_sha:0:12})} -> $tag ($new_sha) [${published:-unknown}, ~${size_mb} MiB, ${expected_part_count} part(s)]"
    print_github_compare "$NINFER_REPO" "$old_sha" "$new_sha"

    if [[ "$check_only" -eq 1 ]]; then
        return 0
    fi

    (
        local tmp_dir="" stage_dir=""
        cleanup_ninfer_update() {
            [[ -n "$tmp_dir" ]] && rm -rf "$tmp_dir"
            [[ -n "$stage_dir" ]] && rm -rf "$stage_dir"
        }
        trap cleanup_ninfer_update EXIT

        tmp_dir=$(mktemp -d "${TMPDIR:-/tmp}/ninfer-update.XXXXXX") || exit 1
        mkdir -p "$NINFER_BASE_DIR" || exit 1
        stage_dir=$(mktemp -d "$NINFER_BASE_DIR/.staging.XXXXXX") || exit 1

        echo "📥 Downloading $sums_name and ${expected_part_count} archive part(s)..."
        curl -fL --retry 3 -o "$tmp_dir/$sums_name" "$sums_url" || exit 1
        local -a part_paths=()
        for ((idx = 0; idx < expected_part_count; idx++)); do
            echo "  -> ${part_names[idx]}"
            curl -fL --retry 3 -o "$tmp_dir/${part_names[idx]}" "${part_urls[idx]}" || exit 1
            part_paths+=("$tmp_dir/${part_names[idx]}")
        done

        echo "🔐 Verifying SHA-256..."
        (cd "$tmp_dir" && sha256sum -c "$sums_name") || exit 1

        echo "🔍 Validating archive layout..."
        local top_dir=""
        if ! top_dir=$(cat "${part_paths[@]}" | tar --zstd -tf - | awk -F/ '
            {
                p = $0
                sub(/^\.\//, "", p)
                if (p == "" || p == ".") next
                if (p ~ /^\// || p ~ /(^|\/)\.\.(\/|$)/) { print "UNSAFE:" p; exit 2 }
                sub(/\/.*/, "", p)
                if (root == "") { root = p }
                else if (p != root) { print "MULTI:" root ":" p; exit 3 }
            }
            END {
                if (root == "") exit 4
                print root
            }
        '); then
            echo "❌ Archive layout validation failed: ${top_dir:-empty}"
            exit 1
        fi
        if [[ -z "$top_dir" || "$top_dir" == UNSAFE:* || "$top_dir" == MULTI:* || "$top_dir" != ninfer-${NINFER_VARIANT}-* ]]; then
            echo "❌ Unexpected top-level archive directory: '${top_dir:-empty}'"
            exit 1
        fi

        echo "📦 Extracting into staging directory..."
        cat "${part_paths[@]}" | tar --zstd -xf - -C "$stage_dir" || exit 1

        local staged_new="$stage_dir/$top_dir"
        local new_ver_out
        if ! new_ver_out=$(LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" "$staged_new/ninfer-serve" --version); then
            echo "❌ Verification failed for $staged_new/ninfer-serve"
            exit 1
        fi

        local new_dir="$NINFER_BASE_DIR/$top_dir"
        local backup_dir=""
        if [[ -e "$new_dir" ]]; then
            backup_dir="$NINFER_BASE_DIR/.old-${top_dir}.$$"
            mv "$new_dir" "$backup_dir" || exit 1
        fi
        if ! mv "$staged_new" "$new_dir"; then
            [[ -n "$backup_dir" && -e "$backup_dir" ]] && mv "$backup_dir" "$new_dir"
            echo "❌ Failed to move verified build into $new_dir"
            exit 1
        fi
        if [[ -n "$backup_dir" && -d "$backup_dir" ]]; then
            rm -rf "$backup_dir"
        fi

        local d
        for d in "$NINFER_BASE_DIR"/ninfer-"${NINFER_VARIANT}"-*; do
            [[ -d "$d" && "$d" != "$new_dir" ]] || continue
            [[ -f "$d/BUILD-INFO.json" && -x "$d/ninfer-serve" ]] || continue
            echo "🧹 Removing old build: $(basename "$d")"
            rm -rf "$d"
        done

        echo "✅ NInfer-all updated: $new_ver_out"
    )
}

update_polystrata() {
    local check_only="${1:-0}"

    if ! command -v git >/dev/null 2>&1; then
        echo "❌ Error: 'git' is required to update PolyStrata."
        return 1
    fi
    if [[ ! -d "$POLY_DIR/.git" ]]; then
        echo "ℹ️  PolyStrata is not installed at $POLY_DIR (run 'ai-local setup-flash-coder')."
        return 0
    fi

    local old_head
    old_head=$(git -C "$POLY_DIR" rev-parse HEAD) || return 1

    if [[ "$check_only" -eq 1 ]]; then
        local remote_head=""
        if ! remote_head=$(git -C "$POLY_DIR" ls-remote origin refs/heads/main 2>/dev/null | awk '{print $1}') || [[ -z "$remote_head" ]]; then
            echo "❌ Failed to query PolyStrata remote HEAD."
            return 1
        fi
        if [[ "$remote_head" == "$old_head" ]]; then
            echo "✅ PolyStrata is up to date (${old_head:0:9})"
        else
            echo "📦 PolyStrata: ${old_head:0:9} -> ${remote_head:0:9}"
            if command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
                print_github_compare "$POLY_REPO" "$old_head" "$remote_head"
            fi
        fi
        return 0
    fi

    echo "🔄 Updating PolyStrata via ./setup.sh --update..."
    (
        cd "$POLY_DIR" || exit 1
        LD_LIBRARY_PATH="/run/opengl-driver/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ./setup.sh --update || exit 1
    ) || return 1

    local new_head
    new_head=$(git -C "$POLY_DIR" rev-parse HEAD) || return 1
    if [[ "$new_head" != "$old_head" ]]; then
        local total
        total=$(git -C "$POLY_DIR" rev-list --count "$old_head..$new_head" 2>/dev/null || echo "0")
        echo "  Changes ($total commit(s)):"
        git -C "$POLY_DIR" log --oneline -n 25 "$old_head..$new_head" | sed 's/^/    - /'
        if [[ "$total" -gt 25 ]]; then
            echo "    ... and $((total - 25)) more commit(s)"
        fi
    fi
    echo "✅ PolyStrata HEAD: ${new_head:0:9}"
}

cmd_update() {
    local check_only=0
    local target="all"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --check|check)
                check_only=1
                ;;
            ninfer|ninfer-all)
                target="ninfer"
                ;;
            polystrata|poly|strata)
                target="polystrata"
                ;;
            all)
                target="all"
                ;;
            *)
                echo "Usage: ai-local update [--check] [all|ninfer|polystrata]"
                return 1
                ;;
        esac
        shift
    done

    if [[ "$check_only" -eq 0 ]] && is_server_running; then
        echo "❌ Local AI server is currently running. Stop it first with 'ai-local stop' (or use 'ai-local update --check')."
        return 1
    fi

    local rc=0
    if [[ "$target" == "all" || "$target" == "ninfer" ]]; then
        update_ninfer "$check_only" || rc=1
    fi
    if [[ "$target" == "all" || "$target" == "polystrata" ]]; then
        update_polystrata "$check_only" || rc=1
    fi
    return "$rc"
}

tail_log() {
    local engine="ninfer"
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
    else
        if [[ ! -f "$NINFER_LOG_FILE" ]]; then
            echo "Log file does not exist yet at $NINFER_LOG_FILE"
            exit 1
        fi
        echo "Tailing NInfer-all log from $NINFER_LOG_FILE (Ctrl+C to exit)..."
        tail -f "$NINFER_LOG_FILE"
    fi
}

print_guide() {
    echo "================================================================================"
    echo "  ai-local — Quick Scenario Guide (RTX 4070 12 GB, 31 GiB RAM)"
    echo "================================================================================"
    echo "  SCENARIO                              COMMAND"
    echo "  ------------------------------------  ----------------------------------------"
    echo "  Fast + browser/video + vision (128k)  ai-local fast-xhigh --desktop"
    echo "  Fast + browser/video + vision (256k)  ai-local fast-256-xhigh --desktop"
    echo "  Max speed, lighter think (128k)       ai-local turbo --desktop"
    echo ""
    echo "  Smart (IQ3_XXS, max quality, 64k)     ai-local smart              [browser OK]"
    echo "  Smart (IQ3_XXS, 128k, no vision)      ai-local smart-128          [light browse]"
    echo "  Smart (IQ3_XXS, 64k/128k + vision)    ai-local smart --vision     [CLOSE BROWSER]"
    echo "                                        ai-local smart-128 --vision [CLOSE BROWSER]"
    echo "  Smart (IQ3_XXS, 256k, no vision)      ai-local smart --ctx 256k   [CLOSE BROWSER]"
    echo ""
    echo "  Smart + browser + vision (128k FULL)  ai-local smart-browser      [video OK!]"
    echo "  Smart + browser + vision (256k)       ai-local smart-browser-256  [video OK!]"
    echo "  Smart + browser, NO vision (256k)     ai-local smart-browser-256 --no-vision"
    echo ""
    echo "  Note: chrome-mcp runs headless with --disable-gpu (0 MiB VRAM)."
    echo "        Tight VRAM causes Ghostty/browser freezes on resize, NOT slowdowns."
    echo "================================================================================"
}

print_help() {
    print_guide
    echo ""
    echo "Usage: ai-local [COMMAND|PROFILE] [OPTIONS]"
    echo ""
    echo "Launch Options (start, restart, mode, toggle, or direct profile):"
    echo "  --ctx SIZE                  Override context (64k, 96k, 128k, 256k, or tokens >= 1024)"
    echo "  --vision / --no-vision      Enable/disable image & video (auto-tunes Muse KV/resolution)"
    echo "  --uncensored                Muse only: attach OpenUncensored LoRA (7.5 MB, no extra VRAM)"
    echo "  --desktop, --safe-vram      Qwen4/Swift MoE: --expert-cache-mib ${DESKTOP_EXPERT_CACHE_MIB} (~1-2 GiB free)"
    echo "  --expert-cache-mib N|auto   Qwen4/Swift MoE GPU expert cache (alias: --cache; default: auto)"
    echo "  Env: AI_LOCAL_EXPERT_CACHE_MIB (default: auto; cold start/restart/mode; CLI overrides)"
    echo ""
    echo "Core Profiles:"
    echo "  fast / fast-xhigh           Qwen4 UD-Q4_K_M · 128k + vision (~127-141 / ~87-94 tok/s)"
    echo "  fast-256 / fast-256-xhigh   Qwen4 UD-Q4_K_M · 256k + vision (~86-127 tok/s)"
    echo "  smart / muse                Muse 1.5 IQ3_XXS · 64k sk4v4 · max quality (15 GiB, ~39-42 tok/s)"
    echo "  smart-browser / muse2       Muse 1.5 IQ2_S · 128k sk4v4 + full vision (16 GiB, ~42-46 tok/s)"
    echo "  smart-browser-256           Muse 1.5 IQ2_S · 256k sk2v2 + vision mm=1024 (browser OK)"
    echo "  turbo / turbo-xhigh         Swift IQ4_XS · 128k + vision (~153-168 / ~95-103 tok/s)"
    echo ""
    echo "More / Legacy Aliases:"
    echo "  smart-96 / smart-128        Muse IQ3_XXS · 96k (sk4v4) / 128k (sk4v2)"
    echo "  smart-xhigh                 Alias for fast-xhigh (Qwen4 xhigh 128k)"
    echo "  ninfer-qwen4-64[-xhigh], swift-64[-xhigh], uncensored[-64][-xhigh]"
    echo "  flash-coder / flash-coder-128 (optional PolyStrata reinstall)"
    echo ""
    echo "Commands:"
    echo "  guide / profiles            Show the scenario cheat-sheet above"
    echo "  status                      Show health, context, expert cache, VRAM, RAM and mode"
    echo "  start [mode] [OPTIONS]      Start server (default: last mode, else default_mode)"
    echo "  stop | restart [OPTIONS]    Stop or restart daemon"
    echo "  mode [mode|toggle] [OPTS]   Switch mode or cycle profiles"
    echo "  toggle [OPTIONS]            Cycle: fast -> fast-xhigh -> smart -> smart-browser"
    echo "  setup-ninfer-qwen4          Download Qwen4 UD-Q4_K_M + Q8_0 ngram table"
    echo "  setup-ninfer-muse           Download Muse 1.5 IQ3_XXS (15.13 GiB)"
    echo "  setup-ninfer-muse-iq2s      Download Muse 1.5 IQ2_S (14.37 GiB)"
    echo "  setup-ninfer-swift          Download Swift IQ4_XS + Q8_0 ngram table"
    echo "  setup-ninfer-qwen4-uncensored Download Qwen4 Uncensored DealignAI Q4_K_M (v4)"
    echo "  setup-flash-coder [Q] [CTX] Reinstall PolyStrata + Flash-Next Coder (default: IQ1_M, 65536)"
    echo "  update [--check] [target]   Update installed engines (skips PolyStrata if absent)"
    echo "  log                         Tail active server log"
}

main() {
    local cmd="${1:-status}"
    case "$cmd" in
        start)
            shift
            parse_launch_flags "$@"
            if (( ${#POSITIONAL_ARGS[@]} > 1 )); then
                echo "❌ Too many arguments for 'start': ${POSITIONAL_ARGS[*]}" >&2
                echo "Usage: ai-local start [mode] [--ctx SIZE] [--vision|--no-vision] [--uncensored] [--desktop|--expert-cache-mib N|auto]" >&2
                exit 1
            fi
            cmd_start "${POSITIONAL_ARGS[0]:-}"
            ;;
        stop)
            stop_server
            ;;
        restart)
            shift
            parse_launch_flags "$@"
            if (( ${#POSITIONAL_ARGS[@]} > 0 )); then
                echo "❌ Unexpected arguments for 'restart': ${POSITIONAL_ARGS[*]}" >&2
                echo "Usage: ai-local restart [--ctx SIZE] [--vision|--no-vision] [--uncensored] [--desktop|--expert-cache-mib N|auto]" >&2
                exit 1
            fi
            stop_server
            cmd_start ""
            ;;
        mode)
            shift
            parse_launch_flags "$@"
            if (( ${#POSITIONAL_ARGS[@]} > 1 )); then
                echo "❌ Too many arguments for 'mode': ${POSITIONAL_ARGS[*]}" >&2
                echo "Usage: ai-local mode [mode|toggle] [--ctx SIZE] [--vision|--no-vision] [--uncensored] [--desktop|--expert-cache-mib N|auto]" >&2
                exit 1
            fi
            cmd_mode "${POSITIONAL_ARGS[0]:-}"
            ;;
        toggle)
            shift
            parse_launch_flags "$@"
            if (( ${#POSITIONAL_ARGS[@]} > 0 )); then
                echo "❌ Unexpected arguments for 'toggle': ${POSITIONAL_ARGS[*]}" >&2
                echo "Usage: ai-local toggle [--ctx SIZE] [--vision|--no-vision] [--uncensored] [--desktop|--expert-cache-mib N|auto]" >&2
                exit 1
            fi
            cmd_mode "toggle"
            ;;
        setup-flash-coder|install-flash-coder)
            shift
            setup_polystrata "coder" "$POLY_DEFAULT_QUANT_CODER" "$@"
            ;;
        setup-ninfer-qwen4|install-ninfer-qwen4)
            setup_ninfer "qwen4"
            ;;
        setup-ninfer-muse|install-ninfer-muse)
            setup_ninfer "muse"
            ;;
        setup-ninfer-muse-iq2s|install-ninfer-muse-iq2s|setup-ninfer-smart-browser)
            setup_ninfer "muse-iq2s"
            ;;
        setup-ninfer-swift|install-ninfer-swift)
            setup_ninfer "swift"
            ;;
        setup-ninfer-qwen4-uncensored|install-ninfer-qwen4-uncensored)
            setup_ninfer "qwen4-uncensored"
            ;;
        update)
            shift
            cmd_update "$@"
            ;;
        status)
            show_status
            ;;
        log|logs)
            tail_log
            ;;
        guide|profiles|list)
            print_guide
            ;;
        -h|--help|help)
            print_help
            ;;
        *)
            parse_launch_flags "$@"
            if (( ${#POSITIONAL_ARGS[@]} != 1 )); then
                echo "❌ Expected a single profile or command, got: ${POSITIONAL_ARGS[*]:-(none)}" >&2
                echo "Run 'ai-local --help' for usage." >&2
                exit 1
            fi
            if [[ "$(get_profile_params "${POSITIONAL_ARGS[0]}")" != "unknown" ]]; then
                apply_mode "${POSITIONAL_ARGS[0]}"
            else
                echo "❌ Unknown command: ${POSITIONAL_ARGS[0]}" >&2
                echo "Run 'ai-local --help' for usage." >&2
                exit 1
            fi
            ;;
    esac
}

main "$@"
