#!/usr/bin/env bash
set -euo pipefail

echo "==> Блочные устройства (eMMC / SSD / USB)"
lsblk -d -o NAME,TYPE,SIZE,ROTA,TRAN,MODEL 2>/dev/null || lsblk

echo
echo "==> Монтирование / и опции"
findmnt -no TARGET,SOURCE,FSTYPE,OPTIONS / || true

echo
echo "==> Свободное место и tmpfs"
df -h / /tmp /var/tmp 2>/dev/null || df -h /

echo
echo "==> Журнал systemd (journald)"
journalctl --disk-usage 2>/dev/null || true

echo
echo "==> Таймер fstrim"
systemctl is-enabled fstrim.timer 2>/dev/null || true
systemctl is-active fstrim.timer 2>/dev/null || true

echo
echo "==> Swap и zswap"
cat /proc/swaps 2>/dev/null || true
if [[ -d /sys/module/zswap/parameters ]]; then
  for p in enabled compressor max_pool_percent zpool; do
    if [[ -r "/sys/module/zswap/parameters/${p}" ]]; then
      printf "  zswap.%s = %s\n" "$p" "$(cat "/sys/module/zswap/parameters/${p}")"
    fi
  done
else
  echo "  zswap модуль/параметры недоступны в /sys/module/zswap/parameters"
fi

echo
echo "==> Ресурс eMMC (EXT_CSD, нужен root и mmc-utils)"
if [[ $EUID -eq 0 ]] && command -v mmc >/dev/null 2>&1; then
  for dev in /dev/mmcblk[0-9]; do
    [[ -e "$dev" ]] || continue
    echo "--- $dev ---"
    mmc extcsd read "$dev" 2>/dev/null \
      | grep -E "EXT_CSD_REV|PRE_EOL_INFO|LIFE_TIME_EST|CACHE_CTRL|FFU" || true
  done
else
  echo "  Пропущено (запустите от root с установленным mmc-utils: apt install mmc-utils)"
fi
