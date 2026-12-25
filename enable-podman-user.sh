#!/bin/bash
set -euo pipefail

# Убедимся, что окружение user systemd доступно даже по SSH без активного TTY
USER_ID="$(id -u)"
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/${USER_ID}}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=${XDG_RUNTIME_DIR}/bus}"

if [ ! -S "${XDG_RUNTIME_DIR}/bus" ]; then
    echo "ERROR: user systemd bus not found at ${XDG_RUNTIME_DIR}/bus."
    echo "Check that linger is enabled: sudo loginctl enable-linger $(whoami)"
    exit 1
fi

echo "==> Reloading user systemd daemon..."
systemctl --user daemon-reload

# Включаем сокет / сервисы Podman (если присутствуют в дистрибутиве)
for unit in podman.socket podman-restart.service; do
    if systemctl --user list-unit-files "$unit" --no-legend 2>/dev/null | grep -q "$unit"; then
        echo "==> Enabling and starting ${unit}..."
        systemctl --user enable --now "$unit"
    fi
done

# Если используются Quadlet / сгенерированные юниты контейнеров или podman-compose сервисы
echo "==> Restarting Podman containers..."
if podman ps -a --format '{{.ID}}' | grep -q .; then
    # Перезапускаем запущенные и контейнеры с restart policy
    podman container restart --all || true
fi

# Если есть podman-compose.yml / compose.yaml в текущей директории — опционально поднять
if [ -f "compose.yaml" ] || [ -f "docker-compose.yml" ] || [ -f "podman-compose.yml" ]; then
    if command -v podman-compose >/dev/null 2>&1; then
        echo "==> Restarting compose stack in $(pwd)..."
        podman-compose up -d --force-recreate
    fi
fi

echo "==> Current Podman user units status:"
systemctl --user --no-pager --full status podman.socket podman-restart.service 2>/dev/null || true
