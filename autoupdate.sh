#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Автообновление системы (ядро + Docker / Podman) и Hawser для Debian/Ubuntu.
# ---------------------------------------------------------------------------
set -euo pipefail

AUTO_REBOOT="${AUTO_REBOOT:-true}"
REBOOT_TIME="${REBOOT_TIME:-04:00}"
PRUNE_DOCKER="${PRUNE_DOCKER:-true}"
HAWSER_UPDATE_TIME="${HAWSER_UPDATE_TIME:-03:30}"
HAWSER_UPDATE_DELAY="${HAWSER_UPDATE_DELAY:-30m}"

UPDATER=/usr/local/sbin/hawser-update.sh

if [[ $EUID -ne 0 ]]; then
  echo "Запустите от root (sudo bash $0)" >&2
  exit 1
fi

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

run_as_user_systemd() {
  local user="$1"
  shift
  local uid runtime_dir bus_addr
  uid=$(id -u "$user")
  runtime_dir="/run/user/${uid}"
  bus_addr="unix:path=${runtime_dir}/bus"

  if [[ -S "${runtime_dir}/bus" ]]; then
    su - "$user" -c "export XDG_RUNTIME_DIR='${runtime_dir}' DBUS_SESSION_BUS_ADDRESS='${bus_addr}'; $*"
  else
    echo "    WARN: user systemd bus для ${user} не найден" >&2
    return 1
  fi
}

# --- определение ОС ---------------------------------------------------------
. /etc/os-release
case "${ID}" in
  debian|ubuntu) OS_FAMILY="${ID}" ;;
  *)
    case "${ID_LIKE:-}" in
      *ubuntu*) OS_FAMILY="ubuntu" ;;
      *debian*) OS_FAMILY="debian" ;;
      *) echo "Unsupported OS: ${ID}" >&2; exit 1 ;;
    esac
    ;;
esac
echo "==> ${PRETTY_NAME:-$ID}: профиль ${OS_FAMILY}"

# --- unattended-upgrades -----------------------------------------------------
echo "==> Установка unattended-upgrades"
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y -qq unattended-upgrades apt-listchanges ca-certificates curl tar >/dev/null

if [[ "$OS_FAMILY" == "ubuntu" ]]; then
  ORIGINS='    "origin=Ubuntu,archive=${distro_codename}";
    "origin=Ubuntu,archive=${distro_codename}-security";
    "origin=Ubuntu,archive=${distro_codename}-updates";
    "origin=UbuntuESMApps,archive=${distro_codename}-apps-security";
    "origin=UbuntuESM,archive=${distro_codename}-infra-security";'
else
  ORIGINS='    "origin=Debian,codename=${distro_codename},label=Debian";
    "origin=Debian,codename=${distro_codename}-security,label=Debian-Security";
    "origin=Debian,codename=${distro_codename}-updates";'
fi

if grep -rqs "download.docker.com" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
  ORIGINS="${ORIGINS}
    \"origin=Docker,label=Docker CE\";"
  echo "    Docker-репозиторий найден: docker-ce будет обновляться автоматически"
fi

# Если подключён внешний репозиторий Podman (например, OBS/Kubic) — разрешаем его в unattended-upgrades
if grep -rqsE "download\.opensuse\.org|kubic|containers" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
  ORIGINS="${ORIGINS}
    \"origin=devel:kubic:libcontainers:unstable\";
    \"origin=Podman\";"
  echo "    Репозиторий Podman найден: добавлен в Origins-Pattern"
fi

echo "==> Запись /etc/apt/apt.conf.d/52autoupdate-custom"
cat > /etc/apt/apt.conf.d/52autoupdate-custom <<EOF
// Создано autoupdate.sh
Unattended-Upgrade::Origins-Pattern {
${ORIGINS}
};

Unattended-Upgrade::Automatic-Reboot "false";

Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-New-Unused-Dependencies "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
EOF

cat > /etc/apt/apt.conf.d/20auto-upgrades <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
APT::Periodic::AutocleanInterval "7";
EOF

systemctl enable --now unattended-upgrades >/dev/null 2>&1 || true
systemctl enable --now apt-daily.timer apt-daily-upgrade.timer >/dev/null 2>&1 || true

# --- Docker или Podman (только автообновление) ------------------------------
CONTAINER_ENGINE="none"
TARGET_PODMAN_USER="$(detect_podman_user)"

if command -v docker >/dev/null 2>&1; then
  CONTAINER_ENGINE="docker"
  DAEMON_JSON=/etc/docker/daemon.json
  mkdir -p /etc/docker
  if [[ ! -s "$DAEMON_JSON" ]]; then
    echo "==> Docker: включаю live-restore"
    echo '{ "live-restore": true }' > "$DAEMON_JSON"
    systemctl reload docker 2>/dev/null || true
  elif grep -q '"live-restore"' "$DAEMON_JSON"; then
    echo "==> Docker: live-restore уже задан в ${DAEMON_JSON}"
  elif command -v python3 >/dev/null 2>&1; then
    echo "==> Docker: добавляю live-restore в существующий ${DAEMON_JSON}"
    cp "$DAEMON_JSON" "${DAEMON_JSON}.bak.$(date +%s)"
    python3 - "$DAEMON_JSON" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p))
d["live-restore"] = True
json.dump(d, open(p, "w"), indent=2)
PY
    systemctl reload docker 2>/dev/null || true
  else
    echo "==> Docker: добавьте \"live-restore\": true в ${DAEMON_JSON} вручную (нет python3)"
  fi
elif command -v podman >/dev/null 2>&1; then
  CONTAINER_ENGINE="podman"
  echo "==> Podman найден: автообновление пакета через apt/unattended-upgrades включено"

  if [[ -n "$TARGET_PODMAN_USER" ]] && id "$TARGET_PODMAN_USER" >/dev/null 2>&1; then
    if command -v loginctl >/dev/null 2>&1; then
      loginctl enable-linger "$TARGET_PODMAN_USER" || true
    fi
    run_as_user_systemd "$TARGET_PODMAN_USER" "systemctl --user daemon-reload && systemctl --user enable --now podman.socket podman-auto-update.timer" || true
  fi
else
  echo "==> Ни Docker, ни Podman не найдены (обновляются только пакеты ОС)"
fi

# --- Перезагрузка после обновлений (+ prune docker/podman) ----------------
REBOOT_SCRIPT=/usr/local/sbin/autoupdate-reboot.sh

if [[ "$AUTO_REBOOT" == "true" ]]; then
  echo "==> Настройка автоперезагрузки в ${REBOOT_TIME} (prune: ${PRUNE_DOCKER}, engine: ${CONTAINER_ENGINE})"

  {
    echo '#!/usr/bin/env bash'
    echo "PRUNE_DOCKER=${PRUNE_DOCKER}"
    echo "CONTAINER_ENGINE=${CONTAINER_ENGINE}"
    echo "PODMAN_USER=${TARGET_PODMAN_USER}"
    cat <<'RBEOF'
set -uo pipefail

if [[ ! -f /var/run/reboot-required ]]; then
  echo "Перезагрузка не требуется"
  exit 0
fi

if [[ "$PRUNE_DOCKER" == "true" ]]; then
  if [[ "$CONTAINER_ENGINE" == "docker" ]] && command -v docker >/dev/null 2>&1; then
    echo "==> docker system prune -af"
    timeout 600 docker system prune -af || echo "docker prune не выполнен (продолжаю)" >&2
  elif [[ "$CONTAINER_ENGINE" == "podman" ]] && command -v podman >/dev/null 2>&1; then
    echo "==> podman system prune -af"
    if [[ -n "$PODMAN_USER" && "$PODMAN_USER" != "root" ]]; then
      uid=$(id -u "$PODMAN_USER")
      runtime_dir="/run/user/${uid}"
      timeout 600 su - "$PODMAN_USER" -c "XDG_RUNTIME_DIR='${runtime_dir}' DBUS_SESSION_BUS_ADDRESS='unix:path=${runtime_dir}/bus' podman system prune -af" || true
    else
      timeout 600 podman system prune -af || true
    fi
  fi
fi

echo "==> Перезагрузка"
systemctl reboot
RBEOF
  } > "$REBOOT_SCRIPT"
  chmod 755 "$REBOOT_SCRIPT"

  cat > /etc/systemd/system/autoupdate-reboot.service <<EOF
[Unit]
Description=Reboot after updates (with optional container prune)
After=hawser-update.service unattended-upgrades.service

[Service]
Type=oneshot
ExecStart=${REBOOT_SCRIPT}
EOF

  cat > /etc/systemd/system/autoupdate-reboot.timer <<EOF
[Unit]
Description=Daily reboot check after updates

[Timer]
OnCalendar=*-*-* ${REBOOT_TIME}
Persistent=false

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now autoupdate-reboot.timer
else
  echo "==> Автоперезагрузка отключена"
  systemctl disable --now autoupdate-reboot.timer >/dev/null 2>&1 || true
fi

# --- Hawser: скрипт обновления + systemd ------------------------------------
if [[ -x /usr/local/bin/hawser || -f /etc/systemd/system/hawser.service ]]; then
  echo "==> Hawser найден: настраиваю автообновление"

  mkdir -p /var/lib/hawser
  cat > "$UPDATER" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

case "$(uname -m)" in
  x86_64) ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  armv7l|armv7|arm) ARCH=arm ;;
  *) echo "Unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

BIN=/usr/local/bin/hawser
STATE=/var/lib/hawser/version

CURL=(curl -fsSL --retry 5 --retry-delay 10 --retry-all-errors --connect-timeout 20)

LATEST=$("${CURL[@]}" "https://api.github.com/repos/Finsys/hawser/releases/latest" 2>/dev/null \
  | grep '"tag_name"' | sed -E 's/.*"tag_name": *"v?([^"]+)".*/\1/' || true)
if [[ -z "$LATEST" ]]; then
  LATEST=$("${CURL[@]}" -o /dev/null -w '%{url_effective}' "https://github.com/Finsys/hawser/releases/latest" \
    | sed -E 's|.*/tag/v?||' || true)
fi
[[ -n "$LATEST" ]] || { echo "Не удалось определить последнюю версию" >&2; exit 1; }

CURRENT=$(cat "$STATE" 2>/dev/null || true)
if [[ "$CURRENT" == "$LATEST" ]]; then
  echo "Hawser актуален (${LATEST})"
  exit 0
fi
echo "Обновление Hawser: ${CURRENT:-неизвестно} -> ${LATEST}"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
"${CURL[@]}" "https://github.com/Finsys/hawser/releases/download/v${LATEST}/hawser_${LATEST}_linux_${ARCH}.tar.gz" -o "$TMP/hawser.tar.gz"
tar -xzf "$TMP/hawser.tar.gz" -C "$TMP"
[[ -f "$TMP/hawser" ]] || { echo "В архиве нет бинарника hawser" >&2; exit 1; }

[[ -f "$BIN" ]] && cp "$BIN" "${BIN}.prev"
install -m 755 "$TMP/hawser" "$BIN"
systemctl restart hawser
sleep 5

if systemctl is-active --quiet hawser; then
  echo "$LATEST" > "$STATE"
  echo "Hawser обновлён до ${LATEST}"
else
  echo "Новая версия не стартует, откат" >&2
  if [[ -f "${BIN}.prev" ]]; then
    install -m 755 "${BIN}.prev" "$BIN"
    systemctl restart hawser || true
  fi
  exit 1
fi
EOF
  chmod 755 "$UPDATER"

  cat > /etc/systemd/system/hawser-update.service <<EOF
[Unit]
Description=Update Hawser agent
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=${UPDATER}
EOF

  cat > /etc/systemd/system/hawser-update.timer <<EOF
[Unit]
Description=Daily Hawser update

[Timer]
OnCalendar=*-*-* ${HAWSER_UPDATE_TIME}
RandomizedDelaySec=${HAWSER_UPDATE_DELAY}
Persistent=true

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now hawser-update.timer
  echo "    Первый запуск проверки..."
  systemctl start hawser-update.service || echo "    (проверьте: journalctl -u hawser-update)"
else
  echo "==> Hawser не найден, пропускаю"
fi

echo
echo "==> Проверка unattended-upgrades (dry-run)"
unattended-upgrade --dry-run 2>&1 | tail -n 5 || true

echo
echo "Готово. Движок контейнеров: ${CONTAINER_ENGINE}"
