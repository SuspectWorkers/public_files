#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Hawser (Edge mode) installer for Debian (Docker & rootless Podman)
# Docs: https://github.com/Finsys/hawser
# ---------------------------------------------------------------------------
set -euo pipefail

HAWSER_HOME="/var/lib/hawser"
CONFIG_DIR="/etc/hawser"
CONFIG_FILE="${CONFIG_DIR}/config"
INSTALL_DIR="/usr/local/bin"
VERSION="${HAWSER_VERSION:-latest}"

# --- must be root ------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  echo "Please run as root (e.g. sudo bash $0)" >&2
  exit 1
fi

# --- must be Debian ------------------------------------------------------------
if [[ ! -f /etc/debian_version ]]; then
  echo "This script targets Debian; /etc/debian_version not found." >&2
  exit 1
fi

echo "==> Installing prerequisites"
apt-get update -qq
apt-get install -y -qq curl tar ca-certificates >/dev/null

# --- detect runtime (Docker vs rootless Podman) ------------------------------
detect_podman_user() {
  if [[ -n "${PODMAN_USER:-}" ]]; then
    echo "$PODMAN_USER"
    return
  fi
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    echo "$SUDO_USER"
    return
  fi
  awk -F: '$3 >= 1000 && $1 != "nobody" { print $1; exit }' /etc/passwd || true
}

RUNTIME="docker"
TARGET_USER=""
SOCKET_PATH="/var/run/docker.sock"
STACKS_DIR="${HAWSER_STACKS_DIR:-/data/stacks}"
UNIT_AFTER="network-online.target docker.service"
UNIT_REQUIRES="Requires=docker.service"

if ! command -v docker >/dev/null 2>&1 && command -v podman >/dev/null 2>&1; then
  RUNTIME="podman"
  TARGET_USER="$(detect_podman_user)"
  if [[ -z "$TARGET_USER" ]] || ! id "$TARGET_USER" >/dev/null 2>&1; then
    echo "Podman detected, but target non-root user could not be determined (set PODMAN_USER)." >&2
    exit 1
  fi
  USER_UID="$(id -u "$TARGET_USER")"
  USER_HOME="$(getent passwd "$TARGET_USER" | cut -d: -f6)"
  SOCKET_PATH="/run/user/${USER_UID}/podman/podman.sock"
  STACKS_DIR="${HAWSER_STACKS_DIR:-${USER_HOME}/.local/share/hawser/stacks}"
  UNIT_AFTER="network-online.target"
  UNIT_REQUIRES=""
fi

echo "==> Runtime: ${RUNTIME} | Stacks dir: ${STACKS_DIR} | Socket: ${SOCKET_PATH}"

# --- collect Edge mode connection details -------------------------------------
DOCKHAND_SERVER_URL="${HAWSER_SERVER_URL:-}"
TOKEN="${HAWSER_TOKEN:-}"

if [[ -z "$DOCKHAND_SERVER_URL" ]]; then
  read -rp "Dockhand server URL (wss://<host>/api/hawser/connect): " DOCKHAND_SERVER_URL
fi
if [[ -z "$TOKEN" ]]; then
  read -rsp "Agent token (from Dockhand -> Settings -> Environments): " TOKEN
  echo
fi
if [[ -z "$DOCKHAND_SERVER_URL" || -z "$TOKEN" ]]; then
  echo "Both server URL and token are required for Edge mode." >&2
  exit 1
fi

# --- arch / os detection -------------------------------------------------------
OS="linux"
ARCH_RAW=$(uname -m)
case "$ARCH_RAW" in
  x86_64) ARCH="amd64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  armv7l|armv7|arm) ARCH="arm" ;;
  *) echo "Unsupported architecture: $ARCH_RAW" >&2; exit 1 ;;
esac

CURL=(curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors --connect-timeout 20)

echo "==> Fetching Hawser (${OS}/${ARCH}, version: ${VERSION})"
if [[ "$VERSION" == "latest" ]]; then
  LATEST_VERSION=$("${CURL[@]}" "https://api.github.com/repos/Finsys/hawser/releases/latest" 2>/dev/null \
    | grep '"tag_name"' | sed -E 's/.*"tag_name": *"v?([^"]+)".*/\1/' || true)
  if [[ -z "$LATEST_VERSION" ]]; then
    LATEST_VERSION=$("${CURL[@]}" -o /dev/null -w '%{url_effective}' "https://github.com/Finsys/hawser/releases/latest" \
      | sed -E 's|.*/tag/v?||' || true)
  fi
  if [[ -z "$LATEST_VERSION" ]]; then
    echo "Could not determine latest version" >&2
    exit 1
  fi
  echo "    Latest version: $LATEST_VERSION"
  DOWNLOAD_URL="https://github.com/Finsys/hawser/releases/download/v${LATEST_VERSION}/hawser_${LATEST_VERSION}_${OS}_${ARCH}.tar.gz"
else
  V="${VERSION#v}"
  DOWNLOAD_URL="https://github.com/Finsys/hawser/releases/download/v${V}/hawser_${V}_${OS}_${ARCH}.tar.gz"
fi

TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT
if [[ -n "${HAWSER_TARBALL:-}" ]]; then
  [[ -f "$HAWSER_TARBALL" ]] || { echo "Файл не найден: $HAWSER_TARBALL" >&2; exit 1; }
  echo "    Используется локальный архив: $HAWSER_TARBALL"
  cp "$HAWSER_TARBALL" "$TMP_DIR/hawser.tar.gz"
else
  "${CURL[@]}" "${HAWSER_DOWNLOAD_URL:-$DOWNLOAD_URL}" -o "$TMP_DIR/hawser.tar.gz"
fi
tar -xzf "$TMP_DIR/hawser.tar.gz" -C "$TMP_DIR"
install -m 755 "$TMP_DIR/hawser" "${INSTALL_DIR}/hawser"

# --- directories ---------------------------------------------------------------
echo "==> Creating directories"
mkdir -p "$CONFIG_DIR"
mkdir -p "$STACKS_DIR"
mkdir -p "${HAWSER_HOME}/.docker"

if [[ "$RUNTIME" == "podman" ]]; then
  chown -R "${TARGET_USER}:" "$STACKS_DIR"
fi

# --- config file (Edge mode) ----------------------------------------------------
if [[ -f "$CONFIG_FILE" ]]; then
  BACKUP="${CONFIG_FILE}.bak.$(date +%s)"
  echo "==> Existing config found, backing up to ${BACKUP}"
  cp "$CONFIG_FILE" "$BACKUP"
fi

echo "==> Writing ${CONFIG_FILE}"
cat > "$CONFIG_FILE" <<EOF
# Hawser Configuration - Edge Mode
# See https://github.com/Finsys/hawser for documentation
DOCKER_SOCKET=${SOCKET_PATH}
STACKS_DIR=${STACKS_DIR}
DOCKHAND_SERVER_URL=${DOCKHAND_SERVER_URL}
TOKEN=${TOKEN}
BIND_ADDRESS=127.0.0.1
EOF
chmod 600 "$CONFIG_FILE"

# --- systemd unit ----------------------------------------------------------------
echo "==> Installing systemd service"
USER_DIRECTIVE=""
RW_PATHS="${SOCKET_PATH} ${STACKS_DIR} ${HAWSER_HOME} /tmp"
if [[ "$RUNTIME" == "podman" ]]; then
  USER_DIRECTIVE="User=${TARGET_USER}"
  RW_PATHS="/run/user/${USER_UID}/podman ${STACKS_DIR} ${HAWSER_HOME} /tmp"
fi

cat > /etc/systemd/system/hawser.service <<EOF
[Unit]
Description=Hawser - Remote Agent for Dockhand
Documentation=https://github.com/Finsys/hawser
After=${UNIT_AFTER}
Wants=network-online.target
${UNIT_REQUIRES}

[Service]
Type=simple
${USER_DIRECTIVE}
ExecStart=${INSTALL_DIR}/hawser
Restart=always
RestartSec=10
EnvironmentFile=${CONFIG_FILE}
Environment=DOCKER_CONFIG=${HAWSER_HOME}/.docker
Environment=HOME=${HAWSER_HOME}

# Security hardening
NoNewPrivileges=false
ProtectSystem=strict
ProtectHome=false
ReadWritePaths=${RW_PATHS}

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now hawser

echo ""
echo "Hawser installed and running in Edge mode (${RUNTIME})."
echo "  Config:     ${CONFIG_FILE}"
echo "  Stacks dir: ${STACKS_DIR}"
echo "  Socket:     ${SOCKET_PATH}"
echo "  Status:     systemctl status hawser"
echo "  Logs:       journalctl -u hawser -f"
