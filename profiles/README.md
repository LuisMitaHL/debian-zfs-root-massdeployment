# Profiles and seeds

A **profile** describes hardware and storage policy: which disks, which pool topology,
which firmware, whether and how it is encrypted, swap policy. It is reusable across machines
of the same hardware class.

A **seed** describes one specific machine: hostname, network configuration, serial console,
login user/keys, dropbear unlock key and optional LUKS keyfile. See
[`../seeds/README.md`](../seeds/README.md) for the seed schema and examples.

`scripts/zfs-stamp.sh` accepts `--profile FILE --seed FILE`. When `--seed` is given,
per-machine keys in the profile are rejected. Legacy combined profiles (everything in one
file) are still accepted when `--seed` is omitted.

## Format

Profiles are **shell fragments sourced by `scripts/zfs-stamp.sh`**. This is deliberate: the
stamp environment (live installer or booted Pi helper) is minimal, and sourcing gives us real
arrays for disk lists with **zero parser dependencies** (`yq`, `jq`, Python). There is no YAML
parser to install and nothing to break offline.

> **Trust note:** because a profile is sourced, it executes as shell. Profiles must come from
> the operator's own carrier USB and must never be fetched from an untrusted source.

## Schema

### Required

| Key | Meaning | Values |
|---|---|---|
| `PROFILE_NAME` | Human label, used in logs and the confirmation prompt | string |
| `CLASS` | Hardware class | `mini` \| `server` |
| `DISKS` | Bash array of whole-disk paths | **must be `/dev/disk/by-id/*`** |
| `TOPOLOGY` | Pool layout | `single` \| `mirror` \| `raidz1` \| `raidz2` \| `raidz3` |
| `BOOT_MODE` | Firmware to support | `uefi` \| `bios` \| `both` \| `rpi` |

### Optional (defaults shown)

| Key | Default | Notes |
|---|---|---|
| `POOL` | `rpool` | pool name; must not already be imported on the stamp host — if a booted Pi helper itself uses `rpool`, set e.g. `POOL="rpi02"` |
| `ESP_SIZE` | `1G` | per disk; on `rpi` it is the FAT `/boot/firmware` partition (firmware + kernel8.img + initramfs8) |
| `BOOT_SIZE` | `2G` | ext4 `/boot`, mdadm RAID1 on `server` |
| `BIOS_SIZE` | `1M` | `EF02` BIOS Boot Partition |
| `BOOT_DISKS` | all of `DISKS` | disks that receive a bootloader |
| `CRYPT` | `yes` | LUKS2 containers under the pool (`yes` \| `no`) |
| `LUKS_CIPHER` | `aes-xts-plain64` | `aes-xts-plain64` (512-bit key) \| `xchacha12,aes-adiantum-plain64` (256-bit key) |
| `LUKS_SECTOR_SIZE` | `auto` | `auto` (cryptsetup picks from the device) \| `512` \| `4096`; explicit value is passed as `--sector-size` |
| `SWAP_CIPHER` | `aes-xts-plain64` | plain dm-crypt cipher for `SWAP=ephemeral`; same values as `LUKS_CIPHER` |
| `SWAP_SECTOR_SIZE` | `512` | plain dm-crypt sector size for `SWAP=ephemeral`: `512` \| `4096` |
| `SWAP` | `ephemeral` on `mini`, `none` on `server` and on `rpi` | `ephemeral` \| `none` |
| `SWAP_SIZE` | `4G` | mini only (also `rpi` when `SWAP=ephemeral`) |
| `ZSWAP` | `yes` on `mini`, `no` on `server` and on `rpi` | compressed cache in front of swap |
| `ZRAM` | `no` on `mini`, `yes` on `server` and on `rpi` | RAM-only compressed swap — the **default on `rpi`** (no disk-swap writes, no SD/SSD wear); `SWAP=ephemeral` + `ZSWAP=yes` remain available by setting them explicitly |
| `ZRAM_SIZE` | `ram / 2` | **an expression in MiB, not a percentage** — see note below |
| `GOLDEN_STREAM` | `/media/carrier/rpool.stream.zst` | path to the `zfs send` payload; the interactive installer detects/mounts the carrier and writes the found path here; on a booted Pi helper pass `GOLDEN_STREAM=/path/rpool.stream.zst` or set it here |
| `BOOT_PAYLOAD` | `/media/carrier/boot.tar.zst` | kernel+initramfs payload for ext4 `/boot`; unused on `rpi`; interactive installer writes the detected carrier path |
| `RPI_CONFIG_EXTRA` | empty | `rpi` only: file on the carrier installed as `zfs-stamp-local.txt` on the firmware partition and pulled into the stamp-owned `config.txt` via the firmware's `include` directive |

Per-machine keys (`HOSTNAME`, `ADDRESS`, `IPV4`, `CIDR`, `GATEWAY`, `DNS`, `SERIAL_CONSOLE`,
`USERNAME`, `USER_PASSWORD_HASH`, `USER_AUTHORIZED_KEYS`, `USER_SHELL`,
`DROPBEAR_AUTHORIZED_KEYS`, `LUKS_KEYFILE`) belong in a **seed file**, not a profile — see
[`../seeds/README.md`](../seeds/README.md).

### Encryption (LUKS and ephemeral swap)

Both cipher settings accept the same two names and derive the key size automatically:

| Cipher | Key size | Notes |
|---|---|---|
| `aes-xts-plain64` | 512 bits | Default; uses AES acceleration on x86. |
| `xchacha12,aes-adiantum-plain64` | 256 bits | Adiantum; for CPUs without AES acceleration. The selected cipher also encrypts LUKS2 keyslots. |

```sh
LUKS_CIPHER="aes-xts-plain64"
LUKS_SECTOR_SIZE="auto"      # auto | 512 | 4096
SWAP_CIPHER="aes-xts-plain64"
SWAP_SECTOR_SIZE="512"       # 512 | 4096
```

- The LUKS and swap settings are independent: `SWAP_CIPHER`/`SWAP_SECTOR_SIZE` apply only
  when `SWAP=ephemeral` and are carried explicitly in crypttab
  (`swap,cipher=...,size=...,sector-size=...`). An explicit LUKS sector size is stored in the
  LUKS2 header, so crypttab needs no sector-size option for pool containers.
- `LUKS_SECTOR_SIZE="auto"` leaves the choice to `cryptsetup` (512 on most devices, 4096 on
  4Kn drives). Pass `4096` to force 4 KiB encryption sectors on 512e disks, or `512` for
  compatibility. A larger encryption sector than the physical sector increases the chance of
  torn writes after power loss unless the stack has integrity protection; ZFS checksums and
  redundancy sit above LUKS here, but choose deliberately.
- Adiantum requires kernel crypto support (`CONFIG_CRYPTO_ADIANTUM`). Both golden kernels
  provide it as a module; the arm64 `rpi-v8` kernel ships `adiantum`/`chacha20` modules and
  Debian's `cryptsetup-initramfs` copies them into the initramfs when selected. `scripts/zfs-stamp.sh`
  benchmarks the selected cipher in preflight and verifies the target kernel/initramfs provide
  Adiantum when selected. Plain `aes-xts-plain64` remains the default on every class, including
  `BOOT_MODE=rpi`.

### `ZRAM_SIZE` is an expression, not a percentage

`systemd-zram-generator` evaluates `zram-size` as a function of `MemTotal` in MiB:
`ram / 2`, `min(ram / 2, 4096)`, `ram / 10`.

`ZRAM_SIZE="50%"` does **not** mean half of RAM. The generator exits with
`Error: zram-size zram0` and creates **no zram device at all** — which on a server
(`SWAP=none`, `ZRAM=yes`) leaves the machine with **no swap whatsoever**.
`zfs-stamp.sh`'s verification stage rejects a percentage for this reason.

### Login user and remote unlock

These are seed fields, not profile fields: see [`../seeds/README.md`](../seeds/README.md)
for `USERNAME`, `USER_PASSWORD_HASH`, `USER_AUTHORIZED_KEYS`, `USER_SHELL` and
`DROPBEAR_AUTHORIZED_KEYS`. Password hashes are generated with `openssl passwd -6` and must
be single-quoted because they contain `$`.

### `SERIAL_CONSOLE` (headless machines)

This is a seed field: `SERIAL_CONSOLE="ttyS0,115200"` sets all three layers on x86:

1. the kernel command line (`console=tty0 console=ttyS0,115200` — `tty0` first so a monitor, if
   present, still shows kernel messages, while `/dev/console` and therefore the LUKS prompt is
   the serial port);
2. GRUB (`GRUB_TERMINAL="console serial"`), so the menu and the GRUB shell are usable remotely;
3. a `serial-getty@ttyS0.service` login prompt on the installed system.

Without it the prompt is written to the VGA console only, and the *only* way in is
`dropbear` in the initramfs. Note that VGA-only also makes automated boot testing blind: there
is no way to observe the boot without a framebuffer capture.

## Raspberry Pi (`BOOT_MODE=rpi`)

The Pi 4 B is a different boot world; `rpi` switches the stamp to it while keeping every
other stage (pool, receive, LUKS flag, user, verify) shared:

- **No GRUB, no UEFI.** The stock Broadcom EEPROM firmware reads an **MBR** with a FAT
  partition 1 mounted at `/boot/firmware` and loads `start4.elf` → `kernel8.img` +
  `initramfs8`. There is no `EF02` BIOS partition, no ext4 `/boot`, no
  `grub-install`/`update-grub` — the boot contract is `cmdline.txt` (`root=ZFS=…`,
  `nohibernate`, consoles) instead of `grub.cfg`, and `stage_verify` checks that instead.
- **The stamp owns `config.txt` and `cmdline.txt`.** Verified on the reference machine:
  neither file is owned by any package (`dpkg -S` finds nothing) and `raspi-firmware`'s
  postinst only copies blobs, with the z50 hooks copying kernel/initramfs — nothing ever
  rewrites them. Overrides go through `RPI_CONFIG_EXTRA` (installed as
  `zfs-stamp-local.txt` and pulled in with the firmware's `include` directive), so one-off
  settings survive re-stamps without fighting the stamp for ownership.
- **Partitioning uses `sfdisk` (MBR)**, not `sgdisk` (GPT-only): p1 FAT `/boot/firmware`,
  optional p2 swap (`type=82`), rest `type=83` → LUKS2 (if `CRYPT=yes`) → pool.
- **zram-only swap by default** — no disk-swap writes (wear):
  `SWAP=none`/`ZRAM=yes`/`ZSWAP=no`. Real disk swap stays available: `SWAP="ephemeral"`
  (plain dm-crypt, per-boot random key — works with `CRYPT=no` too) plus `ZSWAP="yes"`.
- **`CRYPT` is a profile flag, default `no` on `rpi`** — encryption stays fully supported
  by flipping it to `yes` (dropbear unlock, crypttab, `CRYPTSETUP=y` apply unchanged).
- **No installer ISO for the Pi.** Raspberry Pi firmware cannot boot ISO images, and
  `build-live.sh` is x86_64-only (it excludes `rpi` profiles). The arm64 rootfs is stamped from
  an **already-booted 64-bit (aarch64) Raspberry Pi helper** with the target SSD attached over
  USB. The helper needs `zfsutils-linux`, `cryptsetup`, `zstd`, `dosfstools` and `util-linux`
  (`modprobe zfs` first). 32-bit `armv7l` userlands are rejected; an x86_64 host with
  `qemu-aarch64` binfmt remains a fallback stamp host.
- **Pool name conflict on a helper Pi.** If the helper is itself booted from ZFS pool `rpool`
  (for example another stamped Pi), set `POOL="rpi02"` (or another unused name) in the target
  profile. The golden stream is received under that name and the boot files reference it;
  preflight refuses to run if `$POOL` is already imported on the helper. The stamp also saves
  and restores the helper's own `/etc/hostid` after creating the target pool.
- **Serial console** uses `serial0` (the firmware alias for the primary UART) —
  `SERIAL_CONSOLE="serial0,115200"`; `enable_uart=1` is added to `config.txt`
  automatically, and the serial getty comes from systemd's getty-generator reading
  `console=` at boot (there is no getty symlink to verify at stamp time).

## Rules the script enforces

1. **`DISKS` must use `/dev/disk/by-id/`.** Anything else is rejected — `/dev/sdX` names are
   not stable across reboots and are the single most common cause of "it installed to the
   wrong disk".
2. `TOPOLOGY=single` requires exactly one disk; `mirror`/`raidz*` require at least the minimum
   device count for that level.
3. `CLASS=mini` requires exactly one disk.
4. `CLASS=server` with `TOPOLOGY=single` is rejected (that is a mini PC with extra steps).
5. Disk size uniformity is checked; mismatched sizes are a warning, not an error.

## Examples

- [`mini-single.conf`](mini-single.conf) + [`../seeds/mini-single.seed`](../seeds/mini-single.seed) —
  single-SSD mini PC, LUKS everywhere, ephemeral encrypted swap + zswap.
- [`server-mirror.conf`](server-mirror.conf) + [`../seeds/server-mirror.seed`](../seeds/server-mirror.seed) —
  two-disk mirror, mdadm RAID1 `/boot`, zram.
- [`server-raidz2.conf`](server-raidz2.conf) + [`../seeds/server-raidz2.seed`](../seeds/server-raidz2.seed) —
  six-disk raidz2.
- [`rpi4-usb.conf`](rpi4-usb.conf) + [`../seeds/rpi4-usb.seed`](../seeds/rpi4-usb.seed) —
  Raspberry Pi 4 B, stock Pi firmware (MBR, no GRUB), USB SSD, no LUKS by default, zram-only
  swap, serial console on `serial0`.
