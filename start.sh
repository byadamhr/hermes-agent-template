#!/bin/bash
set -e

# ─── Graceful PostgreSQL shutdown on SIGTERM/SIGINT ─────────────────────────
# Railway sends SIGTERM on deploy/restart. Without this, PostgreSQL doesn't
# shut down cleanly and forces WAL recovery on next boot (grows pg_wal/).
# Note: PG_BIN/HONCHO_PGDATA defined below, so the trap references them at
# execution time (not definition time), which is fine.

# /app/patch_websocket_config.sh  # DISABLED: corrupts hermes_state.py on boot

# ─── PostgreSQL (Honcho backend) ────────────────────────────────────────────
# Honcho requires PostgreSQL + pgvector. Data lives on /data/honcho-db/
# so it survives container rebuilds. On first boot, we initialize the
# cluster; on subsequent boots, we just start the existing one.
HONCHO_PGDATA="/data/honcho-db"
HONCHO_DB_USER="honcho"
HONCHO_DB_PASS="honcho"
HONCHO_DB_NAME="honcho"
PG_BIN="/usr/lib/postgresql/15/bin"
export PGDATA="$HONCHO_PGDATA"

if [ ! -f "$HONCHO_PGDATA/PG_VERSION" ]; then
  echo "=== Initializing PostgreSQL for Honcho ==="
  mkdir -p "$HONCHO_PGDATA"
  chown postgres:postgres "$HONCHO_PGDATA"
  su - postgres -c "$PG_BIN/initdb -D '$HONCHO_PGDATA' --auth=trust --encoding=UTF8 --locale=C"
  # Allow local connections without password (trust auth)
  echo "local all all trust" > "$HONCHO_PGDATA/pg_hba.conf"
  echo "host all all 127.0.0.1/32 trust" >> "$HONCHO_PGDATA/pg_hba.conf"
  echo "host all all ::1/128 trust" >> "$HONCHO_PGDATA/pg_hba.conf"
fi

# Start PostgreSQL (always, even if already running from a previous boot)
if ! su - postgres -c "$PG_BIN/pg_isready" >/dev/null 2>&1; then
  echo "=== Starting PostgreSQL ==="
  su - postgres -c "$PG_BIN/pg_ctl -D '$HONCHO_PGDATA' -l '$HONCHO_PGDATA/pg.log' start -w"
  for i in $(seq 1 30); do
    if su - postgres -c "$PG_BIN/pg_isready" >/dev/null 2>&1; then
      echo "=== PostgreSQL ready ==="
      break
    fi
    sleep 1
  done
fi

# Create Honcho database and user if they don't exist
su - postgres -c "$PG_BIN/psql -tc \"SELECT 1 FROM pg_roles WHERE rolname='$HONCHO_DB_USER'\"" | grep -q 1 || \
  su - postgres -c "$PG_BIN/psql -c \"CREATE USER $HONCHO_DB_USER WITH PASSWORD '$HONCHO_DB_PASS';\""
su - postgres -c "$PG_BIN/psql -tc \"SELECT 1 FROM pg_database WHERE datname='$HONCHO_DB_NAME'\"" | grep -q 1 || \
  su - postgres -c "$PG_BIN/psql -c \"CREATE DATABASE $HONCHO_DB_NAME OWNER $HONCHO_DB_USER ENCODING 'UTF8' LC_COLLATE='C' LC_CTYPE='C' TEMPLATE=template0;\""
# Enable pgvector extension
su - postgres -c "$PG_BIN/psql -d $HONCHO_DB_NAME -c 'CREATE EXTENSION IF NOT EXISTS vector;'" 2>/dev/null || true

# ─── Honcho configuration ──────────────────────────────────────────────────
HONCHO_CONFIG="/data/.hermes/honcho.json"
if [ ! -f "$HONCHO_CONFIG" ]; then
  echo "=== Creating default Honcho config ==="
  cat > "$HONCHO_CONFIG" <<'HONCHO_EOF'
{
  "apiKey": "",
  "baseUrl": "http://127.0.0.1:8000",
  "workspace": "hermes",
  "peerName": "user",
  "enabled": false,
  "recallMode": "hybrid",
  "contextCadence": 5,
  "dialecticCadence": 3,
  "dialecticDepth": 1,
  "dialecticReasoningLevel": "low",
  "dialecticMaxChars": 600,
  "writeFrequency": "async",
  "saveMessages": true,
  "sessionStrategy": "per-directory",
  "hosts": {
    "hermes": {
      "aiPeer": "hermes",
      "recallMode": "hybrid"
    }
  }
}
HONCHO_EOF
fi

# ─── Honcho server environment ─────────────────────────────────────────────
export DB_CONNECTION_URI="postgresql+psycopg://$HONCHO_DB_USER:$HONCHO_DB_PASS@localhost:5432/$HONCHO_DB_NAME?options=-c%20client_encoding%3DUTF8"
export DB_POOL_SIZE=3
export DB_MAX_OVERFLOW=6
# export DB_POOL_CLASS=null  # NullPool disables connection reuse — use default QueuePool
export WEB_CONCURRENCY=1
export HONCHO_BASE_URL="http://127.0.0.1:8000"

# ─── jemalloc memory optimizer ──────────────────────────────────────────────
# Library on /data/lib/ survives container rebuilds. Config on /data/.hermes/.
# +76% allocation speed, zero fragmentation on API workloads.
# If missing (first boot), install via apt and copy to persistent storage.
if [ ! -f /data/lib/libjemalloc.so.2 ]; then
  echo "=== Installing jemalloc ==="
  apt-get update -qq && apt-get install -y -qq libjemalloc2 2>/dev/null || true
  mkdir -p /data/lib
  cp /usr/lib/x86_64-linux-gnu/libjemalloc.so.2 /data/lib/ 2>/dev/null || true
fi
# Symlink so both LD_PRELOAD paths work
if [ -f /data/lib/libjemalloc.so.2 ] && [ ! -f /usr/lib/x86_64-linux-gnu/libjemalloc.so.2 ]; then
  ln -sf /data/lib/libjemalloc.so.2 /usr/lib/x86_64-linux-gnu/libjemalloc.so.2 2>/dev/null || true
fi
# Source config (can be changed without git push)
if [ -f /data/.hermes/jemalloc.env ]; then
  source /data/.hermes/jemalloc.env
  echo "=== jemalloc loaded: tcache_max=$(echo $MALLOC_CONF | grep -oP 'tcache_max:\K[0-9]+') ==="
fi

# LLM keys for Honcho's background processing (deriver, summary, dialectic)
# Reads OpenRouter key from auth.json credential pool (label: "honcho")
echo "=== DEBUG: auth.json exists: $([ -f /data/.hermes/auth.json ] && echo 'yes' || echo 'no') ==="

OR_KEY=$(python3 -c "
import json
try:
    with open('/data/.hermes/auth.json') as f:
        data = json.load(f)
    for c in data.get('credential_pool', {}).get('openrouter', []):
        if c.get('label') == 'honcho':
            print(c.get('access_token', ''))
            break
except Exception:
    pass
" 2>/dev/null)

# Fallback: if the credential pool read fails or comes up empty, try the
# OPENROUTER_API_KEY env var directly (e.g. set manually on Railway).
if [ -z "$OR_KEY" ] && [ -n "$OPENROUTER_API_KEY" ]; then
  OR_KEY="$OPENROUTER_API_KEY"
fi

if [ -n "$OR_KEY" ]; then
  OR_KEY_FOUND=true
else
  OR_KEY_FOUND=false
fi
echo "=== OpenRouter key status: found=${OR_KEY_FOUND:-false} ==="

if [ -n "$OR_KEY" ]; then
  # Global LLM key (used as fallback)
  export LLM_OPENAI_API_KEY="$OR_KEY"

  OR_BASE="https://openrouter.ai/api/v1"
  MIMO_MODEL="xiaomi/mimo-v2.5"

  # Deriver: builds representations and conclusions from messages
  export DERIVER_MODEL_CONFIG__TRANSPORT="openai"
  export DERIVER_MODEL_CONFIG__MODEL="$MIMO_MODEL"
  export DERIVER_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"

  # Embedding: vector search (needs embedding model, not MiMo)
  export EMBEDDING_MODEL_CONFIG__TRANSPORT="openai"
  export EMBEDDING_MODEL_CONFIG__MODEL="text-embedding-3-small"
  export EMBEDDING_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"

  # Dialectic reasoning levels: all use MiMo v2.5
  for LEVEL in minimal low medium high max; do
    export DIALECTIC_LEVELS__${LEVEL}__MODEL_CONFIG__TRANSPORT="openai"
    export DIALECTIC_LEVELS__${LEVEL}__MODEL_CONFIG__MODEL="$MIMO_MODEL"
    export DIALECTIC_LEVELS__${LEVEL}__MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"
  done

  # Session summarization
  export SUMMARY_MODEL_CONFIG__TRANSPORT="openai"
  export SUMMARY_MODEL_CONFIG__MODEL="$MIMO_MODEL"
  export SUMMARY_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"

  # Dream (deep background processing)
  export DREAM_DEDUCTION_MODEL_CONFIG__TRANSPORT="openai"
  export DREAM_DEDUCTION_MODEL_CONFIG__MODEL="$MIMO_MODEL"
  export DREAM_DEDUCTION_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"
  export DREAM_INDUCTION_MODEL_CONFIG__TRANSPORT="openai"
  export DREAM_INDUCTION_MODEL_CONFIG__MODEL="$MIMO_MODEL"
  export DREAM_INDUCTION_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"

  echo "=== Honcho LLM configured: MiMo v2.5 via OpenRouter ==="
else
  echo "=== WARNING: No OpenRouter key found for Honcho LLM ==="
fi

# Start Honcho API server in background
if [ -d /opt/honcho/.venv ] && [ -f /opt/honcho/src/main.py ]; then
  # Run database migrations FIRST (server crashes without them)
  echo "=== Running Honcho database migrations ==="
  cd /opt/honcho && /opt/honcho/.venv/bin/python scripts/provision_db.py 2>&1 || \
    echo "WARNING: Honcho migration failed"

  # Debug: confirm which honcho-ai version is actually loaded at startup.
  # We rely on the Docker image's bundled SDK (2.2.0, stable as of cf680ef) —
  # this log lets us catch it immediately if that ever drifts again.
  /opt/honcho/.venv/bin/python3 -c "import honcho; print(f'honcho-ai version: {honcho.__version__}')" || true

  echo "=== Starting Honcho API server ==="
  /opt/honcho/.venv/bin/fastapi run --host 127.0.0.1 --port 8000 /opt/honcho/src/main.py \
    > /data/.hermes/logs/honcho-api.log 2>&1 &
  HONCHO_API_PID=$!
  echo "Honcho API PID: $HONCHO_API_PID"

  # Start deriver worker in background
  echo "=== Starting Honcho deriver worker ==="
  /opt/honcho/.venv/bin/python -m src.deriver \
    > /data/.hermes/logs/honcho-deriver.log 2>&1 &
  HONCHO_DERIVER_PID=$!
  echo "Honcho deriver PID: $HONCHO_DERIVER_PID"
fi

# ─── Hermes startup (unchanged from here) ─────────────────────────────────

# Fix: ensure .git ownership matches the current container user.
# Railway mounts /data as a persistent volume whose ownership can lag behind
# image changes (e.g. after switching between root and hermes user). Without
# this, git operations fail with "detected dubious ownership in repository".
chown -R "$(id -u):$(id -g)" /data/hermes-agent-template/.git 2>/dev/null || true

# Mirror dashboard-ref-only's startup: create every directory hermes expects
# and seed a default config.yaml if the volume is empty. Without these,
# `hermes dashboard` endpoints that hit logs/, sessions/, cron/, etc. can fail
# with opaque errors even though no auth is actually involved.
mkdir -p /data/.hermes/cron /data/.hermes/sessions /data/.hermes/logs \
         /data/.hermes/memories /data/.hermes/skills /data/.hermes/pairing \
         /data/.hermes/hooks /data/.hermes/image_cache /data/.hermes/audio_cache \
         /data/.hermes/workspace /data/.hermes/skins /data/.hermes/plans \
         /data/.hermes/home \
         /data/media

if [ ! -f /data/.hermes/config.yaml ] && [ -f /opt/hermes-agent/cli-config.yaml.example ]; then
  cp /opt/hermes-agent/cli-config.yaml.example /data/.hermes/config.yaml
fi

[ ! -f /data/.hermes/.env ] && touch /data/.hermes/.env

# DISABLED: mmap_size sed patch corrupted hermes_state.py on every boot
# The patch attempted to add PRAGMA mmap_size but broke Python indentation
# Commenting out to allow hermes-agent to work with default SQLite config
# STATE_PY="/opt/hermes-agent/hermes_state.py"
# if [ -f "$STATE_PY" ] && ! grep -q "mmap_size" "$STATE_PY" 2>/dev/null; then
#   sed -i '/PRAGMA foreign_keys=ON/a\                # Memory-mapped I/O: OS manages SQLite pages via page cache.\n                # Under pressure, cold DB pages evict to disk automatically.\n                self._conn.execute("PRAGMA mmap_size=268435456")' "$STATE_PY" 2>/dev/null || true
#   # Clear Python bytecode cache so the patched file is imported fresh
#   find /opt/hermes-agent -name "__pycache__" -type d -exec rm -rf {} + 2>/dev/null || true
# fi

# Re-apply cost footer patch (adds cost + tokens to runtime footer).
# /opt/hermes-agent/ is rebuilt on every Railway deploy, so this must
# be re-applied each boot. The skill script lives on persistent /data/.
if [ -f /data/.hermes/skills/devops/cost-footer-patch/scripts/apply_patch.sh ]; then
  bash /data/.hermes/skills/devops/cost-footer-patch/scripts/apply_patch.sh 2>&1 || true
fi

# Re-apply plugin security override: v0.17.0 added a security gate (GHSA-5qr3-c538-wm9j)
# that blocks user-installed plugins from importing Python API routes. Our media and
# synapse plugins live under ~/.hermes/plugins/ (user source) and need their API routes.
# Patch: remove 'user' from the non-bundled blocklist so user plugin APIs are mounted.
# Uses sed (not python3) for reliability in shell context. Idempotent — safe to run
# even if the patch was already applied (sed is a no-op when pattern is absent).
WEB_PY="/opt/hermes-agent/hermes_cli/web_server.py"
if [ -f "$WEB_PY" ]; then
  # Always clear bytecode cache to ensure the patched .py is imported fresh
  find /opt/hermes-agent -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
  # Apply patch if "user" is still in the blocklist
  if grep -q '"user"' "$WEB_PY" 2>/dev/null; then
    sed -i 's/frozenset({"user", "project"})/frozenset({"project"})/' "$WEB_PY"
    # Verify the patch applied
    if grep -q 'frozenset({"project"})' "$WEB_PY" && ! grep -q '"user"' "$WEB_PY"; then
      echo "=== Plugin security override applied (user-installed API routes re-enabled) ==="
    else
      echo "WARNING: Plugin security override may not have applied correctly"
    fi
  else
    echo "=== Plugin security override already applied ==="
  fi
fi

# Disable Telegram bot identity refresh loop — it calls getMe() every 5 min
# (outbound to api.telegram.org) which prevents Railway from sleeping.
# Railway requires zero outbound traffic for 10 min; 5 min < 10 min = never sleeps.
# Only needed if you rename the bot via BotFather (just restart gateway after).
TG_ADAPTER="/opt/hermes-agent/plugins/platforms/telegram/adapter.py"
if [ -f "$TG_ADAPTER" ] && grep -q "_BOT_IDENTITY_TTL_SECONDS = 300" "$TG_ADAPTER" 2>/dev/null; then
  sed -i 's/_BOT_IDENTITY_TTL_SECONDS = 300\.0/_BOT_IDENTITY_TTL_SECONDS = 86400.0/' "$TG_ADAPTER"
  # Clear Python bytecode cache so the patched file is imported fresh
  find /opt/hermes-agent -name '__pycache__' -type d -exec rm -rf {} + 2>/dev/null || true
  echo "=== Telegram identity refresh disabled (TTL=86400s) — restored on next deploy ==="
else
  echo "=== Telegram identity refresh already patched or file not found ==="
fi

# Bootstrap OAuth tokens from env var (e.g. xAI Grok SuperGrok).
# Set HERMES_AUTH_JSON_BOOTSTRAP to the contents of a locally-generated
# ~/.hermes/auth.json. Written only once — subsequent token refreshes update
# the file in place on the persistent volume.
if [ ! -f /data/.hermes/auth.json ] && [ -n "${HERMES_AUTH_JSON_BOOTSTRAP}" ]; then
  printf '%s' "${HERMES_AUTH_JSON_BOOTSTRAP}" > /data/.hermes/auth.json
  chmod 600 /data/.hermes/auth.json
fi

# Clear any stale gateway PID file left over from the previous container.
# `hermes gateway` writes /data/.hermes/gateway.pid on start but does not
# remove it on SIGTERM. Since /data is a persistent volume, the file
# survives container restarts and causes every subsequent boot to exit with
# "ERROR gateway.run: PID file race lost to another gateway instance".
# No hermes process can be running at this point (we're pre-exec in a fresh
# container), so removing the file unconditionally is safe.
rm -f /data/.hermes/gateway.pid

# Stamp install method as "docker" so the dashboard's "Update Hermes" button
# refuses with the pull-a-fresh-image message. The real upgrade path is
# bumping HERMES_REF in the Dockerfile and redeploying.
mkdir -p "$HERMES_HOME"
echo "docker" > "$HERMES_HOME/.install_method"

# Install Python dependencies for translation scripts
if [ -f /data/media/scripts/requirements.txt ]; then
  pip install -q -r /data/media/scripts/requirements.txt 2>/dev/null || true
fi

# Auto-install Pocket TTS + CPU-only PyTorch if missing (lost on Railway redeploys)
if ! command -v pocket-tts &>/dev/null; then
  echo "Installing Pocket TTS (CPU-only)..."
  pip install -q torch --index-url https://download.pytorch.org/whl/cpu 2>/dev/null || true
  pip install -q pocket-tts 2>/dev/null || true
fi

# Auto-install ffmpeg if missing (needed for voice cloning OGG conversion)
if ! command -v ffmpeg &>/dev/null; then
  echo "Installing ffmpeg..."
  apt-get update -qq && apt-get install -y -qq ffmpeg 2>/dev/null || true
fi

# Ensure custom dashboard plugins are in plugins.enabled (security gate blocks unknowns)
# Use direct Python YAML manipulation to avoid escaping corruption from multiple
# hermes config set round-trips. Load once, add all plugins, write once.
HERMES_CFG="/data/.hermes/config.yaml"
if [ -f "$HERMES_CFG" ]; then
  python3 << PYTHON_EOF 2>/dev/null
import yaml
cfg = yaml.safe_load(open('$HERMES_CFG'))
if 'plugins' not in cfg:
    cfg['plugins'] = {}
if 'enabled' not in cfg['plugins']:
    cfg['plugins']['enabled'] = []
elif not isinstance(cfg['plugins']['enabled'], list):
    # If it got corrupted into a string, reset it
    cfg['plugins']['enabled'] = []

# Add plugins if not already present
for plug in ['media', 'synapse', 'tryon', 'gamma']:
    if plug not in cfg['plugins']['enabled']:
        cfg['plugins']['enabled'].append(plug)
        print(f"Added {plug} to plugins.enabled")

# Write back with proper YAML formatting
with open('$HERMES_CFG', 'w') as f:
    yaml.dump(cfg, f, default_flow_style=False)
PYTHON_EOF
fi

# Auto-sync dashboard plugins from the repo into hermes's plugin directory.
# The Dockerfile doesn't COPY plugins/ (it's dev-time code in the repo), but
# hermes discovers dashboard plugins from ~/.hermes/plugins/<name>/dashboard/.
# On Railway, the repo lives at /data/hermes-agent-template/ on the persistent
# volume, so we sync plugin dashboards on every boot to pick up changes
# without a full image rebuild.
REPO="/data/hermes-agent-template"
REPO_PLUGINS="$REPO/plugins"
HERMES_PLUGINS="$HERMES_HOME/plugins"

# If a backup was restored, skip git pull + plugin sync to avoid re-fetching
# broken upstream code. Remove the flag after fixing origin/main:
#   rm /data/.hermes/.skip_git_pull
if [ -f "$HERMES_HOME/.skip_git_pull" ]; then
  echo "⚠️  .skip_git_pull found — skipping git pull and plugin sync (backup restore mode)"
  echo "   Remove with: rm /data/.hermes/.skip_git_pull"
else
  # Pull latest from GitHub before syncing (ensures deploy picks up pushed changes)
  if [ -d "$REPO/.git" ]; then
    cd "$REPO" && git pull --ff-only origin main 2>/dev/null || true
  fi

  if [ -d "$REPO_PLUGINS" ]; then
    for plugin_dir in "$REPO_PLUGINS"/*/dashboard; do
      [ -d "$plugin_dir" ] || continue
      plugin_name="$(basename "$(dirname "$plugin_dir")")"
      dest="$HERMES_PLUGINS/$plugin_name/dashboard"
      mkdir -p "$dest"
      # Nuke old dist/python to avoid stale files, then copy fresh
      rm -rf "$dest"
      mkdir -p "$dest"
      cp -a "$plugin_dir/." "$dest/"
    done
    # Also sync plugin scripts (e.g. synapse_monitor.py)
    for plugin_dir in "$REPO_PLUGINS"/*/scripts; do
      [ -d "$plugin_dir" ] || continue
      plugin_name="$(basename "$(dirname "$plugin_dir")")"
      dest="$HERMES_PLUGINS/$plugin_name/scripts"
      mkdir -p "$dest"
      rm -rf "$dest"
      mkdir -p "$dest"
      cp -a "$plugin_dir/." "$dest/"
    done
  fi
fi

# Start synapse monitor in background (updates /data/synapse_state.json every 5s)
SYNAPSE_MONITOR="/data/.hermes/plugins/synapse/scripts/synapse_monitor.py"
if [ ! -f "$SYNAPSE_MONITOR" ]; then
  # Fallback to repo copy if not synced to plugins dir
  SYNAPSE_MONITOR="/data/hermes-agent-template/plugins/synapse/scripts/synapse_monitor.py"
fi
if [ -f "$SYNAPSE_MONITOR" ]; then
  # Kill any stale monitor from a previous container (if somehow still running)
  pkill -f "synapse_monitor.py" 2>/dev/null || true
  nohup python3 "$SYNAPSE_MONITOR" > /data/.hermes/logs/synapse_monitor.log 2>&1 &
  echo "=== Synapse monitor started (PID: $!) ==="
fi

# ─── Graceful shutdown handler ──────────────────────────────────────────────
# Instead of `exec` (which replaces the shell, losing signal traps), run the
# server in background so bash remains the process that receives SIGTERM.
# This lets us shut down PostgreSQL cleanly before exiting.
cleanup() {
  echo "=== Received shutdown signal — stopping gracefully ==="
  # Stop Python server first (it's the public-facing process)
  kill -TERM "$SERVER_PID" 2>/dev/null || true
  wait "$SERVER_PID" 2>/dev/null || true
  # Then stop PostgreSQL cleanly so WAL segments recycle on next boot
  su - postgres -c "$PG_BIN/pg_ctl -D '$HONCHO_PGDATA' -m fast stop" 2>/dev/null || true
  echo "=== Cleanup complete ==="
}
trap cleanup SIGTERM SIGINT
python /app/server.py &
SERVER_PID=$!
# If server exits on its own, clean up PG and exit with the server's code
wait "$SERVER_PID"
EXIT_CODE=$?
su - postgres -c "$PG_BIN/pg_ctl -D '$HONCHO_PGDATA' -m fast stop" 2>/dev/null || true
exit "$EXIT_CODE"
