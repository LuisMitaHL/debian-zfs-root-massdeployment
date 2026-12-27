#!/usr/bin/env bash
# zfs-install.sh — interactive front-end for scripts/zfs-stamp.sh.
#
# Ships in /home/user on the x86_64 live ISO next to install.seed. It reads the
# seed as placeholder/default data, asks for every per-machine and hardware
# decision (disks, RAID/single, BIOS/UEFI, AES vs Adiantum, LUKS sector size,
# swap, user, keys, ...), writes a clean profile + seed pair under
# ~/zfs-install/, and then runs zfs-stamp.sh --apply --yes.
#
# Seed = per-machine settings (hostname, network, users, keys).
# Profile = hardware/storage policy (disks, topology, boot mode, encryption).
# zfs-stamp.sh sources both files; they must stay separate.

set -Eeuo pipefail

SCRIPT_NAME="${0##*/}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# --------------------------------------------------------------------------- defaults

# Per-machine seed values (overridden by the seed file)
HOSTNAME=""
ADDRESS="dhcp"
IPV4=""
CIDR=""
GATEWAY=""
DNS=""
SERIAL_CONSOLE=""
USERNAME=""
USER_PASSWORD_HASH=""
USER_AUTHORIZED_KEYS=""
USER_SHELL="/bin/bash"
DROPBEAR_AUTHORIZED_KEYS=""
LUKS_KEYFILE=""

# Hardware/profile values
PROFILE_NAME=""
CLASS=""
TOPOLOGY=""
BOOT_MODE=""
DISKS=()
POOL="rpool"
ESP_SIZE="1G"
BOOT_SIZE="2G"
BIOS_SIZE="1M"
CRYPT="yes"
LUKS_CIPHER=""
LUKS_SECTOR_SIZE=""
SWAP=""
SWAP_SIZE=""
SWAP_CIPHER=""
SWAP_SECTOR_SIZE=""
ZSWAP="no"
ZRAM="no"
ZRAM_SIZE="ram / 2"

LUKS_PASSPHRASE=""
SEED_FILE="$SCRIPT_DIR/install.seed"
OUT_DIR=""
PROFILE_OUT=""
SEED_OUT=""
DRY_RUN=0
GOLDEN_STREAM="${GOLDEN_STREAM:-/media/carrier/rpool.stream.zst}"
BOOT_PAYLOAD="${BOOT_PAYLOAD:-/media/carrier/boot.tar.zst}"
CARRIER_MOUNT=""
USB_ENTRIES=()
USB_CANDIDATES=()

BYID="${BYID:-/dev/disk/by-id}"
MENU_ALIAS=()
MENU_NODE=()
PICKED=()
declare -A NODE_ALIASES=()
declare -A NODE_INFO=()

# --------------------------------------------------------------------------- output helpers

c_reset=$'\033[0m'; c_red=$'\033[31m'; c_grn=$'\033[32m'; c_yel=$'\033[33m'; c_blu=$'\033[34m'
info() { printf '%s[info]%s %s\n' "$c_blu" "$c_reset" "$*" >&2; }
ok()   { printf '%s[ ok ]%s %s\n' "$c_grn" "$c_reset" "$*" >&2; }
warn() { printf '%s[warn]%s %s\n' "$c_yel" "$c_reset" "$*" >&2; }
die()  { printf '%s[fail]%s %s\n' "$c_red" "$c_reset" "$*" >&2; exit 1; }

usage() {
  cat >&2 <<EOF
Usage: $SCRIPT_NAME [--seed <file>] [--output-dir <dir>] [--dry-run]

  --seed <file>       per-machine seed file (default: $SCRIPT_DIR/install.seed)
  --output-dir <dir>  where generated profile.conf/seed.conf/luks.key are written
                      (default: \$HOME/zfs-install of the invoking user)
  --dry-run           write the files and print the zfs-stamp command; do not install
  -h, --help          this text
EOF
  exit "${1:-0}"
}

parse_args() {
  while (( $# )); do
    case "$1" in
      --seed)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "--seed requires a file"
        SEED_FILE="$2"; shift 2 ;;
      --output-dir)
        (( $# >= 2 )) && [[ -n "$2" ]] || die "--output-dir requires a directory"
        OUT_DIR="$2"; shift 2 ;;
      --dry-run)    DRY_RUN=1; shift ;;
      -h|--help)    usage 0 ;;
      *) die "unknown argument: $1" ;;
    esac
  done
}

# --------------------------------------------------------------------------- input helpers

# prompt VAR "Question" [default]
# Empty input takes the default; pressing Enter with an empty default leaves empty.
prompt() {
  local __var=$1 question=$2 default=${3-} answer
  if [[ -n "$default" ]]; then
    read -r -p "$question [$default]: " answer || die "input closed"
  else
    read -r -p "$question: " answer || die "input closed"
  fi
  [[ -n "$answer" ]] || answer="$default"
  printf -v "$__var" '%s' "$answer"
}

prompt_secret() {
  local __var=$1 question=$2 answer
  read -r -s -p "$question: " answer || die "input closed"
  printf '\n' >&2
  printf -v "$__var" '%s' "$answer"
}

confirm() {
  local question=$1 default=${2:-y} answer hint
  if [[ "$default" == y ]]; then hint="Y/n"; else hint="y/N"; fi
  while true; do
    read -r -p "$question [$hint]: " answer || die "input closed"
    answer="${answer:-$default}"
    case "${answer,,}" in
      y|yes) return 0 ;;
      n|no)  return 1 ;;
      *) warn "please answer y or n" ;;
    esac
  done
}

is_ipv4() {
  local ip="$1" octet
  [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
  local IFS=.
  for octet in $ip; do
    (( 10#$octet <= 255 )) || return 1
  done
  return 0
}

normalize_cipher() {
  case "$1" in
    aes|aes-xts|aes-xts-plain64)
      printf '%s' "aes-xts-plain64" ;;
    adiantum|xchacha12|xchacha12,aes-adiantum|xchacha12,aes-adiantum-plain64)
      printf '%s' "xchacha12,aes-adiantum-plain64" ;;
    *)
      printf '%s' "$1" ;;
  esac
}

detect_aes() {
  [[ -r /proc/cpuinfo ]] && grep -qw aes /proc/cpuinfo 2>/dev/null
}

suggest_cipher() {
  if detect_aes; then
    printf '%s' "aes-xts-plain64"
  else
    printf '%s' "xchacha12,aes-adiantum-plain64"
  fi
}

# --------------------------------------------------------------------------- carrier USB

# Parse one KEY="value" field from `lsblk -P` output. Values may contain spaces.
lsblk_field() {
  local line="$1" key="$2"
  if [[ "$line" =~ (^|[[:space:]])${key}=\"([^\"]*)\" ]]; then
    printf '%s' "${BASH_REMATCH[2]}"
  fi
}

lsblk_entries() {
  if command -v lsblk >/dev/null 2>&1; then
    lsblk -P -o PATH,PKNAME,TYPE,TRAN,RM,FSTYPE,LABEL,SIZE,MOUNTPOINT 2>/dev/null || true
  fi
}

# Find every USB/removable disk and its partitions. Build:
#   USB_ENTRIES    = path|type|size|fstype|label|mountpoint   (for display)
#   USB_CANDIDATES = path|fstype|label|mountpoint             (mountable partitions,
#                     label CARRIER first)
usb_scan() {
  USB_ENTRIES=()
  USB_CANDIDATES=()
  local -a lines=()
  local line path pk type tran rm fstype label size mnt
  local -A usb_disks=()

  mapfile -t lines < <(lsblk_entries)
  ((${#lines[@]})) || return 0

  # First pass: identify USB/removable whole disks by kernel name (sdb, sdc, ...).
  for line in "${lines[@]}"; do
    path="$(lsblk_field "$line" PATH)"
    type="$(lsblk_field "$line" TYPE)"
    tran="$(lsblk_field "$line" TRAN)"
    rm="$(lsblk_field "$line" RM)"
    if [[ "$type" == "disk" && ( "$tran" == "usb" || "$rm" == "1" ) ]]; then
      usb_disks["${path##*/}"]=1
    fi
  done

  local -a cand_carrier=() cand_other=()
  local is_usb entry
  for line in "${lines[@]}"; do
    path="$(lsblk_field "$line" PATH)"
    pk="$(lsblk_field "$line" PKNAME)"
    type="$(lsblk_field "$line" TYPE)"
    tran="$(lsblk_field "$line" TRAN)"
    rm="$(lsblk_field "$line" RM)"
    fstype="$(lsblk_field "$line" FSTYPE)"
    label="$(lsblk_field "$line" LABEL)"
    size="$(lsblk_field "$line" SIZE)"
    mnt="$(lsblk_field "$line" MOUNTPOINT)"
    is_usb=0
    if [[ "$type" == "disk" ]]; then
      [[ -n "${usb_disks[${path##*/}]:-}" ]] && is_usb=1
    elif [[ "$type" == "part" ]]; then
      [[ -n "${usb_disks[$pk]:-}" ]] && is_usb=1
    fi
    ((is_usb)) || continue

    USB_ENTRIES+=("$path|$type|$size|$fstype|$label|$mnt")

    case "$fstype" in
      ""|swap|crypto_LUKS|linux_raid_member|LVM2_member|zfs_member)
        continue ;;
    esac
    entry="$path|$fstype|$label|$mnt"
    if [[ "${label^^}" == "CARRIER" ]]; then
      cand_carrier+=("$entry")
    else
      cand_other+=("$entry")
    fi
  done
  USB_CANDIDATES=("${cand_carrier[@]}" "${cand_other[@]}")
}

print_usb_devices() {
  printf 'Detected USB/removable devices:\n' >&2
  if ((${#USB_ENTRIES[@]} == 0)); then
    printf '  (none)\n' >&2
    return 0
  fi
  local entry path type size fstype label mnt
  for entry in "${USB_ENTRIES[@]}"; do
    IFS='|' read -r path type size fstype label mnt <<<"$entry"
    printf '  %-14s %-4s %-7s %-8s %-16s %s\n' \
      "$path" "$type" "${size:-?}" "${fstype:--}" "${label:--}" "${mnt:--}" >&2
  done
}

is_mounted() {
  mountpoint -q "$1" 2>/dev/null
}

carrier_has_golden() {
  local mp="$1"
  [[ -d "$mp" && -r "$mp/rpool.stream.zst" && -r "$mp/boot.tar.zst" ]]
}

use_carrier_mount() {
  local mp="$1"
  CARRIER_MOUNT="$mp"
  GOLDEN_STREAM="$mp/rpool.stream.zst"
  BOOT_PAYLOAD="$mp/boot.tar.zst"
  ok "golden image found on carrier at $mp"
}

# Try one candidate partition (already mounted or mount read-only at /media/carrier).
try_mount_carrier_partition() {
  local entry="$1"
  local path fstype label mnt mp
  IFS='|' read -r path fstype label mnt <<<"$entry"

  if [[ -n "$mnt" && "$mnt" != "[SWAP]" && -d "$mnt" ]]; then
    if carrier_has_golden "$mnt"; then
      use_carrier_mount "$mnt"
      return 0
    fi
    return 1
  fi

  if is_mounted /media/carrier; then
    if carrier_has_golden /media/carrier; then
      use_carrier_mount /media/carrier
      return 0
    fi
    mp="/run/zfs-install-carrier-${path##*/}"
  else
    mp="/media/carrier"
  fi

  mkdir -p "$mp" 2>/dev/null || return 1
  if mount -o ro "$path" "$mp" 2>/dev/null || mount "$path" "$mp" 2>/dev/null; then
    if carrier_has_golden "$mp"; then
      use_carrier_mount "$mp"
      return 0
    fi
    info "USB $path (${fstype:-unknown fs}${label:+, label $label}) has no golden files"
    umount "$mp" 2>/dev/null || true
    rmdir "$mp" 2>/dev/null || true
  else
    warn "could not mount USB device $path (${fstype:-unknown fs})"
    rmdir "$mp" 2>/dev/null || true
  fi
  return 1
}

# Ask for the carrier stick, list USB devices, mount candidates and locate the golden files.
prompt_carrier() {
  if [[ -r "$GOLDEN_STREAM" && -r "$BOOT_PAYLOAD" ]]; then
    CARRIER_MOUNT="$(dirname "$GOLDEN_STREAM")"
    ok "golden image present: $GOLDEN_STREAM and $BOOT_PAYLOAD"
    return 0
  fi

  info "Scanning USB devices for the carrier stick (rpool.stream.zst + boot.tar.zst)..."
  local entry ans
  while true; do
    usb_scan
    print_usb_devices
    for entry in "${USB_CANDIDATES[@]}"; do
      if try_mount_carrier_partition "$entry"; then
        return 0
      fi
    done

    warn "No USB carrier containing rpool.stream.zst and boot.tar.zst was found."
    printf 'Plug in the carrier USB stick (FAT32/exFAT, label CARRIER) containing:\n' >&2
    printf '  rpool.stream.zst\n  boot.tar.zst\n' >&2
    read -r -p "Press Enter to scan USB devices again, or 'q' to abort: " ans \
      || die "aborted"
    [[ "$ans" == q || "$ans" == Q ]] && die "carrier USB not found"
  done
}

# --------------------------------------------------------------------------- seed

load_seed() {
  [[ -r "$SEED_FILE" ]] || die "seed file not readable: $SEED_FILE"
  # shellcheck disable=SC1090
  . "$SEED_FILE"

  # Relative key paths in a seed are relative to the seed file's directory.
  local seed_dir var val
  seed_dir="$(cd "$(dirname "$SEED_FILE")" && pwd)"
  for var in LUKS_KEYFILE DROPBEAR_AUTHORIZED_KEYS USER_AUTHORIZED_KEYS; do
    val="${!var:-}"
    if [[ -n "$val" && "$val" != /* ]]; then
      printf -v "$var" '%s/%s' "$seed_dir" "$val"
    fi
  done
}

# --------------------------------------------------------------------------- disk discovery

alias_rank() {
  case "$1" in
    ata-*)     echo 1 ;;
    nvme-eui.*|eui.*) echo 8 ;;
    nvme-*)    echo 2 ;;
    usb-*)     echo 3 ;;
    virtio-*|mmc-*|memstick-*) echo 4 ;;
    scsi-*)    echo 5 ;;
    wwn-*)     echo 7 ;;
    *)         echo 9 ;;
  esac
}

discover_disks() {
  [[ -d "$BYID" ]] || die "$BYID not found — no by-id device names on this machine"
  NODE_ALIASES=()
  NODE_INFO=()

  local p b node ltype lsize lmodel ltran lrm info
  for p in "$BYID"/*; do
    [[ -e "$p" || -L "$p" ]] || continue
    b="${p##*/}"
    case "$b" in
      *-part[0-9]*|dm-*|md-*|lvm-*|*DVD*|*CD-ROM*|*cdrom*)
        continue ;;
    esac
    node="$(readlink -f "$p" 2>/dev/null || true)"
    [[ -n "$node" && -b "$node" ]] || continue
    ltype="$(lsblk -dnro TYPE "$node" 2>/dev/null || true)"
    case "$ltype" in
      disk|mpath) ;;
      *) continue ;;
    esac
    lsize="$(lsblk -dnro SIZE "$node" 2>/dev/null || true)"
    lmodel="$(lsblk -dnro MODEL "$node" 2>/dev/null || true)"
    ltran="$(lsblk -dnro TRAN "$node" 2>/dev/null || true)"
    lrm="$(lsblk -dnro RM "$node" 2>/dev/null || true)"
    info="$ltype|$lsize|${lmodel//\\x20/ }|$ltran|$lrm"
    NODE_ALIASES["$node"]+="$b "
    NODE_INFO["$node"]="$info"
  done

  ((${#NODE_ALIASES[@]} > 0)) \
    || die "no whole disks found under $BYID (are any disks attached?)"

  local -a nodes=()
  mapfile -t nodes < <(printf '%s\n' "${!NODE_ALIASES[@]}" | sort)
  MENU_ALIAS=()
  MENU_NODE=()

  local i=0 best best_rank a rank
  for node in "${nodes[@]}"; do
    i=$((i + 1))
    best=""; best_rank=99
    # shellcheck disable=SC2086
    for a in ${NODE_ALIASES["$node"]}; do
      rank="$(alias_rank "$a")"
      if (( rank < best_rank )); then best="$a"; best_rank="$rank"; fi
    done
    MENU_ALIAS+=("$BYID/$best")
    MENU_NODE+=("$node")

    info="${NODE_INFO["$node"]}"
    local rest size model tran rm_flag
    rest="${info#*|}"; size="${rest%%|*}"; rest="${rest#*|}"
    model="${rest%%|*}"; rest="${rest#*|}"
    tran="${rest%%|*}"; rm_flag="${rest##*|}"
    # shellcheck disable=SC1083
    printf '  %2d) %-58s %-6s %-24s %s\n' \
      "$i" "$BYID/$best" "(${node##*/})" "${size:-?}" \
      "${model:-unknown}${tran:+ [$tran]}${rm_flag:+ rm=$rm_flag}" >&2
  done
}

parse_selection() {
  local input="$1" count="$2"
  local -a nums=()
  local tok a b n
  input="${input//,/ }"
  for tok in $input; do
    if [[ "$tok" == "all" ]]; then
      for (( n = 1; n <= count; n++ )); do nums+=("$n"); done
    elif [[ "$tok" =~ ^([0-9]+)-([0-9]+)$ ]]; then
      a=$((10#${BASH_REMATCH[1]})); b=$((10#${BASH_REMATCH[2]}))
      (( a >= 1 && b <= count && a <= b )) || return 1
      for (( n = a; n <= b; n++ )); do nums+=("$n"); done
    elif [[ "$tok" =~ ^[0-9]+$ ]]; then
      n=$((10#$tok))
      (( n >= 1 && n <= count )) || return 1
      nums+=("$n")
    else
      return 1
    fi
  done
  ((${#nums[@]})) || return 1
  mapfile -t PICKED < <(printf '%s\n' "${nums[@]}" | sort -nu)
}

prompt_disks() {
  info "Whole disks found under $BYID:"
  discover_disks

  local sel n
  while true; do
    read -r -p "Select target disk(s) [numbers, ranges, 'all', q to quit]: " sel \
      || die "aborted (no selection read)"
    [[ "$sel" == "q" ]] && die "aborted"
    if parse_selection "$sel" "${#MENU_ALIAS[@]}"; then break; fi
    warn "invalid selection — try e.g. '1 3', '1-2', or 'all'"
  done

  DISKS=()
  for n in "${PICKED[@]}"; do
    DISKS+=("${MENU_ALIAS[$((n - 1))]}")
  done

  # The carrier USB is itself a removable disk; make accidental selection loud.
  local -a risky=()
  local idx info rest size model tran rm_flag
  for idx in "${!MENU_ALIAS[@]}"; do
    for n in "${PICKED[@]}"; do
      if (( n - 1 == idx )); then
        info="${NODE_INFO["${MENU_NODE[$idx]}"]}"
        rest="${info#*|}"; size="${rest%%|*}"; rest="${rest#*|}"
        model="${rest%%|*}"; rest="${rest#*|}"
        tran="${rest%%|*}"; rm_flag="${rest##*|}"
        if [[ "$tran" == "usb" || "$rm_flag" == "1" ]]; then
          risky+=("${MENU_ALIAS[$idx]} (${model:-unknown}${tran:+ [$tran]})")
        fi
      fi
    done
  done
  if ((${#risky[@]})); then
    warn "selected disk(s) look removable — often the carrier USB itself:"
    printf '  %s\n' "${risky[@]}" >&2
    confirm "Continue with these disks anyway?" n || die "aborted"
  fi
}

derive_class_topology() {
  local n=${#DISKS[@]} suggested
  if (( n == 1 )); then
    CLASS="mini"
    TOPOLOGY="single"
    info "1 disk selected -> single-disk installation (CLASS=mini, TOPOLOGY=single)"
    return 0
  fi

  CLASS="server"
  info "$n disks selected -> RAID server installation (CLASS=server)"
  case "$n" in
    2)       suggested="mirror" ;;
    3|4)     suggested="raidz1" ;;
    *)       suggested="raidz2" ;;
  esac

  while true; do
    prompt TOPOLOGY "Pool topology (mirror/raidz1/raidz2/raidz3)" "$suggested"
    case "$TOPOLOGY" in
      mirror) (( n >= 2 )) && return 0 ;;
      raidz1) (( n >= 3 )) && return 0 ;;
      raidz2) (( n >= 4 )) && return 0 ;;
      raidz3) (( n >= 5 )) && return 0 ;;
    esac
    warn "TOPOLOGY=$TOPOLOGY is invalid for $n disk(s) (mirror >=2, raidz1 >=3, raidz2 >=4, raidz3 >=5)"
  done
}

# --------------------------------------------------------------------------- hardware prompts

prompt_pool() {
  while true; do
    prompt POOL "ZFS pool name" "${POOL:-rpool}"
    [[ "$POOL" =~ ^[A-Za-z][A-Za-z0-9_.:-]*$ ]] && return 0
    warn "invalid pool name: $POOL"
  done
}

prompt_boot_mode() {
  local live_mode="bios"
  [[ -d /sys/firmware/efi ]] && live_mode="uefi"
  info "Live medium booted in ${live_mode} mode"
  while true; do
    prompt BOOT_MODE "Boot mode (uefi/bios/both)" "$live_mode"
    case "$BOOT_MODE" in
      uefi|bios|both) return 0 ;;
      *) warn "must be uefi, bios, or both" ;;
    esac
  done
}

prompt_cipher() {
  local __var=$1 label=$2 default=$3 ans norm
  while true; do
    prompt ans "$label (aes-xts-plain64 or xchacha12,aes-adiantum-plain64)" "$default"
    norm="$(normalize_cipher "$ans")"
    case "$norm" in
      aes-xts-plain64|xchacha12,aes-adiantum-plain64)
        printf -v "$__var" '%s' "$norm"
        return 0 ;;
      *) warn "unsupported cipher: $ans"; default="$norm" ;;
    esac
  done
}

prompt_sector_size() {
  local __var=$1 label=$2 default=$3 mode=$4 ans
  while true; do
    if [[ "$mode" == "auto" ]]; then
      prompt ans "$label (auto/512/4096)" "$default"
      case "$ans" in auto|512|4096) printf -v "$__var" '%s' "$ans"; return 0 ;; esac
      warn "sector size must be auto, 512 or 4096"
    else
      prompt ans "$label (512/4096)" "$default"
      case "$ans" in 512|4096) printf -v "$__var" '%s' "$ans"; return 0 ;; esac
      warn "sector size must be 512 or 4096"
    fi
  done
}

prompt_encryption() {
  if confirm "Encrypt the ZFS pool with LUKS2?" yes; then
    CRYPT="yes"
  else
    CRYPT="no"
    LUKS_CIPHER="aes-xts-plain64"
    LUKS_SECTOR_SIZE="auto"
    LUKS_KEYFILE=""
    LUKS_PASSPHRASE=""
  fi

  local suggested
  suggested="$(suggest_cipher)"

  if [[ "$CRYPT" == "yes" ]]; then
    if detect_aes; then
      info "CPU AES acceleration detected — suggesting AES-XTS (aes-xts-plain64)"
    else
      info "CPU AES acceleration NOT detected — suggesting Adiantum (xchacha12,aes-adiantum-plain64)"
    fi
    prompt_cipher LUKS_CIPHER "LUKS cipher" "${LUKS_CIPHER:-$suggested}"
    prompt_sector_size LUKS_SECTOR_SIZE "LUKS sector size" "${LUKS_SECTOR_SIZE:-auto}" auto
  else
    LUKS_CIPHER="aes-xts-plain64"
    LUKS_SECTOR_SIZE="auto"
  fi

  local def_swap="none"
  [[ "$CLASS" == "mini" ]] && def_swap="ephemeral"
  while true; do
    prompt SWAP "Swap (none/ephemeral)" "${SWAP:-$def_swap}"
    case "$SWAP" in none|ephemeral) break ;; esac
    warn "SWAP must be none or ephemeral"
  done

  if [[ "$SWAP" == "ephemeral" ]]; then
    while true; do
      prompt SWAP_SIZE "Swap size (e.g. 4G or 512M)" "${SWAP_SIZE:-4G}"
      [[ "$SWAP_SIZE" =~ ^[0-9]+[MG]$ ]] && break
      warn "swap size must be a number followed by M or G (e.g. 4G)"
    done
    local swap_default="$suggested"
    if [[ "$CRYPT" == "yes" ]]; then swap_default="$LUKS_CIPHER"; fi
    prompt_cipher SWAP_CIPHER "Swap cipher" "${SWAP_CIPHER:-$swap_default}"
    prompt_sector_size SWAP_SECTOR_SIZE "Swap sector size" "${SWAP_SECTOR_SIZE:-512}" fixed
    ZSWAP="yes"
    ZRAM="no"
  else
    SWAP_SIZE=""
    SWAP_CIPHER="aes-xts-plain64"
    SWAP_SECTOR_SIZE="512"
    ZSWAP="no"
    ZRAM="yes"
  fi
}

# --------------------------------------------------------------------------- per-host prompts

prompt_hostname() {
  local def="${HOSTNAME:-debian-zfs}"
  while true; do
    prompt HOSTNAME "Hostname" "$def"
    if [[ "$HOSTNAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; then
      return 0
    fi
    warn "invalid hostname: $HOSTNAME"
    def="debian-zfs"
  done
}

prompt_serial_console() {
  local live_serial="" tok
  if [[ -r /proc/cmdline ]]; then
    for tok in $(< /proc/cmdline); do
      case "$tok" in
        console=ttyS[0-3],*) live_serial="${tok#console=}"; break ;;
      esac
    done
  fi
  local def="${SERIAL_CONSOLE:-$live_serial}"
  while true; do
    prompt SERIAL_CONSOLE "Serial console (e.g. ttyS0,115200; blank = none)" "$def"
    if [[ -z "$SERIAL_CONSOLE" ]]; then return 0; fi
    if [[ "$SERIAL_CONSOLE" =~ ^ttyS([0-3])(,([0-9]+))?$ ]]; then
      SERIAL_CONSOLE="ttyS${BASH_REMATCH[1]},${BASH_REMATCH[3]:-115200}"
      return 0
    fi
    warn "serial console must look like ttyS0,115200 (or blank)"
    def=""
  done
}

prompt_network() {
  local def_addr="${ADDRESS:-dhcp}"
  while true; do
    prompt ADDRESS "Network mode (dhcp/static)" "$def_addr"
    case "$ADDRESS" in dhcp|static) break ;; esac
    warn "network mode must be dhcp or static"
    def_addr="dhcp"
  done

  if [[ "$ADDRESS" == "static" ]]; then
    while true; do
      prompt IPV4 "Static IPv4 address" "${IPV4:-}"
      is_ipv4 "$IPV4" && break
      warn "invalid IPv4 address: $IPV4"
    done
    while true; do
      prompt CIDR "CIDR prefix length (1-32)" "${CIDR:-24}"
      if [[ "$CIDR" =~ ^[0-9]+$ ]] && (( 10#$CIDR >= 1 && 10#$CIDR <= 32 )); then break; fi
      warn "CIDR prefix must be a number from 1 to 32"
    done
    while true; do
      prompt GATEWAY "Default gateway" "${GATEWAY:-}"
      is_ipv4 "$GATEWAY" && break
      warn "invalid gateway IPv4 address: $GATEWAY"
    done
  else
    IPV4=""
    CIDR=""
    GATEWAY=""
  fi
  prompt DNS "DNS servers (space-separated, optional)" "${DNS:-}"
}

prompt_key_file() {
  local __var=$1 label=$2 default=${3-} ans
  while true; do
    prompt ans "$label (path, '-' for none)" "$default"
    if [[ -z "$ans" || "$ans" == "-" || "$ans" == "none" ]]; then
      printf -v "$__var" ''
      return 0
    fi
    if [[ -f "$ans" && -r "$ans" ]]; then
      printf -v "$__var" '%s' "$(readlink -f "$ans")"
      return 0
    fi
    warn "not a readable file: $ans"
    default=""
  done
}

hash_password() {
  local password="$1"
  command -v openssl >/dev/null 2>&1 \
    || die "openssl not found — install openssl or put USER_PASSWORD_HASH in the seed"
  printf '%s' "$password" | openssl passwd -6 -stdin
}

prompt_user() {
  local def_user="${USERNAME:-}"
  while true; do
    prompt USERNAME "Login user with sudo (empty = root-only)" "$def_user"
    if [[ -z "$USERNAME" ]]; then
      USER_PASSWORD_HASH=""
      USER_AUTHORIZED_KEYS=""
      return 0
    fi
    if [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ && "$USERNAME" != "root" ]]; then break; fi
    warn "invalid username: $USERNAME (lowercase letters, digits, _ and -; not root)"
    def_user=""
  done

  prompt USER_SHELL "Login shell" "${USER_SHELL:-/bin/bash}"
  local seed_hash="${USER_PASSWORD_HASH:-}"
  local pw pw2 label
  while true; do
    if [[ -n "$seed_hash" ]]; then
      label="Password (blank keeps seed hash)"
    else
      label="Password (required unless you provide an SSH key)"
    fi
    prompt_secret pw "$label"
    if [[ -n "$pw" ]]; then
      prompt_secret pw2 "Confirm password"
      if [[ "$pw" != "$pw2" ]]; then
        warn "passwords do not match"
        continue
      fi
      USER_PASSWORD_HASH="$(hash_password "$pw")" \
        || die "could not hash password with openssl passwd -6"
    else
      USER_PASSWORD_HASH="$seed_hash"
    fi

    prompt_key_file USER_AUTHORIZED_KEYS "User SSH authorized_keys file" "${USER_AUTHORIZED_KEYS:-}"
    if [[ -n "$USER_PASSWORD_HASH" || -n "$USER_AUTHORIZED_KEYS" ]]; then break; fi
    warn "user $USERNAME needs a password or an SSH public-key file"
  done
}

prompt_dropbear() {
  if [[ "$CRYPT" != "yes" ]]; then
    DROPBEAR_AUTHORIZED_KEYS=""
    return 0
  fi
  prompt_key_file DROPBEAR_AUTHORIZED_KEYS \
    "Initramfs dropbear authorized_keys file" "${DROPBEAR_AUTHORIZED_KEYS:-}"
  if [[ -z "$DROPBEAR_AUTHORIZED_KEYS" ]]; then
    warn "no dropbear key: LUKS unlock will only be possible from the console/serial port"
  fi
}

prompt_luks_key() {
  if [[ "$CRYPT" != "yes" ]]; then
    LUKS_KEYFILE=""
    LUKS_PASSPHRASE=""
    return 0
  fi

  local ans pw pw2
  while true; do
    prompt ans "LUKS keyfile path (blank = default, '-' = enter passphrase)" "${LUKS_KEYFILE:-}"
    if [[ "$ans" == "-" || "$ans" == "none" ]]; then ans=""; fi
    if [[ -z "$ans" ]]; then
      while true; do
        prompt_secret pw "LUKS passphrase"
        [[ -n "$pw" ]] || { warn "passphrase cannot be empty"; continue; }
        prompt_secret pw2 "Confirm LUKS passphrase"
        [[ "$pw" == "$pw2" ]] || { warn "passphrases do not match"; continue; }
        LUKS_PASSPHRASE="$pw"
        LUKS_KEYFILE=""
        return 0
      done
    fi
    if [[ -f "$ans" && -r "$ans" ]]; then
      LUKS_KEYFILE="$(readlink -f "$ans")"
      LUKS_PASSPHRASE=""
      return 0
    fi
    warn "keyfile not readable: $ans"
    LUKS_KEYFILE=""
  done
}

# --------------------------------------------------------------------------- output

shell_quote() {
  printf '%q' "$1"
}

write_outputs() {
  PROFILE_NAME="${PROFILE_NAME:-$HOSTNAME}"
  PROFILE_OUT="${PROFILE_OUT:-$OUT_DIR/profile.conf}"
  SEED_OUT="${SEED_OUT:-$OUT_DIR/seed.conf}"
  mkdir -p "$OUT_DIR"

  if [[ -n "${LUKS_PASSPHRASE:-}" ]]; then
    LUKS_KEYFILE="$OUT_DIR/luks.key"
    (umask 077; printf '%s' "$LUKS_PASSPHRASE" > "$LUKS_KEYFILE")
  fi

  {
    printf '# Generated by %s — hardware/storage profile only.\n' "$SCRIPT_NAME"
    printf '# Per-machine settings are in %s\n' "$SEED_OUT"
    printf 'PROFILE_NAME=%s\n' "$(shell_quote "$PROFILE_NAME")"
    printf 'CLASS=%s\n' "$(shell_quote "$CLASS")"
    printf 'DISKS=(\n'
    local d
    for d in "${DISKS[@]}"; do
      printf '  %s\n' "$(shell_quote "$d")"
    done
    printf ')\n'
    printf 'TOPOLOGY=%s\n' "$(shell_quote "$TOPOLOGY")"
    printf 'BOOT_MODE=%s\n' "$(shell_quote "$BOOT_MODE")"
    printf 'POOL=%s\n' "$(shell_quote "$POOL")"
    printf 'ESP_SIZE=%s\n' "$(shell_quote "$ESP_SIZE")"
    printf 'BOOT_SIZE=%s\n' "$(shell_quote "$BOOT_SIZE")"
    printf 'BIOS_SIZE=%s\n' "$(shell_quote "$BIOS_SIZE")"
    printf 'CRYPT=%s\n' "$(shell_quote "$CRYPT")"
    printf 'LUKS_CIPHER=%s\n' "$(shell_quote "$LUKS_CIPHER")"
    printf 'LUKS_SECTOR_SIZE=%s\n' "$(shell_quote "$LUKS_SECTOR_SIZE")"
    printf 'SWAP=%s\n' "$(shell_quote "$SWAP")"
    printf 'SWAP_SIZE=%s\n' "$(shell_quote "$SWAP_SIZE")"
    printf 'SWAP_CIPHER=%s\n' "$(shell_quote "$SWAP_CIPHER")"
    printf 'SWAP_SECTOR_SIZE=%s\n' "$(shell_quote "$SWAP_SECTOR_SIZE")"
    printf 'ZSWAP=%s\n' "$(shell_quote "$ZSWAP")"
    printf 'ZRAM=%s\n' "$(shell_quote "$ZRAM")"
    printf 'ZRAM_SIZE=%s\n' "$(shell_quote "$ZRAM_SIZE")"
    if [[ -n "$GOLDEN_STREAM" ]]; then
      printf 'GOLDEN_STREAM=%s\n' "$(shell_quote "$GOLDEN_STREAM")"
    fi
    if [[ -n "$BOOT_PAYLOAD" ]]; then
      printf 'BOOT_PAYLOAD=%s\n' "$(shell_quote "$BOOT_PAYLOAD")"
    fi
  } > "$PROFILE_OUT"
  chmod 0644 "$PROFILE_OUT"

  {
    printf '# Generated by %s — per-machine seed only.\n' "$SCRIPT_NAME"
    printf 'HOSTNAME=%s\n' "$(shell_quote "$HOSTNAME")"
    printf 'ADDRESS=%s\n' "$(shell_quote "$ADDRESS")"
    printf 'IPV4=%s\n' "$(shell_quote "$IPV4")"
    printf 'CIDR=%s\n' "$(shell_quote "$CIDR")"
    printf 'GATEWAY=%s\n' "$(shell_quote "$GATEWAY")"
    printf 'DNS=%s\n' "$(shell_quote "$DNS")"
    printf 'SERIAL_CONSOLE=%s\n' "$(shell_quote "$SERIAL_CONSOLE")"
    printf 'USERNAME=%s\n' "$(shell_quote "$USERNAME")"
    printf 'USER_PASSWORD_HASH=%s\n' "$(shell_quote "$USER_PASSWORD_HASH")"
    printf 'USER_AUTHORIZED_KEYS=%s\n' "$(shell_quote "$USER_AUTHORIZED_KEYS")"
    printf 'USER_SHELL=%s\n' "$(shell_quote "$USER_SHELL")"
    printf 'DROPBEAR_AUTHORIZED_KEYS=%s\n' "$(shell_quote "$DROPBEAR_AUTHORIZED_KEYS")"
    printf 'LUKS_KEYFILE=%s\n' "$(shell_quote "$LUKS_KEYFILE")"
  } > "$SEED_OUT"
  chmod 0600 "$SEED_OUT"

  if [[ -n "$LUKS_KEYFILE" && "$LUKS_KEYFILE" == "$OUT_DIR/luks.key" ]]; then
    chmod 0600 "$LUKS_KEYFILE"
  fi
}

show_summary() {
  printf '\n--- Installation summary ---\n' >&2
  printf 'Hostname ......... %s\n' "$HOSTNAME" >&2
  printf 'Disks (%d) ........ %s\n' "${#DISKS[@]}" "${DISKS[*]}" >&2
  printf 'Class/topology ... %s / %s\n' "$CLASS" "$TOPOLOGY" >&2
  printf 'Boot mode ........ %s\n' "$BOOT_MODE" >&2
  printf 'Pool name ........ %s\n' "$POOL" >&2
  if [[ "$CRYPT" == "yes" ]]; then
    printf 'LUKS cipher ...... %s (sector %s)\n' "$LUKS_CIPHER" "$LUKS_SECTOR_SIZE" >&2
  else
    printf 'LUKS ............. disabled\n' >&2
  fi
  printf 'Swap ............. %s' "$SWAP" >&2
  if [[ "$SWAP" == "ephemeral" ]]; then
    printf ' (%s, %s, sector %s)' "$SWAP_SIZE" "$SWAP_CIPHER" "$SWAP_SECTOR_SIZE" >&2
  fi
  printf '\n' >&2
  printf 'Network .......... %s %s\n' "$ADDRESS" "${IPV4:+$IPV4/$CIDR gw $GATEWAY}" >&2
  printf 'Login user ....... %s\n' "${USERNAME:-<root only>}" >&2
  [[ -n "$CARRIER_MOUNT" ]] && printf 'Carrier mount .... %s\n' "$CARRIER_MOUNT" >&2
  printf 'Golden stream .... %s\n' "$GOLDEN_STREAM" >&2
  printf 'Boot payload ..... %s\n' "$BOOT_PAYLOAD" >&2
  printf 'Profile .......... %s\n' "$PROFILE_OUT" >&2
  printf 'Seed ............. %s\n' "$SEED_OUT" >&2
  [[ -n "$LUKS_KEYFILE" ]] && printf 'LUKS keyfile ..... %s\n' "$LUKS_KEYFILE" >&2
}

find_stamp_script() {
  local candidate
  for candidate in \
    "/usr/local/sbin/zfs-stamp.sh" \
    "$SCRIPT_DIR/zfs-stamp.sh" \
    "$SCRIPT_DIR/../scripts/zfs-stamp.sh"; do
    if [[ -x "$candidate" ]]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

run_install() {
  local stamp
  stamp="$(find_stamp_script)" \
    || die "zfs-stamp.sh not found (expected /usr/local/sbin/zfs-stamp.sh on the live ISO)"
  info "Running: $stamp --profile $PROFILE_OUT --seed $SEED_OUT --apply --yes"
  "$stamp" --profile "$PROFILE_OUT" --seed "$SEED_OUT" --apply --yes
}

main() {
  parse_args "$@"

  if (( EUID != 0 )); then
    if command -v sudo >/dev/null 2>&1; then
      exec sudo -- "$0" "$@"
    fi
    die "must be run as root (or install sudo)"
  fi

  if [[ -z "$OUT_DIR" ]]; then
    local owner="${SUDO_USER:-$(id -un)}" home
    home="$(getent passwd "$owner" 2>/dev/null | cut -d: -f6 || true)"
    [[ -n "$home" ]] || home="${HOME:-/root}"
    OUT_DIR="$home/zfs-install"
  fi

  load_seed
  prompt_carrier
  prompt_hostname
  prompt_pool
  prompt_disks
  derive_class_topology
  prompt_boot_mode
  prompt_encryption
  prompt_serial_console
  prompt_network
  prompt_user
  prompt_dropbear
  prompt_luks_key

  write_outputs
  show_summary

  if (( DRY_RUN )); then
    info "dry-run: installation not started"
    exit 0
  fi

  if ! confirm "Proceed with installation now? Everything on the selected disks will be destroyed" y; then
    warn "installation cancelled; files kept at $PROFILE_OUT and $SEED_OUT"
    exit 0
  fi

  run_install
  ok "installation finished"
}

# Allow tests to source functions without running the installer.
if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
