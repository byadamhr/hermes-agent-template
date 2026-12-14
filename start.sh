#!/bin/bash
set -e

# Printed at every start so it heads Railway's deploy logs (build-time output only
# reaches Build Logs, and Docker skips it when a cached layer is reused).
echo "[hermes-template] Hermes Agent template · Hermes ${HERMES_REF:-unknown}"
echo "[hermes-template] Before upgrading to a newer release, download a backup: Setup → Backup & Restore."
echo "[hermes-template] The template also takes an automatic backup before every Hermes upgrade."
echo "[hermes-template] If an upgrade causes problems, redeploy your previous release and restore the backup there."

# Refuse links before seeding directories/stamps. Config and .env are seeded
# by the preparation worker only after interrupted PM publication is recovered.
for path in /data/.hermes /data/.hermes/config.yaml /data/.hermes/.env /data/.hermes/profiles \
            /data/.hermes/.install_method /data/.hermes/auth.json; do
  if [ -L "$path" ]; then
    echo "[template-config-migrate] ERROR: refusing symlinked Hermes path: $path" >&2
    exit 1
  fi
done

# Create the directories Hermes expects before the admin server starts.
# The preparation worker seeds config only after journal recovery. Without these,
# `hermes dashboard` endpoints that hit logs/, sessions/, cron/, etc. can fail
# with opaque errors even though no auth is actually involved.
# NOTE (hermes >= v2026.7.1): several dirs were consolidated and are now
# resolved via get_hermes_dir("<new>", "<old>"), which returns the NEW path
# unless the OLD one already has *content*. Seeding an empty legacy stub no
# longer "claims" it — hermes ignores empty stubs and writes to the new path
# (upstream #27602). So we seed the NEW paths: pairing -> platforms/pairing,
# image_cache -> cache/images, audio_cache -> cache/audio. A populated legacy
# dir from a pre-v2026.7.1 deploy still wins on both sides, so no migration is
# needed. server.py:_resolve_pairing_dir() mirrors this same rule for the
# admin panel's Users tab — keep the two in sync on future bumps.
mkdir -p /data/.hermes/cron /data/.hermes/sessions /data/.hermes/logs \
         /data/.hermes/memories /data/.hermes/skills /data/.hermes/platforms/pairing \
         /data/.hermes/hooks /data/.hermes/cache/images /data/.hermes/cache/audio \
         /data/.hermes/workspace /data/.hermes/skins /data/.hermes/plans \
         /data/.hermes/home

# Stamp the install method as "docker" so hermes treats this as an immutable
# container image, not a pip checkout. detect_install_method() reads the
# code-scoped /opt/hermes-agent/.install_method baked by Dockerfile first, then
# this home-scoped stamp when running in a container, before .git / pip fallback.
# Those stamps make the dashboard's "Update Hermes" button refuse an ephemeral
# in-container pip upgrade, which could desync the Python package from this
# image's pre-built web_dist/ui-tui bundles. The real upgrade path is to bump
# HERMES_REF and redeploy. Rewrite this home stamp each boot to self-heal it.
printf 'docker\n' > /data/.hermes/.install_method

# PM now owns optional dependencies. Keep any legacy lazy-packages directory
# intact for rollback, but never load its Python 3.12 extensions into 3.14.
unset HERMES_LAZY_INSTALL_TARGET
mkdir -p /data/media
# server.py binds /setup and /health before running template_helpers/prepare_hermes.py under a
# bounded, visible supervisor. That worker settles interrupted PM publication,
# refreshes the current image's dependencies and migrates root/named configs
# before either Hermes child can start.

# Bootstrap OAuth tokens from env var (e.g. xAI Grok SuperGrok).
# Set HERMES_AUTH_JSON_BOOTSTRAP to the contents of a locally-generated
# ~/.hermes/auth.json. Written only once — subsequent token refreshes update
# the file in place on the persistent volume.
# Created under umask 077 so the tokens are never briefly world-readable
# between the write and the chmod.
if [ ! -f /data/.hermes/auth.json ] && [ -n "${HERMES_AUTH_JSON_BOOTSTRAP}" ]; then
  (umask 077 && printf '%s' "${HERMES_AUTH_JSON_BOOTSTRAP}" > /data/.hermes/auth.json)
  chmod 600 /data/.hermes/auth.json
fi
# Clear stale gateway runtime files left over from the previous container.
# hermes writes these on start but does not remove them on SIGTERM, and /data
# is a persistent volume, so they survive into the next boot:
#   gateway.pid   -> "PID file race lost to another gateway instance"
#   gateway.lock  -> since v2026.8.27 get_running_pid() also consults the lock,
#                    and the new cross-profile gate makes `--replace` REFUSE a
#                    pid it cannot prove owns this HERMES_HOME (gateway/run.py
#                    "Refusing --replace"), which no retry can clear
#   gateway.sock  -> a stale control socket blocks the fresh bind; since
#                    v0.23.4 a failed control-socket bind is FATAL at gateway
#                    startup, so this sweep is load-bearing
#   processes.json and each named profile's gateway.pid/processes.json ->
#                    v0.23.4's own container boot (hermes_cli/container_boot.py
#                    _STALE_RUNTIME_FILES) clears these per profile: an equal
#                    PID in a new container is a different process
# No hermes process can be running here (we are pre-exec in a fresh
# container), so removing them unconditionally is safe.
rm -f /data/.hermes/gateway.pid /data/.hermes/gateway.lock /data/.hermes/gateway.sock \
      /data/.hermes/processes.json
for profile in /data/.hermes/profiles/*/; do
  [ -d "$profile" ] && [ ! -L "${profile%/}" ] || continue
  rm -f "${profile}gateway.pid" "${profile}processes.json"
done

# ─── PostgreSQL (Honcho backend) ────────────────────────────────────────────
# Honcho requires PostgreSQL + pgvector. Data lives on /data/honcho-db/
# so it survives container rebuilds. On first boot, we initialize the
# cluster; on subsequent boots, we just start the existing one.
HONCHO_PGDATA="/data/honcho-db"
HONCHO_DB_USER="honcho"
HONCHO_DB_PASS="honcho"
HONCHO_DB_NAME="honcho"

# Self-heal ownership: the postgres uid differs between Debian bases
# (old bookworm image: uid 100, new trixie-pgdg: different uid), while the
# data dir on the persistent volume keeps whatever owner it was created with.
# Without this, `su - postgres -c pg_ctl` fails with "could not open PID
# file: Permission denied" and the container crash-loops on first boot in a
# new image. No-op when the owner already matches.
if [ -d "$HONCHO_PGDATA" ] && [ "$(stat -c %u "$HONCHO_PGDATA" 2>/dev/null)" != "$(id -u postgres)" ]; then
  echo "=== Fixing PostgreSQL data dir ownership (image uid change) ==="
  chown -R postgres:postgres "$HONCHO_PGDATA"
fi

# Self-heal ownership for the control-path check: hermes >= v0.23.4's TUI
# gateway_bootstrap refuses to attach when /data/.hermes is not owned by the
# gateway's uid (root) — "unsafe_control_path" — and this volume has carried
# uid 999 on /data and /data/.hermes since Sep 2026 (pre-dates the check).
# Nothing in this image runs as uid 999, so re-owning is always safe; the
# guard keeps it a no-op on an already-healthy volume.
for _p in /data /data/.hermes; do
  if [ -d "$_p" ] && [ "$(stat -c %u "$_p" 2>/dev/null)" != "0" ]; then
    echo "=== Fixing ownership of $_p (gateway control-path check) ==="
    chown root:root "$_p"
  fi
done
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
OR_KEY=$(python3 -c "
import json
with open('/data/.hermes/auth.json') as f:
    data = json.load(f)
for c in data.get('credential_pool', {}).get('openrouter', []):
    if c.get('label') == 'honcho':
        print(c.get('access_token', ''))
        break
" 2>/dev/null)

if [ -n "$OR_KEY" ]; then
  # Global LLM key (used as fallback)
  export LLM_OPENAI_API_KEY="$OR_KEY"

  OR_BASE="https://openrouter.ai/api/v1"
  MIMO_MODEL="xiaomi/mimo-v2.6-flash"

  # Deriver: builds representations and conclusions from messages
  export DERIVER_MODEL_CONFIG__TRANSPORT="openai"
  export DERIVER_MODEL_CONFIG__MODEL="$MIMO_MODEL"
  export DERIVER_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"

  # Embedding: vector search (needs embedding model, not MiMo)
  export EMBEDDING_MODEL_CONFIG__TRANSPORT="openai"
  export EMBEDDING_MODEL_CONFIG__MODEL="text-embedding-3-small"
  export EMBEDDING_MODEL_CONFIG__OVERRIDES__BASE_URL="$OR_BASE"

  # Dialectic reasoning levels: all use MiMo v2.6-flash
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

  echo "=== Honcho LLM configured: MiMo v2.6-flash via OpenRouter ==="
else
  echo "=== WARNING: No OpenRouter key found for Honcho LLM ==="
fi

# Start Honcho API server in background
if [ -d /opt/honcho/.venv ] && [ -f /opt/honcho/src/main.py ]; then
  # Run database migrations FIRST (server crashes without them)
  echo "=== Running Honcho database migrations ==="
  cd /opt/honcho && /opt/honcho/.venv/bin/python scripts/provision_db.py 2>&1 || \
    echo "WARNING: Honcho migration failed"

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

# Fix: ensure .git ownership matches the current container user.
# Railway mounts /data as a persistent volume whose ownership can lag behind
# image changes (e.g. after switching between root and hermes user). Without
# this, git operations fail with "detected dubious ownership in repository".
chown -R "$(id -u):$(id -g)" /data/hermes-agent-template/.git 2>/dev/null || true

# Re-apply cost footer patch (adds cost + tokens to runtime footer).
# /opt/hermes-agent/ is rebuilt on every Railway deploy, so this must
# be re-applied each boot. The skill script lives on persistent /data/.
if [ -f /data/.hermes/skills/devops/cost-footer-patch/scripts/apply_patch.sh ]; then
  bash /data/.hermes/skills/devops/cost-footer-patch/scripts/apply_patch.sh 2>&1 || true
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

# Apply every /opt/hermes-agent source patch via the loud driver: applied/already/FAILED
# per patch + a BOOT_PATCHES summary in boot.log; always exit 0 so a boot can never break.
# Covers the telegram TTL above, MCP HTTP idle-recycle (Railway sleep), cost footer, vision.
if [ -f /data/.hermes/boot/apply_patches.py ]; then
  python3 /data/.hermes/boot/apply_patches.py 2>&1 || true
fi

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
  /usr/bin/python3 << PYTHON_EOF || echo "⚠️  plugins.enabled YAML update failed (non-fatal)"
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
for plug in ['media', 'synapse', 'tryon']:
    if plug not in cfg['plugins']['enabled']:
        cfg['plugins']['enabled'].append(plug)
        print(f"Added {plug} to plugins.enabled")

# Write back with proper YAML formatting
with open('$HERMES_CFG', 'w') as f:
    yaml.dump(cfg, f, default_flow_style=False)
PYTHON_EOF
fi

# HERMES_DASHBOARD_PUBLIC_URL is deliberately NOT exported here. server.py owns
# it: build_hermes_env() sets it only alongside the basic-auth credentials that
# satisfy hermes' auth gate. Declaring the URL without them makes the dashboard
# SystemExit at startup (v2026.8.27's should_require_dashboard_auth), and since
# Dashboard has no respawn supervisor every proxied page 503s until redeploy
# while /setup and /health stay green. Setting it here would skip that pairing.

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
/opt/hermes/wrapper-venv/bin/python -E -s /app/server.py &
SERVER_PID=$!
# If server exits on its own, clean up PG and exit with the server's code
wait "$SERVER_PID"
EXIT_CODE=$?
su - postgres -c "$PG_BIN/pg_ctl -D '$HONCHO_PGDATA' -m fast stop" 2>/dev/null || true
exit "$EXIT_CODE"
