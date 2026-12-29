# debian-zfs-root

Fast, repeatable provisioning of **Debian 13 "trixie" servers with ZFS root**, from a mobile
one-operator setup, for single-SSD mini PCs and multi-disk servers.

The agreed design is in **[DESIGN.md](DESIGN.md)**. The primary-source research behind it is in
[`research/`](research/).

> **Status: the pipeline works end to end.** The ISO builds and boots (UEFI and BIOS), the
> installer stamps a real disk in QEMU, and the stamped machine boots on its own — GRUB → kernel
> → LUKS prompt → pool import → login prompt. See
> [What has actually been proven](#what-has-actually-been-proven). What is *not* done is listed
> in [`remaining.md`](remaining.md).

## How it works

```
   Arch build host                         carrier USB                      target machine
   ───────────────                         ───────────                      ──────────────
   build-golden.sh ──► rpool.stream.zst ─┐
                       boot.tar.zst      │
                                         ├──► live env + stamp script ──► zfs-stamp.sh
   build-live.sh ───► installer.iso ─────┘                                  ├─ partition
                                                                           ├─ mdadm /boot
                                                                           ├─ LUKS2
                                                                           ├─ zpool create
                                                                           ├─ zfs recv
                                                                           └─ grub on every disk
                                                                                  │
                                                                            first boot: seal-identity.sh
```

One golden root dataset, stamped onto any number of machines. Per-machine differences are
split into a **profile** (hardware/storage/encryption policy) and a **seed** (hostname,
network, login user/keys, dropbear unlock key), never a fork of the image.

## Layout

| Path | What it is |
|---|---|
| [`DESIGN.md`](DESIGN.md) | the agreed design — read this first |
| [`profiles/`](profiles/) | hardware/storage profiles + schema |
| [`seeds/`](seeds/) | per-machine seeds + schema (hostname, network, users, keys) |
| [`scripts/zfs-install.sh`](scripts/zfs-install.sh) | interactive installer on the x86_64 ISO (reads a seed as defaults) |
| [`pick-disks.sh`](pick-disks.sh) | fills a profile's `DISKS` from `/dev/disk/by-id` (also at `/root/pick-disks.sh` on the ISO) |
| [`scripts/zfs-stamp.sh`](scripts/zfs-stamp.sh) | stamps the golden image onto a target (dry-run by default; `--profile` + `--seed`) |
| [`scripts/seal-identity.sh`](scripts/seal-identity.sh) | regenerates machine-id, SSH keys, dropbear keys on first boot |
| [`systemd/zfs-stamp-seal.service`](systemd/zfs-stamp-seal.service) | one-shot unit that runs the above |
| [`build/verify-host.sh`](build/verify-host.sh) | checks the build host can actually build |
| [`build/build-golden.sh`](build/build-golden.sh) | builds the golden ZFS dataset and the `/boot` payload (`--arch=arm64` for the Pi fleet) |
| [`build/golden-packages.list`](build/golden-packages.list) | base packages baked into the image (amd64) |
| [`build/golden-packages.arm64.list`](build/golden-packages.arm64.list) | base packages for the Raspberry Pi (arm64) golden image |
| [`build/golden-customize.sh`](build/golden-customize.sh) | mmdebstrap hook: backports ZFS, Zabbly Incus repo + preinstalled incus, rpi kernel on arm64, no-hibernation, sealing unit |
| [`build/build-live.sh`](build/build-live.sh) | builds the x86_64 live installer medium (USB ISO, with sshd + per-boot root password; puts `zfs-install.sh` + `install.seed` in `/home/user`; excludes `rpi` profiles) |
| [`tests/smoke-stamp.sh`](tests/smoke-stamp.sh) | end-to-end test of the whole pipeline inside a throwaway VM |
| [`tests/installer-qemu.sh`](tests/installer-qemu.sh) | drives the real installer ISO in QEMU over SSH and stamps a disk |
| [`tests/boot-stamped.sh`](tests/boot-stamped.sh) | boots a stamped image in QEMU and answers the LUKS prompt on the VGA console |
| [`tests/inspect-stamped.sh`](tests/inspect-stamped.sh) | assembles a stamped image (LUKS → pool) and dumps its boot-critical config |
| [`tests/test-rpi-plan.sh`](tests/test-rpi-plan.sh) | unit test for the rpi MBR partition planner (sector math, layouts, alignment) |
| [`remaining.md`](remaining.md) | handover: what is proven, what is not, and the hard-won gotchas |
| [`research/`](research/) | primary-source research with citations and UNVERIFIED flags; includes the [TPM2 unlock runbook](research/tpm-unlock.md) |

## Before you build

**Run the host check first.** Two things can only fail at the end of a long pipeline:

```sh
sudo ./build/verify-host.sh
```

It checks, among other things, that:

1. **the docker daemon is reachable** — the sandbox where this was written had the `docker`
   binary but no socket, so this is genuinely unverified;
2. **loop devices can be created** — `live-build` cannot assemble an ISO without
   `/dev/loop-control`. This was also unverified at design time.

Do not proceed until both pass.

## Workflow

### 1. Build the golden image (on the Arch build host)

```sh
sudo ./build/verify-host.sh
sudo ./build/build-golden.sh
```

Produces `out/rpool.stream.zst` and `out/boot.tar.zst`. The build creates a **file-backed ZFS
pool literally named `rpool`** so the dataset paths in the stream match the target exactly.
The golden image also preinstalls **Incus** from the official Zabbly repository
(`https://pkgs.zabbly.com/incus/stable`) and allows that origin in
`unattended-upgrades`, so `incus` packages receive automatic upgrades.

For the **Raspberry Pi fleet** pass `--arch=arm64` (add `qemu-user-binfmt` on the host first —
`systemctl start systemd-binfmt` — so mmdebstrap can run arm64 binaries; the DKMS ZFS compile
under qemu takes tens of minutes, that is normal). Both architectures write the same output
filenames, so build one arch at a time and copy to the carrier before building the other, or
use `OUT=out/arm64`. The arm64 image gets the rpi-v8 kernel and firmware blobs from the
Raspberry Pi OS archive, with ZFS pinned to trixie-backports — one ZFS source for the whole
fleet. There is **no live installer medium for the Pi** — Raspberry Pi firmware cannot boot ISO
images and the live ISO is x86_64-only. Deploy the arm64 rootfs from an **already-booted
64-bit (aarch64) Raspberry Pi** with the target SSD attached over USB (see
[Raspberry Pi deployment](#raspberry-pi-deployment-no-iso)); an x86_64 host with qemu-user
binfmt remains a fallback stamp host.

The build aborts if `zfs.ko` is missing from the image or if `/etc/machine-id` is not empty —
both would produce broken or identity-cloned machines.

### 2. Build the live installer medium (x86_64 only)

```sh
sudo ./build/build-live.sh
```

Produces `out/debian-zfs-installer.iso` (~998 MiB hybrid, syslinux + grub-efi). This ISO is
x86_64-only and does **not** include `rpi` profiles; skip it for Raspberry Pi deployment (see
[Raspberry Pi deployment](#raspberry-pi-deployment-no-iso)). The live user's home directory
(`/home/user/`) contains `zfs-install.sh` and the `install.seed` template.

### 3. Prepare the carrier USB (x86_64 targets)

The ISO is static; the golden image is not. Keep them apart so the ISO does not need rebuilding
every time the golden image changes:

```sh
sudo dd if=out/debian-zfs-installer.iso of=/dev/sdX bs=4M status=progress oflag=sync
# then create a second partition on /dev/sdX labelled CARRIER and copy:
#   out/rpool.stream.zst  -> /media/carrier/rpool.stream.zst
#   out/boot.tar.zst      -> /media/carrier/boot.tar.zst
# optional, auto-detected if present:
#   authorized_keys            -> user ~/.ssh/authorized_keys
#   dropbear_authorized_keys   -> initramfs dropbear authorized_keys
```

Profiles default to exactly those paths.

### 4. Stamp a machine

On the live ISO, plug in the carrier USB (the script scans USB/removable devices, lists them,
mounts the partition containing `rpool.stream.zst` + `boot.tar.zst`, and prompts you to plug
it in and rescan if not found). Copy/edit `/home/user/install.seed` (or a seed from the
carrier) and run:

```sh
/home/user/zfs-install.sh --seed /home/user/install.seed
```

It asks for all per-machine data (hostname, network, login user/keys, dropbear unlock key),
shows whole disks from `/dev/disk/by-id` for marking (deriving single vs RAID layout),
detects AES support and suggests AES-XTS or Adiantum, asks BIOS/UEFI and LUKS/swap options,
writes a clean profile + seed under `~/zfs-install/`, then runs the stamp.

To run the stamp manually with a hardware profile and per-machine seed:

```sh
sudo /usr/local/sbin/zfs-stamp.sh \
  --profile /etc/zfs-stamp/profiles/server-mirror.conf \
  --seed /media/carrier/server-mirror.seed
```

**Dry run is the default.** Nothing is written until you add `--apply`. The script refuses to
run unless every disk is a real `/dev/disk/by-id/*` device. Legacy combined profiles without
`--seed` are still accepted.

### 5. Verify

Run the acceptance gate in [DESIGN.md §14](DESIGN.md). The checks that actually catch
golden-image bugs are **identity uniqueness** (stamp two machines, diff their machine-id, SSH
host keys and dropbear initramfs keys) and **single-disk boot** (servers must boot with all but
one disk removed).

## Raspberry Pi deployment (no ISO)

Raspberry Pi firmware cannot boot ISO images, so there is no Pi installer medium and
`build-live.sh` is x86_64-only. Deploy the arm64 golden rootfs from an **already-booted 64-bit
(aarch64) Raspberry Pi** ("helper") with the target SSD attached over USB:

1. On the build host, build the arm64 golden stream (step 1 with `--arch=arm64`). Only
   `out/arm64/rpool.stream.zst` is needed; `boot.tar.zst` is unused on `BOOT_MODE=rpi`.
2. Copy this repository and `out/arm64/rpool.stream.zst` to the helper Pi. The helper userland
   must be 64-bit (`uname -m` prints `aarch64`); 32-bit Raspberry Pi OS is rejected.
3. On the helper, install the stamp tools and load ZFS:

   ```sh
   sudo apt-get update
   sudo apt-get install -y zfsutils-linux cryptsetup zstd dosfstools util-linux
   sudo modprobe zfs
   ```

4. Attach the target SSD over USB and set its `/dev/disk/by-id/*` paths in the profile (or run
   `sudo ./pick-disks.sh profiles/rpi4-usb.conf`). If the helper is itself booted from ZFS pool
   `rpool` (for example another stamped Pi), set a different `POOL` in the target profile, e.g.
   `POOL="rpi02"`; the stream is received under that name and preflight refuses a name that is
   already imported on the helper.
5. From the repository on the helper, dry-run and then apply:

   ```sh
   sudo env GOLDEN_STREAM="$HOME/rpool.stream.zst" \
     ./scripts/zfs-stamp.sh --profile profiles/rpi4-usb.conf \
     --seed seeds/rpi4-usb.seed
   sudo env GOLDEN_STREAM="$HOME/rpool.stream.zst" \
     ./scripts/zfs-stamp.sh --profile profiles/rpi4-usb.conf \
     --seed seeds/rpi4-usb.seed --apply --yes
   ```

   `GOLDEN_STREAM` may be set in the profile instead. The stamp generates a fresh target
   `/etc/hostid` and restores the helper's own `/etc/hostid` after pool creation.
6. Shut down the helper, move the SSD to the target Pi, and boot it. The first boot runs
   `seal-identity.sh` to seal machine-id/SSH/dropbear identity.

An x86_64 Linux host with ZFS and `qemu-aarch64` binfmt still works as a fallback stamp host,
but the booted 64-bit Pi is the primary Pi workflow.

## Testing in a throwaway VM

Four tests, in increasing order of convincingness. All run in the Incus VM, none touch real
hardware.

| Test | What it does | Roughly |
|---|---|---|
| [`tests/smoke-stamp.sh`](tests/smoke-stamp.sh) | stamps loop-backed "disks" with the real script | ~15 min (DKMS dominates; `SKIP_GOLDEN=1` to skip) |
| [`tests/installer-qemu.sh`](tests/installer-qemu.sh) | boots the real ISO in QEMU/BIOS, logs in over SSH, stamps one 16 G disk | ~15 min |
| [`tests/boot-stamped.sh`](tests/boot-stamped.sh) | boots the stamped image in QEMU/BIOS and types the LUKS passphrase on the VGA console | ~1 min |
| [`tests/inspect-stamped.sh`](tests/inspect-stamped.sh) | assembles a stamped image offline and dumps its boot-critical config | ~30 s |

```sh
incus launch images:debian/13 zfstest --vm -c limits.cpu=4 -c limits.memory=8GiB
incus storage volume create default scratch --type=block size=30GiB
incus config device add zfstest scratch disk pool=default source=scratch
# Note: device names are NOT stable across VM reboots (sda/sdb swap). Find the scratch disk
# by size rather than hardcoding it.
incus exec zfstest -- bash -c 'S=$(lsblk -dno NAME,SIZE | awk "\$2==\"30G\"{print \$1}" | head -1);
  mkfs.ext4 -F "/dev/$S" && mkdir -p /mnt/scratch && mount "/dev/$S" /mnt/scratch'
incus file push -r . zfstest/
incus exec zfstest -- bash /root/debian-zfs-root/tests/installer-qemu.sh
incus exec zfstest -- bash /root/debian-zfs-root/tests/boot-stamped.sh
```

`installer-qemu.sh` takes `scripts/zfs-stamp.sh` **from the carrier**, not from the copy baked
into the ISO, so a script change is testable in ~15 minutes rather than after a ~16-minute ISO
rebuild.

To look at a stamped image without booting it:

```sh
incus exec zfstest -- bash /root/debian-zfs-root/tests/inspect-stamped.sh /mnt/scratch/single.img
```

The smoke test also covers the encryption matrix. Reuse the golden build from the first run:

```sh
# Adiantum volume cipher + 4 KiB LUKS sectors + 4 KiB Adiantum ephemeral swap:
incus exec zfstest -- env REPO=/root/debian-zfs-root SKIP_GOLDEN=1 DISK_SIZE=10G \
  SMOKE_LUKS_CIPHER=xchacha12,aes-adiantum-plain64 SMOKE_LUKS_SECTOR_SIZE=4096 \
  SMOKE_SWAP=ephemeral SMOKE_SWAP_CIPHER=xchacha12,aes-adiantum-plain64 \
  SMOKE_SWAP_SECTOR_SIZE=4096 \
  bash /root/debian-zfs-root/tests/smoke-stamp.sh
```

It prints `crypttab`, `fstab`, the `CRYPTSETUP` hook, `grub.cfg`'s default entry, the root
dataset properties and the initramfs's cryptsetup/dropbear counts, then tears everything down
and — importantly — restores the root dataset's `mountpoint=/`, which it has to change in order
to mount the golden root somewhere harmless. **Prefer BIOS for automated tests**: no OVMF, no
`vars.fd`, no NVRAM to accumulate stale boot entries.

Tear down with:

```sh
incus delete -f zfstest && incus storage volume delete default scratch
```

`build-golden.sh --native` runs `mmdebstrap` directly instead of in a container. It is what the
smoke test uses, and it is also the right mode if you ever build on a Debian host.

## What has actually been proven

Everything below was executed in the test VM; the artifacts are the QEMU console logs.

| Proven | Evidence |
|---|---|
| The ISO **builds** — 998 MiB bootable hybrid, ~16 min with a warm cache | `out/build-live.log` |
| The ISO **boots UEFI and BIOS** | QEMU boot logs of both |
| The **package cache persists** — 890 MB in `out/lb-cache/` | see [Caching downloads](#caching-downloads) |
| The **installer runs end to end in QEMU/BIOS** and stamps one disk | `installed 'mini-single' onto 1 disk(s)` |
| **The stamped machine boots**: GRUB menu → kernel → `Please unlock disk zfs0` → `cryptsetup: zfs0: set up successfully` → `Debian GNU/Linux 13 mini01` → `login:`, in **27 s** | `tests/boot-stamped.sh` |
| **The booted machine's own journal confirms the plumbing**: `root=ZFS=rpool/ROOT/debian … nohibernate zswap.enabled=1`; `zswap: loaded using pool lzo/zsmalloc`; `systemd-makefs: /dev/mapper/swap successfully formatted as swap`; `Activated swap dev-mapper-swap.swap`; **0** dependency failures or timeouts | `journalctl -D <root>/var/log/journal -b` |
| `crypttab` is keyed by **LUKS UUID**, so the boot does not depend on device names | locked container opened by UUID at boot |
| The **ISO carries `/README.txt`** at its root (and `/root/README.txt` in the live session), byte-identical to `build/iso-readme.txt` | `isoinfo -x '/README.TXT;1'` |
| **OpenZFS 2.4.4 compiles via DKMS** against the stock 6.12 kernel | `find … -name 'zfs.ko*'` |
| The initramfs contains **cryptsetup + dropbear** (6 / 7 entries) and a per-machine dropbear host key | `lsinitramfs` |
| `/dev/disk/by-id` behaves; partitions are addressed as `<by-id>-part<N>` | installer log |

**TPM2 unlock is confirmed working with Clevis on Debian 13**; the current policy is to enroll
it **only after Secure Boot is enabled**, using a PCR 7 binding
(`clevis luks bind … tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'`). An earlier no-PCR binding
(`tpm2 '{}'`) was confirmed working on 2026-11-03 but is superseded. The binding is per
machine, not an image change. The full procedure, verification, and rollback are in
[`research/tpm-unlock.md`](research/tpm-unlock.md). Multi-container/single-disk boot and the
passphrase/dropbear fallbacks still need to be recorded across the fleet.

## The bugs booting a stamped image found

The project's own test suite reported success four times on machines that could not boot. Booting
one is what exposed all of these:

1. **No `grub.cfg`.** `grub-install` lays down modules but does *not* write a menu; nothing ran
   `update-grub`. The target had `i386-pc/` with 289 modules, a `grubenv`, and no `grub.cfg` —
   GRUB drops to its own prompt. This is why a stamped machine had never booted.
2. **`systemd-cryptsetup` missing.** It is only a `Recommends` of `systemd`, and
   `--variant=important` drops Recommends. Debian **masks** `cryptdisks.service` (it is a symlink
   to `/dev/null`), so `/etc/crypttab` was *completely inert at boot*: the ephemeral swap device
   never appeared and every boot stalled ~90 s on `dev-mapper-swap.device`. Login prompt at
   **t=112 s → t=24 s** once installed.
3. **`zram-size = 50%` is not a valid value.** `systemd-zram-generator` wants an *expression in
   MiB* (`ram / 2`). `50%` makes the generator exit with an error and create **no device** — so a
   server with `SWAP=none, ZRAM=yes` had **no swap at all**.
4. **zram was on even where it was turned off.** The package ships a bare `[zram0]` section in
   `/usr/lib/systemd/zram-generator.conf`; with no `/etc` override the default applies, so mini
   PCs got zram swap on top of their disk swap. The stamp script now always writes
   `/etc/systemd/zram-generator.conf`.
5. **`zpool export` failed on every run.** Three real causes, all fixed and all mount-related:
   `umount` was being used on ZFS *dataset* mountpoints (`umount -l` detaches a dataset without
   telling ZFS, after which `export`, `export -f` and `destroy -f` all refuse with nothing
   mounted, until a reboot); `zfs unmount -a` **skips `canmount=noauto` datasets**, which the
   staging root deliberately is; and leaving the root mounted while `stage_finish` rewrites its
   `mountpoint` to `/` makes `zpool export` try to unmount the live root. A fourth cause remains
   unidentified **in the live environment only** — the equivalent sequence exports cleanly on the
   VM host, and stopping `zfs-zed` (which does run on the medium) did not help. It is non-fatal
   and the target boots; see [`remaining.md`](remaining.md) §5.5.
6. **`zswap.compressor=zstd` did nothing.** Debian builds the crypto algorithm as a module
   (`CONFIG_CRYPTO_ZSTD=m`) and zswap initialises before modules can load, so every boot logged
   `zswap: compressor zstd not available, using default lzo`. The request has been removed; the
   journal now shows `zswap: loaded using pool lzo/zsmalloc` with no complaint.

`zfs-stamp.sh` gained a `stage_verify` stage that refuses to report success unless `grub.cfg` is
valid, the initramfs can unlock the pool, `crypttab` entries are UUID-keyed, `systemd-cryptsetup`
is present and the zram config matches the class. Every check corresponds to one of the failures
above, plus two that only showed up in the logs.

### The earlier bug the VM test existed to find

Debian's `cryptsetup-initramfs` only pulls itself into the initramfs when it can identify an
encrypted **root device**. With ZFS-on-LUKS the root is a *dataset*, so that detection never
fires: the initramfs shipped with **zero** cryptsetup and **zero** dropbear entries, and a
stamped machine would not have booted. `scripts/zfs-stamp.sh` now forces `CRYPTSETUP=y` in
`/etc/cryptsetup-initramfs/conf-hook`. Measured before/after: cryptsetup 0 → 6 entries,
dropbear 0 → 7, plus the `cryptroot` script.

## Caching downloads

**Yes, and you are already paying for it twice if you don't.** live-build caches by default —
`--cache`, `--cache-packages` and `--cache-indices` all default to *true* — storing downloaded
`.deb` files and apt indices under `<build>/cache`. Our first ISO builds threw that away,
because the build runs on the container's own filesystem (it has to: see below) and the
container is `--rm`.

`build-live.sh` now bind-mounts a host directory (`out/lb-cache`, override with `CACHE_DIR=`)
over `/lb/cache`, so the cache survives between runs. This is safe on the host's `nodev`
subvolume precisely because the cache holds only regular files — no device nodes, unlike the
chroot.

Measured after one build:

| Cache component | Size | What it saves |
|---|---|---|
| `packages.chroot` | 518 M | the bulk of the ~1 GB of `.deb`s |
| `bootstrap` | 261 M | the debootstrap stage |
| `packages.bootstrap` | 48 M | bootstrap packages |
| `contents.chroot` | 49 M | the contents index |
| `packages.binary` | 15 M | binary-stage packages |
| **total** | **890 M** | |

To go further, point the build at your existing **apt-cacher-ng** (`laotrared-debian-mirror`)
with `lb config --apt-http-proxy`. That caches across *machines and clean rebuilds*, which the
local cache cannot.

## Still unverified

| Area | Why it still needs a look |
|---|---|
| **Real hardware** | Everything was tested in QEMU. `DESIGN.md` §14 (identity uniqueness across two machines, single-disk boot, mdadm degradation) has never run on a physical machine. |
| **Raspberry Pi native stamp** | The rpi partition planner and ISO profile exclusion are unit-tested; stamping from an already-booted aarch64 Pi helper has not been exercised on real hardware here. |
| UEFI automated test | The stamped image has only been booted on **BIOS**. UEFI booting of the ISO works, but the automated UEFI test drops to the firmware shell because the reused `vars.fd` accumulates NVRAM entries; use a fresh `OVMF_VARS_4M.fd` per run and `-boot order=d`. |
| **`/etc/hostid` vs the pool-label hostid** | `zgenhostid` writes the file; whether it updates the running kernel hostid ZFS reads is unclear. Symptom if it matters: "pool may be in use from other system" → one-off `zpool import -f`. The stamped image did boot, so it is at least not fatal. |
| Server class end to end | Only the mini profile has been stamped and booted. mdadm RAID1 `/boot`, raidz topologies, and the zram path are exercised only by the loop-disk smoke test. |
| `smoke-stamp.sh` status | It was 14/14 **before** `stage_finish` and the crypttab-UUID change landed, and has not been green since — the VM rebooted mid-run twice. Its assertions have been updated for the new `stage_verify` stage and the root-dataset layout, plus new ones for `grub.cfg`, `systemd-cryptsetup` and zram, but it has not been re-run to green. See `remaining.md` §5.1 and §5.2. |
| Cache speedup | The 890 MB cache is populated; the second-build speedup has not been measured. |
| TPM2 fleet breadth | Clevis TPM2 unlock is confirmed, but enrollment is only done with Secure Boot enabled and PCR 7; multi-container/single-disk boot, passphrase/dropbear fallback, and kernel updates are not yet recorded across the fleet. See [TPM2 unlock](#tpm2-unlock) and [`research/tpm-unlock.md`](research/tpm-unlock.md). |
| Secure Boot | Off and not yet validated end to end. DKMS already auto-signs `zfs.ko` with `/var/lib/dkms/mok.{key,pub}`; the remaining work is per-machine MOK enrollment and testing. See [Secure Boot](#secure-boot). |

## Secure Boot

Secure Boot is **off** by default. The design keeps the path additive, but it is not a
tested feature yet.

**What is already in place**

- GRUB is the only bootloader on UEFI; `/boot` is ext4, so GRUB never reads ZFS. The only
  out-of-tree binary on the boot path is `zfs.ko` (plus `spl.ko`).
- The golden image ships Debian's `shim-signed` and `grub-efi-amd64-signed`
  (`build/golden-packages.list`).
- Trixie's `dkms` auto-signs `zfs.ko`/`spl.ko` with a self-signed MOK key pair at
  `/var/lib/dkms/mok.{key,pub}`. This was observed during the VM smoke test, so signing
  itself is not the missing piece.

**What is not done yet**

- The live installer ISO is built with `--uefi-secure-boot disable` (`build/build-live.sh`).
  Boot the live medium with Secure Boot **off** (or in BIOS/CSM mode); enable Secure Boot
  only on the stamped target.
- No automation imports the MOK key. Enrollment is interactive, per machine, at the firmware
  MOK Manager.
- A stamped image has not been booted with Secure Boot enabled; only BIOS boot has been
  exercised so far.
- The DKMS MOK key pair is currently cloned from the golden image: `seal-identity.sh` does
  **not** regenerate it. Before relying on Secure Boot across a fleet, give each machine its
  own MOK key (or deliberately use a fleet key) and re-sign the ZFS modules before
  enrollment.
- TPM2 unlock is only enrolled **after Secure Boot is enabled**, using a PCR 7 Clevis
  binding; the earlier no-PCR binding is not used. See [TPM2 unlock](#tpm2-unlock) and
  [`research/tpm-unlock.md`](research/tpm-unlock.md).

**Expected manual enablement (per machine, untested)**

1. Boot the stamped machine in UEFI mode with Secure Boot **off**. Confirm the DKMS key and
   module signature are present:

   ```sh
   ls -l /var/lib/dkms/mok.pub
   modinfo zfs | grep -E '^(signer|sig_key|sig_hashalgo)'
   ```

2. Import the MOK key and set a one-time enrollment password:

   ```sh
   sudo mokutil --import /var/lib/dkms/mok.pub
   sudo reboot
   ```

3. At the reboot, enter the firmware **MOK Manager** (usually `Perform MOK management` →
   `Enroll MOK` → `View key` → `Continue` → enter the one-time password → `Reboot`).
4. Enable Secure Boot in the firmware setup, boot the machine, and verify:

   ```sh
   mokutil --sb-state
   modinfo zfs | grep -E '^(signer|sig_key|sig_hashalgo)'
   ```

   `mokutil --sb-state` should report Secure Boot enabled, and `zfs` should load from the
   signed module. If the module fails to load, ZFS root will not import — keep Secure Boot
   disableable in firmware and a recovery medium available.
5. Firmware that does not trust the Microsoft UEFI CA/shim must enroll Debian's key (or your
   own custom keys) in firmware instead of relying only on MOK.
6. Only after Secure Boot is verified enabled, continue with
   [TPM2 unlock](#tpm2-unlock) using a PCR 7 binding.

## TPM2 unlock

TPM2 auto-unlock uses **Clevis with PCR 7** (`tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'`)
on the LUKS2 pool containers. **Secure Boot must be enabled before enrolling TPM2**; do not
bind a machine while Secure Boot is off. The binding is **per machine** and is not automated
by `zfs-stamp.sh`.

**How it works**

- `clevis luks bind` adds one LUKS2 keyslot and one Clevis token per pool container. It does
  not re-encrypt anything: the LUKS master key, cipher, and existing passphrase keyslot stay
  untouched.
- **Enrollment must be additive only.** It must not modify, replace, or remove any existing
  LUKS keyslot or the master key. Do not run `cryptsetup luksKillSlot`, `luksChangeKey`, or
  `luksErase` as part of enrollment. Back up the header first, record the existing keyslots,
  and confirm they are unchanged afterward.
- There are no boot-chain changes. Clevis uses the `initramfs` option already present on the
  pool's `crypttab` entries and its own `clevis-initramfs` hook.
- The passphrase prompt and dropbear on port 2222 remain valid fallbacks.
- The golden image already ships `clevis`, `clevis-luks`, `clevis-tpm2`, and
  `clevis-initramfs` (`build/golden-packages.list`).
- Use Clevis, **not** `systemd-cryptenroll`: trixie's `cryptsetup-initramfs` ignores
  `tpm2-device=` in `crypttab` ([Debian #1137437](https://bugs.debian.org/1137437)), so
  enrollment succeeds but boot still prompts.

**Prerequisite: Secure Boot + PCR 7**

- Enroll TPM2 only after Secure Boot is enabled and verified (`mokutil --sb-state` reports
  `SecureBoot enabled`, and the signed `zfs` module loads).
- The binding uses PCR 7, which measures the Secure Boot policy/state. An earlier no-PCR
  binding (`tpm2 '{}'`) was confirmed working on 2026-11-03, but it is superseded: TPM2
  enrollment is not done with Secure Boot off.
- PCR 7 changes when Secure Boot or firmware policy changes. Repair with `clevis luks regen`
  or unbind/rebind; the passphrase and dropbear fallbacks remain available.
- PCR 7 binds unlock to the Secure Boot state, not to the full booted OS. Keep the passphrase
  keyslot and dropbear recovery path.

Raspberry Pi/arm64 has no TPM2 path; do not enroll Pi machines.

**Preflight**

Run before touching LUKS:

```sh
# Secure Boot must already be enabled and the signed module must load:
mokutil --sb-state                            # expect "SecureBoot enabled"
modinfo zfs | grep -E '^(signer|sig_key|sig_hashalgo)'

# TPM2 present and usable?
cat /sys/class/tpm/tpm0/tpm_version_major    # expect 2
ls -l /dev/tpmrm0

# Fails if TPM owner auth is set:
tpm2_createprimary -C o -c /tmp/clevis-preflight.ctx
tpm2_flushcontext -t
rm -f /tmp/clevis-preflight.ctx

# Test the existing passphrase and dropbear unlock paths first.
# Back up every LUKS header before enrolling:
cryptsetup luksHeaderBackup /dev/disk/by-uuid/<uuid> \
  --header-backup-file /root/luks-header-<host>-<disk>.img
chmod 600 /root/luks-header-<host>-<disk>.img
```

Do not proceed if Secure Boot is disabled. If the TPM is absent, TPM 1.2, or owner auth is
set, skip the machine.

**Enroll**

Bind every pool LUKS container. This prompts once per container for an existing LUKS
passphrase:

```sh
mapfile -t devs < <(
  awk '$2 ~ /^UUID=/ { sub(/^UUID=/, "", $2); print "/dev/disk/by-uuid/" $2 }' /etc/crypttab
)

for dev in "${devs[@]}"; do
  [ -b "$dev" ] || { echo "skip missing $dev"; continue; }
  echo "== $dev"
  sudo clevis luks bind -d "$dev" tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
done
```

A multi-disk server needs a binding on **every** pool container, because each disk must be
able to boot alone. For a root-only keyfile instead of an interactive passphrase, use
`clevis luks bind -d "$dev" -k /root/luks.key tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'`;
keep the keyfile mode `0600`, never on the carrier, and remove it after enrollment.

Existing LUKS keys must remain untouched. If a container has no free keyslot, stop and
investigate; do not overwrite or delete an existing keyslot to make room. Record the keyslot
table before binding and compare it afterward (`cryptsetup luksDump "$dev"`).

**Verify before rebooting**

```sh
for dev in "${devs[@]}"; do
  [ -b "$dev" ] || continue
  echo "== $dev"
  clevis luks list -d "$dev"
  cryptsetup luksDump "$dev" | sed -n '/^Tokens:/,/^Digests:/p'
done

lsinitramfs /boot/initrd.img-$(uname -r) \
  | grep -E 'clevis|tpm2_(unseal|load|createprimary|flushcontext)|tpm_(crb|tis)|libtss2-tcti-device'
```

Every Clevis token must have a linked `Keyslot`: a token without one is the
[Debian #1109055](https://bugs.debian.org/1109055) lockout condition. The full token-export →
`clevis decrypt` → `cryptsetup luksOpen --test-passphrase` check is in
[`research/tpm-unlock.md`](research/tpm-unlock.md). Do not reboot until every token test exits
0 and the initramfs contains the Clevis and TPM pieces.

**Boot behaviour and fallback**

Expect GRUB → kernel with **no passphrase prompt**. The Clevis loop may briefly show the
normal prompt on the local console before clearing it. If it does not clear:

1. Type the LUKS passphrase — the passphrase keyslot is still valid.
2. Or SSH to port 2222 and run `cryptroot-unlock`.
3. Do not reboot repeatedly; capture the console output first.

**Rollback**

```sh
dev=/dev/disk/by-uuid/<uuid>
slot=$(clevis luks list -d "$dev" | awk -F: '/tpm2/{gsub(/ /,"",$1); print $1; exit}')
sudo clevis luks unbind -d "$dev" -s "$slot" -f
```

The passphrase keyslot is unaffected. If unbind is interrupted, an unbound token may remain:
remove it with `cryptsetup token remove --token-id <id> "$dev"`. Purging the Clevis packages
is optional; if done, regenerate the initramfs with `update-initramfs -u -k all`.

**Operations**

- **Kernel/initramfs update:** `apt` regenerates the initramfs with the hook; re-check
  `lsinitramfs` after the first update on a new kernel series.
- **Firmware / Secure Boot change:** PCR 7 changes with the Secure Boot policy/state. If the
  firmware, Secure Boot state, or TPM changes (including a cleared TPM or replaced
  motherboard), boot with the passphrase and repair with `clevis luks regen -d DEV -s SLOT`
  or unbind/rebind.
- **Disk replacement:** bind the new container after stamping; each disk needs its own
  binding.
- **Passphrase rotation:** `cryptsetup luksChangeKey` on the passphrase slot; the TPM
  binding is unaffected.

Not yet verified fleet-wide: multi-container/single-disk boot, passphrase/dropbear fallback,
kernel updates, and unbind/unbound-token recovery. Full runbook, sources, and known bugs:
[`research/tpm-unlock.md`](research/tpm-unlock.md).

## Decisions worth remembering

- **No `bpool`, no ZFSBootMenu.** GRUB on both UEFI and BIOS; `/boot` is ext4 (mdadm RAID1 on
  servers), so no bootloader ever reads ZFS. This keeps the future Secure Boot path to a signed
  Debian GRUB plus a signed `zfs.ko`.
- **No compatibility pin** on `zpool create`. Safe only because the installer environment is
  built from the same trixie-backports source as the target. If the live environment ever moves
  ahead of the fleet's OpenZFS version, the pin must come back — see DESIGN.md §6.
- **No `altroot` (`-R`).** It is a *persistent* pool property, not a per-import one, so it
  survives reboots and has to be cleared before the target can boot. Mountpoints are set
  explicitly instead.
- **The kernel command line is not optional plumbing.** `nohibernate` and the zswap parameters
  all reach the kernel through `/etc/default/grub.d/99-zfs-stamp.cfg`, which only takes effect
  because `update-grub` runs afterwards.
- **Hibernation is disabled four ways**: `nohibernate`, `sleep.conf.d`, masked units, and the
  absence of any resumable swap image.
- **dropbear unlock is interactive; Clevis-TPM2 is the fix.** Every unattended reboot otherwise
  needs a human. Clevis TPM2 with Secure Boot + PCR 7 is the path; TPM2 enrollment is only
  done after Secure Boot is enabled. The passphrase and dropbear remain fallbacks. See
  [`research/tpm-unlock.md`](research/tpm-unlock.md).
- **Time sync is baked into the image, not assumed.** `systemd-timesyncd` (Debian-pool
  defaults, zero config) + `fake-hwclock`. The Pi 4 has no battery RTC: without these the
  clock froze at image-build date after every boot (observed on the first stamped Pi;
  diana survives only via timesyncd). `fake-hwclock load` moves the clock only *forward*, so
  it is a no-op on machines with a working RTC.
- **`atime=off` on the pool.** The fleet is flash-backed; atime updates are pure write
  amplification. `/boot` already mounts `noatime`, and the reference host diana also runs
  `atime=off` locally.
- **Sealing re-homes the persistent journal.** journald (`Storage=auto`) persists only into
  `/var/log/journal/<machine-id>`; PID1 generates a machine-id at boot *before*
  `seal-identity.sh` writes the sealed one, so the script also recreates that directory
  under the new id — otherwise the journal stays volatile-only and `journalctl -b` finds no
  boots (observed on the first stamped Pi).
- **Interface names: `eth0` on mini PCs + all `rpi`, predictable names on servers.** The
  stamp writes an *empty* `/etc/systemd/network/99-default.link` for those classes — systemd
  does not merge `.link` files, so the empty `/etc` file replaces the stock policy and udev
  keeps the kernel's `eth0` (the reference official image uses the same trick; `dpkg -S`
  owns no such file there). Servers keep Debian's `eno1`/`end0`. Cosmetic either way:
  `10-wired.network` matches `Name=en*`, which covers both spellings.
