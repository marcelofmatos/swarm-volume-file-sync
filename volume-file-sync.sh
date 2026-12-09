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
DRY_RUN="${DRY_RUN:-false}"
# Lock de execução única: config Swarm (nome único, criação atômica) com o dono no label.
TASK_ID="${TASK_ID:-$(hostname)}"
LOCK_NAME="${LOCK_NAME:-volume-file-sync-lock-$STOP_SERVICE}"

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

take_lock() {
    echo "$TASK_ID" | docker config create --label "owner=$TASK_ID" "$LOCK_NAME" - >/dev/null 2>&1
}

# Sai com 0, sem alterar nada, se outra execução ativa já detém o lock.
acquire_lock() {
    take_lock && return 0
    owner=$(docker config inspect "$LOCK_NAME" --format '{{index .Spec.Labels "owner"}}' 2>/dev/null || true)
    state=$(docker inspect --type task "$owner" --format '{{.Status.State}}' 2>/dev/null || true)
    case "$state" in
        new|pending|assigned|accepted|ready|preparing|starting|running)
            log "outra execução em andamento (task $owner, $state); saindo sem alterar nada"
            exit 0
            ;;
    esac
    log "removendo lock órfão $LOCK_NAME (task ${owner:-?}, estado ${state:-inexistente})"
    docker config rm "$LOCK_NAME" >/dev/null 2>&1 || true
    if ! take_lock; then
        log "lock assumido por outra execução; saindo sem alterar nada"
        exit 0
    fi
}

cleanup() {
    rc=$?
    trap - EXIT INT TERM
    remove_copy_job || rc=1
    log "subindo $STOP_SERVICE ($STOP_SERVICE_REPLICAS réplica(s))"
    run service scale "$STOP_SERVICE=$STOP_SERVICE_REPLICAS" --detach=false || rc=1
    [ "$DRY_RUN" = true ] || docker config rm "$LOCK_NAME" >/dev/null 2>&1 || rc=1
    log "fim: status $rc em $(( $(date +%s) - START ))s"
    exit "$rc"
}

[ "$DRY_RUN" = true ] || acquire_lock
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
# Em background + wait para que TERM interrompa na hora (o trap roda já).
run service create --name "$COPY_JOB" \
    --mode replicated-job --restart-condition none --detach=false \
    --constraint "node.hostname==$NODE" \
    --mount "type=volume,src=$SRC_VOLUME,dst=/src,readonly" \
    --mount "type=volume,src=$DST_VOLUME,dst=/dst" \
    --entrypoint sh "$COPY_IMAGE" \
    -c "cp -f /src/$FILE_NAME /dst/$FILE_NAME.tmp && mv -f /dst/$FILE_NAME.tmp /dst/$FILE_NAME" &
wait $!

if [ "$DRY_RUN" != true ]; then
    state=$(docker service ps "$COPY_JOB" --format '{{.CurrentState}}' | head -n 1)
    case "$state" in
        Complete*) log "cópia concluída ($state)" ;;
        *)
            log "ERRO: job de cópia terminou como '$state'"
            docker service logs "$COPY_JOB" 2>&1 | tail -n 50 || true
            exit 1
            ;;
    esac
fi
