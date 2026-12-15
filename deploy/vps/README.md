# Deploy the relay on a VPS

This runs the relay, Postgres and [Caddy](https://caddyserver.com/) with Docker
Compose on one small Linux server (2 vCPU and 4 GB RAM is plenty for a closed
beta). Caddy obtains and renews the TLS certificate and forwards everything,
including the `/v1/sync` WebSocket, to the relay. The relay itself publishes no
port.

For the full configuration reference, see [Running a relay](../../docs/relay.md).
The [Synology guide](../synology/README.md) covers the same relay behind a NAS
reverse proxy and explains several settings at more length.

## Prerequisites

- A Linux VPS with Docker Engine and the Compose plugin, and `git`.
- A DNS `A` record (and `AAAA`, if the server has IPv6) for the relay hostname,
  for example `sync.example.com`, pointing at the server.
- A firewall that admits only TCP 22, TCP 80, TCP 443 and UDP 443. Port 80 is
  needed for the certificate challenge and HTTP-to-HTTPS redirects. Docker
  publishes ports around `ufw`, so use the provider's cloud firewall as well,
  or instead.

## 1. Configure

```sh
sudo git clone https://github.com/daniel-daga/easynotes.git /opt/easynotes
cd /opt/easynotes/deploy/vps
sudo cp .env.example .env && sudo chmod 600 .env
sudo mkdir -p /srv/easynotes/media /srv/easynotes-backups
sudo chown 10001:10001 /srv/easynotes/media   # the relay runs as uid 10001
```

Edit `.env`. Each placeholder there says how to generate its value:

- `RELAY_DOMAIN`: the hostname from the DNS record.
- `POSTGRES_PASSWORD`: `openssl rand -hex 32`.
- `RELAY_TOKEN_SIGNING_KEY`, `RELAY_ACCESS_KEYS` and `RELAY_ADMIN_SECRET`:
  different base64url 32-byte keys, each from
  `openssl rand -base64 32 | tr '+/' '-_' | tr -d '=\n'` (or
  `docker compose run --rm --no-deps relay access-key` once the image is
  built).
- **Do not set `RELAY_ACCESS_KEYS=open` for a beta.** An open relay lets anyone
  who finds the hostname store data on it.
- `RELAY_ACCESS_KEYS` holds two keys, comma-separated: your own operator key,
  and a separate beta key that goes into the tester build (step 3). Never
  build your own key into an app.
- `RELAY_TOKENS=on` with `RELAY_ADMIN_ADDR=127.0.0.1:9091` (the example's
  values) lets you mint revocable device tokens for your own devices.

Store the secrets in a password manager as well. A lost signing key only logs
devices in again; a lost `.env` with no copy means re-keying every device and
shipping a new tester build.

## 2. Start and check

```sh
sudo ./update.sh
```

On a first run it skips the backup, builds the relay image (several minutes on
a small server), starts the stack and waits until the relay is healthy. Then:

```sh
curl -fsS https://sync.example.com/v1/health    # the process is up
curl -fsS https://sync.example.com/v1/ready     # and its database answers
sudo docker compose exec relay easynotes-relay check
sudo docker compose logs relay | grep -E 'relay listening|signing key|access key'
```

The log should say `using configured relay token signing key` and
`only devices holding an access key may write here`. Point an external uptime
monitor at `/v1/ready`, which answers 503 when the database is gone.

## 3. Let testers in

Testers install a preconfigured build: the app built with this relay's address
and the beta key ([Running a relay: a preconfigured app
build](../../docs/relay.md#a-preconfigured-app-build)). Its first run offers
"Turn on sync", and the tester only creates an account (or restores one with
their twelve words). Nobody types or pastes an address, a key or a relay link.

- Set the repository variable `EASYNOTES_DEFAULT_RELAY` to
  `https://sync.example.com` and the repository secret
  `EASYNOTES_DEFAULT_ACCESS_KEY` to the beta key, then dispatch the release
  workflow with `beta` checked (and its own version tag). Only a beta run bakes
  the two in; it goes to Play's internal track, or with `play_track: alpha`
  to the closed test, and publishes nothing else.
  The TestFlight workflow has the same `beta` input, for internal testers only.
- The beta key is an extra entry in `RELAY_ACCESS_KEYS`, separate from your
  operator key: `RELAY_ACCESS_KEYS=<operator key>,<beta key>`.
- The beta key can be read out of the build, and every tester shares it, so
  one tester cannot be revoked alone. Rotating it is the only revocation: put
  a new beta key in `.env`, restart the relay (`sudo ./update.sh`), update the
  repository secret and ship a new build. Testers on the old build stop
  syncing until they update; the app picks the new key up with the update.
- Keep the beta key out of any build meant for a public store: never promote a
  beta build to open testing or production; a public release is an ordinary
  run, which leaves the key out.

For your own devices, keep the operator key, or with `RELAY_TOKENS=on` mint a
device token and connect with the relay link
`https://sync.example.com/#access=<id>.<secret>` under **Sync & devices →
Switch server → Connect another server**:

```sh
sudo docker compose exec relay easynotes-relay token create
sudo docker compose exec relay easynotes-relay token revoke <id>
sudo docker compose exec relay easynotes-relay token read-only <id> on
```

A token binds to the first device that uses it. Revocation closes that device's
open socket within `RELAY_TOKEN_TTL_SECS` (15 minutes by default). Send relay
links only over a private channel.

## 4. Backups

The Synology scripts work unchanged here; they find the database container by
name and take their paths from the environment. Add a root cron job
(`sudo crontab -e`):

```cron
17 3 * * * BACKUP_DIR=/srv/easynotes-backups MEDIA_DIR=/srv/easynotes/media /opt/easynotes/deploy/synology/backup.sh >>/var/log/easynotes-backup.log 2>&1
```

It writes a checked Postgres dump and an archive of the attachments with the
same timestamp, then prunes copies older than `BACKUP_KEEP_DAYS` (30). A
non-zero exit is the failure signal: have cron mail it (`MAILTO`) or check the
log.

A backup on the same server does not survive losing the server. Copy
`/srv/easynotes-backups` off it after each run, encrypted, for example with
`restic` or `rsync` to a storage box or another machine, with its own
retention. The dumps hold encrypted note bytes but also relay metadata and the
device-token table.

Check a restore monthly; it uses a throwaway database and never touches the
live one:

```sh
sudo BACKUP_DIR=/srv/easynotes-backups /opt/easynotes/deploy/synology/restore-check.sh
```

The real restore procedure is in the
[Synology guide, step 4](../synology/README.md#4-backups-and-updates); the
container names are the same.

## 5. Update

```sh
cd /opt/easynotes && sudo git pull && sudo deploy/vps/update.sh
```

It takes a backup first, rebuilds the relay image, recreates the containers and
waits for the relay to report healthy, printing its log if it does not. Update
the relay before, or together with, the apps. Rerun it after editing `.env`: a
container's environment is fixed when it is created, so a restart alone does
not apply changes. Caddy and Postgres are pinned in `compose.yaml`; change the
tag there to move them.

Metrics are published on the server's loopback only:
`curl -s http://127.0.0.1:19090/metrics` over SSH.

## Known limits for a beta

- **One relay instance.** Account transfers pair in the relay's memory, so a
  restart mid-transfer loses the pairing, and a second instance would not see
  it (see issue #37 and [docs/relay.md](../../docs/relay.md)). Run exactly one
  of this stack per hostname and do not scale the `relay` service.
- **Open relay-audit findings.** A security and resource audit of the relay
  has findings still open, about quotas, memory use and deletion. Keep the beta closed, hand access only to known testers,
  and watch the metrics; see the relay audit issues before widening it.
- IPv6 clients: unless Docker's IPv6 support is enabled, Docker may hand
  connections arriving over IPv6 to Caddy from its gateway address, so those
  clients share one rate limit. Leave out the `AAAA` record if that matters.
