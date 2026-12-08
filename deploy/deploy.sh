#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# FEXA EC2 Automated Deployment Script
#
# ROLLBACK SCOPE NOTICE:
#   If deployment or health checks fail after the frontend bundle is synced,
#   this script automatically rolls back ONLY the frontend static files in
#   /var/www/fexa from /var/www/.fexa-prev.
#   It does NOT roll back Git commits, backend dependencies, or backend code.
# ==============================================================================

APP_DIR="/home/ubuntu/fexa"
BACKEND_DIR="$APP_DIR/backend"
FRONTEND_DIR="$APP_DIR/frontend"
WEB_ROOT="/var/www/fexa"
PREV_WEB_ROOT="/var/www/.fexa-prev"
ECOSYSTEM_FILE="$APP_DIR/ecosystem.config.cjs"

# Ensure HOME points to /home/ubuntu so nvm, npm, git, and PM2 state resolve consistently
if [ "$(id -un)" = "ubuntu" ] && [ -d "/home/ubuntu" ]; then
  export HOME="/home/ubuntu"
fi

# Detailed tool logs stay locally on EC2 with owner-only permissions (never streamed to GitHub Actions)
LOG_DIR="$HOME/.pm2/logs"
DEPLOY_LOG="$LOG_DIR/fexa-deploy.log"
mkdir -p "$LOG_DIR"
touch "$DEPLOY_LOG"
chmod 600 "$DEPLOY_LOG"

HAS_FRONTEND_BACKUP=false
FRONTEND_SYNCED=false
NGINX_RELOADED=false

on_exit() {
  local exit_code=$?
  if [ "$exit_code" -ne 0 ] && [ "$FRONTEND_SYNCED" = "true" ]; then
    echo "=== [FEXA Deploy] Failure detected (exit $exit_code) after frontend sync — initiating frontend-only rollback ==="
    if [ "$HAS_FRONTEND_BACKUP" = "true" ] && [ -d "$PREV_WEB_ROOT" ]; then
      sudo rsync -a --delete "$PREV_WEB_ROOT/" "$WEB_ROOT/" >>"$DEPLOY_LOG" 2>&1 || true
      sudo chown -R www-data:www-data "$WEB_ROOT" >>"$DEPLOY_LOG" 2>&1 || true
      if [ "$NGINX_RELOADED" = "true" ]; then
        sudo nginx -t >>"$DEPLOY_LOG" 2>&1 && sudo systemctl reload nginx >>"$DEPLOY_LOG" 2>&1 || true
      fi
      echo "=== [FEXA Deploy] Frontend-only rollback complete: restored previous $WEB_ROOT (backend code/deps untouched) ==="
    else
      echo "=== [FEXA Deploy] Frontend rollback skipped: no previous $WEB_ROOT snapshot existed ==="
    fi
  fi
  exit "$exit_code"
}
trap 'on_exit' EXIT

echo "=== [FEXA Deploy] Starting deployment at $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
echo "=== Deployment run started at $(date -u '+%Y-%m-%d %H:%M:%S UTC') ===" >>"$DEPLOY_LOG"

# Load nvm / Node / global npm binaries for non-interactive shells
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$HOME/.local/bin:$PATH"
if [ -s "$HOME/.nvm/nvm.sh" ]; then
  # shellcheck disable=SC1091
  . "$HOME/.nvm/nvm.sh"
fi

if ! command -v node >/dev/null 2>&1 || ! command -v npm >/dev/null 2>&1 || ! command -v pm2 >/dev/null 2>&1; then
  echo "ERROR: node, npm, or pm2 not found in PATH."
  exit 1
fi

echo "Runtime versions: Node $(node -v) | npm $(npm -v) | PM2 $(pm2 -v)"

# 1. Pre-flight check: Ensure production .env files exist (never overwrite or print values)
if [ ! -f "$BACKEND_DIR/.env" ]; then
  echo "ERROR: Missing $BACKEND_DIR/.env. Aborting to protect production configuration."
  exit 1
fi

if [ ! -f "$FRONTEND_DIR/.env" ] && [ ! -f "$FRONTEND_DIR/.env.production" ]; then
  echo "ERROR: Missing $FRONTEND_DIR/.env (or .env.production). Aborting build."
  exit 1
fi

# 2. Safe Git update on main branch (never touches gitignored .env, uploads, or backups)
cd "$APP_DIR"
git config --global --add safe.directory "$APP_DIR" >>"$DEPLOY_LOG" 2>&1 || true

if ! git diff --quiet || ! git diff --cached --quiet; then
  echo "ERROR: Working tree on EC2 has uncommitted changes to tracked files. Aborting."
  exit 1
fi

echo "=== [FEXA Deploy] Fetching and pulling origin/main ==="
git fetch origin main >>"$DEPLOY_LOG" 2>&1
git checkout main >>"$DEPLOY_LOG" 2>&1
git pull --ff-only origin main >>"$DEPLOY_LOG" 2>&1
echo "Checked out commit: $(git rev-parse --short HEAD)"

# 3. Backend dependency installation & syntax sanity check
echo "=== [FEXA Deploy] Installing backend production dependencies ==="
cd "$BACKEND_DIR"
npm ci --omit=dev --no-audit --no-fund >>"$DEPLOY_LOG" 2>&1
node --check server.js >>"$DEPLOY_LOG" 2>&1
node --check app.js >>"$DEPLOY_LOG" 2>&1

# 4. Frontend production build
echo "=== [FEXA Deploy] Building frontend production bundle ==="
cd "$FRONTEND_DIR"
npm ci --no-audit --no-fund >>"$DEPLOY_LOG" 2>&1
npm run build >>"$DEPLOY_LOG" 2>&1

if [ ! -s "$FRONTEND_DIR/dist/index.html" ]; then
  echo "ERROR: Frontend build output $FRONTEND_DIR/dist/index.html is missing or empty."
  exit 1
fi

# 5. Snapshot existing frontend & sync new build safely to Nginx web root
sudo mkdir -p "$WEB_ROOT"
if [ -n "$(ls -A "$WEB_ROOT" 2>/dev/null)" ]; then
  echo "=== [FEXA Deploy] Saving frontend rollback snapshot of $WEB_ROOT to $PREV_WEB_ROOT ==="
  sudo mkdir -p "$PREV_WEB_ROOT"
  sudo rsync -a --delete "$WEB_ROOT/" "$PREV_WEB_ROOT/" >>"$DEPLOY_LOG" 2>&1
  HAS_FRONTEND_BACKUP=true
fi

echo "=== [FEXA Deploy] Syncing frontend/dist to $WEB_ROOT ==="
FRONTEND_SYNCED=true
sudo rsync -a --delete "$FRONTEND_DIR/dist/" "$WEB_ROOT/" >>"$DEPLOY_LOG" 2>&1
sudo chown -R www-data:www-data "$WEB_ROOT"

# 6. PM2 backend reload/start (preserves existing environment & leaves unrelated processes intact)
echo "=== [FEXA Deploy] Reloading fexa-backend via PM2 ==="
cd "$APP_DIR"
if pm2 describe fexa-backend >/dev/null 2>&1; then
  pm2 restart "$ECOSYSTEM_FILE" --only fexa-backend --update-env >>"$DEPLOY_LOG" 2>&1
else
  pm2 start "$ECOSYSTEM_FILE" --only fexa-backend >>"$DEPLOY_LOG" 2>&1
fi
pm2 save >>"$DEPLOY_LOG" 2>&1

# 7. Validate and reload Nginx
echo "=== [FEXA Deploy] Validating and reloading Nginx ==="
sudo nginx -t >>"$DEPLOY_LOG" 2>&1
sudo systemctl reload nginx >>"$DEPLOY_LOG" 2>&1
NGINX_RELOADED=true

# 8. Deployment Health Verification (never print unrestricted application logs or env vars)
echo "=== [FEXA Deploy] Running post-deployment health checks ==="
HEALTH_OK=false
LAST_HEALTH_CODE="000"
for attempt in $(seq 1 15); do
  LAST_HEALTH_CODE=$(curl -sS -o /tmp/fexa-health.json -w "%{http_code}" "http://127.0.0.1:5000/api/health" 2>>"$DEPLOY_LOG" || echo "000")
  if [ "$LAST_HEALTH_CODE" = "200" ] && grep -q '"status":"healthy"' /tmp/fexa-health.json 2>/dev/null; then
    HEALTH_OK=true
    break
  fi
  echo "Waiting for backend health endpoint (attempt $attempt/15, HTTP $LAST_HEALTH_CODE)..."
  sleep 2
done
rm -f /tmp/fexa-health.json

if [ "$HEALTH_OK" != "true" ]; then
  echo "ERROR: Backend health check failed on http://127.0.0.1:5000/api/health (last HTTP status: $LAST_HEALTH_CODE)."
  pm2 jlist 2>/dev/null | node -e '
    let raw = "";
    process.stdin.on("data", c => raw += c);
    process.stdin.on("end", () => {
      try {
        const list = JSON.parse(raw);
        const proc = list.find(p => p.name === "fexa-backend");
        if (proc && proc.pm2_env) {
          console.log("Sanitized PM2 status:", JSON.stringify({
            name: proc.name,
            status: proc.pm2_env.status,
            restarts: proc.pm2_env.restart_time,
            unstable_restarts: proc.pm2_env.unstable_restarts
          }));
        }
      } catch {}
    });
  ' || true
  echo "HINT: Connect directly to FEXA-SERVER to inspect $DEPLOY_LOG and PM2 logs locally."
  exit 1
fi

echo "Backend /api/health verified (HTTP 200, healthy)."

FRONTEND_CODE=$(curl -sS -o /dev/null -w "%{http_code}" "http://127.0.0.1/" 2>>"$DEPLOY_LOG" || echo "000")
if [ "$FRONTEND_CODE" != "200" ]; then
  echo "ERROR: Nginx frontend check failed on http://127.0.0.1/ (HTTP $FRONTEND_CODE)."
  exit 1
fi

PROXY_HEALTH_CODE=$(curl -sS -o /tmp/fexa-proxy-health.json -w "%{http_code}" "http://127.0.0.1/api/health" 2>>"$DEPLOY_LOG" || echo "000")
if [ "$PROXY_HEALTH_CODE" != "200" ] || ! grep -q '"status":"healthy"' /tmp/fexa-proxy-health.json 2>/dev/null; then
  rm -f /tmp/fexa-proxy-health.json
  echo "ERROR: Nginx API proxy check failed on http://127.0.0.1/api/health (HTTP $PROXY_HEALTH_CODE)."
  exit 1
fi
rm -f /tmp/fexa-proxy-health.json

echo "Nginx frontend (HTTP 200) & /api/ proxy (HTTP 200) verified."
echo "=== [FEXA Deploy] Deployment completed successfully at $(date -u '+%Y-%m-%d %H:%M:%S UTC') ==="
