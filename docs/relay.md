# Running a relay

The EasyNotes relay stores and forwards encrypted updates and attachments.
It cannot read note content, but it sees routing and connection metadata; see
[SECURITY.md](../SECURITY.md). The app and relay are still experimental.

## Build and run

From the repository root, with stable Rust installed:

```sh
cargo build -p easynotes-relay --release
```

The binary is `target/release/easynotes-relay` (`.exe` on Windows). Running it
without configuration listens on `127.0.0.1:8080`, allows unrestricted access,
and keeps data in memory. **All in-memory data is lost on exit.** These defaults
are for development, not for an internet-facing relay.

For a persistent relay:

1. Create a Postgres 16 database and set `DATABASE_URL` to its connection URL.
   The relay runs its database migrations on connection.
2. Set `RELAY_MEDIA_DIR` to a writable directory on persistent storage. With
   Postgres but no media directory, attachments are disabled rather than stored
   in memory. Back up the database and media directory together.
3. Generate independent keys with `easynotes-relay access-key`. Set
   `RELAY_TOKEN_SIGNING_KEY` to one key and `RELAY_ACCESS_KEYS` to another.
   Retain them securely across restarts; do not commit them.
4. Put the relay behind an HTTPS reverse proxy that supports WebSocket upgrades.
   Restrict `RELAY_ALLOWED_ORIGINS` to your browser app's exact origins and
   configure `RELAY_TRUSTED_PROXIES` only for trusted proxy addresses.
5. Keep admin and metrics listeners off the public network. Test recovery from
   backups before relying on the deployment.

The root [Dockerfile](../Dockerfile) builds a non-root relay image. For a
complete container, reverse-proxy and backup example, use the
[Synology deployment guide](../deploy/synology/README.md), or the
[VPS deployment guide](../deploy/vps/README.md) for a Linux server with Caddy
in front. Its
[Compose file](../compose.synology.yaml) and [`.env.example`](../.env.example)
include deployment-specific settings; the standalone binary reads environment
variables, not `.env` files automatically.

## Configuration reference

Limits below take integer byte counts, not strings such as `1 GiB`. Defaults
describe the standalone binary; containers or Compose can override them.

| Variable | Default | Purpose |
| --- | --- | --- |
| `DATABASE_URL` | unset | Postgres connection URL; unset uses in-memory storage |
| `RELAY_ADDR` | `127.0.0.1:8080` | Listen address; the Docker image uses `0.0.0.0:8080` |
| `RELAY_ALLOWED_ORIGINS` | any | Comma-separated browser origins allowed to handshake; not a replacement for access control |
| `RELAY_TOKEN_SIGNING_KEY` | temporary process key | Base64url 32-byte Ed25519 seed for signed session tokens; keep stable across restarts and instances |
| `RELAY_TOKEN_TTL_SECS` | `900` | Positive session lifetime in seconds; bounds how long existing sockets can retain access after a token is revoked or made read-only |
| `RELAY_ACCESS_KEYS` | open unless token-only | Comma-separated base64url 32-byte access keys, or explicit `open`; use keys for restricted access |
| `RELAY_TOKENS` | off | `on` enables per-device access tokens; cannot be combined with `RELAY_ACCESS_KEYS=open` |
| `RELAY_ADMIN_ADDR` | unset | Optional private token-management listener, e.g. `127.0.0.1:9091` |
| `RELAY_ADMIN_SECRET` | unset | Base64url 32-byte bearer secret required with the admin listener; must differ from every access key |
| `RELAY_WRITE_BURST` | 200 MiB | Positive byte budget one client address may write at once |
| `RELAY_WRITE_PER_HOUR` | 200 MiB/hour | Positive sustained write budget per address; `off` disables the write budget |
| `RELAY_STORAGE_CEILING` | 16 GiB | Total live-log bytes before new notes are refused; existing notes can still append; `off` removes the ceiling |
| `RELAY_MAX_ORPHAN_TOMBSTONES` | 1000000 | Tombstones kept for purged topics that had no owner and no registered compaction key; past it such purges are refused; `off` removes the cap. See [Purge](#purge) |
| `RELAY_MEDIA_DIR` | unset | Persistent attachment directory; otherwise media is in-memory for an in-memory relay, disabled for Postgres |
| `RELAY_MEDIA_PER_NOTE` | 1 GiB | Attachment bytes per note, including upload reservations |
| `RELAY_MEDIA_CEILING` | 64 GiB | Total attachment byte ceiling; `off` removes it |
| `RELAY_MEDIA_STAGING_CEILING` | 8 GiB | Ceiling for upload reservations in progress; `off` removes it |
| `RELAY_TRUSTED_PROXIES` | unset | Proxy addresses/CIDRs trusted to supply `X-Forwarded-For` for rate limiting |
| `RELAY_RATE_LIMIT` | on | `off` disables rate limits, not storage/media ceilings; development only |
| `RELAY_DRAIN_SECONDS` | `8` | Graceful-shutdown timeout; keep below the container's stop grace period |
| `RELAY_METRICS_ADDR` | unset | Optional separate Prometheus `/metrics` listener |
| `RUST_LOG` | `easynotes_relay=info` | Rust tracing filter |

## Device access tokens

Shared access keys are enough for a small private relay. For individually
revocable device access, set `RELAY_TOKENS=on`. Leave `RELAY_ACCESS_KEYS` unset
for token-only access, or configure shared keys to accept either credential.
Do not use `open` with tokens; the relay refuses that combination.

Enable the private admin listener with `RELAY_ADMIN_ADDR` and an independent
`RELAY_ADMIN_SECRET`. The CLI uses those same environment variables to call
the running relay:

```sh
easynotes-relay token create
easynotes-relay token read-only <id> on
easynotes-relay token read-only <id> off
easynotes-relay token revoke <id>
easynotes-relay token unbind <id>
```

`create` prints `<id>.<secret>` for a relay link or QR code. Treat it as a
secret. A token binds to a device key on first use; `unbind` allows it to be
claimed again. Revocation and read-only changes reach already-open sockets
within `RELAY_TOKEN_TTL_SECS`.

The admin listener uses plain HTTP. Keep it on loopback, or behind a private
TLS-protected connection; otherwise bearer credentials and minted device
secrets cross the network in cleartext. It must never be a public route.

## A preconfigured app build

An operator who builds the app for a known group can bake in this relay, so
the first run offers sync on it without anyone typing or pasting an address,
a key or a relay link:

```sh
flutter build apk --release \
  --dart-define=EASYNOTES_DEFAULT_RELAY=https://sync.example.com \
  --dart-define=EASYNOTES_DEFAULT_ACCESS_KEY=<a dedicated access key>
```

The first run then recommends "Turn on sync". It checks the relay with the
built-in address and key, asks whether to take notes already on the device
along (only if there are any), and goes on to the account: a new twelve-word
phrase, or the twelve words from an earlier device to restore it. Nothing
connects before the account exists, backing out leaves the device local, and
"Only on this device" and "Use your own sync server" stay available. The same
choice is offered later in Sync & devices. The key is never shown in the app,
never logged, and never put in a server link or an invite: an invite to this
relay carries no key, and a build with the same default fills it back in.

Rules the app applies to the two defines:

- both empty — the default — is the ordinary build, unchanged;
- the address must be `https://` (`wss://` is the same); plain `http://` is
  accepted only on loopback, for development;
- the key must be a bare 32-byte access key in base64url, as `RELAY_ACCESS_KEYS`
  takes it. A device token (`<id>.<secret>`) is refused: it belongs to one
  device, not to every install. An address without a key is an open relay;
- anything else is treated as no default, and the app starts as an ordinary
  build rather than failing.

The release and TestFlight workflows pass `EASYNOTES_DEFAULT_RELAY` from the
repository variable and `EASYNOTES_DEFAULT_ACCESS_KEY` from the repository
secret of the same names, **only when dispatched with `beta`**. An ordinary
run builds with both empty even while the variable and secret are set, so a
release meant for the public never contains the key. A beta run of
`release.yml` publishes nothing — no draft GitHub release, no workflow
artifact, no provenance attestation — and goes to Play's internal track or,
with `play_track: alpha`, to the closed test, under a release name marked
"beta"; it refuses to start without the relay,
the key and the Play service account. A beta run of the TestFlight workflow
uploads as usual: give that build to internal testers only, never to App
Store review or a public TestFlight link. Never promote a beta build to open
testing or production; a public release is a separate, ordinary run with its
own version tag.

**What baking a key in means.** A key in a build is not a secret from anyone
who has the build: it can be read out of an APK or IPA in minutes. Every
install shares the same key, so one person cannot be revoked on their own;
the only revocation is to rotate the key and ship a new build. So:

- generate a dedicated key for the build and add it to `RELAY_ACCESS_KEYS`
  next to your own (`RELAY_ACCESS_KEYS=<your key>,<build key>`); never bake in
  the key your own devices use;
- to rotate it, replace the build key in `RELAY_ACCESS_KEYS`, restart the
  relay, update the repository secret, and ship a new build. The app does not
  save the built-in key with a profile, so an install picks the new key up
  when it updates; until then it stops syncing. A key someone entered for the
  relay themselves is saved and kept;
- only hand such a build to people you would give the key to anyway. A build
  meant for a public store should be built without these defines, or with
  per-device tokens (see [Device access tokens](#device-access-tokens))
  instead of a shared key.

## Purge

`POST /v1/purge` deletes topics for good and leaves a tombstone for each, so a
stale device cannot upload the topic again
([ADR 0026](decisions.md#adr-0026)). Each topic carries a signature, checked
against the authority the relay recorded for it:

| The topic has | Accepted |
| --- | --- |
| an owner key (it was shared) | a signature by the owner key, with or without a device token |
| no owner, and a registered compaction key | a signature by that key, with or without a device token |
| neither, or the relay never stored it | any signature, from a caller that may write here: a valid device token (`Authorization: Bearer`, read-only tokens included) on a relay with access keys or tokens; anyone on an open relay, at a cost to the address's write budget for a topic it never stored |
| already gone | anything; purging is idempotent |

A topic refused for lack of a token is named in the response's `refused` list
and the rest of the request still goes. The app authenticates before it
purges, and purges without a token only when the relay no longer gives it one.

Tombstones of the third row are orphans: nobody's key protects them. The relay
counts them and refuses more once `RELAY_MAX_ORPHAN_TOMBSTONES` are kept,
naming each refused topic; tombstones of owned or compacted topics are not
counted. `easynotes_relay_orphan_tombstones` reports the count. Tombstones
are never expired.

## Health, monitoring and operational limits

- `/v1/health` reports whether the process is up.
- `/v1/ready` also checks database availability. `easynotes-relay check` queries
  this endpoint at `RELAY_ADDR`, exiting 0 on success and 1 on failure.
- `/metrics` is available only on the optional `RELAY_METRICS_ADDR` listener.
  Example alerts are in [`deploy/prometheus/alerts.yml`](../deploy/prometheus/alerts.yml).

Account transfers use process-local pairings. One relay process must serve
both devices, and restarting it loses pending pairings. Shared database and
signing keys do not make transfers work across multiple instances.

Removed attachment bytes are reclaimed after compaction stops referencing them
and a retention delay; see [ADR 0027](decisions.md#adr-0027). Deletion does not
erase older encrypted backups or copies already held by collaborators.
