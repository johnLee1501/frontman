#!/usr/bin/env bash
# =============================================================================
# Frontman Blue-Green Deploy Script
#
# Deploys a new release tarball with zero downtime:
#   1. Extract to inactive slot
#   2. Atomic symlink swap
#   3. Run database migrations
#   4. Restart inactive slot's systemd service
#   5. Readiness check loop
#   6. Switch Caddy upstream (zero-downtime reload)
#   7. Wait for old slot executions to drain, then stop old slot
#
# Usage: deploy.sh <path-to-release.tar.gz>
#
# This script runs on the production server as the `deploy` user.
# =============================================================================
set -euo pipefail

# --- Configuration ---
APP_NAME="frontman_server"
DEPLOY_ROOT="/opt/frontman"
DOMAIN="api.frontman.sh"
READY_PATH="/ready"
READY_TIMEOUT="${READY_TIMEOUT:-30}"
READY_INTERVAL="${READY_INTERVAL:-2}"
DRAIN_TIMEOUT="${DRAIN_TIMEOUT:-300}"
DRAIN_INTERVAL="${DRAIN_INTERVAL:-5}"
KEEP_RELEASES=3

# --- Validate arguments ---
if [ $# -lt 1 ]; then
  echo "Usage: $0 <path-to-release.tar.gz>"
  exit 1
fi

TARBALL="$1"
if [ ! -f "${TARBALL}" ]; then
  echo "ERROR: Tarball not found: ${TARBALL}"
  exit 1
fi

echo "=== Frontman Deploy ==="
echo "Tarball: ${TARBALL}"
echo ""

# --- Determine active/inactive slots ---
ACTIVE_SLOT=$(cat "${DEPLOY_ROOT}/active_slot" 2>/dev/null || echo "blue")

if [ "${ACTIVE_SLOT}" = "blue" ]; then
  INACTIVE_SLOT="green"
  INACTIVE_PORT=4001
else
  INACTIVE_SLOT="blue"
  INACTIVE_PORT=4000
fi

echo "Active slot:   ${ACTIVE_SLOT}"
echo "Deploying to:  ${INACTIVE_SLOT} (port ${INACTIVE_PORT})"
echo ""

active_execution_count() {
  if ! count=$(slot_rpc "${ACTIVE_SLOT}" "FrontmanServer.Drain.status().active_executions"); then
    echo "  WARNING: ${ACTIVE_SLOT} release does not support drain status; skipping active execution wait." >&2
    count=0
  fi

  echo "${count}"
}

slot_rpc() {
  local slot="$1"
  local expression="$2"

  (
    set -a
    source "${DEPLOY_ROOT}/${slot}/env"
    set +a
    "${DEPLOY_ROOT}/${slot}/current/bin/${APP_NAME}" rpc "${expression}"
  )
}

start_active_draining() {
  if ! slot_rpc "${ACTIVE_SLOT}" "FrontmanServer.Drain.start_draining()"; then
    echo "WARNING: ${ACTIVE_SLOT} release does not support drain RPC; continuing without readiness flip."
  fi
}

# --- Extract release to inactive slot ---
TIMESTAMP=$(date +%Y%m%d%H%M%S)
RELEASE_DIR="${DEPLOY_ROOT}/${INACTIVE_SLOT}/releases/${TIMESTAMP}"

echo ">>> Extracting release to ${RELEASE_DIR}..."
mkdir -p "${RELEASE_DIR}"
tar -xzf "${TARBALL}" -C "${RELEASE_DIR}"

# --- Atomic symlink swap ---
echo ">>> Swapping symlink to new release..."
ln -sfn "${RELEASE_DIR}" "${DEPLOY_ROOT}/${INACTIVE_SLOT}/current.tmp"
mv -T "${DEPLOY_ROOT}/${INACTIVE_SLOT}/current.tmp" "${DEPLOY_ROOT}/${INACTIVE_SLOT}/current"

# --- Run database migrations ---
echo ">>> Running database migrations..."
(
  set -a
  source "${DEPLOY_ROOT}/${INACTIVE_SLOT}/env"
  set +a
  "${DEPLOY_ROOT}/${INACTIVE_SLOT}/current/bin/migrate"
)
echo "Migrations complete."

# --- Restart inactive slot ---
echo ">>> Starting ${INACTIVE_SLOT} slot..."
sudo /usr/bin/systemctl restart "frontman-${INACTIVE_SLOT}"

# --- Readiness check loop ---
echo ">>> Waiting for ${INACTIVE_SLOT} to become ready (port ${INACTIVE_PORT})..."
ELAPSED=0
READY=false

while [ "${ELAPSED}" -lt "${READY_TIMEOUT}" ]; do
  if curl -sf "http://localhost:${INACTIVE_PORT}${READY_PATH}" > /dev/null 2>&1; then
    READY=true
    break
  fi
  sleep "${READY_INTERVAL}"
  ELAPSED=$((ELAPSED + READY_INTERVAL))
  echo "  Waiting... (${ELAPSED}s / ${READY_TIMEOUT}s)"
done

if [ "${READY}" = false ]; then
  echo ""
  echo "FATAL: ${INACTIVE_SLOT} failed readiness check after ${READY_TIMEOUT}s!"
  echo "Stopping ${INACTIVE_SLOT}, keeping ${ACTIVE_SLOT} active."
  echo ""
  echo "Check logs: journalctl -u frontman-${INACTIVE_SLOT} -n 50"
  sudo /usr/bin/systemctl stop "frontman-${INACTIVE_SLOT}"
  exit 1
fi

echo "${INACTIVE_SLOT} is ready!"
echo ""

# --- Mark active slot draining before routing new traffic away ---
echo ">>> Marking ${ACTIVE_SLOT} slot draining..."
start_active_draining

# --- Switch Caddy to new slot ---
echo ">>> Switching Caddy to ${INACTIVE_SLOT} (port ${INACTIVE_PORT})..."
cat > /tmp/Caddyfile.new <<EOF
${DOMAIN} {
    reverse_proxy localhost:${INACTIVE_PORT}
}
EOF
sudo mv /tmp/Caddyfile.new /etc/caddy/Caddyfile
sudo /usr/bin/systemctl reload caddy
echo "Caddy reloaded. Traffic now routed to ${INACTIVE_SLOT}."

# --- Update active slot marker + monitoring metric ---
echo "${INACTIVE_SLOT}" > "${DEPLOY_ROOT}/active_slot"
"${DEPLOY_ROOT}/monitoring/update-active-slot.sh" || true

# --- Stop old slot after active executions drain or timeout ---
echo ">>> Draining old slot (${ACTIVE_SLOT})..."
DRAIN_ELAPSED=0
DRAIN_COMPLETE=false

while [ "${DRAIN_ELAPSED}" -lt "${DRAIN_TIMEOUT}" ]; do
  ACTIVE_EXECUTIONS=$(active_execution_count)
  echo "  Active executions: ${ACTIVE_EXECUTIONS} (${DRAIN_ELAPSED}s / ${DRAIN_TIMEOUT}s)"

  if [ "${ACTIVE_EXECUTIONS}" -eq 0 ]; then
    DRAIN_COMPLETE=true
    break
  fi

  sleep "${DRAIN_INTERVAL}"
  DRAIN_ELAPSED=$((DRAIN_ELAPSED + DRAIN_INTERVAL))
done

if [ "${DRAIN_COMPLETE}" = true ]; then
  echo "Drain complete after ${DRAIN_ELAPSED}s."
else
  ACTIVE_EXECUTIONS=$(active_execution_count)
  echo "Drain timeout after ${DRAIN_TIMEOUT}s; stopping ${ACTIVE_SLOT} with ${ACTIVE_EXECUTIONS} active executions remaining."
fi

sudo /usr/bin/systemctl stop "frontman-${ACTIVE_SLOT}"
echo "Old slot stopped."

# --- Clean up old releases (keep last N) ---
echo ">>> Cleaning old releases..."
for SLOT in blue green; do
  RELEASES_DIR="${DEPLOY_ROOT}/${SLOT}/releases"
  if [ -d "${RELEASES_DIR}" ]; then
    # List releases sorted by name (timestamp), remove all but the last KEEP_RELEASES
    RELEASE_COUNT=$(ls -1d "${RELEASES_DIR}"/*/ 2>/dev/null | wc -l)
    if [ "${RELEASE_COUNT}" -gt "${KEEP_RELEASES}" ]; then
      REMOVE_COUNT=$((RELEASE_COUNT - KEEP_RELEASES))
      ls -1d "${RELEASES_DIR}"/*/ | head -n "${REMOVE_COUNT}" | while read -r OLD_RELEASE; do
        # Don't remove the release that "current" points to
        CURRENT_TARGET=$(readlink -f "${DEPLOY_ROOT}/${SLOT}/current" 2>/dev/null || echo "")
        if [ "${OLD_RELEASE%/}" != "${CURRENT_TARGET}" ]; then
          echo "  Removing old release: ${OLD_RELEASE}"
          rm -rf "${OLD_RELEASE}"
        fi
      done
    fi
  fi
done

# --- Clean up tarball ---
rm -f "${TARBALL}"

echo ""
echo "=== Deploy Complete ==="
echo "Active slot: ${INACTIVE_SLOT} (port ${INACTIVE_PORT})"
echo "Previous slot (${ACTIVE_SLOT}) stopped."
echo ""
