#!/bin/sh
# golden-customize.sh — mmdebstrap --customize-hook for the golden image.
#
# Runs on the build host (inside the Debian container), with the target root as $1.
# TODO-VALIDATE: confirm the exact mmdebstrap hook invocation — some versions pass the target
# as $1 and run outside the chroot, others offer in-chroot hook variants.
#
# Responsibilities:
#   0. detect target arch; on arm64 add the Raspberry Pi OS archive, pin ZFS to
#      trixie-backports, and install the rpi-v8 kernel + firmware blobs BEFORE ZFS/DKMS
#   1. add trixie-backports, install ZFS from it
#   2. write the full APT sources (trixie + security + updates, all components)
#   3. add the Zabbly Incus repository, install incus, and allow its origin in
#      unattended-upgrades
#   3a. disable hibernation unconditionally (DESIGN.md §8.1)
#   3b. sysctl tuning: fq + bbr + kernel.panic
#   4. install the identity-sealing unit (DESIGN.md §11)
#   5. enable the services the design depends on
#   6. generate the es_BO.UTF-8 locale and make it the default

set -eu

TARGET="$1"
ROOT="chroot $TARGET"
# Original /etc/resolv.conf of the image, stashed before the build resolver replaces it and
# restored as the LAST step of this hook: Debian 13 ships a systemd-resolved stub SYMLINK
# (/run/systemd/resolve/stub-resolv.conf — empty /run in a chroot, so it is unreadable
# during the build), and a stamped machine MUST get that symlink back or DNS dies on
# first boot (nothing listens on whatever nameserver the build chroot used).
RESOLV_LINK=""
RESOLV_ORIG=""

echo "==> golden-customize: adding trixie-backports"
cat > "$TARGET/etc/apt/sources.list.d/backports.list" <<'EOF'
deb http://deb.debian.org/debian trixie-backports main contrib
EOF

echo "==> golden-customize: full APT sources (trixie + security + updates)"
# Replace whatever mmdebstrap left behind so the suites/components are exactly
# these — no duplicates, no missing non-free. (No deb-src: source packages are
# never needed on a stamped server.)
rm -f "$TARGET/etc/apt/sources.list" "$TARGET/etc/apt/sources.list.d/debian.sources"
cat > "$TARGET/etc/apt/sources.list.d/debian.sources" <<'EOF'
Types: deb
URIs: http://deb.debian.org/debian/
Suites: trixie trixie-updates
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg

Types: deb
URIs: http://security.debian.org/debian-security/
Suites: trixie-security
Components: main contrib non-free non-free-firmware
Signed-By: /usr/share/keyrings/debian-archive-keyring.gpg
EOF

# The build chroot must resolve DNS for apt and for keyring downloads. Debian 13 ships
# /etc/resolv.conf as a systemd-resolved stub SYMLINK, which is unreadable inside the
# chroot (nothing listens on /run/systemd/resolve/stub-resolv.conf until boot). Stash the
# original for restoration at the end, and install a real file for the build.
RESOLV_LINK="$(readlink "$TARGET/etc/resolv.conf" 2>/dev/null || true)"
RESOLV_ORIG="$(cat "$TARGET/etc/resolv.conf" 2>/dev/null || true)"
rm -f "$TARGET/etc/resolv.conf"
if ! cp -L /etc/resolv.conf "$TARGET/etc/resolv.conf" 2>/dev/null \
   || ! grep -q '^nameserver' "$TARGET/etc/resolv.conf" 2>/dev/null; then
  printf 'nameserver 1.1.1.1\nnameserver 9.9.9.9\n' > "$TARGET/etc/resolv.conf"
fi

# ------------------------------------------------------------- arm64 (Raspberry Pi) branch
# The same hook serves both fleets. arm64 needs the Raspberry Pi OS archive BEFORE
# anything kernel-related: linux-image-rpi-v8/linux-headers-rpi-v8 do not exist in Debian
# at all, and rpi-eeprom is raspi-archive-only (verified against the reference machine's
# apt policy; raspi's raspi-firmware and firmware-brcm80211 builds are simply current,
# while Debian's are years old). Everything raspi-dependent is installed HERE because
# mmdebstrap's --include runs before this hook — no raspi source exists that early.
TARGET_ARCH="$($ROOT dpkg --print-architecture 2>/dev/null || echo amd64)"
echo "==> golden-customize: target architecture: $TARGET_ARCH"

if [ "$TARGET_ARCH" = "arm64" ]; then
  echo "==> arm64: adding archive.raspberrypi.com (rpi kernel, firmware blobs, EEPROM tools)"
  # Keyring: fetched by the TARGET's curl (curl + ca-certificates are in
  # golden-packages.arm64.list, installed before this hook runs). Paths are inside the
  # chroot because curl itself runs there. Retries: a resolver blip must not cost a
  # whole bootstrap.
  #
  # The key is NOT at the repo root — archive.raspberrypi.com/debian/*.gpg all 404
  # (verified against live Pi diana: its keyring comes from package
  # raspberrypi-archive-keyring, file /usr/share/keyrings/raspberrypi-archive-keyring.pgp).
  # Bootstrap exactly the way that package does: newest *_all.deb from the repo's OWN
  # pool, extracted with dpkg-deb (dpkg is essential — always in the chroot).
  KR_POOL="https://archive.raspberrypi.com/debian/pool/main/r/raspberrypi-archive-keyring"
  KR_DEB="$($ROOT curl -fsSL --retry 3 --retry-delay 2 "$KR_POOL/" \
    | grep -oE 'raspberrypi-archive-keyring_[^"<>]*_all\.deb' | sort -Vu | tail -1)"
  test -n "$KR_DEB" || { echo "golden-customize: FATAL: no keyring .deb found in $KR_POOL/" >&2; exit 1; }
  echo "==> arm64: keyring from $KR_DEB"
  $ROOT curl -fsSL --retry 3 --retry-delay 2 "$KR_POOL/$KR_DEB" -o /tmp/kr.deb
  $ROOT sh -c 'dpkg-deb -x /tmp/kr.deb /tmp/kr
    install -D -m 0644 /tmp/kr/usr/share/keyrings/raspberrypi-archive-keyring.pgp \
      /usr/share/keyrings/raspberrypi-archive-keyring.gpg
    rm -rf /tmp/kr /tmp/kr.deb'
  cat > "$TARGET/etc/apt/sources.list.d/raspi.sources" <<'EOF'
Types: deb
URIs: http://archive.raspberrypi.com/debian/
Suites: trixie
Components: main
Signed-By: /usr/share/keyrings/raspberrypi-archive-keyring.gpg
EOF

  # ZFS source invariant (DESIGN.md §6: one ZFS build source per fleet): the raspi archive
  # ships its own zfs-dkms (~bpo13+0~rpt1) at default priority 500, which beats
  # trixie-backports' 100 on every apt run — on the reference machine this had already
  # flipped apt's Candidate from the installed backports build to the raspi build. Pin
  # the raspi origin DOWN and backports UP: ZFS comes from trixie-backports on arm64
  # exactly as on amd64; kernel/firmware still come from the raspi archive.
  cat > "$TARGET/etc/apt/preferences.d/zz-zfs-source" <<'EOF'
Package: zfs* libzfs* libnvpair* libuutil* libzpool* spl*
Pin: origin "archive.raspberrypi.com"
Pin-Priority: 100

Package: zfs* libzfs* libnvpair* libuutil* libzpool* spl*
Pin: release a=trixie-backports
Pin-Priority: 990
EOF

  echo "==> arm64: installing the rpi-v8 kernel + headers (DKMS build target) and firmware"
  # The kernel MUST be installed before the zfs-dkms install below: DKMS compiles against
  # the installed kernel's headers at package-install time. Under qemu binfmt that compile
  # takes tens of minutes — slow, not hung.
  $ROOT apt-get update
  $ROOT env DEBIAN_FRONTEND=noninteractive \
    apt-get install -y --no-install-recommends \
      linux-image-rpi-v8 linux-headers-rpi-v8 \
      raspi-firmware rpi-eeprom firmware-brcm80211
fi

echo "==> golden-customize: adding Zabbly Incus repository"
# Official Incus stable repository: https://github.com/zabbly/incus
# Key: https://pkgs.zabbly.com/key.asc (ASCII-armored, used directly by Signed-By).
mkdir -p "$TARGET/etc/apt/keyrings"
$ROOT curl -fsSL --retry 3 --retry-delay 2 https://pkgs.zabbly.com/key.asc -o /tmp/zabbly.asc
$ROOT sh -c 'install -D -m 0644 /tmp/zabbly.asc /etc/apt/keyrings/zabbly.asc && rm -f /tmp/zabbly.asc'
cat > "$TARGET/etc/apt/sources.list.d/zabbly-incus.sources" <<'EOF'
Types: deb
URIs: https://pkgs.zabbly.com/incus/stable
Suites: trixie
Components: main
Architectures: amd64 arm64
Signed-By: /etc/apt/keyrings/zabbly.asc
EOF

echo "==> golden-customize: installing ZFS from trixie-backports (DKMS builds against 6.12)"
$ROOT apt-get update
$ROOT env DEBIAN_FRONTEND=noninteractive \
  apt-get install -y --no-install-recommends -t trixie-backports \
    zfsutils-linux zfs-initramfs zfs-zed zfs-dkms

echo "==> golden-customize: installing Incus from the Zabbly repository"
$ROOT env DEBIAN_FRONTEND=noninteractive \
  apt-get install -y --no-install-recommends incus

echo "==> golden-customize: allowing Zabbly Incus upgrades in unattended-upgrades"
cat > "$TARGET/etc/apt/apt.conf.d/60unattended-upgrades-zabbly" <<'EOF'
// Upgrades from the official Zabbly Incus repository are security/bugfix updates for the
// preinstalled incus stack and should be applied with the normal unattended-upgrades run.
Unattended-Upgrade::Origins-Pattern {
    "origin=pkgs.zabbly.com,label=incus-stable,codename=trixie";
};
EOF
cat > "$TARGET/etc/apt/apt.conf.d/20auto-upgrades" <<'EOF'
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

echo "==> golden-customize: verifying the module was actually built"
# DKMS installs to lib/modules/<kver>/updates/dkms/, NOT the in-tree kernel/zfs/ path.
# Search both, and both /lib and /usr/lib because of usr-merge.
zfs_ko="$(find "$TARGET/lib/modules" "$TARGET/usr/lib/modules" \
            -name 'zfs.ko*' -print -quit 2>/dev/null || true)"
if [ -z "$zfs_ko" ]; then
  echo "ERROR: no zfs.ko anywhere in the image — DKMS did not build." >&2
  echo "       On first boot this would leave an unbootable machine." >&2
  exit 1
fi
echo "    found: ${zfs_ko#"$TARGET"}"

echo "==> golden-customize: disabling hibernation unconditionally"
mkdir -p "$TARGET/etc/systemd/sleep.conf.d"
cat > "$TARGET/etc/systemd/sleep.conf.d/10-no-hibernate.conf" <<'EOF'
[Sleep]
AllowHibernation=no
AllowHybridSleep=no
AllowSuspendThenHibernate=no
EOF

echo "==> golden-customize: sysctl tuning"
mkdir -p "$TARGET/etc/sysctl.d"
# fq + bbr: low-latency network scheduling and congestion control.
# kernel.panic=10: reboot 10 s after a kernel panic instead of hanging forever
# (an unattended server should come back on its own).
cat > "$TARGET/etc/sysctl.d/99-custom.conf" <<'EOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
kernel.panic = 10
EOF

echo "==> golden-customize: kernel command line"
mkdir -p "$TARGET/etc/default/grub.d"
# nohibernate goes in GRUB_CMDLINE_LINUX_DEFAULT ONLY. grub-mkconfig puts both
# GRUB_CMDLINE_LINUX and GRUB_CMDLINE_LINUX_DEFAULT on the kernel line, so listing it twice
# just produced `... ro nohibernate quiet nohibernate`. Per-machine parameters (zswap)
# are appended by zfs-stamp.sh into /etc/default/grub.d/99-zfs-stamp.cfg.
# Debian's /etc/default/grub ships `quiet`; strip it so boot and error messages stay visible
# on the local console.
cat > "$TARGET/etc/default/grub.d/99-zfs-root.cfg" <<'EOF'
# nohibernate is mandatory (DESIGN.md §8.1) — never remove it from this line.
# init_on_alloc=0: skip zeroing heap on alloc (throughput; default-on in Debian).
# zfs.zfs_txg_timeout=30: sync a transaction group every 30 s instead of 5 s
# (fewer txgs, better streaming throughput; larger loss window on power loss).
GRUB_CMDLINE_LINUX="$(printf ' %s ' "$GRUB_CMDLINE_LINUX" | sed 's/ quiet / /g; s/  */ /g; s/^ //; s/ $//')"
GRUB_CMDLINE_LINUX_DEFAULT="$(printf ' %s ' "$GRUB_CMDLINE_LINUX_DEFAULT" | sed 's/ quiet / /g; s/  */ /g; s/^ //; s/ $//')"
GRUB_CMDLINE_LINUX_DEFAULT="${GRUB_CMDLINE_LINUX_DEFAULT:+$GRUB_CMDLINE_LINUX_DEFAULT }nohibernate init_on_alloc=0 zfs.zfs_txg_timeout=30"
GRUB_ENABLE_CRYPTODISK=y
EOF

echo "==> golden-customize: zswap on the kernel command line (mini PCs)"
mkdir -p "$TARGET/etc/default"
cat > "$TARGET/etc/default/zfs-stamp-cmdline" <<'EOF'
# Appended by zfs-stamp.sh, but only for machines with a swap device (the mini class).
#
# zswap is NOT on by default in Debian's kernel (CONFIG_ZSWAP_DEFAULT_ON is not set), so
# zswap.enabled=1 is required.
#
# NO zswap.compressor HERE, deliberately. zswap is initialised during early boot, before any
# module can be loaded, and Debian builds every non-default compressor as a module
# (CONFIG_CRYPTO_ZSTD=m). Asking for zstd therefore does nothing except print
#     zswap: compressor zstd not available, using default lzo
# on every boot. The kernel default is lzo (CONFIG_ZSWAP_COMPRESSOR_DEFAULT="lzo"), which is
# what actually gets used. To get zstd you would have to leave zswap off on the command line,
# load the crypto modules from the initramfs, and then write to
# /sys/module/zswap/parameters/enabled — not worth it for the marginal gain.
zswap.enabled=1
EOF

echo "==> golden-customize: generating the es_BO.UTF-8 locale"
# `locales` is in golden-packages.list, but a fresh mmdebstrap root only has C.UTF-8
# until a locale is generated. Uncomment (or append) the entry, generate just that
# locale, and make it the system default.
if grep -q '^[#[:space:]]*es_BO\.UTF-8 UTF-8' "$TARGET/etc/locale.gen"; then
  sed -i 's/^[#[:space:]]*es_BO\.UTF-8 UTF-8/es_BO.UTF-8 UTF-8/' "$TARGET/etc/locale.gen"
else
  printf '%s\n' 'es_BO.UTF-8 UTF-8' >> "$TARGET/etc/locale.gen"
fi
$ROOT locale-gen es_BO.UTF-8
cat > "$TARGET/etc/default/locale" <<'EOF'
LANG=es_BO.UTF-8
EOF

echo "==> golden-customize: timezone America/La_Paz"
# tzdata is in golden-packages.list. Symlink + timezone file is the Debian mechanism
# (what dpkg-reconfigure tzdata writes); no daemon reconfiguration needed.
ln -sf /usr/share/zoneinfo/America/La_Paz "$TARGET/etc/localtime"
printf '%s\n' 'America/La_Paz' > "$TARGET/etc/timezone"

echo "==> golden-customize: dropbear unlock on port 2222 (not 22)"
# Upstream mechanism (README.initramfs): DROPBEAR_OPTIONS in this file is baked into
# every initrd by update-initramfs — which the stamp re-runs per machine, so the port
# reaches all targets. Port 22 stays the real sshd's; 2222 is unambiguously "unlock me".
DBCONF="$TARGET/etc/dropbear/initramfs/dropbear.conf"
if [ -f "$DBCONF" ] && grep -q '^#DROPBEAR_OPTIONS=' "$DBCONF"; then
  sed -i 's/^#DROPBEAR_OPTIONS=.*/DROPBEAR_OPTIONS="-p 2222"/' "$DBCONF"
elif ! grep -q '^DROPBEAR_OPTIONS=' "$DBCONF" 2>/dev/null; then
  printf '%s\n' 'DROPBEAR_OPTIONS="-p 2222"' >> "$DBCONF"
fi
grep -q '^DROPBEAR_OPTIONS="-p 2222"$' "$DBCONF" \
  || { echo "ERROR: could not set dropbear port in $DBCONF" >&2; exit 1; }

echo "==> golden-customize: installing the identity-sealing unit"
: "${REPO_DIR:?REPO_DIR must point at the repository}"
install -m 0755 "$REPO_DIR/scripts/seal-identity.sh" "$TARGET/usr/local/sbin/seal-identity.sh"
install -m 0644 "$REPO_DIR/systemd/zfs-stamp-seal.service" \
  "$TARGET/etc/systemd/system/zfs-stamp-seal.service"

echo "==> golden-customize: enabling services"
$ROOT systemctl enable zfs-import-cache.service zfs-mount.service zfs-zed.service || true
$ROOT systemctl enable zfs-stamp-seal.service
$ROOT systemctl enable systemd-networkd.service || true
$ROOT systemctl enable unattended-upgrades.service || true
# Time: timesyncd keeps the clock right (Debian pool defaults need no config); fake-hwclock
# covers the RTC-less gap at boot (Pi fleet has no battery clock at all). NO `|| true` here:
# a missing unit would silently recreate the frozen-clock bug this fixes — fail the build.
$ROOT systemctl enable systemd-timesyncd.service
$ROOT systemctl enable fake-hwclock-load.service fake-hwclock-save.timer
$ROOT systemctl set-default multi-user.target

echo "==> golden-customize: identity must NOT be baked in"
: > "$TARGET/etc/machine-id"
rm -f "$TARGET/etc/ssh/ssh_host_"*
rm -f "$TARGET/etc/dropbear/dropbear_"*_host_key
rm -f "$TARGET/etc/dropbear/initramfs/dropbear_"*_host_key
rm -f "$TARGET/etc/hostid"
# Build-time journal output must not travel to stamped machines (keep the directory itself:
# tmpfiles.d creates /var/log/journal with mode 2755 root:systemd-journal, and journald's
# Storage=auto persists only while that directory exists).
rm -rf "$TARGET/var/log/journal/"* 2>/dev/null || true

# Restore the image's ORIGINAL /etc/resolv.conf (stashed above). Every apt run in this hook —
# kernel install, ZFS install, Incus install — happens BEFORE this line, with the working
# build-time resolver; the shipped image goes back to Debian's convention (stub symlink,
# or its original file) so first-boot DNS works on real hardware.
if [ -n "$RESOLV_LINK" ]; then
  echo "==> golden-customize: restoring /etc/resolv.conf (stub symlink $RESOLV_LINK)"
  rm -f "$TARGET/etc/resolv.conf"
  ln -s "$RESOLV_LINK" "$TARGET/etc/resolv.conf"
elif [ -n "$RESOLV_ORIG" ]; then
  echo "==> golden-customize: restoring original /etc/resolv.conf"
  rm -f "$TARGET/etc/resolv.conf"
  printf '%s\n' "$RESOLV_ORIG" > "$TARGET/etc/resolv.conf"
else
  echo "==> golden-customize: restoring Debian stub /etc/resolv.conf symlink"
  rm -f "$TARGET/etc/resolv.conf"
  ln -s /run/systemd/resolve/stub-resolv.conf "$TARGET/etc/resolv.conf"
fi

echo "==> golden-customize: done"
