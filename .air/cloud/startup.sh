#!/usr/bin/env bash
#
# Air cloud environment startup for kotlinlang.org (kotlin-web-site).
#
# Runs in two modes:
#   * TASK   — booted under `dind.sh air-workspace-start.sh`. Starts the Next.js dev
#              server in the background and exits promptly so the user is not blocked.
#   * WARMUP — the env-setup companion that bakes the filesystem snapshot. Does the same
#              work, then blocks in `healthcheck` so downloads/compilation finish and land
#              in the snapshot.
#
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$REPO_DIR"

NODE_VERSION="$(tr -d ' \t\nv' < .nvmrc)"   # .nvmrc pins the Node version (e.g. 22.9.0)
YARN_VERSION="1.22.22"                      # matches package.json "packageManager"
NODE_ROOT="$HOME/.nvm/versions/node/v${NODE_VERSION}"
DEV_PORT=3000                               # playwright.config.ts baseURL + Orca exposed port
DEV_LOG="/tmp/next-dev.log"
NEXT_PID=""

log() { echo "[startup] $*"; }
die() { echo "[startup] FATAL: $*" >&2; exit 1; }

_ps="$(ps -ax -o args= 2>/dev/null || true)"
if grep -q 'dind.sh air-workspace-start.sh' <<<"$_ps"; then WARMUP=; MODE=TASK; else WARMUP=1; MODE=WARMUP; fi
log "mode: ${MODE}  repo: $REPO_DIR"

# ---------------------------------------------------------------------------
# Node.js — the repo pins v$NODE_VERSION in .nvmrc; the base image ships a newer
# Node, so install the pinned one in userspace (sudo is password-gated here).
# The tarball is unpacked into the nvm layout so `nvm use` also finds it, but nvm
# itself is not used: sourcing nvm.sh aborts under `set -u`.
# ---------------------------------------------------------------------------
install_node() {
  if [ -x "$NODE_ROOT/bin/node" ]; then
    log "Node v${NODE_VERSION} already installed (cached from the snapshot)"
    return 0
  fi

  local arch tarball
  case "$(uname -m)" in
    x86_64)  arch=x64 ;;
    aarch64|arm64) arch=arm64 ;;
    *) die "unsupported architecture $(uname -m) for a Node tarball install" ;;
  esac
  # .tar.gz, not .tar.xz — the base image has no xz binary.
  tarball="node-v${NODE_VERSION}-linux-${arch}.tar.gz"

  log "Downloading https://nodejs.org/dist/v${NODE_VERSION}/${tarball} ..."
  mkdir -p "$NODE_ROOT"
  curl -fsSL "https://nodejs.org/dist/v${NODE_VERSION}/${tarball}" \
    | tar -xz -C "$NODE_ROOT" --strip-components=1

  [ -x "$NODE_ROOT/bin/node" ] || die "Node v${NODE_VERSION} install did not produce $NODE_ROOT/bin/node"
  log "Node v${NODE_VERSION} installed"
}

install_node
export PATH="$NODE_ROOT/bin:$PATH"
log "node $(node -v), npm $(npm -v)"

# ---------------------------------------------------------------------------
# Yarn 1.x. Corepack's default download host (registry.yarnpkg.com) is reached
# for package tarballs, but the corepack bootstrap itself is flaky behind the
# egress proxy, so install the pinned Yarn from registry.npmjs.org instead.
# ---------------------------------------------------------------------------
if [ "$(yarn --version 2>/dev/null || true)" = "$YARN_VERSION" ]; then
  log "Yarn $YARN_VERSION already installed"
else
  log "Installing Yarn $YARN_VERSION ..."
  rm -f "$NODE_ROOT/bin/yarn" "$NODE_ROOT/bin/yarnpkg"   # drop corepack shims
  npm install -g --no-fund --no-audit --registry=https://registry.npmjs.org "yarn@${YARN_VERSION}"
  log "yarn $(yarn --version)"
fi

# Make the pinned toolchain the default for interactive shells in the task.
PROFILE_MARK="# air: kotlin-web-site node toolchain"
for rc in "$HOME/.bashrc" "$HOME/.profile"; do
  if [ -f "$rc" ] && ! grep -qF "$PROFILE_MARK" "$rc"; then
    printf '\n%s\nexport PATH="%s/bin:$PATH"\n' "$PROFILE_MARK" "$NODE_ROOT" >> "$rc"
    log "added Node v${NODE_VERSION} to PATH in $rc"
  fi
done

# ---------------------------------------------------------------------------
# Dependencies. .npmrc points the @webteam scope at the JetBrains Space registry,
# which requires WEBTEAM_UI_NPM_TOKEN — 23 @webteam/* packages 401 without it.
# ---------------------------------------------------------------------------
if [ -z "${WEBTEAM_UI_NPM_TOKEN:-}" ]; then
  die "WEBTEAM_UI_NPM_TOKEN is not set. .npmrc authenticates the @webteam scope against
       https://packages.jetbrains.team/npm/p/wt/npm/ and yarn install cannot resolve the
       @webteam/* dependencies without it. Add it as a secret in the environment
       configuration (Space -> https://jetbrains.team/p/wt/packages/npm/npm -> Connect ->
       Generate personal token)."
fi

# Note: the @webteam registry 307-redirects tarballs to s3.eu-west-1.amazonaws.com, so
# both hosts must be reachable. Downloads go through the egress proxy and can be flaky,
# hence the retry.
log "Installing JS dependencies (yarn install --frozen-lockfile) ..."
if ! yarn install --frozen-lockfile --network-timeout 600000; then
  log "yarn install failed; retrying once with reduced network concurrency ..."
  yarn install --frozen-lockfile --network-timeout 600000 --network-concurrency 4
fi
log "JS dependencies installed"

# YAML -> JSON data consumed by the Next.js pages (public/data is gitignored).
log "Generating page data (yarn generate-data) ..."
yarn generate-data
log "Page data generated"

# Playwright images for scripts/run-e2e-tests.sh (docker-compose-e2e.yml). A locally
# downloaded Playwright browser cannot run here — chrome needs libnspr4/libnss3 and
# `playwright install --with-deps` requires sudo, which is password-gated — so the
# repo's Docker path is the working one. Pre-pull the images into the snapshot.
log "Pre-pulling the e2e Docker images (this is cached in the snapshot) ..."
for image in "mcr.microsoft.com/playwright:v1.57.0-noble" "nginx:stable-alpine"; do
  if docker image inspect "$image" >/dev/null 2>&1; then
    log "  $image already present"
  elif docker pull -q "$image"; then
    log "  pulled $image"
  else
    log "  WARNING: could not pull $image — scripts/run-e2e-tests.sh will pull it on first run"
  fi
done

# NOTE: `yarn next-build-static` (and `yarn build`) cannot complete in a plain clone:
# pages/grammar.tsx requires grammar.xml, a TeamCity artifact of the BuildKotlinGrammar
# build that is gitignored. The dev server tolerates its absence (getStaticProps returns
# empty data when NODE_ENV=development), so the dev server is what gets started here.

# ---------------------------------------------------------------------------
# Runtime: the Next.js dev server. Only bytes on disk survive into the snapshot,
# so this has to start on every boot. Bind 0.0.0.0 so the exposed port serves it.
# ---------------------------------------------------------------------------
start_dev_server() {
  if curl -fsS --noproxy '*' -o /dev/null "http://127.0.0.1:${DEV_PORT}/" 2>/dev/null; then
    log "something already answers on port ${DEV_PORT}; not starting a second dev server"
    return 0
  fi
  log "Starting the Next.js dev server on 0.0.0.0:${DEV_PORT} (log: ${DEV_LOG}) ..."
  : > "$DEV_LOG"
  nohup yarn next dev --hostname 0.0.0.0 --port "$DEV_PORT" >> "$DEV_LOG" 2>&1 &
  NEXT_PID=$!
  log "dev server pid ${NEXT_PID}"
}

# ---------------------------------------------------------------------------
# healthcheck — asserts the environment works the way a real task needs it to:
# the toolchain is the pinned one, node_modules actually resolves the framework,
# generated page data exists, and the dev server serves the site over HTTP.
# Polls until ready; no internal timeout (the setup system applies its own).
# ---------------------------------------------------------------------------
healthcheck() {
  log "healthcheck: verifying the toolchain ..."
  [ "$(node -v)" = "v${NODE_VERSION}" ] || { echo "[healthcheck] node is $(node -v), expected v${NODE_VERSION}" >&2; return 1; }
  [ "$(yarn --version)" = "$YARN_VERSION" ] || { echo "[healthcheck] yarn is $(yarn --version), expected $YARN_VERSION" >&2; return 1; }
  node -e "require.resolve('next'); require.resolve('react'); require.resolve('@webteam/article')" \
    || { echo "[healthcheck] node_modules is incomplete (next/react/@webteam/article not resolvable)" >&2; return 1; }
  [ -s public/data/universities.json ] \
    || { echo "[healthcheck] generated page data public/data/universities.json is missing" >&2; return 1; }
  log "healthcheck: toolchain and dependencies OK"

  log "healthcheck: waiting for the dev server to answer on http://127.0.0.1:${DEV_PORT}/ ..."
  local body="/tmp/healthcheck-page.html" code attempt=0
  while true; do
    attempt=$((attempt + 1))

    if [ -n "$NEXT_PID" ] && ! kill -0 "$NEXT_PID" 2>/dev/null; then
      echo "[healthcheck] the dev server process exited. Last 60 log lines:" >&2
      tail -n 60 "$DEV_LOG" >&2 || true
      return 1
    fi

    code="$(curl -s --noproxy '*' --max-time 60 -o "$body" -w '%{http_code}' \
              "http://127.0.0.1:${DEV_PORT}/" || true)"

    if [ "$code" = "200" ] && grep -qi 'kotlin' "$body"; then
      log "healthcheck: dev server returned 200 and served the Kotlin home page"
      return 0
    fi

    if [ $((attempt % 6)) -eq 0 ]; then
      log "healthcheck: still waiting (attempt ${attempt}, last HTTP status '${code:-none}'); recent dev-server output:"
      tail -n 5 "$DEV_LOG" >&2 || true
    fi
    sleep 5
  done
}

# Compile a few representative routes so the dev server's on-demand build cache
# (.next/cache) is populated in the snapshot instead of on the user's first page load.
prewarm_routes() {
  log "Pre-compiling common routes to warm the dev build cache ..."
  for route in / /community/ /education/ /docs/home.html; do
    local code
    code="$(curl -s --noproxy '*' --max-time 300 -o /dev/null -w '%{http_code}' \
              "http://127.0.0.1:${DEV_PORT}${route}" || true)"
    log "  ${route} -> HTTP ${code:-none}"
  done
}

start_dev_server

if [ -n "${WARMUP:-}" ]; then
  healthcheck
  prewarm_routes
  log "WARMUP complete — environment verified"
else
  log "TASK boot complete — dev server starting in the background on port ${DEV_PORT} (log: ${DEV_LOG})"
fi
