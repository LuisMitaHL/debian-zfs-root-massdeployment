#!/bin/bash
# Boot a *stamped* disk image in QEMU/BIOS and drive the LUKS prompt on the VGA console.
# No ISO: this is the stamped machine starting on its own, which is the one thing the whole
# project is for.
#
#   ./boot-stamped.sh [image] [passphrase] [extra-image...]
#
# One disk boots a mini image; pass a mirror pair (server0.img PASS server1.img) to boot
# the server profile, exercising the mdadm RAID1 /boot and multi-container unlock. Every
# LUKS prompt on the console is answered; single-disk boot (DESIGN.md §14) is just the
# pair with one image omitted.
#
# BIOS, not UEFI, on purpose: no OVMF, no NVRAM, no vars.fd, and — unlike UEFI in this VM —
# SeaBIOS has never dropped into a firmware shell mid-test.
#
# Requires tesseract on the host to read the VGA framebuffer via QEMU monitor screendump.
set -u

SCRATCH=/mnt/scratch
IMG="${1:-$SCRATCH/single.img}"
PASS="${2:-smoke-test-passphrase}"
shift $(( $# >= 2 ? 2 : $# ))
# Extra images ($3...) attach as further virtio disks. $1/$2 keep their historical
# meaning so existing single-disk callers are unaffected.
EXTRA_IMGS=("$@")
MPORT=4556
DEADLINE=${DEADLINE:-360}   # seconds of guest time before we give up
# Never boot the only copy: ZFS writes to the pool during import, and a half-finished boot
# leaves the image in a state we may want to compare against.
BOOTIMG="$SCRATCH/boot-test.img"
LOG="$SCRATCH/boot.log"
SCREEN="$SCRATCH/boot.ppm"

command -v tesseract >/dev/null 2>&1 || { echo "tesseract is required to read the VGA console" >&2; exit 1; }

rm -f "$LOG" "$SCREEN" "$SCRATCH/qemu-boot.err"
echo "=== source image(s) ==="
ls -lh "$IMG" ${EXTRA_IMGS[@]+"${EXTRA_IMGS[@]}"}

echo "=== copying (the originals stay untouched) ==="
rm -f "$BOOTIMG" "$SCRATCH"/boot-test-*.img
cp --sparse=always "$IMG" "$BOOTIMG" || exit 1
ls -lh "$BOOTIMG"
BOOT_EXTRA=()
i=1
for e in ${EXTRA_IMGS[@]+"${EXTRA_IMGS[@]}"}; do
  cp --sparse=always "$e" "$SCRATCH/boot-test-$i.img" || exit 1
  BOOT_EXTRA+=("$SCRATCH/boot-test-$i.img")
  i=$((i + 1))
done

echo "=== booting (BIOS, VGA console, monitor tcp:$MPORT) ==="
EXTRA_QEMU=""
i=1
for e in ${BOOT_EXTRA[@]+"${BOOT_EXTRA[@]}"}; do
  EXTRA_QEMU="$EXTRA_QEMU -drive file=$e,format=raw,if=none,id=d$i -device virtio-blk-pci,drive=d$i,serial=zfstarget$i"
  i=$((i + 1))
done
# shellcheck disable=SC2086
qemu-system-x86_64 -m 4096 -smp 2 -enable-kvm \
  -drive file="$BOOTIMG",format=raw,if=none,id=d0 \
  -device virtio-blk-pci,drive=d0,serial=zfstarget \
  $EXTRA_QEMU \
  -boot order=c \
  -vga std \
  -display none -monitor tcp:127.0.0.1:$MPORT,server,nowait \
  </dev/null >"$SCRATCH/qemu-boot.err" 2>&1 &
QPID=$!

wait_port() {
  local p="$1" i
  for (( i = 0; i < 40; i++ )); do
    (exec 9<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null && return 0
    kill -0 "$QPID" 2>/dev/null || return 1
    sleep 1
  done
  return 1
}

if ! wait_port "$MPORT"; then echo "no monitor socket"; tail -5 "$SCRATCH/qemu-boot.err"; kill "$QPID" 2>/dev/null; exit 1; fi
exec 4<>"/dev/tcp/127.0.0.1/$MPORT"

screen_text() {
  rm -f "$SCREEN"
  printf 'screendump %s\n' "$SCREEN" >&4
  sleep 0.4
  if [[ -s "$SCREEN" ]]; then
    tesseract "$SCREEN" stdout --psm 6 2>/dev/null || true
  fi
}

key_for() {
  case "$1" in
    [a-z]) printf '%s' "$1" ;;
    [A-Z]) printf 'shift-%s' "${1,,}" ;;
    [0-9]) printf '%s' "$1" ;;
    ' ') printf 'spc' ;;
    '-') printf 'minus' ;;
    '_') printf 'shift-minus' ;;
    '/') printf 'slash' ;;
    '.') printf 'dot' ;;
    ';') printf 'semicolon' ;;
    ':') printf 'shift-semicolon' ;;
    '|') printf 'shift-backslash' ;;
    "'") printf 'apostrophe' ;;
    '"') printf 'shift-apostrophe' ;;
    '=') printf 'equal' ;;
    ',') printf 'comma' ;;
    '$') printf 'shift-4' ;;
    '(') printf 'shift-9' ;;
    ')') printf 'shift-0' ;;
    '*') printf 'shift-8' ;;
    '?') printf 'shift-slash' ;;
    '>') printf 'shift-dot' ;;
    '<') printf 'shift-comma' ;;
    '[') printf 'bracket_left' ;;
    ']') printf 'bracket_right' ;;
    *) return 1 ;;
  esac
}

send_text() {
  local text="$1" i ch key
  for (( i = 0; i < ${#text}; i++ )); do
    ch="${text:i:1}"
    if [[ "$ch" == $'\n' ]]; then
      printf 'sendkey ret\n' >&4
    else
      key="$(key_for "$ch")" || { echo "no keymap for character: $ch" >&2; return 1; }
      printf 'sendkey %s\n' "$key" >&4
    fi
    sleep 0.05
  done
}

# Answer the LUKS prompt. Poll the VGA console instead of sleeping a fixed amount: the prompt
# appears at a different moment on every machine, and typing the passphrase into GRUB's menu
# rather than the initramfs prompt is the classic way to get an inexplicable hang.
sent=0
unlocked=0
up=0
last=""
for (( t = 0; t < DEADLINE; t++ )); do
  text="$(screen_text)"
  if [[ -n "$text" && "$text" != "$last" ]]; then
    printf '--- t=%ss ---\n%s\n' "$t" "$text" >> "$LOG"
    last="$text"
  fi
  n=$(grep -aoc "unlock disk" <<<"$text" 2>/dev/null || true); n=${n:-0}
  if (( n > sent )); then
    sent=$n
    send_text "$PASS"$'\n'
    echo "  [t=${t}s] answered LUKS prompt #$sent"
  fi
  if (( ! unlocked )) && grep -qaE "set up successfully|Command successful" <<<"$text" 2>/dev/null; then
    unlocked=1; echo "  [t=${t}s] container unlocked"
  fi
  if grep -qa "Kernel panic\|Attempted to kill init" <<<"$text" 2>/dev/null; then
    echo "  [t=${t}s] PANIC"; up=-1; break
  fi
  # An initramfs shell means the disks were unlocked but root could not be mounted — a real
  # failure, and worth reporting in seconds rather than after the whole deadline.
  if grep -qa "(initramfs)" <<<"$text" 2>/dev/null; then
    echo "  [t=${t}s] dropped to an (initramfs) shell — root could not be mounted"
    up=-1; break
  fi
  if grep -qa "login:" <<<"$text" 2>/dev/null; then
    up=1; echo "  [t=${t}s] login prompt reached"; break
  fi
  sleep 1
done

# Optional: log in after the prompt and run commands, so a degraded boot can be
# inspected from inside (mdadm state, pool topology). Used for the single-disk
# server boot: LOGIN_USER=smokeuser LOGIN_PASS=smoke-test-passphrase.
# POST_CMDS defaults to a degraded-state dump.
if (( up == 1 )) && [[ -n "${LOGIN_USER:-}" ]]; then
  echo "  logging in as $LOGIN_USER"
  send_text "$LOGIN_USER"$'\n'
  for (( t = 0; t < 30; t++ )); do
    grep -qa "Password:" <<<"$(screen_text)" 2>/dev/null && break
    sleep 1
  done
  send_text "${LOGIN_PASS:-}"$'\n'
  sleep 6
  send_text "${POST_CMDS:-mdadm --detail /dev/md0 | head -12; zpool status -x; zpool list; swapon --show; systemctl --failed --no-legend | head -5; echo POST_DONE}"$'\n'
  sleep 20
  echo "  post-boot commands sent"
fi

# Give the login prompt a moment to flush, then stop the guest from the monitor.
sleep 8
printf 'quit\n' >&4
for _ in $(seq 1 20); do kill -0 "$QPID" 2>/dev/null || break; sleep 1; done
kill "$QPID" 2>/dev/null
wait "$QPID" 2>/dev/null

echo
echo "=== result: up=$up unlocked=$unlocked prompts=$sent ==="
echo "=== boot markers ==="
grep -aoE "GRUB version [0-9.]+|Loading Linux|Please unlock disk [A-Za-z0-9]+|Command successful|Importing pool|zfs-mount|Welcome to Debian|Debian GNU/Linux 13|login:|Kernel panic|Attempted to kill init" \
  "$LOG" 2>/dev/null | sed 's/\x1b\[[0-9;]*m//g' | sort | uniq -c | sort -rn | head -20
echo "=== last screen ==="
tail -30 "$LOG" 2>/dev/null

if (( up == 1 )); then
  echo
  echo "RESULT: PASS — the stamped image booted to a login prompt."
  exit 0
fi
echo
echo "RESULT: FAIL — the stamped image did not reach a login prompt."
exit 1
