#!/usr/bin/env bash
set -euo pipefail

# DBHub Project-Aware Launcher
# Automatically connects DBHub MCP server to the active project's database.

PROJECT_ROOT="${PWD:-$(pwd)}"
DBHUB_VERSION="1.4.0"

run_dbhub() {
  exec npx -y --package "@bytebase/dbhub@${DBHUB_VERSION}" --package pg --package mysql2 dbhub \
    --transport stdio \
    "$@"
}

# 1. Check for project-level config file:
# Priorities:
# - ./dbhub.toml
# - ./.dbhub.toml
# - ./.agents/dbhub.toml
# - ./.agent/dbhub.toml
CONFIG_FILE=""
if [ -f "${PROJECT_ROOT}/dbhub.toml" ]; then
  CONFIG_FILE="${PROJECT_ROOT}/dbhub.toml"
elif [ -f "${PROJECT_ROOT}/.dbhub.toml" ]; then
  CONFIG_FILE="${PROJECT_ROOT}/.dbhub.toml"
elif [ -f "${PROJECT_ROOT}/.agents/dbhub.toml" ]; then
  CONFIG_FILE="${PROJECT_ROOT}/.agents/dbhub.toml"
elif [ -f "${PROJECT_ROOT}/.agent/dbhub.toml" ]; then
  CONFIG_FILE="${PROJECT_ROOT}/.agent/dbhub.toml"
fi

if [ -n "$CONFIG_FILE" ]; then
  run_dbhub --config "$CONFIG_FILE" "$@"
fi

# 2. Check environment variables or .env file in project:
DSN="${DSN:-${DATABASE_URL:-}}"
if [ -z "$DSN" ] && [ -f "${PROJECT_ROOT}/.env" ]; then
  ENV_DSN=$(grep -E '^[[:space:]]*(export[[:space:]]+)?(DSN|DATABASE_URL)=' "${PROJECT_ROOT}/.env" \
    | head -n 1 | cut -d '=' -f2- | tr -d '\r"' | tr -d "'" || true)
  if [ -n "$ENV_DSN" ]; then
    # Expand relative sqlite paths to absolute (required by node:sqlite)
    if [[ "$ENV_DSN" =~ ^sqlite:(//)?\./(.+)$ ]]; then
      REL_PATH="${BASH_REMATCH[2]}"
      DSN="sqlite://${PROJECT_ROOT}/${REL_PATH}"
    elif [[ "$ENV_DSN" =~ ^sqlite://[^/] ]]; then
      DSN="sqlite://${PROJECT_ROOT}/${ENV_DSN#sqlite://}"
    elif [[ "$ENV_DSN" =~ ^sqlite:///(.+) ]] && [ -f "${PROJECT_ROOT}/${BASH_REMATCH[1]}" ]; then
      DSN="sqlite://${PROJECT_ROOT}/${BASH_REMATCH[1]}"
    else
      DSN="$ENV_DSN"
    fi
  fi
fi

# 3. Auto-detect SQLite database files in project (skip if in HOME or root directories):
if [ -z "$DSN" ] && [ "$PROJECT_ROOT" != "$HOME" ] && [ "$PROJECT_ROOT" != "/" ] && [ "$PROJECT_ROOT" != "/root" ]; then
  DB_FILE=$(find "$PROJECT_ROOT" -maxdepth 3 \
    -type d \( -name .git -o -name node_modules -o -name vendor -o -name .direnv -o -name target -o -name dist -o -name build -o -name .cache -o -name .venv -o -name venv -o -name __pycache__ \) -prune -o \
    -type f \( -name "*.sqlite" -o -name "*.sqlite3" -o -name "*.db" \) ! -name "*-shm" ! -name "*-wal" -print 2>/dev/null | sort | head -n 1 || true)

  if [ -n "$DB_FILE" ] && [ -f "$DB_FILE" ]; then
    DSN="sqlite://${DB_FILE}"
  fi
fi

# 4. Fallback when project has no database:
if [ -z "$DSN" ]; then
  DEFAULT_DB="${HOME}/.local/share/dbhub/default.db"
  if [ -f "$DEFAULT_DB" ]; then
    DSN="sqlite://${DEFAULT_DB}"
  else
    DSN="sqlite:///:memory:"
  fi
fi

run_dbhub --dsn "$DSN" "$@"
