# TPM2 boot unlock with Clevis (no PCR)

**Status: CONFIRMED WORKING (2026-11-03).** A LUKS2 container bound with
`clevis luks bind -d DEV tpm2 '{}'` unlocks at boot without a passphrase prompt on the
Debian 13 / stock `initramfs-tools` stack. The binding uses **no PCR policy** — the
`{}` configuration is deliberate, not a placeholder.

This document is the operator procedure. Nothing here is implemented in `zfs-stamp.sh`;
TPM binding is per machine, because the key is sealed to that machine's TPM.

## Why this route

- **No re-encryption.** Clevis adds one LUKS2 keyslot and one JSON token. The LUKS master
  key, the cipher, and the existing passphrase keyslot are untouched.
- **No boot-chain changes.** No GRUB, kernel command line, `crypttab`, or `fstab` edit.
  The repo's pool containers already carry the `initramfs` crypttab option, which is what
  the Clevis initramfs script keys off.
- **Fallbacks remain.** The passphrase prompt and `dropbear-initramfs` on port 2222 still
  work. If TPM unseal fails, the machine is not bricked.
- **No Tang server.** The TPM2 pin is local; no network dependency.

Do **not** use `systemd-cryptenroll` with the stock initramfs. Trixie's
`cryptsetup-initramfs` 2:2.7.5-2 ignores `tpm2-device=` in `crypttab`
([Debian #1137437](https://bugs.debian.org/1137437)): enrollment succeeds, but boot still
prompts. Clevis's own initramfs hook is the working path on trixie.

## Why no PCR

`tpm2 '{}'` seals the key to the TPM with no PCR policy. It is the most reliable option:

- Secure Boot is currently **off**. PCR 7 measures the Secure Boot policy/state, not the
  OS being booted. With Secure Boot off, PCR 7 does not stop another OS on the same machine
  from booting; it mainly adds a failure mode when firmware policy changes.
- No-PCR is unaffected by firmware updates that change PCR values.
- The threat model is **disk theft**, not a whole-machine evil-maid attacker. A thief with
  the machine and its TPM can boot it and unlock. If evil-maid resistance is required, enable
  Secure Boot + MOK first, then rebind with PCR 7.

Future PCR 7 binding, after Secure Boot is on and stable:

```sh
clevis luks bind -d DEV tpm2 '{"pcr_bank":"sha256","pcr_ids":"7"}'
```

PCR 7 changes when the Secure Boot policy changes; repair with `clevis luks regen` (below).

## What changes

| Component | Change |
|---|---|
| Packages | `clevis`, `clevis-luks`, `clevis-tpm2`, `clevis-initramfs` |
| Initramfs | Clevis hook, `tpm2-tools` helpers, `libtss2-tcti-device`, `tpm_crb`/`tpm_tis` |
| LUKS header | One extra keyslot + one `clevis` token per pool container |
| Everything else | Unchanged: master key, passphrase, crypttab, GRUB, ZFS layout, dropbear |

TPM binding must be repeated for **every disk** that has a pool LUKS container. On a
multi-disk server each disk must boot alone, so each container needs its own binding.

**Enrollment must not touch existing LUKS keys.** `clevis luks bind` must only add a new
keyslot and token; the existing passphrase/keyfile keyslots and the LUKS master key must
remain unchanged. Never remove or overwrite an existing keyslot to make room. Back up the
header first and compare `cryptsetup luksDump` keyslots before and after binding.

## Preflight

Run before touching LUKS:

```sh
# TPM2 present and usable?
cat /sys/class/tpm/tpm0/tpm_version_major        # expect 2
ls -l /dev/tpmrm0

# Owner auth set? This transient create fails if it is.
tpm2_createprimary -C o -c /tmp/clevis-preflight.ctx
tpm2_flushcontext -t
rm -f /tmp/clevis-preflight.ctx

# Existing unlock paths
# - passphrase tested on console/IPMI
# - ssh -p 2222 root@<addr> + cryptroot-unlock tested
df -h /boot

# Back up each LUKS header before enrolling
cryptsetup luksHeaderBackup /dev/disk/by-uuid/<uuid> \
  --header-backup-file /root/luks-header-<host>-<disk>.img
chmod 600 /root/luks-header-<host>-<disk>.img
```

If the TPM is absent, TPM 1.2, or owner auth is set, skip the machine rather than forcing it.

## Enroll

```sh
apt-get update
apt-get install -y --no-install-recommends \
  clevis clevis-luks clevis-tpm2 clevis-initramfs
```

Bind each pool container. This prompts once per container for an existing LUKS passphrase:

```sh
mapfile -t devs < <(
  awk '$2 ~ /^UUID=/ { sub(/^UUID=/, "", $2); print "/dev/disk/by-uuid/" $2 }' /etc/crypttab
)

for dev in "${devs[@]}"; do
  [ -b "$dev" ] || { echo "skip missing $dev"; continue; }
  echo "== $dev"
  clevis luks bind -d "$dev" tpm2 '{}'
done
```

For a root-only keyfile instead of an interactive passphrase:

```sh
clevis luks bind -d "$dev" -k /root/luks.key tpm2 '{}'
```

Keep the keyfile `chmod 600`, never on the carrier, and remove it after enrollment.

## Verify before rebooting

```sh
for dev in "${devs[@]}"; do
  [ -b "$dev" ] || continue
  echo "== $dev"
  clevis luks list -d "$dev"

  # Every clevis token must have a Keyslot. A token without one is the
  # Debian #1109055 lockout condition.
  cryptsetup luksDump "$dev" | sed -n '/^Tokens:/,/^Digests:/p'
  tokens=$(cryptsetup luksDump "$dev" | sed -n '/^Tokens:/,/^Digests:/p' \
           | grep -cE '^[[:space:]]+[0-9]+: clevis')
  keyslots=$(cryptsetup luksDump "$dev" | sed -n '/^Tokens:/,/^Digests:/p' \
             | grep -c 'Keyslot:')
  [ "$tokens" -eq "$keyslots" ] \
    || echo "WARNING: $tokens clevis token(s), $keyslots keyslot link(s)"

  # Exercise the same token-export -> clevis decrypt path the initramfs uses.
  id=$(cryptsetup luksDump "$dev" \
       | sed -rn 's/^[[:space:]]+([0-9]+): clevis/\1/p' | head -1)
  [ -n "$id" ] || { echo "NO CLEVIS TOKEN"; continue; }

  cryptsetup token export --token-id "$id" "$dev" \
    | jose fmt -j- -Og jwe -o- \
    | jose jwe fmt -i- -c \
    | clevis decrypt \
    | cryptsetup luksOpen --test-passphrase --key-file - "$dev"
  echo "token test: $?"
done
```

Check the generated initramfs:

```sh
lsinitramfs /boot/initrd.img-$(uname -r) \
  | grep -E 'clevis|tpm2_(unseal|load|createprimary|flushcontext)|tpm_(crb|tis)|libtss2-tcti-device'
```

Do not reboot until every token test exits 0 and the initramfs contains the Clevis and TPM
pieces.

## Boot behaviour

Expect the normal GRUB -> kernel path, then **no passphrase prompt**. The Clevis loop starts
alongside `cryptsetup`'s askpass, finds the token, unseals it, and writes the key into the
passfifo. On the local console the prompt may appear briefly; it should clear on its own.

If it does not clear:

1. Type the LUKS passphrase. The passphrase keyslot is still valid.
2. Or SSH to port 2222 and run `cryptroot-unlock`.
3. Do not reboot repeatedly; capture the console output first.

The Clevis loop retries every 5 seconds and does not kill the passphrase prompt, so a normal
unseal failure degrades to the existing manual paths. The exception is an unbound token
(#1109055), which is why the keyslot check above matters.

## Rollback

```sh
dev=/dev/disk/by-uuid/<uuid>
slot=$(clevis luks list -d "$dev" | awk -F: '/tpm2/{gsub(/ /,"",$1); print $1; exit}')

clevis luks unbind -d "$dev" -s "$slot" -f

# Expect no output / no clevis token:
clevis luks list -d "$dev"
cryptsetup luksDump "$dev" | sed -n '/^Tokens:/,/^Digests:/p'
```

Clevis unbinds by killing the keyslot first and removing the token second. If the second
step is interrupted, an unbound token remains — the #1109055 lockout condition. Remove it:

```sh
cryptsetup token remove --token-id <id> "$dev"
```

The passphrase keyslot is unaffected throughout. Purging the packages is optional:

```sh
apt-get purge clevis-initramfs clevis-tpm2 clevis-luks clevis
update-initramfs -u -k all
```

## Operations

- **Kernel/initramfs update:** no action; `apt` regenerates the initramfs with the hook.
  Re-check `lsinitramfs` after the first update on a new kernel series.
- **Firmware update / Secure Boot change:** with no PCR, the binding is unaffected. If the
  TPM was cleared or the motherboard replaced, boot with the passphrase and rebind:
  `clevis luks regen -d DEV -s SLOT` (prompts for an existing LUKS password), or unbind and
  bind again.
- **Disk replacement:** bind the new container after stamping. Each disk needs its own
  binding.
- **Passphrase rotation:** `cryptsetup luksChangeKey` on the passphrase slot; the TPM
  binding is unaffected.
- **TPM owner auth:** set before enrollment makes `clevis luks bind` fail. Clear it or skip
  the machine.
- **Monitoring:** alert when a machine that normally auto-unlocks reaches the passphrase
  prompt or dropbear. That is the early warning for a TPM/PCR/header change.

## Known bugs and residual risks

- **[Debian #1137437](https://bugs.debian.org/1137437):** stock `cryptsetup-initramfs`
  ignores `tpm2-device=`; `systemd-cryptenroll` alone does not unlock. Use Clevis.
- **[Debian #1109055](https://bugs.debian.org/1109055):** a `clevis` token without a
  `Keyslot` can feed a wrong key and lock out the passphrase prompt. Always verify the
  token has a keyslot after bind/unbind.
- **Multi-container unlock:** Debian's `clevis` local-top script is askpass-driven and
  should handle every `crypttab` entry carrying the `initramfs` option. The docs only
  promise the root volume, so confirm all containers on a multi-disk machine before fleet
  rollout.
- **Whole-machine theft:** no-PCR TPM does not prevent it. Pair with Secure Boot + MOK and
  PCR 7 if that is in scope.
- **Pi/arm64:** exclude. The Pi path has `CRYPT` default `no` and typically no TPM2; keep
  Clevis out of `build/golden-packages.arm64.list`.

## Confirmation status

| Check | Status |
|---|---|
| No-PCR bind + boot unlock | **Confirmed working (2026-11-03)** |
| Multi-container / all pool disks | Verify on the target server class |
| Single-disk boot | Verify |
| Passphrase fallback | Verify |
| Dropbear fallback | Verify |
| Kernel/initramfs update | Verify |
| Unbind + unbound-token recovery | Verify |
| PCR 7 + Secure Boot | Not used yet |

## Sources

- Repo: [README.md](../README.md), [DESIGN.md](../DESIGN.md) §7/§13/§15,
  [bootloader-luks-notes.md](bootloader-luks-notes.md) §8/§9.
- `clevis-luks-bind(1)`, `clevis-luks-unbind(1)`, `clevis-luks-regen(1)`,
  `clevis-encrypt-tpm2(1)` — <https://manpages.debian.org/trixie/clevis-luks/clevis-luks-bind.1.en.html>
- Debian trixie packages: `clevis`, `clevis-luks`, `clevis-tpm2`, `clevis-initramfs`
  (all 20-1), `tpm2-tools` 5.7-1 — <https://packages.debian.org/trixie/clevis>
- Debian bugs: <https://bugs.debian.org/1137437>, <https://bugs.debian.org/1109055>
- Clevis upstream: <https://github.com/latchset/clevis>
- Clevis initramfs-tools scripts (trixie 20-1):
  <https://sources.debian.org/src/clevis/20-1/src/initramfs-tools/>
- ArchWiki Clevis (PCR 7 and `regen` guidance):
  <https://wiki.archlinux.org/title/Clevis>
