#!/bin/sh
# Update the VPS stack in one go: back up, rebuild the relay image, recreate
# the containers, and wait until the new relay reports healthy.
#
#   /opt/easynotes/deploy/vps/update.sh
#
# Pull the new repository version first. When a database container exists the
# backup runs before anything is rebuilt; if it fails, nothing is restarted.
# On a first start, with no database container yet, it creates the stack.
#
# The relay applies pending schema migrations itself when it starts.
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$here"

for file in compose.yaml Caddyfile .env; do
    if [ ! -f "$file" ]; then
        printf 'error: %s not found in %s\n' "$file" "$here" >&2
        exit 1
    fi
done

# backup.sh is shared with the Synology deployment; these are the paths
# compose.yaml uses on a VPS.
BACKUP_DIR=${BACKUP_DIR:-/srv/easynotes-backups}
MEDIA_DIR=${MEDIA_DIR:-/srv/easynotes/media}
export BACKUP_DIR MEDIA_DIR

db_ids=$(docker ps -aq --filter 'name=^easynotes-db$') || {
    printf 'error: cannot query Docker for the easynotes-db container\n' >&2
    exit 1
}
if [ -n "$db_ids" ]; then
    printf 'Backing up the database and attachments...\n'
    ../synology/backup.sh
    backed_up=1
else
    printf 'No database container yet; skipping the pre-update backup.\n'
    backed_up=0
fi

printf 'Building the relay image...\n'
docker compose build relay

printf 'Starting the containers...\n'
docker compose up -d --remove-orphans

printf 'Waiting for the relay to become healthy...\n'
state=
attempt=0
while [ "$attempt" -lt 45 ]; do
    state=$(docker inspect -f \
        '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' \
        easynotes-relay 2>/dev/null || true)
    case "$state" in
        healthy | unhealthy | exited | dead) break ;;
    esac
    attempt=$((attempt + 1))
    sleep 2
done

if [ "$state" != healthy ]; then
    printf 'error: the relay is %s after %s seconds\n' \
        "${state:-not running}" "$((attempt * 2))" >&2
    docker logs --tail 50 easynotes-relay >&2 2>&1 || true
    exit 1
fi

docker compose ps
if [ "$backed_up" = 1 ]; then
    printf 'Update complete. Backups are in %s\n' "$BACKUP_DIR"
else
    printf 'Update complete. No backup was taken; there was no database yet.\n'
fi
