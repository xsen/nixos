#!/usr/bin/env bash
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"

AI_LOCAL_BIN="${AI_LOCAL_BIN:-$(command -v ai-local || echo "$HOME/.local/bin/ai-local")}"
PI_AGENTS_FILE="${PI_AGENTS_FILE:-$HOME/.pi/agent/AGENTS.md}"
STATE_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/local-ai"
HOST="127.0.0.1"
PORT="18080"

PROFILES_CSV="fast,smart"
TASK_ARG=".agent/TASK.md"
VERIFY_CMD=""
TIMEOUT_SEC="1800"
VERIFY_TIMEOUT_SEC="300"
OUT_DIR_ARG=".agent/ab"
KEEP_WORKTREES=0
RESTORE_SERVER=1

usage() {
    cat <<'EOF'
Usage:
  ai-ab [OPTIONS]
  ai-ab apply <profile> [out_dir]
  ai-ab clean [out_dir]

Run an automated A/B benchmark of local-coder profiles (via pi) on isolated
temporary git worktrees against the current repository state and task spec.

Options:
  -p, --profiles LIST   Comma-separated ai-local profiles (default: fast,smart)
  -t, --task PATH       Task file inside repo root (default: .agent/TASK.md)
  -v, --verify CMD      Independent verification command run in each worktree
  -T, --timeout SEC     Per-profile timeout for pi in seconds (default: 1800)
  -o, --out-dir DIR     Directory for summary and patches (default: .agent/ab)
      --keep-worktrees  Preserve temporary worktrees under /tmp for inspection
      --no-restore      Leave the last server state instead of restoring prior state
  -h, --help            Show this help message
EOF
}

sanitize_name() {
    printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'
}

resolve_abs_path() {
    local base="$1"
    local raw="$2"
    local combined
    if [[ "$raw" = /* ]]; then
        combined="$raw"
    else
        combined="$base/$raw"
    fi
    realpath -m "$combined"
}

require_opt_arg() {
    local opt="$1"
    local argc="$2"
    local val="${3:-}"
    if [[ "$argc" -lt 2 || -z "$val" ]]; then
        echo "Error: option '$opt' requires a non-empty argument." >&2
        exit 1
    fi
}

is_reserved_ai_local_cmd() {
    case "$1" in
        start|stop|restart|mode|toggle|status|log|logs|help|-*|setup-*|install-*)
            return 0
            ;;
        *)
            return 1
            ;;
    esac
}

cmd_apply() {
    local profile="${1:-}"
    local out_arg="${2:-$OUT_DIR_ARG}"
    if [[ -z "$profile" ]]; then
        echo "Error: profile name is required for 'apply'." >&2
        exit 1
    fi
    local repo_root out_dir patch
    repo_root=$(realpath -e "$(git rev-parse --show-toplevel)")
    out_dir=$(resolve_abs_path "$repo_root" "$out_arg")
    patch="$out_dir/diff-$(sanitize_name "$profile").patch"
    if [[ ! -f "$patch" ]]; then
        echo "Error: patch not found: $patch" >&2
        exit 1
    fi
    if [[ ! -s "$patch" ]]; then
        echo "Warning: patch is empty ($patch), nothing to apply."
        return 0
    fi
    git -C "$repo_root" apply --check "$patch"
    git -C "$repo_root" apply "$patch"
    echo "Applied patch: $patch"
}

cmd_clean() {
    local out_arg="${1:-$OUT_DIR_ARG}"
    local repo_root home_abs out_dir
    repo_root=$(realpath -e "$(git rev-parse --show-toplevel)")
    home_abs=$(realpath -m "$HOME")
    out_dir=$(resolve_abs_path "$repo_root" "$out_arg")

    if [[ -z "$out_dir" || "$out_dir" == "/" || "$out_dir" == "$home_abs" || "$out_dir" == "$repo_root" ]]; then
        echo "Error: refusing unsafe clean target: '$out_dir'" >&2
        exit 1
    fi
    if [[ "$out_dir" != "$repo_root/"* && "$out_dir" != "/tmp/"* ]]; then
        echo "Error: clean target must be inside repository or /tmp: '$out_dir'" >&2
        exit 1
    fi

    rm -rf "$out_dir"
    echo "Removed A/B artifacts: $out_dir"
}

if [[ "${1:-}" == "apply" ]]; then
    shift
    cmd_apply "$@"
    exit 0
elif [[ "${1:-}" == "clean" ]]; then
    shift
    cmd_clean "$@"
    exit 0
fi

while [[ $# -gt 0 ]]; do
    case "$1" in
        -p|--profiles)
            require_opt_arg "$1" "$#" "${2:-}"
            PROFILES_CSV="$2"
            shift 2
            ;;
        -t|--task)
            require_opt_arg "$1" "$#" "${2:-}"
            TASK_ARG="$2"
            shift 2
            ;;
        -v|--verify)
            require_opt_arg "$1" "$#" "${2:-}"
            VERIFY_CMD="$2"
            shift 2
            ;;
        -T|--timeout)
            require_opt_arg "$1" "$#" "${2:-}"
            TIMEOUT_SEC="$2"
            shift 2
            ;;
        -o|--out-dir)
            require_opt_arg "$1" "$#" "${2:-}"
            OUT_DIR_ARG="$2"
            shift 2
            ;;
        --keep-worktrees)
            KEEP_WORKTREES=1
            shift
            ;;
        --no-restore)
            RESTORE_SERVER=0
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Error: unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [[ ! "$TIMEOUT_SEC" =~ ^[0-9]+$ || "$TIMEOUT_SEC" -le 0 ]]; then
    echo "Error: --timeout must be a positive integer (got '$TIMEOUT_SEC')." >&2
    exit 1
fi
if ! command -v git >/dev/null 2>&1; then
    echo "Error: 'git' is required." >&2
    exit 1
fi
if ! command -v pi >/dev/null 2>&1; then
    echo "Error: 'pi' is required." >&2
    exit 1
fi
if [[ ! -x "$AI_LOCAL_BIN" ]]; then
    echo "Error: ai-local binary not found/executable at $AI_LOCAL_BIN" >&2
    exit 1
fi

REPO_ROOT=$(realpath -e "$(git rev-parse --show-toplevel)")
if ! HEAD_SHA=$(git -C "$REPO_ROOT" rev-parse --verify HEAD 2>/dev/null); then
    echo "Error: repository must have at least one commit (HEAD is unborn)." >&2
    exit 1
fi

TASK_ABS=$(resolve_abs_path "$REPO_ROOT" "$TASK_ARG")
if [[ ! -f "$TASK_ABS" ]]; then
    echo "Error: task file not found: $TASK_ABS" >&2
    exit 1
fi
if [[ "$TASK_ABS" != "$REPO_ROOT/"* ]]; then
    echo "Error: --task must point to a file inside repository '$REPO_ROOT' (got '$TASK_ABS')." >&2
    exit 1
fi
TASK_REL="${TASK_ABS#"$REPO_ROOT"/}"

OUT_DIR=$(resolve_abs_path "$REPO_ROOT" "$OUT_DIR_ARG")
if [[ "$OUT_DIR" == "$REPO_ROOT" || "$OUT_DIR" == "/" ]]; then
    echo "Error: unsafe --out-dir: '$OUT_DIR'" >&2
    exit 1
fi
OUT_DIR_IN_REPO=0
OUT_DIR_REL=""
if [[ "$OUT_DIR" == "$REPO_ROOT/"* ]]; then
    OUT_DIR_IN_REPO=1
    OUT_DIR_REL="${OUT_DIR#"$REPO_ROOT"/}"
    OUT_DIR_REL="${OUT_DIR_REL%/}"
fi

IFS=',' read -r -a RAW_PROFILES <<< "$PROFILES_CSV"
declare -a PROFILES=()
declare -A SEEN_SAFE=()
for raw_p in "${RAW_PROFILES[@]}"; do
    p=$(echo "$raw_p" | tr -d '[:space:]')
    [[ -z "$p" ]] && continue
    if is_reserved_ai_local_cmd "$p"; then
        echo "Error: '$p' is a reserved ai-local command, not a model profile." >&2
        exit 1
    fi
    safe=$(sanitize_name "$p")
    if [[ -n "${SEEN_SAFE[$safe]:-}" ]]; then
        echo "Error: duplicate or colliding profile name '$p' (sanitized: '$safe')." >&2
        exit 1
    fi
    SEEN_SAFE[$safe]=1
    PROFILES+=("$p")
done
if [[ "${#PROFILES[@]}" -eq 0 ]]; then
    echo "Error: no valid profiles specified." >&2
    exit 1
fi

mkdir -p "$OUT_DIR"
RUN_TMP=$(mktemp -d "/tmp/ai-ab.XXXXXX")
declare -a CREATED_WTS=()
CLEANED_UP=0

WAS_RUNNING=0
PREV_MODE=""
if curl -fsS --max-time 2 "http://$HOST:$PORT/health" >/dev/null 2>&1; then
    WAS_RUNNING=1
    if [[ -s "$STATE_DIR/current_mode" ]]; then
        PREV_MODE=$(tr -d '[:space:]' < "$STATE_DIR/current_mode" || true)
    fi
fi

cleanup() {
    if [[ "$CLEANED_UP" -eq 1 ]]; then
        return 0
    fi
    CLEANED_UP=1

    local wt
    if [[ "$KEEP_WORKTREES" -eq 0 ]]; then
        for wt in "${CREATED_WTS[@]}"; do
            if [[ -d "$wt" ]]; then
                git -C "$REPO_ROOT" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
            fi
        done
        git -C "$REPO_ROOT" worktree prune >/dev/null 2>&1 || true
        rm -rf "$RUN_TMP"
    else
        rm -f "$RUN_TMP/base-tracked.patch" "$RUN_TMP/untracked.nul" "$RUN_TMP/results.jsonl"
    fi

    if [[ "$RESTORE_SERVER" -eq 1 ]]; then
        if [[ "$WAS_RUNNING" -eq 1 && -n "$PREV_MODE" ]]; then
            "$AI_LOCAL_BIN" start "$PREV_MODE" >/dev/null 2>&1 || true
        elif [[ "$WAS_RUNNING" -eq 0 ]]; then
            "$AI_LOCAL_BIN" stop >/dev/null 2>&1 || true
        fi
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Snapshot uncommitted workspace state (contracts + TASK.md) without touching main repo.
git -C "$REPO_ROOT" diff --binary HEAD > "$RUN_TMP/base-tracked.patch"
git -C "$REPO_ROOT" ls-files -z --others --exclude-standard > "$RUN_TMP/untracked.nul"

declare -a DIFF_EXCLUDES=(
    ":!$TASK_REL"
    ':(exclude)*__pycache__*'
    ':(exclude)*.pyc'
)
if [[ "$OUT_DIR_IN_REPO" -eq 1 && -n "$OUT_DIR_REL" ]]; then
    DIFF_EXCLUDES+=(":!$OUT_DIR_REL")
fi

PI_PROMPT="Read $TASK_REL carefully and implement every item strictly within Scope without modifying contracts. Run the verification command and fix all failures until 100% pass."
declare -a PI_ARGS=(
    --mode text -p --offline --no-session --no-extensions --no-mcp
    --no-skills --no-context-files --no-approve
)
if [[ -f "$PI_AGENTS_FILE" ]]; then
    PI_ARGS+=(--append-system-prompt "$PI_AGENTS_FILE")
fi

SUMMARY_MD="$OUT_DIR/summary.md"
SUMMARY_JSONL="$RUN_TMP/results.jsonl"
: > "$SUMMARY_JSONL"

{
    echo "# Local AI A/B Benchmark"
    echo ""
    echo "- Repo: \`$REPO_ROOT\`"
    echo "- Base commit: \`${HEAD_SHA:0:9}\`"
    echo "- Task: \`$TASK_REL\`"
    if [[ -n "$VERIFY_CMD" ]]; then
        echo "- Independent verify: \`$VERIFY_CMD\`"
    fi
    echo ""
    echo "| Profile | pi exit | Verify | Wall (s) | Files | +Lines / -Lines | Patch |"
    echo "| :--- | :---: | :---: | ---: | ---: | :---: | :--- |"
} > "$SUMMARY_MD"

hydrate_worktree() {
    local wt="$1"
    if [[ -s "$RUN_TMP/base-tracked.patch" ]]; then
        git -C "$wt" apply --whitespace=nowarn --allow-empty "$RUN_TMP/base-tracked.patch"
    fi

    while IFS= read -r -d '' rel; do
        [[ -z "$rel" ]] && continue
        if [[ "$OUT_DIR_IN_REPO" -eq 1 && -n "$OUT_DIR_REL" ]]; then
            if [[ "$rel" == "$OUT_DIR_REL" || "$rel" == "$OUT_DIR_REL/"* ]]; then
                continue
            fi
        fi
        mkdir -p "$wt/$(dirname "$rel")"
        cp -a "$REPO_ROOT/$rel" "$wt/$rel"
    done < "$RUN_TMP/untracked.nul"

    local dep
    for dep in node_modules .venv venv vendor; do
        if [[ -e "$REPO_ROOT/$dep" && ! -e "$wt/$dep" ]] && git -C "$REPO_ROOT" check-ignore -q "$dep" 2>/dev/null; then
            ln -s "$REPO_ROOT/$dep" "$wt/$dep"
        fi
    done
}

for profile in "${PROFILES[@]}"; do
    safe=$(sanitize_name "$profile")
    wt="$RUN_TMP/wt-$safe"
    CREATED_WTS+=("$wt")

    echo "============================================================"
    echo "🧪 Running profile: $profile"
    echo "============================================================"

    git -C "$REPO_ROOT" worktree add --quiet --detach "$wt" "$HEAD_SHA"
    hydrate_worktree "$wt"

    git -C "$wt" add -A
    git -C "$wt" -c user.name=ai-ab -c user.email=ai-ab@local commit -q --allow-empty -m "ai-ab baseline"
    base_wt_sha=$(git -C "$wt" rev-parse HEAD)

    pi_log="$OUT_DIR/pi-${safe}.log"
    verify_log="$OUT_DIR/verify-${safe}.log"
    patch_file="$OUT_DIR/diff-${safe}.patch"
    stat_file="$OUT_DIR/stat-${safe}.txt"

    pi_rc="N/A"
    verify_rc="-"
    wall_s=0
    files_changed=0
    ins=0
    del=0

    if "$AI_LOCAL_BIN" "$profile" > "$OUT_DIR/server-${safe}.log" 2>&1; then
        t0=$(date +%s)
        set +e
        (
            cd "$wt"
            timeout "$TIMEOUT_SEC" pi "${PI_ARGS[@]}" "$PI_PROMPT"
        ) > "$pi_log" 2>&1
        pi_rc=$?
        set -e
        t1=$(date +%s)
        wall_s=$((t1 - t0))

        git -C "$wt" add -N . >/dev/null 2>&1 || true
        git -C "$wt" diff --binary "$base_wt_sha" -- . "${DIFF_EXCLUDES[@]}" > "$patch_file"
        git -C "$wt" diff --stat "$base_wt_sha" -- . "${DIFF_EXCLUDES[@]}" > "$stat_file"
        read -r files_changed ins del <<< "$(
            git -C "$wt" diff --numstat "$base_wt_sha" -- . "${DIFF_EXCLUDES[@]}" \
            | awk '{f+=1; if ($1 ~ /^[0-9]+$/) i+=$1; if ($2 ~ /^[0-9]+$/) d+=$2} END {printf "%d %d %d", f+0, i+0, d+0}'
        )"

        if [[ -n "$VERIFY_CMD" ]]; then
            set +e
            (
                cd "$wt"
                timeout "$VERIFY_TIMEOUT_SEC" bash -c "$VERIFY_CMD"
            ) > "$verify_log" 2>&1
            verify_rc=$?
            set -e
        fi
    else
        pi_rc="switch_err"
        echo "Failed to switch ai-local to '$profile'. See server-${safe}.log" > "$pi_log"
        : > "$patch_file"
        : > "$stat_file"
    fi

    verify_badge="$verify_rc"
    if [[ "$verify_rc" == "0" ]]; then
        verify_badge="PASS (0)"
    elif [[ "$verify_rc" != "-" ]]; then
        verify_badge="FAIL ($verify_rc)"
    fi

    if [[ "$OUT_DIR_IN_REPO" -eq 1 && -n "$OUT_DIR_REL" ]]; then
        patch_disp="$OUT_DIR_REL/diff-${safe}.patch"
    else
        patch_disp="$patch_file"
    fi
    printf "| \`%s\` | %s | %s | %ss | %s | +%s / -%s | \`%s\` |\n" \
        "$profile" "$pi_rc" "$verify_badge" "$wall_s" "$files_changed" "$ins" "$del" "$patch_disp" >> "$SUMMARY_MD"

    if command -v jq >/dev/null 2>&1; then
        jq -cn \
            --arg profile "$profile" \
            --arg pi_rc "$pi_rc" \
            --arg verify_rc "$verify_rc" \
            --argjson wall_s "$wall_s" \
            --argjson files "$files_changed" \
            --argjson ins "$ins" \
            --argjson del "$del" \
            --arg patch "$patch_disp" \
            '{profile:$profile, pi_exit:$pi_rc, verify_exit:$verify_rc, wall_s:$wall_s, files:$files, insertions:$ins, deletions:$del, patch:$patch}' \
            >> "$SUMMARY_JSONL"
    fi

    if [[ "$KEEP_WORKTREES" -eq 0 ]]; then
        git -C "$REPO_ROOT" worktree remove --force "$wt" >/dev/null 2>&1 || rm -rf "$wt"
    else
        echo "Kept worktree: $wt"
    fi
done

if command -v jq >/dev/null 2>&1 && [[ -s "$SUMMARY_JSONL" ]]; then
    jq -s '.' "$SUMMARY_JSONL" > "$OUT_DIR/summary.json"
fi

{
    echo ""
    echo "## Next Steps"
    if [[ "$OUT_DIR_IN_REPO" -eq 1 && -n "$OUT_DIR_REL" ]]; then
        echo "- Inspect diffs: \`$OUT_DIR_REL/diff-<profile>.patch\`"
        echo "- Apply winner: \`ai-ab apply <profile>\`"
        echo "- Clean artifacts: \`ai-ab clean\`"
    else
        echo "- Inspect diffs: \`$OUT_DIR/diff-<profile>.patch\`"
        echo "- Apply winner: \`ai-ab apply <profile> \"$OUT_DIR\"\`"
        echo "- Clean artifacts: \`ai-ab clean \"$OUT_DIR\"\`"
    fi
} >> "$SUMMARY_MD"

echo ""
cat "$SUMMARY_MD"
