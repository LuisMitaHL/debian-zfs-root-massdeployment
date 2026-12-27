# Per-machine seeds

A **profile** describes hardware and storage policy: disks, pool topology, firmware mode,
encryption/swap choices. A **seed** describes one specific machine: its hostname, network
configuration, serial console, login user/keys, remote-unlock keys and optional LUKS keyfile.

`scripts/zfs-stamp.sh` takes a profile with `--profile` and a seed with `--seed`:

```sh
sudo /usr/local/sbin/zfs-stamp.sh \
  --profile /etc/zfs-stamp/profiles/server-mirror.conf \
  --seed /media/carrier/server-mirror.seed
```

The legacy single-file form (all settings in one profile) is still accepted for existing
carriers, but new deployments should keep the two files separate. Per-machine keys are
rejected in a profile when `--seed` is used, so a profile can be reused across a fleet
without accidentally cloning hostnames or credentials.

Seeds are **shell fragments sourced by `scripts/zfs-stamp.sh`**, like profiles. Only use
seeds you wrote yourself or trust completely. Single-quote password hashes because they
contain `$` characters.

## Schema

| Key | Default | Meaning |
|---|---|---|
| `HOSTNAME` | required | target hostname (DNS label) |
| `ADDRESS` | `dhcp` | `dhcp` or `static`; applied via `systemd-networkd` |
| `IPV4`, `CIDR`, `GATEWAY`, `DNS` | empty | required when `ADDRESS=static` |
| `SERIAL_CONSOLE` | empty | x86: `ttyS0,115200`; rpi: `serial0,115200` (also `ttyAMA0`/`ttyS0`) — GRUB/kernel/getty console |
| `USERNAME` | empty | login user to create with sudo; empty = root-only |
| `USER_PASSWORD_HASH` | empty | crypt hash (`openssl passwd -6`), never plaintext |
| `USER_AUTHORIZED_KEYS` | empty | path to public-key file installed as `~/.ssh/authorized_keys` |
| `USER_SHELL` | `/bin/bash` | login shell (absolute path) |
| `DROPBEAR_AUTHORIZED_KEYS` | empty | public-key file accepted by initramfs dropbear (port 2222); needed for remote LUKS unlock |
| `LUKS_KEYFILE` | empty | non-interactive `luksFormat`/`open` keyfile; automation only, never leave on carrier |

Relative `LUKS_KEYFILE`, `DROPBEAR_AUTHORIZED_KEYS` and `USER_AUTHORIZED_KEYS` paths are
resolved relative to the seed file's directory.

## Interactive installer (x86_64 ISO)

The live ISO puts `zfs-install.sh` and the `install.seed` template in the live user's home
directory (`/home/user/`). The script:

1. loads the seed as defaults/placeholders;
2. asks for hostname, serial console, network mode/static addressing;
3. lists whole disks from `/dev/disk/by-id` and lets you mark them (numbers/ranges/all),
   then immediately derives `single` vs `server` and suggests `mirror`/`raidz1`/`raidz2`;
4. asks BIOS/UEFI/both (defaulting from the booted firmware);
5. detects AES CPU support and suggests `aes-xts-plain64` or
   `xchacha12,aes-adiantum-plain64`, then asks LUKS sector size (`auto`/`512`/`4096`) and
   swap policy/cipher/sector size;
6. asks login user/password (hashes locally with `openssl passwd -6`), SSH keys, dropbear
   unlock key and LUKS passphrase/keyfile;
7. writes a clean `profile.conf` and `seed.conf` (seed mode `0600`) under `~/zfs-install/`
   and runs `zfs-stamp.sh --profile ... --seed ... --apply --yes`.

```sh
/home/user/zfs-install.sh                    # use ~/install.seed as defaults
/home/user/zfs-install.sh --dry-run          # generate files, show command, do not stamp
/home/user/zfs-install.sh --seed /media/carrier/myhost.seed
```

## Examples

- [`install.seed`](install.seed) — template carried on the ISO
- [`mini-single.seed`](mini-single.seed) — matches `profiles/mini-single.conf`
- [`server-mirror.seed`](server-mirror.seed) — matches `profiles/server-mirror.conf`
- [`server-raidz2.seed`](server-raidz2.seed) — matches `profiles/server-raidz2.conf`
- [`rpi4-usb.seed`](rpi4-usb.seed) — matches `profiles/rpi4-usb.conf`
