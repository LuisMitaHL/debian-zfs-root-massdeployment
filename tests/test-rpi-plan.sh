#!/usr/bin/env bash
# Unit-ish test for the rpi MBR partition planner in zfs-stamp.sh.
set -euo pipefail
cd "$(dirname "$0")/.."

# Pull the helper functions out of the script verbatim. build_partition_plan is cut at the
# `local idx=0` line (the x86 path) and closed with a brace — only the rpi branch, which
# returns before that line, is under test.
eval "$(awk '/^size_to_sectors\(\) \{/,/^\}/' scripts/zfs-stamp.sh)"
eval "$(awk '/^aligned_disk_end_excl\(\) \{/,/^\}/' scripts/zfs-stamp.sh)"
eval "$(awk '/^build_partition_plan\(\) \{/{f=1} f{print} f && /^  local idx=0/{exit;}' scripts/zfs-stamp.sh; echo '}')"

# Fake a 64 GiB disk with 512-byte logical sectors; tests can override the size/ss below.
FAKE_DISK=/dev/fake-disk
FAKE_DISK_BYTES=$((64 * 1024 * 1024 * 1024))
FAKE_DISK_SS=512
blockdev() {
  case "$1" in
    --getsize64) printf '%s\n' "$FAKE_DISK_BYTES" ;;
    --getss)     printf '%s\n' "$FAKE_DISK_SS" ;;
    *) return 1 ;;
  esac
}

fail=0
check() { # desc expected actual
  if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: expected [$2] got [$3]"; fail=1; fi
}

# --- size_to_sectors ---
check "512M -> sectors" "1048576" "$(size_to_sectors 512M)"
check "1G   -> sectors" "2097152" "$(size_to_sectors 1G)"
check "4G   -> sectors" "8388608" "$(size_to_sectors 4G)"
check "bare number passes through" "2048" "$(size_to_sectors 2048)"

plan() { # swap_mode
  BOOT_MODE=rpi ESP_SIZE=1G SWAP="$1" SWAP_SIZE=4G
  PART_ESP_IDX=""; PART_BIOS_IDX=""; PART_BOOT_IDX=""; PART_SWAP_IDX=""; PART_ZFS_IDX=""
  SFDISK_SCRIPT=""; SGDISK_ARGS=(stale)
  build_partition_plan "$FAKE_DISK"
}

# --- rpi, zram-only (default) ---
# 64 GiB = 134217728 512-byte sectors; last partition ends on a 4096-byte boundary.
out="$(plan none; printf '%s' "$SFDISK_SCRIPT")"
expected='label: dos
unit: sectors
start=2048, size=2097152, type=c, bootable
start=2099200, size=132118528, type=83'
check "zram-only: MBR script" "$expected" "$out"
plan none
check "zram-only: indices" "esp=1 swap= zfs=2" "esp=$PART_ESP_IDX swap=$PART_SWAP_IDX zfs=$PART_ZFS_IDX"
check "zram-only: SGDISK_ARGS empty" "" "${SGDISK_ARGS[*]}"

# --- rpi, ephemeral swap ---
out="$(plan ephemeral; printf '%s' "$SFDISK_SCRIPT")"
expected='label: dos
unit: sectors
start=2048, size=2097152, type=c, bootable
start=2099200, size=8388608, type=82
start=10487808, size=123729920, type=83'
check "ephemeral: MBR script" "$expected" "$out"
plan ephemeral
check "ephemeral: indices" "esp=1 swap=2 zfs=3" "esp=$PART_ESP_IDX swap=$PART_SWAP_IDX zfs=$PART_ZFS_IDX"

# --- alignment: non-aligned sizes still start and end on 4096-byte boundaries ---
FAKE_DISK_BYTES=$((64 * 1024 * 1024 * 1024 + 3 * 512))  # not a multiple of 4096
BOOT_MODE=rpi ESP_SIZE=513M SWAP=ephemeral SWAP_SIZE=4445M
PART_ESP_IDX=""; PART_SWAP_IDX=""; PART_ZFS_IDX=""; SFDISK_SCRIPT=""
build_partition_plan "$FAKE_DISK"
zstart="$(grep 'type=83' <<<"$SFDISK_SCRIPT" | sed 's/.*start=\([0-9]*\), size=\([0-9]*\).*/\1/')"
zsize="$(grep 'type=83' <<<"$SFDISK_SCRIPT" | sed 's/.*start=\([0-9]*\), size=\([0-9]*\).*/\2/')"
check "odd sizes: zfs start aligned to 4096" "0" "$(( zstart % 8 ))"
check "odd sizes: zfs end aligned to 4096" "0" "$(( (zstart + zsize) % 8 ))"
check "odd sizes: zfs end fits disk" "134217728" "$(( zstart + zsize ))"

# --- x86_64 ISO excludes rpi profiles (build-live.sh filter) ---
is_rpi_profile() { grep -qE '^[[:space:]]*BOOT_MODE=.*rpi' "$1"; }
is_rpi_profile profiles/rpi4-usb.conf && rpi_excluded=yes || rpi_excluded=no
is_rpi_profile profiles/mini-single.conf && mini_excluded=yes || mini_excluded=no
check "rpi profile excluded from x86 ISO" "yes" "$rpi_excluded"
check "x86 profile kept on x86 ISO" "no" "$mini_excluded"

exit "$fail"
