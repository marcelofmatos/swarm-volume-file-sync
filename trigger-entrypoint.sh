#!/bin/sh
# Entrypoint do serviço "sync" (modo replicated, 1 réplica). Sincroniza só quando o
# serviço recebeu um disparo novo, ou seja, quando o contador ForceUpdate mudou
# (update --force: webhook do Portainer, cron ou manual). Depois fica ocioso.
# Deploy, reinício do container ou troca de nó não disparam sincronização.
set -eu

echo "volume-file-sync-trigger ${APP_VERSION:-dev} iniciando"

: "${SELF_SERVICE:?defina SELF_SERVICE (nome deste serviço; na stack vem de {{.Service.Name}})}"
: "${STOP_SERVICE:?defina STOP_SERVICE}"
# Último ForceUpdate processado, guardado no label de uma config Swarm.
STATE_NAME="${STATE_NAME:-volume-file-sync-state-$STOP_SERVICE}"
IDLE_SECONDS="${IDLE_SECONDS:-2147483647}"

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }

# TERM (stop do container, por exemplo num update) repassa para a sincronização em
# andamento, que limpa o job de cópia e religa o serviço antes de sair.
child=""
on_term() {
    trap - TERM INT
    if [ -n "$child" ]; then
        kill -TERM "$child" 2>/dev/null || true
        wait "$child" || true
    fi
    exit 0
}
trap on_term TERM INT

force=$(docker service inspect "$SELF_SERVICE" --format '{{.Spec.TaskTemplate.ForceUpdate}}')
last=$(docker config inspect "$STATE_NAME" --format '{{index .Spec.Labels "force_update"}}' 2>/dev/null || true)

save_state() {
    docker config rm "$STATE_NAME" >/dev/null 2>&1 || true
    echo "$force" | docker config create --label "force_update=$force" "$STATE_NAME" - >/dev/null
}

if [ -z "$last" ]; then
    log "primeira execução: registrando o disparo atual (ForceUpdate=$force) sem sincronizar"
    save_state
elif [ "$force" = "$last" ]; then
    log "nenhum disparo novo (ForceUpdate=$force); aguardando"
else
    log "disparo novo (ForceUpdate $last -> $force): sincronizando"
    # Grava antes: se o container reiniciar no meio, a sincronização não se repete sozinha.
    save_state
    volume-file-sync & child=$!
    rc=0
    wait "$child" || rc=$?
    child=""
    log "sincronização terminou com status $rc"
fi

sleep "$IDLE_SECONDS" & wait $!
