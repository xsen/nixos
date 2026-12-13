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

mkdir -p "$DATA_DIR" "$STATE_DIR"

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
    if [[ "$norm_mode" == *-xhigh ]]; then
        thinking_level="xhigh"
    fi

    local models_filter='
      (if ($active_id | startswith("qwen4")) then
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
                  "input": ["text"],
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
        --arg baseURL "http://$HOST:$PORT/v1"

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
    local base_args="--expert-residency host --expert-host-mib 20480 --host-cache-mib 1024 --kv-dtype rk4v4"
    local xhigh_args="--default-reasoning-effort xhigh --default-thinking-budget 6144 --post-thinking --reasoning-loop conclude"
    local m_repo m_file extra="$base_args"

    case "$name" in
        qwen4|qwen4-xhigh)
            m_repo="WaveCut/Qwen4-35B-A3B-UD-Q4_K_M-NInfer-v3"
            m_file="Qwen4-35B-A3B-UD-Q4_K_M-ninfer-v3.ninfer"
            ;;
        qwen4-uncensored|qwen4-uncensored-xhigh)
            m_repo="WaveCut/Qwen4-35B-A3B-NVFP4-Abliterated-NInfer-v3"
            m_file="Qwen4-35B-A3B-NVFP4-Abliterated-ninfer-v3.ninfer"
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
        qwen4-uncensored|qwen4-uncensored-xhigh) echo "setup-ninfer-qwen4-uncensored" ;;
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
            echo "ninfer:qwen4|qwen4-35b-a3b|131072|Qwen4 35B-A3B UD-Q4_K_M 128k (NInfer)|MoE 35B-A3B Host + rk4v4 128k · ~105.5-113.9 tok/s (0% drop)|ninfer-qwen4"
            ;;
        ninfer-qwen4-xhigh|qwen4-xhigh|qwen4-128-xhigh|fast-xhigh)
            echo "ninfer:qwen4-xhigh|qwen4-35b-a3b-xhigh|131072|Qwen4 35B-A3B xhigh 128k (NInfer)|MoE 35B-A3B Host + rk4v4 + xhigh(6k) + post-thinking|ninfer-qwen4-xhigh"
            ;;
        ninfer-qwen4-64|qwen4-64)
            echo "ninfer:qwen4|qwen4-35b-a3b|65536|Qwen4 35B-A3B UD-Q4_K_M 64k (NInfer)|MoE 35B-A3B Host + rk4v4 64k · Lighter RAM|ninfer-qwen4-64"
            ;;
        ninfer-qwen4-64-xhigh|qwen4-64-xhigh)
            echo "ninfer:qwen4-xhigh|qwen4-35b-a3b-xhigh|65536|Qwen4 35B-A3B xhigh 64k (NInfer)|MoE 35B-A3B Host + rk4v4 + xhigh(6k) + post-thinking 64k|ninfer-qwen4-64-xhigh"
            ;;
        ninfer-qwen4-256|qwen4-256)
            echo "ninfer:qwen4|qwen4-35b-a3b|262144|Qwen4 35B-A3B UD-Q4_K_M 256k (NInfer)|MoE 35B-A3B Host + rk4v4 256k · ~101-130 tok/s (tight RAM)|ninfer-qwen4-256"
            ;;
        ninfer-qwen4-256-xhigh|qwen4-256-xhigh)
            echo "ninfer:qwen4-xhigh|qwen4-35b-a3b-xhigh|262144|Qwen4 35B-A3B xhigh 256k (NInfer)|MoE 35B-A3B Host + rk4v4 + xhigh(6k) + post-thinking 256k|ninfer-qwen4-256-xhigh"
            ;;
        ninfer-qwen4-uncensored|qwen4-uncensored|uncensored)
            echo "ninfer:qwen4-uncensored|qwen4-35b-a3b-nvfp4-abliterated|131072|Qwen4 35B-A3B NVFP4 Abliterated 128k (NInfer)|MoE 35B-A3B NVFP4 Host + rk4v4 128k · ~78-83 tok/s|ninfer-qwen4-uncensored"
            ;;
        ninfer-qwen4-uncensored-xhigh|qwen4-uncensored-xhigh|uncensored-xhigh)
            echo "ninfer:qwen4-uncensored-xhigh|qwen4-35b-a3b-nvfp4-abliterated-xhigh|131072|Qwen4 35B-A3B NVFP4 Abliterated xhigh 128k (NInfer)|MoE 35B-A3B NVFP4 Host + rk4v4 + xhigh(6k) + post-thinking|ninfer-qwen4-uncensored-xhigh"
            ;;
        ninfer-qwen4-uncensored-64|qwen4-uncensored-64|uncensored-64)
            echo "ninfer:qwen4-uncensored|qwen4-35b-a3b-nvfp4-abliterated|65536|Qwen4 35B-A3B NVFP4 Abliterated 64k (NInfer)|MoE 35B-A3B NVFP4 Host + rk4v4 64k · Lighter RAM|ninfer-qwen4-uncensored-64"
            ;;
        ninfer-qwen4-uncensored-64-xhigh|qwen4-uncensored-64-xhigh|uncensored-64-xhigh)
            echo "ninfer:qwen4-uncensored-xhigh|qwen4-35b-a3b-nvfp4-abliterated-xhigh|65536|Qwen4 35B-A3B NVFP4 Abliterated xhigh 64k (NInfer)|MoE 35B-A3B NVFP4 Host + rk4v4 + xhigh(6k) + post-thinking 64k|ninfer-qwen4-uncensored-64-xhigh"
            ;;
        flash-coder|qwen38-coder|flash|coder)
            echo "polystrata:coder|qwen3.8-flash-next-coder|65536|Qwen3.8-Flash-Next Coder 64k (PolyStrata)|Pruned 256-Expert MoE 64k · ~44.5-50.5 tok/s|flash-coder"
            ;;
        flash-coder-128|qwen38-coder-128|flash-128|smart)
            echo "polystrata:coder|qwen3.8-flash-next-coder|131072|Qwen3.8-Flash-Next Coder 128k (PolyStrata)|Pruned 256-Expert MoE 128k · ~37-41 tok/s|flash-coder-128"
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
        echo "Available modes: fast, fast-xhigh, qwen4-64, qwen4-64-xhigh, qwen4-256, qwen4-256-xhigh, uncensored, uncensored-xhigh, uncensored-64, uncensored-64-xhigh, flash-coder, smart"
        exit 1
    fi

    local engine model_id ctx_size title desc norm_mode
    IFS='|' read -r engine model_id ctx_size title desc norm_mode <<< "$params"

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
    else
        local ninfer_profile="${engine#ninfer:}"
        start_ninfer_server "$ninfer_profile" "$model_id" "$ctx_size"
    fi

    echo "$norm_mode" > "$CURRENT_MODE_FILE"
    update_opencode_config "$model_id" "$ctx_size" "$title"
    update_pi_config "$model_id" "$ctx_size" "$title" "$norm_mode"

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
                ninfer-qwen4|ninfer-qwen4-64|ninfer-qwen4-256)
                    apply_mode "ninfer-qwen4-xhigh"
                    ;;
                ninfer-qwen4-xhigh|ninfer-qwen4-64-xhigh|ninfer-qwen4-256-xhigh)
                    apply_mode "flash-coder"
                    ;;
                flash-coder)
                    apply_mode "flash-coder-128"
                    ;;
                *)
                    apply_mode "ninfer-qwen4"
                    ;;
            esac
            ;;
        "")
            echo "Usage: ai-local mode [fast|fast-xhigh|qwen4-64|qwen4-64-xhigh|qwen4-256|qwen4-256-xhigh|uncensored|uncensored-xhigh|uncensored-64|uncensored-64-xhigh|flash-coder|smart|toggle]"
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
    echo "💡 Quick Switch:     ai-local fast | fast-xhigh | qwen4-256 | uncensored | flash-coder | smart"
    echo "============================================================"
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
        setup-flash-coder|install-flash-coder)
            shift
            setup_polystrata "coder" "$POLY_DEFAULT_QUANT_CODER" "$@"
            ;;
        setup-ninfer-qwen4|install-ninfer-qwen4)
            setup_ninfer "qwen4"
            ;;
        setup-ninfer-qwen4-uncensored|install-ninfer-qwen4-uncensored)
            setup_ninfer "qwen4-uncensored"
            ;;
        status)
            show_status
            ;;
        log|logs)
            tail_log
            ;;
        -h|--help|help)
            echo "Local AI CLI & Daemon Controller (Qwen4-35B-A3B + Qwen3.8-Flash-Next Coder)"
            echo "Usage: ai-local [COMMAND] [ARGS]"
            echo ""
            echo "Profiles:"
            echo "  fast / ninfer-qwen4         Qwen4 35B-A3B UD-Q4_K_M · 128k (NInfer, ~105.5-113.9 tok/s)"
            echo "  fast-xhigh / qwen4-xhigh    Qwen4 35B-A3B UD-Q4_K_M · 128k (xhigh + budget 6k + post-thinking)"
            echo "  ninfer-qwen4-64             Qwen4 35B-A3B UD-Q4_K_M · 64k (lighter RAM)"
            echo "  ninfer-qwen4-64-xhigh       Qwen4 35B-A3B UD-Q4_K_M · 64k (xhigh + budget 6k + lighter RAM)"
            echo "  qwen4-256 / ninfer-qwen4-256 Qwen4 35B-A3B UD-Q4_K_M · 256k (~101-130 tok/s, tight RAM)"
            echo "  qwen4-256-xhigh             Qwen4 35B-A3B UD-Q4_K_M · 256k (xhigh + budget 6k)"
            echo "  uncensored                  Qwen4 35B-A3B NVFP4 Abliterated · 128k (NInfer, ~78-83 tok/s)"
            echo "  uncensored-xhigh            Qwen4 35B-A3B NVFP4 Abliterated · 128k (xhigh + budget 6k + post-thinking)"
            echo "  uncensored-64               Qwen4 35B-A3B NVFP4 Abliterated · 64k (lighter RAM)"
            echo "  uncensored-64-xhigh         Qwen4 35B-A3B NVFP4 Abliterated · 64k (xhigh + budget 6k + lighter RAM)"
            echo "  flash-coder                 Qwen3.8-Flash-Next Coder · 64k (PolyStrata, ~44.5-50.5 tok/s)"
            echo "  smart / flash-coder-128     Qwen3.8-Flash-Next Coder · 128k (PolyStrata, ~37-41 tok/s)"
            echo ""
            echo "Commands:"
            echo "  status                      Show server health, context, VRAM, RAM and active mode"
            echo "  start [mode]                Start local AI server (default: last mode, else default_mode)"
            echo "  stop                        Stop local AI server daemon"
            echo "  restart                     Restart local AI server daemon"
            echo "  mode [mode|toggle]          Switch mode or toggle across active profiles"
            echo "  toggle                      Cycle: ninfer-qwen4 -> ninfer-qwen4-xhigh -> flash-coder -> flash-coder-128"
            echo "  setup-ninfer-qwen4          Download Qwen4-35B-A3B UD-Q4_K_M + Q8_0 ngram table"
            echo "  setup-ninfer-qwen4-uncensored Download Qwen4 NVFP4 Abliterated + Q8_0 ngram table"
            echo "  setup-flash-coder [Q] [CTX] Install PolyStrata + Qwen3.8-Flash-Next Coder (default: IQ1_M, 65536)"
            echo "  log                         Tail active server log in real time"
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
