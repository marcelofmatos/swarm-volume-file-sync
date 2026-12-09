#!/bin/sh
# Agenda o disparo do job de sync: no horário, força update do serviço-job
# (mesmo caminho do webhook do Portainer).
set -eu

echo "volume-file-sync-cron ${APP_VERSION:-dev} iniciando"

: "${CRON_SCHEDULE:?defina CRON_SCHEDULE (UTC), ex.: 0 6 * * *}"
: "${SYNC_SERVICE:?defina SYNC_SERVICE (<nome-da-stack>_sync)}"
CRONTAB_FILE="${CRONTAB_FILE:-/etc/crontabs/root}"

echo "$CRON_SCHEDULE docker service update --force --detach $SYNC_SERVICE > /proc/1/fd/1 2>&1" > "$CRONTAB_FILE"
echo "agenda (UTC): $CRON_SCHEDULE -> docker service update --force $SYNC_SERVICE"

exec crond -f -l 2
