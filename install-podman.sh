#!/bin/bash
set -euo pipefail

# Detect OS (debian / ubuntu, including derivatives)
. /etc/os-release
case "${ID}" in
    debian|ubuntu) PODMAN_OS="${ID}" ;;
    *)
        case "${ID_LIKE:-}" in
            *ubuntu*) PODMAN_OS="ubuntu" ;;
            *debian*) PODMAN_OS="debian" ;;
            *) echo "Unsupported OS: ${ID}"; exit 1 ;;
        esac
        ;;
esac

CODENAME="${UBUNTU_CODENAME:-${VERSION_CODENAME:-}}"
TARGET_USER="${1:-${SUDO_USER:-$(whoami)}}"

if ! id "$TARGET_USER" >/dev/null 2>&1; then
    echo "User not found: ${TARGET_USER}"
    exit 1
fi

echo "==> Detected ${PRETTY_NAME:-$ID} (${PODMAN_OS} / ${CODENAME:-n/a})"
echo "==> Target user for linger & rootless setup: ${TARGET_USER}"

export DEBIAN_FRONTEND=noninteractive
apt-get update
apt-get install -y ca-certificates curl gnupg uidmap slirp4netns fuse-overlayfs

# Попытка установить podman и podman-compose из репозиториев дистрибутива
apt-get install -y podman || true
if apt-cache show podman-compose >/dev/null 2>&1; then
    apt-get install -y podman-compose
fi

# Fallback для свежих Ubuntu/Debian (например, если в apt нет podman или podman-compose)
if ! command -v podman >/dev/null 2>&1; then
    if [ -n "$CODENAME" ]; then
        echo "==> Trying Kubic/OBS Podman repo fallback..."
        install -m 0755 -d /etc/apt/keyrings
        curl -fsSL "https://download.opensuse.org/repositories/devel:/kubic:/libcontainers:/unstable/xUbuntu_${VERSION_ID}/Release.key" \
            | gpg --dearmor -o /etc/apt/keyrings/kubic.gpg 2>/dev/null || true
        if [ -s /etc/apt/keyrings/kubic.gpg ]; then
            echo "deb [signed-by=/etc/apt/keyrings/kubic.gpg] https://download.opensuse.org/repositories/devel:/kubic:/libcontainers:/unstable/xUbuntu_${VERSION_ID}/ /" \
                > /etc/apt/sources.list.d/kubic.list
            apt-get update && apt-get install -y podman || true
        fi
    fi
fi

if ! command -v podman-compose >/dev/null 2>&1; then
    echo "==> podman-compose not in apt, installing via pipx/pip..."
    if apt-cache show pipx >/dev/null 2>&1; then
        apt-get install -y pipx
        su - "$TARGET_USER" -c "pipx ensurepath && pipx install podman-compose" || true
    elif apt-cache show python3-pip >/dev/null 2>&1; then
        apt-get install -y python3-pip
        pip3 install --break-system-packages podman-compose
    fi
fi

# Разрешаем непривилегированный бинд портов от 80 (нужно для rootless reverse-proxy / web)
echo "==> Configuring unprivileged port start (80)"
echo "net.ipv4.ip_unprivileged_port_start=80" | tee /etc/sysctl.d/99-podman-ports.conf >/dev/null
sysctl --system >/dev/null

# Проверка subuid/subgid для rootless Podman
if ! grep -q "^${TARGET_USER}:" /etc/subuid 2>/dev/null; then
    usermod --add-subuids 100000-165535 --add-subgids 100000-165535 "$TARGET_USER"
fi

# Включаем lingering (чтобы user systemd и контейнеры жили после выхода из сессии)
if command -v loginctl >/dev/null 2>&1; then
    loginctl enable-linger "$TARGET_USER"
    echo "==> Linger enabled for ${TARGET_USER}"
else
    echo "WARN: loginctl not found, enable linger manually"
fi

echo "==> Done. Podman version: $(podman --version || echo 'not installed')"
