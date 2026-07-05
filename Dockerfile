# syntax=docker/dockerfile:1.7
#
# Open Design + OpenCode (OpenRouter BYOK) — single all-in-one image for Coolify.
#
# What this builds:
#   - Open Design daemon (serves API + built Next.js UI on port 7456)
#   - The `opencode` CLI bundled inside the same image, so Open Design can use it
#     as its "design engine" (it spawns `opencode run --format json`).
#   - OpenCode auto-loads the OpenRouter provider from the OPENROUTER_API_KEY
#     env var (models.dev catalog). No interactive `/connect`, no auth.json needed.
#     The model is selectable from the Open Design UI (`opencode models`).
#
# Upstream reference: https://github.com/nexu-io/open-design/blob/main/deploy/Dockerfile
#
# Pin the Open Design source to a specific release for reproducible builds.
ARG OPEN_DESIGN_REF=open-design-v0.13.0
ARG OPEN_DESIGN_REPO=https://github.com/nexu-io/open-design.git
ARG PNPM_VERSION=10.33.2

ARG NODE_IMAGE=docker.io/library/node:24-alpine
ARG RUNTIME_IMAGE=docker.io/library/node:24-alpine

########################################
# Stage 0 — fetch Open Design source
########################################
FROM ${NODE_IMAGE} AS source

ARG OPEN_DESIGN_REF
ARG OPEN_DESIGN_REPO

RUN apk add --no-cache git
WORKDIR /src
# Shallow-clone the pinned tag/branch, then drop the .git history to keep the
# build context small for the next stage.
RUN git clone --depth 1 --branch "${OPEN_DESIGN_REF}" "${OPEN_DESIGN_REPO}" . \
    && rm -rf .git

########################################
# Stage 1 — build daemon + web (mirrors upstream deploy/Dockerfile)
########################################
FROM ${NODE_IMAGE} AS build

ARG PNPM_VERSION

# Standard proxy passthrough (harmless when unset; useful behind corp proxies).
ARG HTTP_PROXY
ARG HTTPS_PROXY
ARG http_proxy
ARG https_proxy
ARG no_proxy
ARG NO_PROXY
ENV HTTP_PROXY=${HTTP_PROXY} \
    HTTPS_PROXY=${HTTPS_PROXY} \
    http_proxy=${http_proxy} \
    https_proxy=${https_proxy} \
    no_proxy=${no_proxy} \
    NO_PROXY=${NO_PROXY} \
    CI=true

RUN apk add --no-cache python3 make g++

WORKDIR /app

# Install deps first (better layer caching). Copy only manifests + files the
# postinstall script needs.
COPY --from=source /src/package.json /src/pnpm-lock.yaml /src/pnpm-workspace.yaml ./
COPY --from=source /src/scripts/postinstall.mjs ./scripts/postinstall.mjs
COPY --from=source /src/packages ./packages
COPY --from=source /src/tools ./tools
COPY --from=source /src/apps/daemon/package.json ./apps/daemon/package.json
COPY --from=source /src/apps/web/package.json ./apps/web/package.json
COPY --from=source /src/e2e/package.json ./e2e/package.json
RUN corepack enable \
    && corepack prepare pnpm@${PNPM_VERSION} --activate \
    && pnpm install --frozen-lockfile

# Build daemon + web, then produce a pruned production deployment.
COPY --from=source /src/apps ./apps
RUN pnpm --filter @open-design/daemon build \
    && pnpm --filter @open-design/web build \
    && pnpm --filter @open-design/daemon deploy --legacy --prod /app/deploy/daemon \
    && pnpm store prune \
    && rm -rf \
        /root/.cache \
        /root/.local/share/pnpm/store \
        /app/deploy/daemon/node_modules/.cache \
        /app/deploy/daemon/node_modules/@types \
        /app/deploy/daemon/node_modules/.pnpm/@types+* \
        /app/deploy/daemon/node_modules/.pnpm/better-sqlite3@*/node_modules/better-sqlite3/deps \
        /app/deploy/daemon/node_modules/.pnpm/better-sqlite3@*/node_modules/better-sqlite3/src \
    && find /app/deploy/daemon/node_modules -type d \( \
        -name test -o -name tests -o -name "__tests__" -o \
        -name docs -o -name doc -o -name example -o -name examples -o \
        -name ".github" \
        \) -prune -exec rm -rf '{}' + \
    && find /app/deploy/daemon/node_modules -type f \( \
        -name "*.md" -o -name "*.markdown" -o \
        -name "*.d.ts" -o -name "*.d.cts" -o -name "*.d.mts" -o \
        -name "*.map" -o -name "*.tsbuildinfo" -o -name "binding.gyp" \
        \) -delete

# Bundled runtime assets (skills, design systems, templates, official plugins).
COPY --from=source /src/skills ./skills
COPY --from=source /src/design-systems ./design-systems
COPY --from=source /src/craft ./craft
COPY --from=source /src/prompt-templates ./prompt-templates
COPY --from=source /src/assets ./assets
COPY --from=source /src/plugins/_official ./plugins/_official

########################################
# Stage 2 — runtime (Open Design daemon + OpenCode CLI)
########################################
FROM ${RUNTIME_IMAGE}

# tini: init/reaper · poppler-utils: PDF export · bash/git: agent + tooling
# libc6-compat: lets the glibc-linked OpenCode binary run on Alpine (musl).
RUN apk add --no-cache tini poppler-utils bash git libc6-compat \
    && addgroup -S -g 1001 open-design \
    && adduser -S -D -u 1001 -G open-design -h /home/open-design open-design

WORKDIR /app

# --- Open Design runtime files (copied from build stage) ---
COPY --from=build --chown=open-design:open-design /app/deploy/daemon ./apps/daemon
COPY --from=build --chown=open-design:open-design /app/apps/web/out ./apps/web/out
COPY --from=build --chown=open-design:open-design /app/skills ./skills
COPY --from=build --chown=open-design:open-design /app/design-systems ./design-systems
COPY --from=build --chown=open-design:open-design /app/craft ./craft
COPY --from=build --chown=open-design:open-design /app/prompt-templates ./prompt-templates
COPY --from=build --chown=open-design:open-design /app/assets/frames ./assets/frames
COPY --from=build --chown=open-design:open-design /app/assets/community-pets ./assets/community-pets
COPY --from=build --chown=open-design:open-design /app/plugins/_official ./plugins/_official

# --- Install the OpenCode CLI globally ---
# `opencode-ai` ships a platform binary via postinstall; libc6-compat (above)
# lets it run on Alpine. npm links it onto PATH at /usr/local/bin/opencode.
# We verify it launches so OPENCODE_BIN below always resolves.
RUN npm install -g opencode-ai \
    && opencode --version \
    && command -v opencode \
    && npm cache clean --force

# Data dir (default OD_DATA_DIR) and HOME for the OpenCode CLI config/state.
# The user is created WITH a home dir (-h) so opencode can write
# ~/.config/opencode and ~/.local/share/opencode.
RUN mkdir -p /app/.od /home/open-design \
    && chown -R open-design:open-design /app /home/open-design

ENV NODE_ENV=production \
    NODE_OPTIONS=--max-old-space-size=192 \
    OD_BIND_HOST=0.0.0.0 \
    OD_PORT=7456 \
    OD_DATA_DIR=/app/.od \
    HOME=/home/open-design \
    OPENCODE_BIN=/usr/local/bin/opencode \
    OPENCODE_DISABLE_PROJECT_CONFIG=true

EXPOSE 7456

USER open-design
ENTRYPOINT ["/sbin/tini", "--"]
CMD ["node", "apps/daemon/dist/cli.js", "--no-open"]
