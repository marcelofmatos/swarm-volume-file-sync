#!/bin/sh
# Copia um arquivo entre dois volumes Docker locais de um nó Swarm, com o serviço
# que usa o volume de destino parado: scale 0 -> job one-shot de cópia no nó ->
# scale de volta (sempre, mesmo se a cópia falhar ou o job for interrompido).
set -eu

echo "volume-file-sync ${APP_VERSION:-dev} iniciando"

: "${STOP_SERVICE:?defina STOP_SERVICE (serviço que usa o volume de destino)}"
: "${NODE:?defina NODE (hostname do nó onde estão os volumes)}"
: "${SRC_VOLUME:?defina SRC_VOLUME}"
: "${DST_VOLUME:?defina DST_VOLUME}"
: "${FILE_NAME:?defina FILE_NAME (arquivo a copiar)}"
STOP_SERVICE_REPLICAS="${STOP_SERVICE_REPLICAS:-1}"
COPY_IMAGE="${COPY_IMAGE:-alpine:3}"
COPY_JOB="${COPY_JOB:-volume-file-sync-copy}"
STOP_TIMEOUT="${STOP_TIMEOUT:-300}"
COPY_POLL="${COPY_POLL:-10}"
DRY_RUN="${DRY_RUN:-false}"

START=$(date +%s)

log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*"; }

# Comandos que alteram o cluster passam por aqui (DRY_RUN só imprime).
run() {
    if [ "$DRY_RUN" = true ]; then
        echo "+ docker $*"
    else
        docker "$@"
    fi
}

remove_copy_job() {
    if docker service inspect "$COPY_JOB" >/dev/null 2>&1; then
        log "removendo job de cópia $COPY_JOB"
        run service rm "$COPY_JOB" >/dev/null
    fi
}

cleanup() {
    rc=$?
    trap - EXIT INT TERM
    remove_copy_job || rc=1
    log "subindo $STOP_SERVICE ($STOP_SERVICE_REPLICAS réplica(s))"
    run service scale "$STOP_SERVICE=$STOP_SERVICE_REPLICAS" --detach=false || rc=1
    log "fim: status $rc em $(( $(date +%s) - START ))s"
    exit "$rc"
}

trap cleanup EXIT
trap 'log "interrompido (TERM)"; exit 143' TERM
trap 'log "interrompido (INT)"; exit 130' INT
remove_copy_job

log "parando $STOP_SERVICE"
run service scale "$STOP_SERVICE=0" --detach=false

waited=0
while docker service ps "$STOP_SERVICE" --format '{{.CurrentState}}' | grep -q '^Running'; do
    if [ "$waited" -ge "$STOP_TIMEOUT" ]; then
        log "ERRO: $STOP_SERVICE ainda tem task rodando após ${STOP_TIMEOUT}s"
        exit 1
    fi
    sleep 5
    waited=$((waited + 5))
done

log "copiando $SRC_VOLUME/$FILE_NAME -> $DST_VOLUME/$FILE_NAME em $NODE"
# Serviço replicated com 1 réplica e sem restart (não replicated-job: em alguns clusters o
# Swarm cria mais de uma task por job, e cópias paralelas no mesmo arquivo o corrompem).
run service create --name "$COPY_JOB" \
    --mode replicated --replicas 1 --restart-condition none --detach \
    --constraint "node.hostname==$NODE" \
    --mount "type=volume,src=$SRC_VOLUME,dst=/src,readonly" \
    --mount "type=volume,src=$DST_VOLUME,dst=/dst" \
    --entrypoint sh "$COPY_IMAGE" \
    -c "cp -f /src/$FILE_NAME /dst/$FILE_NAME.tmp && mv -f /dst/$FILE_NAME.tmp /dst/$FILE_NAME"

[ "$DRY_RUN" = true ] && exit 0
while :; do
    state=$(docker service ps "$COPY_JOB" --format '{{.CurrentState}}' | head -n 1)
    case "$state" in
        Complete*) log "cópia concluída ($state)"; break ;;
        Failed*|Rejected*|Shutdown*|Orphaned*)
            log "ERRO: job de cópia terminou como '$state'"
            docker service logs "$COPY_JOB" 2>&1 | tail -n 50 || true
            exit 1
            ;;
    esac
    # Em background + wait para que TERM interrompa na hora (o trap roda já).
    sleep "$COPY_POLL" & wait $!
done
