# Tang server deployment (Clevis network-bound LUKS unlock)

**Status: deployment instructions.** Nothing here is implemented in `zfs-stamp.sh`. The
Tang server is a separate host; the installer only needs the `clevis*` packages on the
client. This document covers deploying Tang on Debian 13 (trixie) for our authorized
networks, which clients reach over VPN.

Primary sources:

- Tang upstream README and `tang(8)`: <https://github.com/latchset/tang>
- Tang man page (`doc/tang.8.adoc`): <https://github.com/latchset/tang/blob/master/doc/tang.8.adoc>
- Clevis upstream README: <https://github.com/latchset/clevis>
- Debian `tang` / `tang-common` 15-2 package files and `README.Debian`
- Debian `clevis-initramfs` 20-1 scripts (`local-top/clevis`, `hook/clevis`)

## 1. What this buys us

Tang is a **stateless, unauthenticated network-presence service**. A LUKS2 volume bound to
Tang gets an extra keyslot; at boot Clevis contacts the Tang server, performs the
McCallum–Relyea exchange, and recovers the keyslot passphrase. The server stores no
per-client secret and needs no TLS or client authentication. A machine that can reach the
Tang server at boot unlocks unattended; a disk removed from the network cannot.

It is not a replacement for the existing passphrase keyslot. Keep the passphrase keyslot
and the dropbear/console recovery paths; Tang is an additional keyslot.

Tang works without a TPM. It can also be combined with TPM2 via Clevis SSS (for example
"TPM2 **or** Tang") — see §8.

## 2. Network requirement (VPN caveat)

The client's initramfs must be able to reach the Tang server **before the root filesystem
is mounted**. That means:

- The VPN must be **network-level/site-to-site** (router, firewall, WireGuard/OpenVPN on a
  gateway, or a VPN client present in the initramfs). A VPN client that only starts inside
  the installed OS is **too late** — the root disk is still locked at that point.
- If the machine is on a LAN that already routes to the Tang host over the VPN gateway,
  DHCP from the LAN is enough. If it needs a VPN tunnel established from the machine
  itself, that tunnel must be configurable from the initramfs (`ip=`, initramfs VPN
  scripts) and is significantly more fragile.
- Tang should listen only on the authorized network / VPN-reachable interface. Do not
  expose it to the public internet: anyone who can reach `/rec/<kid>` can attempt the
  exchange. Restrict by firewall/source address and network segmentation.
- `clevis-initramfs`'s `local-top/clevis` calls `configure_networking` only when a
  `tang` token is present on the device being unlocked. It uses the kernel `ip=` parameter
  or DHCP. With multiple NICs and no `ip=`, Debian warns and may configure the wrong
  interface. Set `ip=` explicitly for multi-NIC servers.
- Boot-time reachability must be tested after a **cold boot**, not just from the running
  OS. A VPN that works after login proves nothing about initramfs.

Document the Tang URL reachable from initramfs (for example
`http://tang.internal.example:80` or `http://10.x.y.z:9090`).

## 3. Install Tang on the server

On a Debian 13 host inside the authorized network:

```sh
apt-get update
apt-get install -y tang
```

`tang` pulls in `tang-common` and `jose`. The Debian package:

- creates the `_tang` system user/group and `/var/lib/tang` (`0750`, `_tang:_tang`);
- enables and starts `tangd.socket` via the package's systemd integration;
- listens on port **80** by default (`tangd.socket`: `ListenStream=80`, `Accept=true`);
- runs one `tangd` process per connection through `tangd@.service`, as user `_tang`.

Verify:

```sh
systemctl status tangd.socket
ss -ltnp | grep ':80 '
curl -s http://127.0.0.1/adv | jose fmt -j - -g payload -y -o -
```

The first request generates fresh keys if `/var/lib/tang` is empty: an `ES512` signing key
and an `ECMR` exchange key (plus ML-KEM keys if the installed `jose` supports them).
No key generation step is required.

### Non-standard port

If port 80 is unavailable, override the socket unit:

```sh
systemctl edit tangd.socket
```

```ini
[Socket]
ListenStream=
ListenStream=9090
```

Then:

```sh
systemctl daemon-reload
systemctl restart tangd.socket
```

Client Tang URLs must include the port, e.g. `http://tang.internal:9090`. The Debian
`tang-show-keys` helper defaults to port 80; pass the port as its first argument when
using another port.

### Firewall

Allow TCP to the chosen port only from the authorized networks/VPN client subnets. For
example, with nftables/ufw, restrict the source to the internal LAN and VPN range. Do not
NAT or publish Tang to the internet.

### Service hardening notes

- Do not run Tang behind a reverse proxy that strips/rewrites the `/adv` and `/rec`
  paths; it needs both endpoints.
- Upstream notes systemd socket activation spawns one process per connection. For a small
  fleet this is fine. For larger scale, proxy with connection pooling (upstream
  recommends Apache `mod_proxy` `ProxyPass`).
- No TLS is required by the protocol. If TLS is terminated in front of Tang, Clevis must
  be configured with `cacert` (and optionally client cert/key); plain `http://` and TLS
  fields cannot be mixed.

## 3a. Docker deployment (optional)

Yes — Tang runs in a container. Upstream links a community image
(<https://gitlab.com/AdrianKoshka/tang-docker-container/>); there is no official Tang-maintained
image. This repo ships a minimal self-built image and Compose file:

- `research/tang-docker/Dockerfile`
- `research/tang-docker/docker-compose.yml`

The Dockerfile builds Tang `v15` from upstream source in a Debian trixie build stage, then copies
only `tangd` and its linked libraries into a `scratch` runtime image (~10 MB). It is
multi-architecture (verified on `linux/amd64` and `linux/arm64`; the loader/library paths are
discovered from `ldd` rather than hardcoded). It runs as uid/gid
`10001`, stores keys in `/var/db/tang`, listens on container port 9090, and uses a read-only root
filesystem with all capabilities dropped. It contains no shell, package manager, or healthcheck
tool — use `docker logs` and probe from the host.

### Deploy

```sh
cd research/tang-docker

# Bind-mounted key directory must be writable by container uid 10001.
sudo install -d -m 0750 -o 10001 -g 10001 ./tang-db

# Set TANG_BIND to the LAN/VPN-facing host IP (or firewall the default).
TANG_BIND=10.x.y.z docker compose up -d --build
```

Compose maps host port `${TANG_PORT:-80}` (default 80) to container port 9090 and bind-mounts
`./tang-db` at `/var/db/tang`. If port 80 is taken on the host, set `TANG_PORT=9090`; client
Tang URLs then need `:9090`. `./tang-db/` is ignored by git (`.gitignore`) so keys are never
committed. If you use another path, update the bind mount in `docker-compose.yml` and chown it to
`10001:10001`.

The service is reachable only after the host firewall/VPN allows TCP to the published port —
same rule as §3: restrict to authorized networks, never expose publicly.

### Verify

```sh
docker compose ps
docker logs "$(docker compose ps -q tang)"      # expect "Listening on 0.0.0.0:9090"
curl -fsS "http://127.0.0.1:${TANG_PORT:-80}/adv" | head -c 200
```

First `/adv` request auto-generates the `ES512` signing key and `ECMR` exchange key in the
volume (mode 0440, owned by uid 10001). Record the signing-key thumbprint from a client that has
`jose`:

```sh
curl -fsS http://tang.internal/adv \
  | jose fmt -j - -g payload -y -o - \
  | jose jwk thp -i - -a S256
```

Use that `thp` in `clevis luks bind` (§5). To verify the full client protocol without touching
LUKS, on a machine with Clevis:

```sh
printf 'tang-test-secret' \
  | clevis encrypt tang '{"url":"http://tang.internal","thp":"<thumbprint>"}' > /tmp/jwe
clevis decrypt < /tmp/jwe          # must print tang-test-secret
```

Verified 2026-12-26: image built at ~10 MB on amd64 (~9.5 MB on arm64); `/adv` returned a valid
signed advertisement on both architectures; both
keys were generated in the volume; Clevis `encrypt`/`decrypt` round-trip succeeded with pinned
`thp`; `docker compose restart` preserved the same key/thumbprint; read-only rootfs, uid 10001,
and `CAP_DROP=ALL` confirmed via `docker inspect`.

### Backup and updates

Back up the key directory including hidden rotated keys before relying on it:

```sh
sudo tar -C research/tang-docker/tang-db \
  -czf /root/tang-keys-$(hostname)-$(date +%F).tar.gz .
```

Never delete or recreate `tang-db` without a backup: new keys make existing Tang-bound clients
unable to unlock. To update the image, edit `ARG TANG_VERSION` in the Dockerfile (or rebuild with
`--build-arg TANG_VERSION=...`), then `docker compose up -d --build`; the bind-mounted key
directory persists. Key rotation is done directly on `tang-db` as in §6 (the container has no
shell, so rotate from the host or with a helper container).

### Debian package alternative

The Debian `tang` package (15-2) also works in a container but produces a much larger image
(~80 MB with `debian:trixie-slim` + `tang`) because it pulls `jose`, `adduser`, scripts, and the
Debian base. It uses `/var/lib/tang` and user `_tang` instead of `/var/db/tang` and uid 10001.
If you switch, update the Compose volume path and Dockerfile `USER`/`VOLUME`/entrypoint
accordingly. The source-built scratch image is preferred for size; the Debian package is
simpler and gets distro security updates via rebuilds.

Caveats:

- **Persist the key directory.** `/var/db/tang` is bind-mounted from `./tang-db`; keep that
  directory backed up including hidden (rotated) files, same as §4. It must stay owned by
  `10001:10001` with mode `0750`.
- **Do not store the Tang keys on the same physical medium as the disks you are protecting.**
  Upstream calls this out explicitly for container/cluster deployments — a stolen disk that
  carries its own Tang keys defeats the network binding. Run Tang on a separate host.
- **Publish only to the authorized network/VPN address.** Set `TANG_BIND` to the LAN/VPN
  interface IP or firewall the port.
- Container startup/health do not replace the initramfs requirement (§2): clients still need
  network reachability to Tang before root mount.
- The image has no shell, so `docker compose exec tang sh` will not work. Use logs, host-side
  `curl`, and a helper container for volume inspection/backup.

## 4. Back up and record the advertisement

Tang keys are the only secret that matters. Back up `/var/lib/tang` **including hidden
files** (rotated keys are renamed with a leading dot) to secure offline storage before
binding any client.

```sh
tar -C /var/lib/tang -czf /root/tang-keys-$(hostname)-$(date +%F).tar.gz .
chmod 600 /root/tang-keys-*.tar.gz
```

Record the server's signing key thumbprints; clients can pin them so a rogue advertisement
cannot silently replace Tang keys:

```sh
tang-show-keys                 # port 80
# or: tang-show-keys 9090
```

Alternatively compute from a client:

```sh
curl -fsS http://tang.internal/adv \
  | jose fmt -j - -g payload -y -o - \
  | jose jwk thp -i - -a S256
```

Keep the thumbprint(s) in the deployment record. `tang-show-keys` requires `curl`.

## 5. Client binding (on the Debian 13 machine)

Install the client packages (already listed in `build/golden-packages.list`):

```sh
apt-get install -y clevis clevis-luks clevis-tpm2 clevis-initramfs
```

Bind each LUKS2 container to Tang. Clevis adds a new LUKS2 keyslot and a Clevis token; it
does **not** re-encrypt or change the master key.

```sh
# interactive: shows the advertisement and asks to trust its signing key
clevis luks bind -d /dev/disk/by-uuid/<uuid> tang '{"url":"http://tang.internal"}'
```

For unattended/scripted binding, pin the expected thumbprint and use `-y`:

```sh
clevis luks bind -y -d /dev/disk/by-uuid/<uuid> tang \
  '{"url":"http://tang.internal","thp":"<S256-thumbprint>"}'
```

Notes:

- The `thp` value is the S256 thumbprint printed by `tang-show-keys`. Pinning it prevents
  a different server/key from satisfying the binding.
- Use the exact URL the client will use at boot, including port if non-standard.
- The existing passphrase keyslot remains; test it before and after binding.
- Back up each LUKS header before enrolling (see `research/tpm-unlock.md` preflight).
- Multi-disk servers: every disk that must boot alone needs its own binding, same as the
  TPM procedure.

### Initramfs network and rebuild

On Debian initramfs-tools:

1. Ensure the initramfs can bring up the network. For a single-NIC DHCP host, the
   `ip=` kernel parameter or initramfs networking configuration is needed; `clevis` only
   runs `configure_networking` when it sees a Tang token. Add `ip=dhcp` (or a static
   `ip=<client>:<server>:<gw>:<mask>:<host>:<iface>:none`) to `GRUB_CMDLINE_LINUX` if the
   initramfs has no other network setup, then `update-grub`.
2. The repo's pool containers already use the `initramfs` crypttab option. If any LUKS
   device that should unlock via Clevis lacks it, add `initramfs` to its `/etc/crypttab`
   entry.
3. Rebuild the initramfs:

```sh
update-initramfs -u -k all
```

`clevis-initramfs` copies `clevis`, `clevis-decrypt-tang`, `jose`, `curl`, `luksmeta`
and related helpers into the initramfs. It configures networking on demand in
`local-top/clevis`, retries every 5 seconds on failure, and leaves the normal passphrase
prompt available as a fallback.

### Verify

```sh
clevis luks list -d /dev/disk/by-uuid/<uuid>
cryptsetup luksDump /dev/disk/by-uuid/<uuid>    # extra keyslot + clevis token
```

Then test a **cold reboot**. Watch the console/dropbear: Clevis should unlock without a
passphrase. Also confirm that with Tang unreachable the passphrase prompt still appears
(do not lock yourself out). If the machine uses `dropbear-initramfs`, SSH on port 2222
remains the recovery path.

## 6. Key rotation

Rotate periodically or on suspected compromise. Rotation is online; no Tang restart is
needed and no data is re-encrypted.

Upstream script (if shipped/available) or manual equivalent:

```sh
# generate new keys
jose jwk gen -i '{"alg":"ES512"}' -o /var/lib/tang/new_sig.jwk
jose jwk gen -i '{"alg":"ECMR"}'  -o /var/lib/tang/new_exc.jwk
chown _tang:_tang /var/lib/tang/*.jwk
chmod 0440 /var/lib/tang/*.jwk

# hide old keys from advertisement (leading dot)
mv /var/lib/tang/<old_sig>.jwk /var/lib/tang/.<old_sig>.jwk
mv /var/lib/tang/<old_exc>.jwk /var/lib/tang/.<old_exc>.jwk
```

New bindings use the new keys; existing clients continue using hidden old keys. **Do not
delete old keys until every client has been rebound** to the new keys — deleting a key
still referenced by a client makes that disk unbootable via Tang (passphrase/dropbear
still apply). Rebind clients with `clevis luks bind` (new keyslot/token) or `clevis luks
regen` as appropriate, verify cold boot, then remove old hidden keys. Record new
thumbprints and update `thp` pins if used.

If `/var/lib/tang` is lost and not backed up, all Tang-bound clients lose that unlock path
(the LUKS passphrase keyslot remains). Backups must include hidden files.

## 7. High availability

Upstream recommends **client redundancy** over key sharing:

- Run two independent Tang servers with independent keys.
- On the client, use Clevis `sss` with a threshold of 1 over multiple Tang pins, e.g.:

```sh
clevis luks bind -d /dev/disk/by-uuid/<uuid> sss \
  '{"t":1,"pins":{"tang":[{"url":"http://tang1.internal"},{"url":"http://tang2.internal"}]}}'
```

Threshold 1 means either Tang server can unlock. For two servers, a 2-of-2 TPM2 + Tang
policy would be `"t":2` with both pins (strictly requires both).

- Avoid sharing the same key directory between servers unless necessary; if you do, copy
  all files including hidden ones and use DNS round-robin. Shared keys increase compromise
  blast radius.
- Each server's keys must be backed up separately.

## 8. Combining with TPM2

Clevis SSS can require or allow alternatives:

```sh
# TPM2 only — existing per-machine path (research/tpm-unlock.md)
clevis luks bind -d DEV tpm2 '{}'

# TPM2 OR Tang (unlock if either works; useful fallback when TPM unseal fails)
clevis luks bind -d DEV sss \
  '{"t":1,"pins":{"tpm2":{},"tang":{"url":"http://tang.internal","thp":"<thumbprint>"}}}'

# TPM2 AND Tang
clevis luks bind -d DEV sss \
  '{"t":2,"pins":{"tpm2":{},"tang":{"url":"http://tang.internal","thp":"<thumbprint>"}}}'
```

Tang needs the initramfs network path described above; TPM2 does not. Do not remove the
passphrase keyslot.

## 9. Troubleshooting checklist

- `systemctl status tangd.socket` / `journalctl -u tangd@*` on server.
- `curl http://tang.internal/adv` from the client's **running OS** first; then confirm the
  same reachability from initramfs (kernel `ip=`, DHCP, VPN gateway route, firewall).
- `clevis luks list -d DEV` shows the token; `clevis decrypt < jwe` can test manually.
- Multi-NIC hosts: set `ip=` so `configure_networking` picks the right interface.
- VPN only up after login is the usual failure: move Tang behind a network-level VPN
  gateway or put Tang on a LAN reachable before root mount.
- `tang-show-keys` prints nothing if `curl` is missing or the socket/port is wrong.
- If the initramfs hangs waiting for network, the passphrase prompt/dropbear should still
  be available; verify before relying on Tang.
