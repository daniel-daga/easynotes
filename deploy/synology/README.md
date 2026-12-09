# Deploy the relay on Synology

This runs the relay and Postgres in Synology Container Manager, with an optional
static web app container. The relay listens on its Docker network; only the NAS
itself can reach it at `127.0.0.1:18080`. DSM's reverse proxy provides the
public HTTPS endpoint and WebSocket upgrade.

For standalone setup and the full binary configuration reference, see
[Running a relay](../../docs/relay.md). The settings below are specific to
this Compose deployment.

## 1. Prepare the project on the NAS

Install **Container Manager** from Package Center. Copy or clone the complete
EasyNotes repository to a NAS folder such as `/volume1/docker/easynotes`. The
Compose file and Dockerfile use the repository root as their build context, so
keep the repository structure intact.

In that folder, copy `.env.example` to `.env`. Edit `.env`:

- The browser app is optional: set `COMPOSE_PROFILES=web` in `.env` to include
  it, or leave it empty for a relay-and-database-only install; after clearing
  the setting, stop the existing web container (its name ends in
  `easynotes-web`). Its image is built from this repository on the NAS by
  `update.sh` (or Container Manager's **Build**), so nothing has to be copied
  there. It needs an x86_64 NAS — Flutter publishes no Linux ARM64 SDK — and
  outbound network; the first build downloads Flutter and the wasm toolchain
  and takes a while. `WEB_PORT` defaults to `18081` and is bound to the NAS
  loopback for DSM's reverse proxy.
- Set `RELAY_ALLOWED_ORIGINS` to the exact browser-app origin, such as
  `https://notes.example.net`. This is required for browser-to-relay sync.
  Native apps do not send browser origins; if you only use native apps, set it
  to the relay's own HTTPS origin. If the browser app is served from more than
  one origin, list each exact origin separated by commas.
- Set `POSTGRES_PASSWORD` to a long random hexadecimal secret. For example,
  generate one on a computer with `openssl rand -hex 32`.
- Set `RELAY_TOKEN_SIGNING_KEY` to a stable random 32-byte key encoded as
  base64url. Generate it once with `openssl rand -base64 32 | tr '+/' '-_' |
  tr -d '=\n'`, store it in `.env`, and keep a protected backup. Every relay
  instance must use the same key. Changing it immediately invalidates active
  device tokens; retaining it lets them remain usable until expiry.
- Set `RELAY_ACCESS_KEYS` to a second key, made the same way as the signing
  key (a different value). Only devices holding it can use the relay; everyone
  you let in gets it as part of the relay link in step 7. Set it to `open`
  instead only if you mean anyone who finds the hostname to be able to fill
  the relay. Compose refuses to start with neither.
- Optionally set `RELAY_TOKENS=on` to accept a per-device access token,
  `<id>.<secret>`, as well as the access key ([ADR
  0038](../../docs/decisions.md#adr-0038)). With the Compose file's required
  `RELAY_ACCESS_KEYS`, both are accepted; a relay started without an access
  key takes tokens alone. This is the shape the hosted relay uses. Tokens are
  minted and revoked through the private admin listener, so to use them set
  `RELAY_ADMIN_ADDR=127.0.0.1:9091` and `RELAY_ADMIN_SECRET` to a third
  random key, made the same way and never one of `RELAY_ACCESS_KEYS`. Keep
  the listener on loopback, or on a private network with TLS in front of it:
  the admin secret and every minted device secret cross it in cleartext
  otherwise.
- Optionally set `RELAY_WRITE_BURST` and `RELAY_WRITE_PER_HOUR`, the bytes one
  client address may write at once and in an hour, notes and attachments
  together (200 MiB each by default). A household uploading an evening's
  photos fits inside that; raise it if yours does not.
- Optionally set `RELAY_STORAGE_CEILING` to the number of bytes the relay
  may hold before it refuses to start new notes. Notes it already has keep
  working. Leave it empty for the default of 16 GiB, or set it to `off`.
- Optionally set `RELAY_MAX_ORPHAN_TOMBSTONES`, how many tombstones the relay
  keeps for deleted notes that nobody owned on it: never shared, never
  compacted, or never uploaded at all. Past it, deleting such a note is
  refused. Leave it empty for the default of a million, or set it to `off`.
  `easynotes_relay_orphan_tombstones` says how many there are.
- Optionally set `RELAY_MEDIA_PER_NOTE` and `RELAY_MEDIA_CEILING`, the bytes
  one note's attachments may hold (default 1 GiB) and all of them together
  (default 64 GiB, or `off`). A removed attachment stops counting against
  its note at the next compaction, which the device that removed it asks
  for, and its bytes are deleted about a week after that
  ([ADR 0027](../../docs/decisions.md#adr-0027)). Until they are, they
  still count against `RELAY_MEDIA_CEILING`, because they are still on the
  disk. `easynotes_relay_media_bytes{state="doomed"}` says how much is
  waiting to go.
- Optionally set `RELAY_MEDIA_STAGING_CEILING`, the bytes uploads still in
  progress may hold together (default 8 GiB, or `off`). A device reserves an
  attachment's room before it sends it, so this keeps reservations nobody
  uploads from filling the media ceiling. Past it, a new upload is refused
  until earlier ones commit or expire;
  `easynotes_relay_quota_refusals_total{scope="staging"}` counts those.
- Leave `RELAY_NETWORK` empty unless the NAS already uses `172.30.87.0/24`.
  It is the subnet of the Compose network, and the relay trusts the
  `X-Forwarded-For` header only from that range, which is where DSM's reverse
  proxy reaches it from. Without that trust every device would arrive from one
  address and share one rate limit. If you change it, pick another private
  range that nothing else on the NAS uses.
- Set `NAS_DATA_DIR` to a persistent shared-folder path, for example
  `/volume1/docker/easynotes-data`.

Create the data directory in File Station and ensure the Container Manager
service can write to it. Postgres stores its database under
`$NAS_DATA_DIR/postgres`, and the relay keeps attachment bytes under
`$NAS_DATA_DIR/media`. The relay runs as uid 10001, so create that folder
and hand it over before the first start, over SSH:

```sh
mkdir -p /volume1/docker/easynotes-data/media
sudo chown 10001:10001 /volume1/docker/easynotes-data/media
```

A relay that cannot write there refuses to start and says so in its log.

## 2. Build and start the project

In **Container Manager → Project → Create**:

1. Name it `easynotes-relay`.
2. Set **Path** to the repository root, for example
   `/volume1/docker/easynotes`.
3. Choose the Compose file `compose.synology.yaml`.
4. Build the project, then start it.

Alternatively, skip the project creation and run
`/volume1/docker/easynotes/deploy/synology/update.sh` over SSH; on a first run
it creates the stack itself, using `COMPOSE_PROJECT_NAME` or the repository
folder name as the Compose project. Choose one route or the other.

A stack created by `update.sh` is not a Container Manager project: rerun
`update.sh` to update it or to apply a changed `.env`; Container Manager's
container list can still stop and start its containers.

The first build compiles Rust and, when `COMPOSE_PROFILES=web` is set, the
Flutter app; it can take a long time, and later builds reuse Docker's layers.
See section 4 for updates. The relay runs database schema migrations when it
starts. Check the relay container log for `relay listening`. Container Manager
should then show the relay as **healthy**: the Compose file checks `/v1/ready`
from inside the container every 30 seconds, which means the relay is up and its
database answers. After configuring the reverse proxy in the next step, check
that its health endpoint returns HTTP 200.

## 3. Add the DSM reverse proxy

In DSM, open **Control Panel → Login Portal → Advanced → Reverse Proxy** (the
menu name varies slightly by DSM version) and create a rule:

- **Source:** HTTPS, your relay DDNS hostname, port 443.
- **Destination:** HTTP, `127.0.0.1`, port `18080`.
- Assign a valid certificate to the source hostname in DSM.
- In **Custom Header**, choose **Create → WebSocket** so DSM forwards the
  `Upgrade` and `Connection` headers.

If `COMPOSE_PROFILES=web`, add a second reverse proxy rule for the browser app:

- **Source:** HTTPS, the browser app hostname, port 443.
- **Destination:** HTTP, `127.0.0.1`, port `18081` (or the value of `WEB_PORT`).
- Assign a valid certificate to this hostname. WebSocket forwarding is not
  needed for this rule.

The app and relay may use separate hostnames. Set `RELAY_ALLOWED_ORIGINS` to
the app's exact origin, including `https://` and no path, then recreate the
relay container after changing `.env`.

Your router should forward public TCP 443 to the NAS. Do not forward ports
18080, 18081, or Postgres port 5432. Keep the relay URL as
`wss://your-relay-hostname` in clients; the app changes it to `https://` for
its HTTP handshake requests.

Check `https://your-relay-hostname/v1/health` returns HTTP 200, and that
`https://your-relay-hostname/v1/ready` returns HTTP 200 with the relay's
version and the range of app protocol versions it speaks. Then point a
client at `https://your-relay-hostname` and verify it can sync; the websocket
endpoint is `/v1/sync`.

For the browser app, open `https://your-app-hostname` and choose the relay URL
in **Sync & devices → Switch server → Connect another server**. The web
container serves the static app
with the cross-origin isolation headers required by threaded WebAssembly, and
with headers that stop other sites framing it. Keep those if you put the files
behind a different web server: copy the `add_header` lines in
`nginx-web.conf`.

## 4. Backups and updates

In **Control Panel → Task Scheduler**, create a scheduled user-defined script
(daily is a reasonable starting point), running as a user allowed to run
Docker. Use this script as the command:

```sh
/volume1/docker/easynotes/deploy/synology/backup.sh
```

Change the path if your repository is elsewhere. It writes a compressed
Postgres dump under `/volume1/docker/easynotes-backups`, then an archive of the
attachment directory (`MEDIA_DIR`, `/volume1/docker/easynotes-data/media` by
default) with the same timestamp, checks that pg_dump finished and both
archives are intact, and only then deletes backups older than
`BACKUP_KEEP_DAYS` (30 by default). The database goes first on purpose: every
object it records as committed was on disk before the dump began, so the
archive taken after it holds its bytes. It exits non-zero when any of that fails:
tick **Send run details by email → only when the script terminates abnormally**
in the task's settings, so a failed backup is an email rather than a surprise.
The database container is found by the `easynotes-db` end of its name, so
Container Manager's hash prefix does not matter; if more than one running
container matches, set `DB_CONTAINER` to the one to dump. The dump is the whole
database, the `access_tokens` table included: a restore that left it out would
revoke every device.
Configure Hyper Backup to copy that folder to a different device or cloud
storage, with encryption and a retention of its own: a backup stored only on
the NAS will not protect against NAS failure.

A backup nobody has restored is a hope. Schedule a second task, monthly, that
restores the newest dump into a throwaway database, checks it holds the relay's
tables, and checks that the media archive with the same timestamp holds every
attachment the dump records as committed, at its recorded size — it never
touches the live database or media directory:

```sh
/volume1/docker/easynotes/deploy/synology/restore-check.sh
```

Size is read from the archive's listing, so that check costs little. Now and
then, and always after changing anything about backups, run it with
`VERIFY_DIGESTS=1` as well: it unpacks the archive into `TMPDIR` (which then
needs room for all of it) and checks every object's SHA-256 against the digest
it was committed under, the only check that proves the bytes themselves.

To restore for real, into an empty database, gunzip a dump and pipe it to the
database container (found by the `easynotes-db` end of its name, as above):

```sh
db=$(docker ps -q --filter 'name=easynotes-db$')
gunzip -c /volume1/docker/easynotes-backups/easynotes-<stamp>.sql.gz |
    docker exec -i "$db" psql -U easynotes easynotes
```

Unpack the media archive with the same timestamp into the empty media directory
(`tar -xzf easynotes-media-<stamp>.tar.gz -C /volume1/docker/easynotes-data`)
before starting the relay. Restore the two together: a database with no media
archive lists attachments whose bytes are gone, and devices that still hold
them have to upload them again. Devices that synced
after the dump was taken notice the relay went backwards, replay it and resend
what they still hold ([ADR 0004](../../docs/decisions.md#adr-0004), "Relay
restore recovery"); history they have already compacted away is not resent. So
treat a real restore as an incident, and check that two devices converge before
calling it over.

To update, copy/pull the new repository version, then run over SSH:

```sh
/volume1/docker/easynotes/deploy/synology/update.sh
```

It takes a backup first, rebuilds the relay image and, when
`COMPOSE_PROFILES=web` is set, the web image, recreates the containers, and
waits until the relay reports healthy, printing recent logs if it does not. The
backup is skipped only when there is neither an `easynotes-db` container nor
`$NAS_DATA_DIR/postgres`; an unreadable or non-literal `NAS_DATA_DIR` stops the
update instead of skipping the backup. On a fresh install it creates the stack
itself (project name from `COMPOSE_PROJECT_NAME`, else the repository folder
name) and skips the backup. Container Manager may prefix container names with a
hash of its own (`c86b..._easynotes-db`); the scripts match the compose name at
the end, and `update.sh` reads the compose project from the service
containers' labels, so it updates that stack instead of creating a second one.
For a Container Manager project, if `update.sh` cannot find the project, set
`COMPOSE_PROJECT_NAME` in `.env` to the project's name in Container Manager, or
update from the Project page instead. In Container Manager the same is
**Project → Action → Build** then **Start**.
The web app and `deploy/synology/nginx-web.conf` are baked into the web image,
so changing either needs a rebuild — rerun `update.sh` with
`COMPOSE_PROFILES=web` set — not a file copy. On an ARM NAS or one without
outbound network, do not enable the web image: leave `COMPOSE_PROFILES` empty
and stop the existing web container (its name ends in `easynotes-web`). The
database directory is separate from the containers and survives normal
rebuilds. A stop is graceful: the relay stops taking connections, closes
every device's sync socket cleanly so the app reconnects on its own, and gives
uploads in flight up to eight seconds (`RELAY_DRAIN_SECONDS`) to finish before
it exits. The log says `stopped cleanly`, or that the drain period ran out; the
second costs a device a resumed upload, not data. Do not remove the project's
data directory when cleaning up containers.

On start the relay brings its database up to date by itself, applying any new
numbered migration (`relay/migrations/`) and logging each one; there is no
step to run by hand, and a restored older backup is brought forward the same
way. Migrations only add, so rolling back to the previous release works on the
newer database. Update the relay before, or together with, the apps that use
it: an app newer than its relay may need a protocol the relay does not speak
yet, and it then stops syncing and tells its user to ask you to update
([ADR 0029](../../docs/decisions.md#adr-0029)).
`easynotes_relay_outdated_total` (section 5) counts the requests refused that
way.

## 5. Monitoring

The relay publishes Prometheus metrics on the NAS's loopback, at
`http://127.0.0.1:19090/metrics` (`RELAY_METRICS_PORT` in `.env` changes the
port). They are not behind DSM's reverse proxy, and should not be: they say how
many notes the relay holds and how close it is to refusing more. Check them
over SSH:

```sh
curl -s http://127.0.0.1:19090/metrics | grep -v '^#'
```

The numbers that matter most on a relay anyone with the hostname can write to
([ADR 0024](../../docs/decisions.md#adr-0024)):

- `easynotes_relay_log_bytes` against `easynotes_relay_log_ceiling_bytes`, and
  `easynotes_relay_media_bytes` against `easynotes_relay_media_ceiling_bytes`.
  At either ceiling the relay stops taking new notes or new attachments.
  Removing attachments does not free media space yet, so that one only climbs.
- `easynotes_relay_store_up`: 0 while the database is not answering.
- `easynotes_relay_quota_refusals_total` and
  `easynotes_relay_rate_limited_total`: writes and requests the relay refused.

Anything that scrapes Prometheus's format works. With Prometheus itself (in
another container on the NAS, with `network_mode: host` so it can reach the
loopback), scrape `127.0.0.1:19090` and load
[`deploy/prometheus/alerts.yml`](../prometheus/alerts.yml), which alerts at 80%
of each ceiling, on the database or the relay going away, on refusals, and on
server errors. Route its alerts somewhere a person reads: an alert nobody sees
is a log line.

The container health check covers the relay without any of that, and Container
Manager restarts a relay that fails it; it does not tell anyone, though, and
it does not see a ceiling coming.

## 6. Check and rotate the token signing key

The key signs the short-lived access tokens devices get from the handshake
([ADR 0021](../../docs/decisions.md#adr-0021)). To confirm the
relay is using yours, look for this line in the relay container's log at start:

```text
using configured relay token signing key
```

If you see `RELAY_TOKEN_SIGNING_KEY is unset` instead, the relay is using a
throwaway key it made at start. Compose refuses to start without the variable,
so that only happens when the relay is run by some other route.

**Rotating** is safe and needs nothing from anyone using the app. A device asks
for a new token every time it connects, and it only presents the token when the
socket opens. A rotation therefore costs, at most, each device's next
reconnect: a connection that was already open stays open, and one opening with
a token the new key does not recognise is refused and retried with a fresh
handshake. To rotate:

1. Generate a new key with the command in step 1, and replace the value in
   `.env`. Update your protected backup at the same time.
2. Recreate the relay container by rerunning `update.sh`. Do not only stop and
   start it from Container Manager's container list: a container's environment
   is fixed when it is created, so the new key would not take effect. If you run
   more than one relay instance, give every instance the new key before starting
   any of them. An instance still on the old key would refuse tokens issued by
   the others.
3. Check the log line above, then `/v1/health`.

Rotate after the key may have leaked (an `.env` copied somewhere it should not
be, or a backup lost) and whenever someone who had it no longer should. There
is no need to rotate on a schedule: the key protects tokens that last fifteen
minutes, and it protects no note content. Notes are end-to-end encrypted under
keys the relay never holds.

## 7. Let people in

With `RELAY_ACCESS_KEYS` set, the relay issues tokens and takes invites only
from devices that prove they hold one of its keys
([ADR 0028](../../docs/decisions.md#adr-0028)). The key is
never sent: a device proves it with an HMAC over the handshake, so neither the
reverse proxy nor anyone reading its logs learns it. The relay's log says at
start how many keys it has:

```text
only devices holding an access key may write here keys=1
```

**Hand out a relay link**, the relay's address with the key after a `#`:

```text
https://your-relay-hostname/#access=<the key from .env>
```

Everything after the `#` stays in the app or the browser and never reaches a
server, so the link can be pasted into a chat without the key landing in an
access log. In the app it goes in **Settings → Relay**, in the relay field; the
key can also be typed into the field beside it. A device already using the relay
enters it with **Enter access key**, and one that has it can **Copy relay
link** there to pass it on. When a list is shared, the owner can have the
relay link sent with the invite; an invite names no relay of its own.

Anyone holding the link can use the relay for as long as the key is valid, the
same as today's relay lets anyone who finds it. What it cannot do is read a
note: those are encrypted under keys the relay never holds.

**Invite links are tappable.** When a list is shared from the app, the message
carries an `https://` link to this relay, with only the invite secret in the
fragment:

```text
https://your-relay-hostname/#<secret>
```

Messengers linkify that address, and the relay's root serves a small join page
that adds its own relay, hands the link to the installed app (or shows the
same link to copy when it is not installed). The page is part of the relay
image; there is nothing to configure, and the optional web container is not
needed for it. The fragment never reaches the relay, so the page's server logs
hold neither the invite nor the access key. Opening the relay root without a
fragment shows "this link is incomplete" rather than anything about the relay.
A browser app served from a different origin keeps the longer
`#join#relay=…` form, because that origin is not the relay.

**Rotating** takes the key away from people who should no longer have it:

1. Add a new key beside the old one, comma separated, and recreate the relay
   by rerunning `update.sh`. Both keys work. A stop and start alone keeps the
   old environment, so the new key would not be read.
2. Hand the new relay link to everyone who should keep using the relay. Each
   device enters it under **Settings → Relay → Change access key**.
3. Once they have, remove the old key and recreate the relay by rerunning
   `update.sh`. A device still on it is told the relay needs an access key, and
   its notes stay on the device.

Tokens already issued last up to fifteen minutes, so a removed key stops
working within that. Rotating the signing key (step 6) at the same time ends it
at once.

**Per-device tokens (the hosted shape).** Instead of one shared key, the hosted
relay gives each device a token of its own ([ADR
0038](../../docs/decisions.md#adr-0038)). The relay stores the token and the
device key it binds to; which tokens belong to one household, and which
household pays, lives in billing, never here. Turn the shape on with
`RELAY_TOKENS=on`, and the private admin listener with `RELAY_ADMIN_ADDR` and
`RELAY_ADMIN_SECRET` from step 1. The listener must stay on loopback, or on a
private network with TLS in front of it: the admin secret and every minted
device secret cross it in cleartext otherwise.

Mint a token inside the running container, and hand `<id>.<secret>` over as the
relay link from earlier in this step:

```sh
relay=$(docker ps -q --filter 'name=easynotes-relay$')
docker exec -e RELAY_ADMIN_ADDR=127.0.0.1:9091 \
    -e RELAY_ADMIN_SECRET=... "$relay" easynotes-relay token create
```

`easynotes-relay token revoke <id>` ends it at once, `token read-only <id>
[on|off]` makes it read history but not write, and `token unbind <id>` returns
it to an unclaimed link. `unbind` forgets the device key so a reinstall or a
link can bind again; it does not evict a device that is already connected.
`revoke` is the eviction, and an open socket closes within
`RELAY_TOKEN_TTL_SECS`. A token belongs to the first device that uses it; a
second device presenting the same one is refused. When a household lapses, mark
its tokens read-only for 30 days and then revoke them: the relay has no billing
code and cannot tell a lapsed household from an active one, so that switch is
billing's, made by token ID.

The relay's records are keyed by token ID; it never has a household, an email
address or a payment ID to log. A backup is the whole database, so the
`access_tokens` table travels with it (step 4).

Deleting an account ([ADR 0026](../../docs/decisions.md#adr-0026))
needs no access key: someone whose access was taken away can still remove what
they put here.

`/metrics` reports `easynotes_relay_access_gated` and
`easynotes_relay_access_refused_total`. A steady stream of refusals is a device
with an old key, or a stranger who found the hostname.

## Troubleshooting

- **Container Manager cannot build:** confirm it has access to the full
  repository, including the workspace crates and `Cargo.lock`.
- **The web image build fails:** it needs outbound network for the Flutter SDK,
  crates, pub and `wasm-pack`'s binaryen, several GB free for Docker's build
  cache, and an x86_64 NAS. Check the first failed download or compile in the
  build log; on an ARM or offline NAS, leave `COMPOSE_PROFILES` empty, stop the
  existing web container (its name ends in `easynotes-web`), and run the relay
  only.
- **You changed the web app or `nginx-web.conf` and nothing happened:**
  there is no build output to copy onto the NAS: pull or copy the changed
  repository there, then rerun `update.sh` with `COMPOSE_PROFILES=web` set,
  which rebuilds the image and recreates the container.
- **Browser handshake fails:** check the browser page's exact origin in
  `RELAY_ALLOWED_ORIGINS` (scheme and hostname; no path), then recreate the
  relay container after editing `.env`.
- **An invite link shows a 404 or "incomplete":** the reverse proxy must send
  the whole host to the relay, not only `/v1`. The link's invite lives in the
  fragment, so a page that loads without it can only say the link is
  incomplete.
- **WebSocket fails but health works:** check the DSM reverse proxy's WebSocket
  custom header and confirm the client uses `wss://` through the HTTPS hostname.
- **Relay does not start:** check that Postgres is healthy and inspect the
  relay logs for a database URL, origin or trusted-proxy configuration error.
- **Log says `a trusted proxy sent a request without X-Forwarded-For`:** DSM's
  reverse proxy normally adds the header. If your DSM version does not, add a
  custom header to the reverse-proxy rule named `X-Forwarded-For` with the
  value `$proxy_add_x_forwarded_for`. Until then every device shares one rate
  limit, and more than about twenty reconnecting at once are refused for a
  minute.

Two unauthenticated status routes exist for monitoring. `/v1/health` says the
process is up and nothing else. `/v1/ready` also asks the database and answers
503 when it does not reply, with only the relay's version in the body; alert on
that one, since a relay whose database is gone still accepts connections and
then fails every write. The public write and sync routes require the
device-key handshake and use the relay's built-in rate limits.

## Licence

The relay is AGPL-3.0-or-later ([`COPYING.md`](../../COPYING.md)). Running it
unmodified for other people needs nothing more. If you change it and let other
people use your changed relay, section 13 of the licence says you must offer
them its source — publish your fork and say where in your service notice.
