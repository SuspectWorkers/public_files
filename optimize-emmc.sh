#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# optimize-emmc.sh — оптимизация для eMMC/SD: noatime, tmpfs только на /tmp,
# ограничение journald, TRIM и выбор compressed swap (zram vs zswap).
#
# Логика выбора (MEMORY_COMPRESSION=auto, по умолчанию):
#   * есть Armbian (armbian-zram-config)          -> zram (Armbian-ветка)
#   * есть быстрый диск (nvme/sd/vd) или swap на нём -> zswap (кэш перед диском)
#   * только eMMC (mmcblk) или swap только на eMMC  -> zram (без записей на eMMC)
#   * иначе                                        -> zram
# zram и zswap взаимоисключающи и никогда не включаются вместе.
#
# Переменные окружения:
#   MEMORY_COMPRESSION=auto|zram|zswap|off   (по умолчанию auto)
#   USE_ZRAM=true / USE_ZSWAP=true           (legacy, переопределяют режим)
#   ASSUME_YES=true                          (без вопросов, дефолты "да")
#   DISABLE_EMMC_SWAP=true|false|""          ("" = спросить; в zram-режиме)
#   DISABLE_DISK_SWAP=true                   (legacy: отключить ВЕСЬ дисковый swap)
#   ZRAM_PERCENTAGE=50                       (% RAM — размер zram-устройства)
#   ZRAM_MEM_LIMIT_PERCENTAGE=50             (% RAM — физический лимит сжатых данных)
#   ZRAM_ALGORITHM=lz4|lzo-rle|zstd|...      (пусто = авто: ARM lzo-rle, x86 zstd)
#   ZSWAP_COMPRESSOR=zstd
#   ZSWAP_MAX_POOL_PERCENT=20
#   ADD_TMPFS=true                           (tmpfs только на /tmp!)
#   JOURNAL_MAX_USE=64M
# ---------------------------------------------------------------------------
set -euo pipefail

MEMORY_COMPRESSION="${MEMORY_COMPRESSION:-auto}"
USE_ZRAM="${USE_ZRAM:-false}"
USE_ZSWAP="${USE_ZSWAP:-false}"
ASSUME_YES="${ASSUME_YES:-false}"
ZRAM_PERCENTAGE="${ZRAM_PERCENTAGE:-50}"
ZRAM_MEM_LIMIT_PERCENTAGE="${ZRAM_MEM_LIMIT_PERCENTAGE:-50}"
ZRAM_ALGORITHM="${ZRAM_ALGORITHM:-}"
ZSWAP_COMPRESSOR="${ZSWAP_COMPRESSOR:-zstd}"
ZSWAP_MAX_POOL_PERCENT="${ZSWAP_MAX_POOL_PERCENT:-20}"
ADD_TMPFS="${ADD_TMPFS:-true}"
JOURNAL_MAX_USE="${JOURNAL_MAX_USE:-64M}"
DISABLE_DISK_SWAP="${DISABLE_DISK_SWAP:-false}"
DISABLE_EMMC_SWAP="${DISABLE_EMMC_SWAP:-}"

if [[ $EUID -ne 0 ]]; then
  echo "Запустите от root (sudo bash $0)" >&2
  exit 1
fi

if [[ "$USE_ZRAM" == "true" && "$USE_ZSWAP" == "true" ]]; then
  echo "ERROR: USE_ZRAM и USE_ZSWAP взаимоисключающие — выберите что-то одно" >&2
  exit 1
fi
[[ "$USE_ZRAM" == "true" ]] && MEMORY_COMPRESSION=zram
[[ "$USE_ZSWAP" == "true" ]] && MEMORY_COMPRESSION=zswap
case "$MEMORY_COMPRESSION" in
  auto|zram|zswap|off) ;;
  *) echo "ERROR: MEMORY_COMPRESSION=$MEMORY_COMPRESSION (допустимо: auto|zram|zswap|off)" >&2; exit 1 ;;
esac

# --- helpers -----------------------------------------------------------------

# ans_yn "вопрос" y|n -> 0 если да, 1 если нет. ASSUME_YES или не-tty: дефолт.
ans_yn() {
  local prompt="$1" def="${2:-y}" ans=""
  local hint="Y/n"
  [[ "$def" == "n" ]] && hint="y/N"
  if [[ "$ASSUME_YES" == "true" ]]; then
    echo "    $prompt [$hint] -> да (ASSUME_YES)"
    return 0
  fi
  if [[ ! -t 0 ]]; then
    [[ "$def" == "y" ]] && return 0 || return 1
  fi
  while true; do
    read -rp "==> $prompt [$hint]: " ans || ans=""
    ans="${ans:-$def}"
    case "$(printf '%s' "$ans" | tr '[:upper:]' '[:lower:]')" in
      y|yes) return 0 ;;
      n|no) return 1 ;;
      *) echo "    Введите y или n" ;;
    esac
  done
}

# Отключить swap-устройства на eMMC и закомментировать их в fstab.
disable_emmc_swap() {
  local dev tmp
  echo "==> Отключаю swap на eMMC"
  while read -r dev _rest; do
    [[ "$dev" == "Filename" ]] && continue
    [[ "$dev" == /dev/mmcblk* ]] || continue
    echo "    swapoff $dev"
    swapoff "$dev" 2>/dev/null || echo "    WARN: swapoff $dev не удался (страницы не влезли в RAM?); в fstab отключено — подействует при ребуте" >&2
  done < /proc/swaps
  cp /etc/fstab "/etc/fstab.bak.$(date +%s)"
  tmp=$(mktemp /etc/fstab.XXXXXX)
  awk '$1 ~ /^\/dev\/mmcblk/ && $3 == "swap" {print "# " $0; next} {print $0}' /etc/fstab > "$tmp"
  cat "$tmp" > /etc/fstab
  rm -f "$tmp"
  # Примечание: swapfile на корневой eMMC-ФС этой правкой не покрывается (ищите строку swapfile вручную).
}

# Отключить весь дисковый swap (legacy DISABLE_DISK_SWAP=true).
disable_all_disk_swap() {
  echo "==> Отключаю весь дисковый swap"
  swapoff -a || true
  sed -i.bak."$(date +%s)" -E 's|^([^#].*[[:space:]]swap[[:space:]])|# \1|' /etc/fstab
}

# Ручной zram (fallback): setup-скрипт + oneshot-юнит. Параметры запекаются при генерации.
setup_zram_manual() {
  echo "==> ZRAM (ручной fallback): ${ZRAM_ALGORITHM}, device ${ZRAM_PERCENTAGE}% RAM"
  cat > /usr/local/sbin/zram-swap-setup.sh <<EOF
#!/usr/bin/env bash
set -euo pipefail
ALGO="${ZRAM_ALGORITHM}"
PERCENT=${ZRAM_PERCENTAGE}
MEM_LIMIT_PERCENT=${ZRAM_MEM_LIMIT_PERCENTAGE}
grep -q '^/dev/zram' /proc/swaps && exit 0
modprobe zram
DEV="\$(zramctl -f | sed 's|.*/||')"
avail="\$(tr -d '[]' < "/sys/block/\$DEV/comp_algorithm")"
for cand in "\$ALGO" lz4 lzo-rle zstd lzo; do
  case " \$avail " in *" \$cand "*) ALGO="\$cand"; break ;; esac
done
echo "\$ALGO" > "/sys/block/\$DEV/comp_algorithm"
total_kb=\$(awk '/^MemTotal:/{print \$2}' /proc/meminfo)
echo \$(( total_kb * 1024 * PERCENT / 100 )) > "/sys/block/\$DEV/disksize"
if [[ \$MEM_LIMIT_PERCENT -gt 0 ]]; then
  echo \$(( total_kb * 1024 * MEM_LIMIT_PERCENT / 100 )) > "/sys/block/\$DEV/mem_limit" 2>/dev/null || true
fi
mkswap "/dev/\$DEV" >/dev/null
swapon -p 100 "/dev/\$DEV"
EOF
  chmod +x /usr/local/sbin/zram-swap-setup.sh
  cat > /etc/systemd/system/zram-swap.service <<'EOF'
[Unit]
Description=ZRAM swap
After=local-fs.target
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/zram-swap-setup.sh

[Install]
WantedBy=swap.target
EOF
  systemctl daemon-reload
  systemctl enable --now zram-swap.service || true
}

setup_zram() {
  echo "==> ZRAM: algorithm=${ZRAM_ALGORITHM} device=${ZRAM_PERCENTAGE}% RAM mem_limit=${ZRAM_MEM_LIMIT_PERCENTAGE}% RAM"
  # zswap поверх zram = двойная компрессия. Гасим всегда.
  [[ -w /sys/module/zswap/parameters/enabled ]] && echo 0 > /sys/module/zswap/parameters/enabled 2>/dev/null || true
  echo 0 > /proc/sys/vm/page-cluster 2>/dev/null || true

  if [[ -x /usr/lib/armbian/armbian-zram-config ]]; then
    echo "    Ветка: Armbian (armbian-zram-config)"
    cp /etc/default/armbian-zram-config "/etc/default/armbian-zram-config.bak.$(date +%s)" 2>/dev/null || true
    cat > /etc/default/armbian-zram-config <<EOF
ENABLED=true
SWAP=true
ZRAM_PERCENTAGE=${ZRAM_PERCENTAGE}
MEM_LIMIT_PERCENTAGE=${ZRAM_MEM_LIMIT_PERCENTAGE}
SWAP_ALGORITHM=${ZRAM_ALGORITHM}
EOF
    # Старые zram-swap гасим, иначе рестарт службы добавит вторые устройства.
    while read -r dev _rest; do
      [[ "$dev" == /dev/zram* ]] || continue
      swapoff "$dev" 2>/dev/null || echo "    WARN: swapoff $dev не удался — новый конфиг применится при ребуте" >&2
    done < /proc/swaps
    systemctl restart armbian-zram-config.service 2>/dev/null || systemctl start armbian-zram-config.service 2>/dev/null || true
  else
    local gen=/usr/lib/systemd/system-generators/zram-generator
    if [[ ! -x "$gen" ]] && ans_yn "Установить systemd-zram-generator (apt)?" y; then
      export DEBIAN_FRONTEND=noninteractive
      apt-get update -qq && apt-get install -y -qq systemd-zram-generator || true
    fi
    if [[ -x "$gen" ]]; then
      echo "    Ветка: systemd-zram-generator"
      mkdir -p /etc/systemd
      cat > /etc/systemd/zram-generator.conf <<EOF
[zram0]
zram-size = ram * ${ZRAM_PERCENTAGE} / 100
compression-algorithm = ${ZRAM_ALGORITHM}
swap-priority = 100
EOF
      systemctl daemon-reload
      systemctl restart systemd-zram-setup@zram0.service 2>/dev/null || systemctl start systemd-zram-setup@zram0.service 2>/dev/null || true
    else
      echo "    Ветка: ручной fallback (нет ни Armbian, ни zram-generator)"
      setup_zram_manual
    fi
  fi

  if grep -q '^/dev/zram' /proc/swaps; then
    echo "    OK: zram swap активен"
  else
    echo "    WARN: zram swap не поднялся сейчас — проверьте journalctl, конфиг применится при ребуте" >&2
  fi

  if $HAS_EMMC_SWAP; then
    if [[ "$DISABLE_EMMC_SWAP" == "true" ]]; then
      disable_emmc_swap
    elif [[ -z "$DISABLE_EMMC_SWAP" ]] && ans_yn "Отключить также дисковый swap на eMMC (останется только RAM/zram)?" y; then
      disable_emmc_swap
    else
      echo "    Дисковый swap на eMMC оставляю как аварийный (низкий приоритет)"
    fi
  fi
}

setup_zswap() {
  echo "==> ZSWAP: compressor=${ZSWAP_COMPRESSOR} max_pool_percent=${ZSWAP_MAX_POOL_PERCENT}"
  if ! $HAS_ANY_SWAP; then
    echo "    WARN: дискового swap нет — zswap без backing swap почти бесполезен, создайте swapfile/партицию" >&2
  fi
  if [[ -d /sys/module/zswap/parameters ]]; then
    if [[ -f /sys/module/zswap/parameters/compressor_avail ]] && ! grep -qw "$ZSWAP_COMPRESSOR" /sys/module/zswap/parameters/compressor_avail; then
      ZSWAP_COMPRESSOR=$(awk '{print $1}' /sys/module/zswap/parameters/compressor_avail)
      echo "    WARN: compressor ${ZSWAP_COMPRESSOR} недоступен, беру ${ZSWAP_COMPRESSOR}" >&2
    fi
    [[ -w /sys/module/zswap/parameters/compressor ]] && echo "$ZSWAP_COMPRESSOR" > /sys/module/zswap/parameters/compressor 2>/dev/null || true
    [[ -w /sys/module/zswap/parameters/max_pool_percent ]] && echo "$ZSWAP_MAX_POOL_PERCENT" > /sys/module/zswap/parameters/max_pool_percent 2>/dev/null || true
    [[ -w /sys/module/zswap/parameters/enabled ]] && echo 1 > /sys/module/zswap/parameters/enabled 2>/dev/null || true
  else
    echo "    WARN: /sys/module/zswap/parameters не найден (ядро может не поддерживать zswap)" >&2
  fi

  local params="zswap.enabled=1 zswap.compressor=${ZSWAP_COMPRESSOR} zswap.max_pool_percent=${ZSWAP_MAX_POOL_PERCENT}"
  if [[ -f /etc/default/grub ]] && command -v update-grub >/dev/null 2>&1; then
    if ! grep -q "zswap.enabled=" /etc/default/grub; then
      cp /etc/default/grub "/etc/default/grub.bak.$(date +%s)"
      sed -i "s/^GRUB_CMDLINE_LINUX_DEFAULT=\"\(.*\)\"/GRUB_CMDLINE_LINUX_DEFAULT=\"\1 ${params}\"/" /etc/default/grub
      update-grub || true
      echo "    Параметры zswap добавлены в GRUB"
    fi
  elif [[ -f /boot/armbianEnv.txt ]] && grep -q '^extraargs=' /boot/armbianEnv.txt && ! grep -q "zswap.enabled=" /boot/armbianEnv.txt; then
    cp /boot/armbianEnv.txt "/boot/armbianEnv.txt.bak.$(date +%s)"
    sed -i "s/^extraargs=\(.*\)$/extraargs=\1 ${params}/" /boot/armbianEnv.txt
    echo "    Параметры zswap добавлены в /boot/armbianEnv.txt (extraargs)"
  else
    echo "    NOTE: GRUB/armbianEnv не найдены — проверьте конфиг вашего загрузчика (extlinux/uEnv/cmdline), иначе zswap не переживёт ребут"
  fi
}

print_memory_state() {
  echo "--- /proc/swaps ---"
  cat /proc/swaps
  if [[ -x /usr/sbin/zramctl ]]; then echo "--- zramctl ---"; /usr/sbin/zramctl || true; fi
  printf 'zswap enabled: '
  cat /sys/module/zswap/parameters/enabled 2>/dev/null || echo "n/a"
}

# --- detection ---------------------------------------------------------------

HAS_EMMC=false HAS_FAST_DISK=false
HAS_ZRAM_SWAP=false HAS_EMMC_SWAP=false HAS_FAST_SWAP=false HAS_OTHER_SWAP=false HAS_ANY_SWAP=false
if command -v lsblk >/dev/null 2>&1; then
  while read -r dev type; do
    [[ "$type" == "disk" ]] || continue
    case "$dev" in
      mmcblk*) HAS_EMMC=true ;;
      nvme*|sd*|vd*|xvd*) HAS_FAST_DISK=true ;;
    esac
  done < <(lsblk -dn -o NAME,TYPE 2>/dev/null || true)
fi

while read -r file _rest; do
  [[ "$file" == "Filename" ]] && continue
  HAS_ANY_SWAP=true
  case "$file" in
    /dev/zram*) HAS_ZRAM_SWAP=true ;;
    /dev/mmcblk*) HAS_EMMC_SWAP=true ;;
    /dev/nvme*|/dev/sd*|/dev/vd*|/dev/xvd*) HAS_FAST_SWAP=true ;;
    /*)
      src=$(findmnt -no SOURCE "$(dirname "$file")" 2>/dev/null || true)
      case "$src" in
        /dev/mmcblk*) HAS_EMMC_SWAP=true ;;
        /dev/nvme*|/dev/sd*|/dev/vd*|/dev/xvd*) HAS_FAST_SWAP=true ;;
        *) HAS_OTHER_SWAP=true ;;
      esac ;;
    *) HAS_OTHER_SWAP=true ;;
  esac
done < /proc/swaps

HAS_ARMBIAN_ZRAM=false
[[ -x /usr/lib/armbian/armbian-zram-config ]] && HAS_ARMBIAN_ZRAM=true

# --- mode choice -------------------------------------------------------------

MODE_EXPLICIT=false
[[ "$MEMORY_COMPRESSION" != "auto" ]] && MODE_EXPLICIT=true
MODE="$MEMORY_COMPRESSION"
REASON=""
if [[ "$MODE" == "auto" ]]; then
  if $HAS_ARMBIAN_ZRAM; then
    MODE=zram; REASON="Armbian с встроенным zram"
  elif $HAS_FAST_DISK || $HAS_FAST_SWAP; then
    MODE=zswap; REASON="есть быстрый диск и/или swap на нём"
  elif $HAS_EMMC || $HAS_EMMC_SWAP; then
    MODE=zram; REASON="только eMMC — без записей на носитель"
  else
    MODE=zram; REASON="быстрых дисков не найдено"
  fi
fi

if [[ -z "$ZRAM_ALGORITHM" ]]; then
  case "$(uname -m)" in
    aarch64|arm*) ZRAM_ALGORITHM=lzo-rle ;;
    *) ZRAM_ALGORITHM=zstd ;;
  esac
fi

echo "==> Обнаружено:"
echo "    eMMC:            $HAS_EMMC"
echo "    быстрый диск:    $HAS_FAST_DISK"
echo "    swap на eMMC:    $HAS_EMMC_SWAP"
echo "    swap на быстром: $HAS_FAST_SWAP"
echo "    zram swap:       $HAS_ZRAM_SWAP"
echo "    Armbian zram:    $HAS_ARMBIAN_ZRAM"
echo "==> Режим compressed swap: $MODE ($REASON)"

if ! $MODE_EXPLICIT; then
  if [[ "$ASSUME_YES" != "true" && -t 0 ]]; then
    if ! ans_yn "Применить режим $MODE?" y; then
      while true; do
        read -rp "==> Режим (zram/zswap/off): " choice || break
        case "$choice" in
          zram|zswap|off) MODE="$choice"; break ;;
          *) echo "    Введите zram, zswap или off" ;;
        esac
      done
    fi
  elif [[ "$ASSUME_YES" != "true" ]]; then
    echo "    (неинтерактивный запуск — применяю $MODE без вопросов; принудительно: MEMORY_COMPRESSION=zram|zswap|off)"
  fi
fi

# --- 0. бэкап fstab ------------------------------------------------------------
echo "==> Бэкап /etc/fstab"
cp /etc/fstab "/etc/fstab.bak.$(date +%s)"

# --- 1. noatime для корневого раздела -----------------------------------------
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

# --- 2. tmpfs только для /tmp ---------------------------------------------------
# NB: /var/tmp намеренно НЕ tmpfs — это место для больших временных файлов
# (туда Podman стейджит blob'ы при пулле), маленький tmpfs там всё ломает.
if [[ "$ADD_TMPFS" == "true" ]]; then
  for mp_spec in "/tmp|size=512M"; do
    mp="${mp_spec%%|*}"
    sz="${mp_spec##*|}"
    if ! grep -qE "[[:space:]]${mp}[[:space:]]+tmpfs[[:space:]]" /etc/fstab; then
      echo "==> Добавляю tmpfs для ${mp} (${sz})"
      printf "tmpfs\t%s\ttmpfs\tdefaults,nosuid,nodev,noatime,%s\t0\t0\n" "$mp" "$sz" >> /etc/fstab
    fi
    mountpoint -q "$mp" 2>/dev/null || mount "$mp" 2>/dev/null || true
  done
fi

# --- 3. ограничение journald -----------------------------------------------------
echo "==> Настраиваю journald (SystemMaxUse=${JOURNAL_MAX_USE})"
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/emmc.conf <<EOF
[Journal]
RuntimeMaxUse=32M
SystemMaxUse=${JOURNAL_MAX_USE}
MaxRetentionSec=3day
EOF
systemctl restart systemd-journald 2>/dev/null || true

# --- 4. TRIM для eMMC --------------------------------------------------------------
if systemctl list-unit-files fstrim.timer --no-legend 2>/dev/null | grep -q "fstrim.timer"; then
  systemctl enable --now fstrim.timer >/dev/null 2>&1 || true
fi

# --- 5. compressed swap: zram или zswap --------------------------------------------
case "$MODE" in
  zram)
    setup_zram
    ;;
  zswap)
    setup_zswap
    ;;
  off)
    echo "==> MEMORY_COMPRESSION=off: zswap выключаю, zram/дисковый swap не трогаю"
    [[ -w /sys/module/zswap/parameters/enabled ]] && echo 0 > /sys/module/zswap/parameters/enabled 2>/dev/null || true
    ;;
esac

# --- 6. legacy: полное отключение дискового swap -------------------------------------
if [[ "$DISABLE_DISK_SWAP" == "true" ]]; then
  if [[ "$MODE" == "zswap" ]]; then
    echo "WARN: DISABLE_DISK_SWAP=true при режиме zswap игнорируется (zswap без backing swap бесполезен)" >&2
  else
    disable_all_disk_swap
  fi
fi

echo
echo "==> Готово. Итоговое состояние:"
bash -c 'findmnt -no TARGET,OPTIONS /'
print_memory_state
