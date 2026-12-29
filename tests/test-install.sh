#!/usr/bin/env bash
# Unit tests for scripts/zfs-install.sh and profile/seed separation in zfs-stamp.sh.
# Runs on any Linux host (no disks, no root, no ZFS required).

set -Eeuo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL="$REPO/scripts/zfs-install.sh"
STAMP="$REPO/scripts/zfs-stamp.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0; FAIL=0
pass() { printf 'PASS  %s\n' "$*"; PASS=$((PASS + 1)); }
fail() { printf 'FAIL  %s\n' "$*"; FAIL=$((FAIL + 1)); }
check_eq() { # name got want
  if [[ "$2" == "$3" ]]; then pass "$1"; else fail "$1 (got '$2', want '$3')"; fi
}
check_ok() { # name command...
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi
}
check_fail() {
  local name=$1; shift
  if "$@" >/dev/null 2>&1; then fail "$name (unexpectedly succeeded)"; else pass "$name"; fi
}

# Load functions without running main (guard checks BASH_SOURCE).
# shellcheck source=/dev/null
. "$INSTALL"

# --------------------------------------------------------------------- cipher helpers
check_eq "normalize aes" "$(normalize_cipher aes)" "aes-xts-plain64"
check_eq "normalize adiantum" "$(normalize_cipher adiantum)" "xchacha12,aes-adiantum-plain64"
check_eq "normalize full cipher" \
  "$(normalize_cipher xchacha12,aes-adiantum-plain64)" \
  "xchacha12,aes-adiantum-plain64"

detect_aes() { return 0; }
check_eq "suggest cipher with AES" "$(suggest_cipher)" "aes-xts-plain64"
detect_aes() { return 1; }
check_eq "suggest cipher without AES" "$(suggest_cipher)" "xchacha12,aes-adiantum-plain64"

# --------------------------------------------------------------------- disk selection
parse_selection "1-2,4" 5
check_eq "parse_selection ranges" "${PICKED[*]}" "1 2 4"
parse_selection "all" 3
check_eq "parse_selection all" "${PICKED[*]}" "1 2 3"
parse_selection "2 2 1" 3
check_eq "parse_selection dedupes/sorts" "${PICKED[*]}" "1 2"
check_fail "parse_selection rejects 0" parse_selection "0" 4
check_fail "parse_selection rejects out of range" parse_selection "5" 4
check_fail "parse_selection rejects junk" parse_selection "x" 4

discover_disks() {
  MENU_ALIAS=("/dev/disk/by-id/disk-a" "/dev/disk/by-id/disk-b" "/dev/disk/by-id/disk-c")
  MENU_NODE=(/dev/sda /dev/sdb /dev/sdc)
  NODE_INFO=( [/dev/sda]="disk|10G|m1|sata|0" [/dev/sdb]="disk|10G|m2|sata|0" [/dev/sdc]="disk|10G|m3|sata|0" )
}
prompt_disks <<< '1-2' >/dev/null 2>&1
check_eq "prompt_disks maps by-id paths" "${DISKS[*]}" "/dev/disk/by-id/disk-a /dev/disk/by-id/disk-b"

DISKS=(/dev/disk/by-id/disk-a)
derive_class_topology >/dev/null 2>&1
check_eq "single disk derives mini" "$CLASS/$TOPOLOGY" "mini/single"

DISKS=(/dev/disk/by-id/a /dev/disk/by-id/b)
derive_class_topology <<< '' >/dev/null 2>&1
check_eq "two disks derive server mirror" "$CLASS/$TOPOLOGY" "server/mirror"

DISKS=(/dev/disk/by-id/a /dev/disk/by-id/b /dev/disk/by-id/c /dev/disk/by-id/d)
derive_class_topology <<< '' >/dev/null 2>&1
check_eq "four disks suggest raidz1" "$CLASS/$TOPOLOGY" "server/raidz1"

# --------------------------------------------------------------------- carrier USB discovery
lsblk_entries() {
  cat <<'EOF'
PATH="/dev/sda" PKNAME="" TYPE="disk" TRAN="usb" RM="1" FSTYPE="" LABEL="" SIZE="16G" MOUNTPOINT=""
PATH="/dev/sda1" PKNAME="sda" TYPE="part" TRAN="" RM="1" FSTYPE="vfat" LABEL="CARRIER" SIZE="16G" MOUNTPOINT=""
PATH="/dev/sdb" PKNAME="" TYPE="disk" TRAN="usb" RM="1" FSTYPE="" LABEL="" SIZE="32G" MOUNTPOINT=""
PATH="/dev/sdb1" PKNAME="sdb" TYPE="part" TRAN="" RM="1" FSTYPE="exfat" LABEL="DATA" SIZE="32G" MOUNTPOINT=""
PATH="/dev/nvme0n1" PKNAME="" TYPE="disk" TRAN="nvme" RM="0" FSTYPE="" LABEL="" SIZE="1T" MOUNTPOINT=""
PATH="/dev/nvme0n1p1" PKNAME="nvme0n1" TYPE="part" TRAN="nvme" RM="0" FSTYPE="ext4" LABEL="" SIZE="1T" MOUNTPOINT="/"
EOF
}
usb_scan
check_eq "USB entries include disks and partitions" "${#USB_ENTRIES[@]}" "4"
check_eq "CARRIER candidate first" "${USB_CANDIDATES[0]}" "/dev/sda1|vfat|CARRIER|"
check_eq "other USB candidate second" "${USB_CANDIDATES[1]}" "/dev/sdb1|exfat|DATA|"

mkdir -p "$TMP/carrier" "$TMP/carrier-mount"
: > "$TMP/carrier/rpool.stream.zst"; : > "$TMP/carrier/boot.tar.zst"
GOLDEN_STREAM="$TMP/carrier/rpool.stream.zst"
BOOT_PAYLOAD="$TMP/carrier/boot.tar.zst"
prompt_carrier >/dev/null 2>&1
check_eq "prompt_carrier accepts explicit golden paths" \
  "$GOLDEN_STREAM|$BOOT_PAYLOAD" \
  "$TMP/carrier/rpool.stream.zst|$TMP/carrier/boot.tar.zst"

: > "$TMP/carrier-mount/rpool.stream.zst"; : > "$TMP/carrier-mount/boot.tar.zst"
CARRIER_MOUNT=""
try_mount_carrier_partition "/dev/sda1|vfat|CARRIER|$TMP/carrier-mount" >/dev/null 2>&1
check_eq "already-mounted carrier found" \
  "$CARRIER_MOUNT|$GOLDEN_STREAM|$BOOT_PAYLOAD" \
  "$TMP/carrier-mount|$TMP/carrier-mount/rpool.stream.zst|$TMP/carrier-mount/boot.tar.zst"

mkdir -p "$TMP/keycarrier"
: > "$TMP/keycarrier/rpool.stream.zst"; : > "$TMP/keycarrier/boot.tar.zst"
printf 'ssh-ed25519 AAAAuser\n' > "$TMP/keycarrier/authorized_keys"
printf 'ssh-ed25519 AAAAdropbear\n' > "$TMP/keycarrier/dropbear_authorized_keys"
USER_AUTHORIZED_KEYS=""; DROPBEAR_AUTHORIZED_KEYS=""
GOLDEN_STREAM="$TMP/keycarrier/rpool.stream.zst"
BOOT_PAYLOAD="$TMP/keycarrier/boot.tar.zst"
prompt_carrier >/dev/null 2>&1
check_eq "carrier detects user authorized_keys" \
  "$USER_AUTHORIZED_KEYS" "$TMP/keycarrier/authorized_keys"
check_eq "carrier detects dropbear authorized_keys" \
  "$DROPBEAR_AUTHORIZED_KEYS" "$TMP/keycarrier/dropbear_authorized_keys"

USER_AUTHORIZED_KEYS="/seed/authorized_keys"
DROPBEAR_AUTHORIZED_KEYS="/seed/dropbear_authorized_keys"
detect_carrier_keys "$TMP/keycarrier"
check_eq "carrier keys do not override seed paths" \
  "$USER_AUTHORIZED_KEYS|$DROPBEAR_AUTHORIZED_KEYS" \
  "/seed/authorized_keys|/seed/dropbear_authorized_keys"

# --------------------------------------------------------------------- seed loading
mkdir -p "$TMP/seeddir/keys"
printf 'secret' > "$TMP/seeddir/keys/luks.key"
cat > "$TMP/seeddir/host.seed" <<'EOF'
HOSTNAME="seedhost"
ADDRESS="static"
IPV4="192.0.2.5"
CIDR="24"
GATEWAY="192.0.2.1"
DNS="192.0.2.53"
USERNAME=""
USER_PASSWORD_HASH=""
USER_AUTHORIZED_KEYS=""
USER_SHELL="/bin/bash"
DROPBEAR_AUTHORIZED_KEYS=""
LUKS_KEYFILE="keys/luks.key"
EOF
SEED_FILE="$TMP/seeddir/host.seed"
load_seed
check_eq "seed hostname loaded" "$HOSTNAME" "seedhost"
check_eq "seed relative key resolved" "$LUKS_KEYFILE" "$TMP/seeddir/keys/luks.key"

# --------------------------------------------------------------------- encryption prompts
# Non-AES CPU should make Adiantum the accepted default for LUKS and swap.
detect_aes() { return 1; }
CRYPT="yes"; CLASS="mini"
LUKS_CIPHER=""; LUKS_SECTOR_SIZE=""
SWAP=""; SWAP_SIZE=""; SWAP_CIPHER=""; SWAP_SECTOR_SIZE=""
ZSWAP="no"; ZRAM="no"
prompt_encryption <<< $'y\n\n\n\n\n\n\n' >/dev/null 2>&1
check_eq "non-AES suggests Adiantum for LUKS" "$LUKS_CIPHER" "xchacha12,aes-adiantum-plain64"
check_eq "Adiantum swap default follows LUKS" "$SWAP_CIPHER" "xchacha12,aes-adiantum-plain64"
check_eq "ephemeral swap enables zswap" "$ZSWAP/$ZRAM" "yes/no"

# AES CPU suggests AES-XTS and allows explicit 4096 sectors.
detect_aes() { return 0; }
CRYPT="yes"; CLASS="server"
LUKS_CIPHER=""; LUKS_SECTOR_SIZE=""
SWAP=""; SWAP_SIZE=""; SWAP_CIPHER=""; SWAP_SECTOR_SIZE=""
ZSWAP="no"; ZRAM="no"
prompt_encryption <<< $'y\n\n4096\nnone\n' >/dev/null 2>&1
check_eq "AES suggests AES-XTS" "$LUKS_CIPHER" "aes-xts-plain64"
check_eq "explicit LUKS sector size kept" "$LUKS_SECTOR_SIZE" "4096"
check_eq "server none swap uses zram" "$SWAP/$ZSWAP/$ZRAM" "none/no/yes"

# --------------------------------------------------------------------- user prompt
if command -v openssl >/dev/null 2>&1; then
  USERNAME="seeduser"
  USER_PASSWORD_HASH='$6$salt$hashvalue'
  USER_AUTHORIZED_KEYS=""
  USER_SHELL="/bin/bash"
  prompt_user <<< $'\n\n\n-\n' >/dev/null 2>&1
  check_eq "user prompt keeps seed defaults" "$USERNAME/$USER_PASSWORD_HASH/$USER_SHELL" \
    'seeduser/$6$salt$hashvalue//bin/bash'
  # The key prompt "-" clears keys; the hash remains, so validation passes.
else
  printf 'SKIP  openssl not installed\n'
fi

# --------------------------------------------------------------------- output separation
OUT_DIR="$TMP/out"
PROFILE_OUT=""; SEED_OUT=""
PROFILE_NAME=""
HOSTNAME="newhost"; ADDRESS="static"; IPV4="192.0.2.9"; CIDR="24"
GATEWAY="192.0.2.1"; DNS="192.0.2.53"
USERNAME="admin"; USER_PASSWORD_HASH='$6$x$y'; USER_AUTHORIZED_KEYS=""
USER_SHELL="/bin/bash"; DROPBEAR_AUTHORIZED_KEYS=""; LUKS_KEYFILE=""
LUKS_PASSPHRASE="passphrase-test"
CLASS="server"; TOPOLOGY="mirror"; BOOT_MODE="both"; POOL="rpool"
DISKS=(/dev/disk/by-id/a /dev/disk/by-id/b)
ESP_SIZE="1G"; BOOT_SIZE="2G"; BIOS_SIZE="1M"
CRYPT="yes"; LUKS_CIPHER="xchacha12,aes-adiantum-plain64"; LUKS_SECTOR_SIZE="4096"
SWAP="none"; SWAP_SIZE=""; SWAP_CIPHER="aes-xts-plain64"; SWAP_SECTOR_SIZE="512"
ZSWAP="no"; ZRAM="yes"; ZRAM_SIZE="ram / 2"
write_outputs
check_ok "profile syntax valid" bash -n "$PROFILE_OUT"
check_ok "seed syntax valid" bash -n "$SEED_OUT"
check_fail "profile has no per-host HOSTNAME" grep -q '^HOSTNAME=' "$PROFILE_OUT"
check_ok "profile has hardware CRYPT" grep -Eq '^CRYPT="?yes"?$' "$PROFILE_OUT"
check_ok "profile has LUKS sector size" grep -Eq '^LUKS_SECTOR_SIZE="?4096"?$' "$PROFILE_OUT"
check_ok "profile has GOLDEN_STREAM" grep -q '^GOLDEN_STREAM=' "$PROFILE_OUT"
check_ok "profile has BOOT_PAYLOAD" grep -q '^BOOT_PAYLOAD=' "$PROFILE_OUT"
check_fail "seed has no hardware CRYPT" grep -q '^CRYPT=' "$SEED_OUT"
check_fail "seed has no serial console setting" grep -q '^SERIAL_CONSOLE=' "$SEED_OUT"
check_ok "seed has HOSTNAME" grep -Eq '^HOSTNAME="?newhost"?$' "$SEED_OUT"
check_ok "seed points at generated LUKS key" \
  grep -Eq "^LUKS_KEYFILE=\"?$OUT_DIR/luks.key\"?$" "$SEED_OUT"
check_eq "seed mode 0600" "$(stat -c %a "$SEED_OUT")" "600"
check_eq "LUKS key mode 0600" "$(stat -c %a "$OUT_DIR/luks.key")" "600"
check_eq "LUKS key content" "$(cat "$OUT_DIR/luks.key")" "passphrase-test"

# --------------------------------------------------------------------- zfs-stamp rejects mixed profile
cat > "$TMP/mixed.conf" <<'EOF'
PROFILE_NAME="mixed"
CLASS="mini"
HOSTNAME="oops"
DISKS=(/dev/disk/by-id/nonexistent)
TOPOLOGY="single"
BOOT_MODE="bios"
EOF
cat > "$TMP/clean.seed" <<'EOF'
HOSTNAME="cleanhost"
EOF
out="$("$STAMP" --profile "$TMP/mixed.conf" --seed "$TMP/clean.seed" 2>&1 || true)"
if grep -q "sets per-host fields" <<<"$out"; then
  pass "zfs-stamp rejects per-host fields in profile when --seed is used"
else
  fail "zfs-stamp did not reject mixed profile (output: $out)"
fi

# --------------------------------------------------------------------- summary
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
(( FAIL == 0 ))
