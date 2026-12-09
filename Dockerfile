# Hermes v2026.9.21 introduced a SQLite build without the upstream WAL-reset
# corruption bug. Debian's older shared SQLite remains affected. Build the
# same pinned SQLite release and feature
# set as Hermes' official image. Both stages use the same pinned Debian base
# (v0.23.4 moved its official image to this trixie digest) so the replacement
# shared library matches the runtime libc. PM's Python embeds its own fixed
# SQLite3.53.1; the helper verifies that interpreter too.
FROM debian:trixie-20261020@sha256:4c25275446ca371766b8b093c696782eabce06263fccacb8d5d813b3dc44b308 AS sqlite_build
ARG SQLITE_AUTOCONF_VERSION=3530400
ARG SQLITE_SHA256=0e9483900e92cd5de8fd48d16bf9200145a61f7fd5be542a5ac81d8a9516eb9c
RUN apt-get -o Acquire::Retries=3 update && \
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
        build-essential ca-certificates curl && \
    rm -rf /var/lib/apt/lists/* && \
    (curl -fsSL --retry 1 --retry-all-errors --connect-timeout 15 --max-time 60 \
        -o /tmp/sqlite.tar.gz \
        "https://sqlite.org/2026/sqlite-autoconf-${SQLITE_AUTOCONF_VERSION}.tar.gz" || \
     curl -fsSL --retry 3 --retry-all-errors --connect-timeout 15 --max-time 120 \
        -o /tmp/sqlite.tar.gz \
        "https://sources.buildroot.net/sqlite/sqlite-autoconf-${SQLITE_AUTOCONF_VERSION}.tar.gz") && \
    printf '%s  %s\n' "${SQLITE_SHA256}" /tmp/sqlite.tar.gz > /tmp/sqlite.sha256 && \
    sha256sum -c /tmp/sqlite.sha256 && \
    tar -xzf /tmp/sqlite.tar.gz -C /tmp && \
    cd "/tmp/sqlite-autoconf-${SQLITE_AUTOCONF_VERSION}" && \
    CFLAGS="-O2 \
    -DSQLITE_ENABLE_FTS3 \
    -DSQLITE_ENABLE_FTS3_PARENTHESIS \
    -DSQLITE_ENABLE_FTS4 \
    -DSQLITE_ENABLE_FTS5 \
    -DSQLITE_ENABLE_RTREE \
    -DSQLITE_ENABLE_GEOPOLY \
    -DSQLITE_ENABLE_COLUMN_METADATA \
    -DSQLITE_ENABLE_UNLOCK_NOTIFY \
    -DSQLITE_ENABLE_DBSTAT_VTAB \
    -DSQLITE_ENABLE_DBPAGE_VTAB \
    -DSQLITE_ENABLE_MATH_FUNCTIONS \
    -DSQLITE_ENABLE_PREUPDATE_HOOK \
    -DSQLITE_ENABLE_SESSION \
    -DSQLITE_SECURE_DELETE \
    -DSQLITE_THREADSAFE=1 \
    -DSQLITE_MAX_VARIABLE_NUMBER=250000" \
    ./configure --prefix=/opt/sqlite-fixed --disable-static && \
    make -j"$(nproc)" && \
    make install

FROM debian:trixie-20261020@sha256:4c25275446ca371766b8b093c696782eabce06263fccacb8d5d813b3dc44b308

ARG HERMES_REF=v0.23.4
ENV HERMES_REF=${HERMES_REF} \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1 \
    HERMES_RUNTIME_DIR=/opt/hermes/tools \
    LD_LIBRARY_PATH=/usr/local/lib \
    CC=gcc CXX=g++ \
    HERMES_GATEWAY_LOCK_DIR=/tmp/hermes-gateway-locks

# The distro Python bootstraps PM; the application uses PM's checksum-verified
# Python/uv/Node/npm/pnpm pins from this release's lock. Keep tini as our
# supervisor. v0.23.4's official image adds tmux: the bundled hermes-agent
# skill's interactive-spawning recipe needs it ("tmux: command not found").
# The gateway lock dir is image-wide (not only in build_hermes_env) so a
# `railway ssh` shell's `hermes gateway status` looks where the gateway writes.
RUN apt-get -o Acquire::Retries=3 update && \
    apt-get -o Acquire::Retries=3 install -y --no-install-recommends \
        ca-certificates curl git tini python3 python-is-python3 python3-dev python3-yaml \
        gcc g++ make cmake libffi-dev libolm-dev libatomic1 openssh-client \
        procps iproute2 xz-utils tmux gnupg && \
    rm -rf /var/lib/apt/lists/*

# ─── Custom (ours): PostgreSQL 15 + pgvector for self-hosted Honcho ─────────
# Data directory lives on the /data volume so it survives redeployments
# (~50MB in the image). trixie-pgdg, NOT bookworm-pgdg: the base image moved
# to trixie with v0.23.4.
RUN curl -fsSL https://www.postgresql.org/media/keys/ACCC4CF8.asc \
      | gpg --dearmor -o /etc/apt/keyrings/postgresql.gpg && \
    echo "deb [signed-by=/etc/apt/keyrings/postgresql.gpg] http://apt.postgresql.org/pub/repos/apt trixie-pgdg main" \
      > /etc/apt/sources.list.d/pgdg.list && \
    apt-get update && \
    apt-get install -y --no-install-recommends \
      postgresql-15 postgresql-15-pgvector && \
    rm -rf /var/lib/apt/lists/*

COPY --from=sqlite_build /opt/sqlite-fixed/lib/libsqlite3.so.3.53.4 /usr/local/lib/
RUN ln -sf libsqlite3.so.3.53.4 /usr/local/lib/libsqlite3.so.0 && \
    ln -sf libsqlite3.so.3.53.4 /usr/local/lib/libsqlite3.so && \
    printf '/usr/local/lib\n' > /etc/ld.so.conf.d/000-sqlite-fixed.conf && \
    ldconfig

# A parent payload manifest is required by PM's fresh/fallback child launchers.
# /opt/hermes-agent remains available as a compatibility link after assembly.
RUN git clone --depth 1 --branch "${HERMES_REF}" \
        https://github.com/NousResearch/hermes-agent.git /opt/hermes/repo && \
    if [ "${HERMES_REF}" = v0.23.4 ]; then \
        test "$(git -C /opt/hermes/repo rev-parse HEAD)" = \
            8fc0374447313e276f6b9a2764bfc750190c966a; \
    fi
WORKDIR /opt/hermes/repo
COPY template_helpers/build_hermes_image.py /app/template_helpers/build_hermes_image.py
COPY requirements.txt /app/requirements.txt
RUN python3 /app/template_helpers/build_hermes_image.py tools

# ─── Custom (ours): Honcho server for self-hosting ───────────────────────────
# Honcho is AGPL-3.0. It runs in its own venv (/opt/honcho) so Hermes and
# Honcho dependencies stay isolated; start.sh launches the API server, deriver
# worker and migrations from it. uv is bootstrapped standalone because the base
# image has no uv at this point (PM's uv lands under /opt/hermes/bin, and PATH
# for it is set further below). --python 3.13 matches honcho's uv.lock; trixie's
# distro python3 is 3.13, and uv downloads 3.13 if the distro one is unsuitable.
RUN curl -LsSf https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh && \
    git clone --depth 1 https://github.com/plastic-labs/honcho.git /opt/honcho && \
    cd /opt/honcho && \
    /usr/local/bin/uv sync --no-group dev --python 3.13 && \
    rm -rf /opt/honcho/.git /opt/honcho/tests

# Freeze the declared release graph and its exact baked-extra baseline. No raw
# pip/uv mutations follow it. The retired honcho extra belongs to its plugin.
RUN python3 /app/template_helpers/build_hermes_image.py dependencies
ENV HERMES_PYTHON=/opt/hermes/venv/bin/python
RUN python3 /app/template_helpers/build_hermes_image.py frontends && \
    python3 /app/template_helpers/build_hermes_image.py assemble && \
    python3 /app/template_helpers/build_hermes_image.py verify && \
    rm -rf /root/.cache /root/.hermes /root/.npm /root/.local/share/pnpm /root/.local/state/pnpm && \
    find /opt/hermes/uv-cache ! -type l -perm -0002 -exec chmod o-w {} +

# ─── Custom (ours): suppress Git "dubious ownership" on the /data volume ─────
# Railway mounts /data as a persistent volume; .git/ ownership there can
# mismatch the container user across deployments, breaking every git command
# (repo auto-sync + pushes from inside the container). --system writes
# /etc/gitconfig, which applies regardless of the runtime HOME=/data.
RUN git config --system --add safe.directory '*'

# The admin server uses only the image-owned wrapper/base environment. PM may
# select new application generations without changing its dependency imports.
ENV PATH="/opt/hermes/bin:/opt/hermes/wrapper-venv/bin:${PATH}" \
    HOME=/data \
    HERMES_HOME=/data/.hermes \
    HERMES_TUI_DIR=/opt/hermes/ui-tui
# Login shells (`railway ssh`, the dashboard terminal's `bash -l`) reset PATH
# from /etc/profile and would lose the image's `hermes` launcher.
RUN mkdir -p /data/.hermes && \
    printf '%s\n' 'case ":$PATH:" in *:/opt/hermes/bin:*) ;; *) PATH="/opt/hermes/bin:/opt/hermes/wrapper-venv/bin:$PATH" ;; esac' \
        'export PATH' > /etc/profile.d/hermes.sh
COPY server.py /app/server.py
COPY template_helpers/ /app/template_helpers/
COPY templates/ /app/templates/
COPY start.sh /app/start.sh
RUN chmod +x /app/start.sh

ENTRYPOINT ["/usr/bin/tini", "-g", "--"]
CMD ["/app/start.sh"]