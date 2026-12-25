#!/usr/bin/env bash
set -euo pipefail

USE_ZSWAP="${USE_ZSWAP:-false}"
ZSWAP_COMPRESSOR="${ZSWAP_COMPRESSOR:-zstd}"
ZSWAP_MAX_POOL_PERCENT="${ZSWAP_MAX_POOL_PERCENT:-20}"
ADD_TMPFS="${ADD_TMPFS:-true}"
JOURNAL_MAX_USE="${JOURNAL_MAX_USE:-64M}"
DISABLE_DISK_SWAP="${DISABLE_DISK_SWAP:-false}"

if [[ $EUID -ne 0 ]]; then
  echo "Запустите от root (sudo bash $0)" >&2
  exit 1
fi

echo "==> Бэкап /etc/fstab"
cp /etc/fstab "/etc/fstab.bak.$(date +%s)"

# 1. noatime для корневого раздела (если ещё не задан)
ROOT_OPTS=$(findmnt -no OPTIONS / || true)
if [[ -n "$ROOT_OPTS" ]] && ! echo "$ROOT_OPTS" | grep -q "noatime"; then
  echo "==> Добавляю noatime к / в /etc/fstab"
  python3 - <<'PY'
from pathlib import Path
p = Path("/etc/fstab")
lines = p.read_text().splitlines(keepends=True)
out = []
for line in lines:
    stripped = line.strip()
    if not stripped or stripped.startswith("#"):
        out.append(line)
        continue
    parts = line.split()
    if len(parts) >= 4 and parts[1] == "/":
        opts = parts[3].split(",")
        if "noatime" not in opts and " relatime" not in parts[3]:
            opts = [o for o in opts if o != "relatime"]
            opts.append("noatime")
            parts[3] = ",".join(opts)
            line = "\t".join(parts) + ("\n" if line.endswith("\n") else "")
    out.append(line)
p.write_text("".join(out))
PY
  mount -o remount,noatime / 2>/dev/null || true
else
  echo "==> / уже содержит noatime (или не удалось определить)"
fi

# 2. tmpfs для /tmp и /var/tmp
if [[ "$ADD_TMPFS" == "true" ]]; then
  for mp_spec in "/tmp|size=512M" "/var/tmp|size=256M"; do
    mp="${mp_spec%%|*}"
    sz="${mp_spec##*|}"
    if ! grep -qE "[[:space:]]${mp}[[:space:]]+tmpfs[[:space:]]" /etc/fstab; then
      echo "==> Добавляю tmpfs для ${mp} (${sz})"
      printf "tmpfs\t%s\ttmpfs\tdefaults,nosuid,nodev,noatime,%s\t0\t0\n" "$mp" "$sz" >> /etc/fstab
    fi
    mountpoint -q "$mp" 2>/dev/null || mount "$mp" 2>/dev/null || true
  done
fi

# 3. Ограничение journald
echo "==> Настраиваю journald (SystemMaxUse=${JOURNAL_MAX_USE})"
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/emmc.conf <<EOF
[Journal]
RuntimeMaxUse=32M
SystemMaxUse=${JOURNAL_MAX_USE}
MaxRetentionSec=3day
EOF
systemctl restart systemd-journald 2>/dev/null || true

# 4. TRIM для eMMC
if systemctl list-unit-files fstrim.timer --no-legend 2>/dev/null | grep -q "fstrim.timer"; then
  systemctl enable --now fstrim.timer >/dev/null 2>&1 || true
fi

# 5. Опционально: отключить дисковый swap на eMMC
if [[ "$DISABLE_DISK_SWAP" == "true" ]]; then
  echo "==> Отключаю дисковый swap"
  swapoff -a || true
  sed -i.bak.$(date +%s) -E 's|^([^#].*[[:space:]]swap[[:space:]])|# \1|' /etc/fstab
fi

# 6. Опционально: включить zswap
if [[ "$USE_ZSWAP" == "true" ]]; then
  echo "==> Настраиваю zswap (compressor=${ZSWAP_COMPRESSOR}, max_pool_percent=${ZSWAP_MAX_POOL_PERCENT})"
  if [[ -d /sys/module/zswap/parameters ]]; then
    [[ -w /sys/module/zswap/parameters/compressor ]] && echo "$ZSWAP_COMPRESSOR" > /sys/module/zswap/parameters/compressor 2>/dev/null || true
    [[ -w /sys/module/zswap/parameters/max_pool_percent ]] && echo "$ZSWAP_MAX_POOL_PERCENT" > /sys/module/zswap/parameters/max_pool_percent 2>/dev/null || true
    [[ -w /sys/module/zswap/parameters/enabled ]] && echo "Y" > /sys/module/zswap/parameters/enabled 2>/dev/null || true
  else
    echo "    WARN: /sys/module/zswap/parameters не найден (ядро может не поддерживать zswap)" >&2
  fi

  # Персистентность через GRUB (если используется; на ARM ТВ-боксах/часте Chromebook загрузчик может быть другим)
  if [[ -f /etc/default/grub ]] && command -v update-grub >/dev/null 2>&1; then
    PARAMS="zswap.enabled=1 zswap.compressor=${ZSWAP_COMPRESSOR} zswap.max_pool_percent=${ZSWAP_MAX_POOL_PERCENT}"
    if ! grep -q "zswap.enabled=" /etc/default/grub; then
      cp /etc/default/grub "/etc/default/grub.bak.$(date +%s)"
      sed -i "s/^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"/GRUB_CMDLINE_LINUX_DEFAULT=\"\1 ${PARAMS}\"/" /etc/default/grub
      update-grub || true
      echo "    Параметры zswap добавлены в GRUB"
    fi
  else
    echo "    NOTE: GRUB не найден — для сохранения zswap после ребута проверьте конфиг вашего загрузчика (extlinux/uEnv/cmdline)"
  fi
fi

echo "==> Готово. Итоговая проверка:"
bash -c 'findmnt -no TARGET,OPTIONS /; cat /sys/module/zswap/parameters/enabled 2>/dev/null || true'
