#!/bin/sh
# Testes dos scripts com docker/crond falsos. Rodar via:
#   docker run --rm -v "$PWD":/app -w /app alpine:3 sh tests/run.sh
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
export PATH="$ROOT/tests/fake-bin:$PATH"
TMP=$(mktemp -d)
# Valores fictícios de exemplo.
export STOP_SERVICE=myapp-staging_database NODE=swarm-worker-1 \
    SRC_VOLUME=myapp_db-data DST_VOLUME=myapp-staging_db-data FILE_NAME=app.fdb
export FAKE_LOG="$TMP/calls.log" FAKE_STATE="$TMP/state" COPY_POLL=0 \
    SELF_SERVICE=myapp-sync_sync IDLE_SECONDS=0
STATE=volume-file-sync-state-myapp-staging_database
PASS=0
FAIL=0

reset() {
    : > "$FAKE_LOG"; rm -rf "$FAKE_STATE"; mkdir -p "$FAKE_STATE"
    unset FAKE_COPY_STATE FAKE_STALE_JOB FAKE_COPY_RUNNING_POLLS FAKE_FORCE DRY_RUN
    export COPY_POLL=0
}
# Simula estado já gravado: último ForceUpdate processado = $1.
set_state() { mkdir "$FAKE_STATE/cfg-$STATE"; echo "$1" > "$FAKE_STATE/cfg-$STATE/label"; }
# O trigger chama volume-file-sync pelo PATH (na imagem fica em /usr/local/bin).
mkdir -p "$TMP/bin" && ln -sf "$ROOT/volume-file-sync.sh" "$TMP/bin/volume-file-sync"
export PATH="$TMP/bin:$PATH"
trigger() { sh "$ROOT/trigger-entrypoint.sh"; }
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
nok() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; sed 's/^/       /' "$FAKE_LOG"; }

# Número da linha da primeira chamada que casa com o padrão (0 se nenhuma).
line_of() { grep -n -- "$1" "$FAKE_LOG" | head -n 1 | cut -d: -f1 | grep . || echo 0; }

t_order() {
    reset
    sh "$ROOT/volume-file-sync.sh" > "$TMP/out" 2>&1; rc=$?
    a=$(line_of 'service scale myapp-staging_database=0')
    b=$(line_of 'service create --name volume-file-sync-copy')
    c=$(line_of 'service scale myapp-staging_database=1')
    if [ $rc -eq 0 ] && [ "$a" -gt 0 ] && [ "$a" -lt "$b" ] && [ "$b" -lt "$c" ] \
        && grep -q 'service rm volume-file-sync-copy' "$FAKE_LOG" \
        && head -n 1 "$TMP/out" | grep -q '^volume-file-sync .* iniciando$'; then
        ok "scale 0 -> cópia -> scale 1, remove job, versão na 1ª linha"
    else nok "ordem dos comandos (rc=$rc)"; fi
}

t_copy_cmd() {
    reset
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1
    if grep -q 'node.hostname==swarm-worker-1' "$FAKE_LOG" \
        && grep -q 'src=myapp_db-data,dst=/src,readonly' "$FAKE_LOG" \
        && grep -q 'src=myapp-staging_db-data,dst=/dst' "$FAKE_LOG" \
        && grep -q -- '--mode replicated --replicas 1 --restart-condition none --detach' "$FAKE_LOG" \
        && ! grep -q 'replicated-job' "$FAKE_LOG" \
        && grep -q 'cp -f /src/app.fdb /dst/app.fdb.tmp && mv -f /dst/app.fdb.tmp /dst/app.fdb' "$FAKE_LOG"; then
        ok "job de cópia: nó, volumes, sem restart, cópia atômica"
    else nok "parâmetros do job de cópia"; fi
}

t_copy_wait() {
    reset
    export FAKE_COPY_RUNNING_POLLS=3
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1; rc=$?
    np=$(grep -c 'service ps volume-file-sync-copy' "$FAKE_LOG")
    r=$(line_of 'service rm volume-file-sync-copy')
    l=$(grep -n 'service ps volume-file-sync-copy' "$FAKE_LOG" | tail -n 1 | cut -d: -f1)
    if [ $rc -eq 0 ] && [ "$np" -eq 4 ] && [ "$l" -lt "$r" ]; then
        ok "aguarda a task de cópia chegar ao estado final antes de seguir"
    else nok "espera da cópia (rc=$rc polls=$np)"; fi
}

t_copy_fails() {
    reset
    export FAKE_COPY_STATE="Failed 2 seconds ago: task: non-zero exit (1)"
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1; rc=$?
    if [ $rc -ne 0 ] && grep -q 'service scale myapp-staging_database=1' "$FAKE_LOG"; then
        ok "cópia falha: sai com erro e ainda sobe o serviço"
    else nok "cópia falha (rc=$rc)"; fi
}

t_term() {
    reset
    export FAKE_COPY_RUNNING_POLLS=1000 COPY_POLL=1
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1 &
    pid=$!
    sleep 1
    kill -TERM "$pid"
    wait "$pid"; rc=$?
    if [ $rc -eq 143 ] && grep -q 'service rm volume-file-sync-copy' "$FAKE_LOG" \
        && grep -q 'service scale myapp-staging_database=1' "$FAKE_LOG"; then
        ok "TERM durante a cópia: remove job e sobe o serviço"
    else nok "TERM (rc=$rc)"; fi
}

t_stale_job() {
    reset
    export FAKE_STALE_JOB=1
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1
    r=$(line_of 'service rm volume-file-sync-copy')
    a=$(line_of 'service scale myapp-staging_database=0')
    if [ "$r" -gt 0 ] && [ "$r" -lt "$a" ]; then
        ok "job de cópia antigo é removido antes de começar"
    else nok "job antigo"; fi
}

t_dry_run() {
    reset
    DRY_RUN=true sh "$ROOT/volume-file-sync.sh" > "$TMP/out" 2>&1; rc=$?
    if [ $rc -eq 0 ] && ! grep -Eq 'service (scale|create|rm)' "$FAKE_LOG" \
        && grep -q '^+ docker service scale myapp-staging_database=0' "$TMP/out" \
        && grep -q '^+ docker service create' "$TMP/out"; then
        ok "DRY_RUN só imprime, não altera nada"
    else nok "DRY_RUN (rc=$rc)"; fi
}

t_cron() {
    reset
    CRON_SCHEDULE="0 6 * * *" SYNC_SERVICE=myapp-sync_sync CRONTAB_FILE="$TMP/crontab" sh "$ROOT/cron-entrypoint.sh" > /dev/null 2>&1; rc=$?
    if [ $rc -eq 0 ] && grep -qx '0 6 \* \* \* docker service update --force --detach myapp-sync_sync > /proc/1/fd/1 2>&1' "$TMP/crontab" \
        && grep -q '^crond -f' "$FAKE_LOG"; then
        ok "cron: crontab gerado e crond em foreground"
    else nok "cron (rc=$rc)"; fi
}

t_cron_missing() {
    reset
    CRONTAB_FILE="$TMP/crontab2" sh "$ROOT/cron-entrypoint.sh" > /dev/null 2>&1; rc=$?
    if [ $rc -ne 0 ] && ! grep -q crond "$FAKE_LOG"; then
        ok "cron: falha sem CRON_SCHEDULE"
    else nok "cron sem schedule (rc=$rc)"; fi
}

t_required() {
    reset
    env -u NODE sh "$ROOT/volume-file-sync.sh" > "$TMP/out" 2>&1; rc=$?
    if [ $rc -ne 0 ] && [ ! -s "$FAKE_LOG" ] && grep -q 'NODE' "$TMP/out"; then
        ok "variável obrigatória ausente: falha sem tocar no cluster"
    else nok "obrigatórias (rc=$rc)"; fi
}

t_trigger_first() {
    reset
    export FAKE_FORCE=0
    trigger > "$TMP/out" 2>&1; rc=$?
    if [ $rc -eq 0 ] && ! grep -q 'service scale' "$FAKE_LOG" \
        && grep -q "config create --label force_update=0 $STATE" "$FAKE_LOG"; then
        ok "trigger: 1ª execução (deploy) só registra o estado, não sincroniza"
    else nok "trigger 1ª execução (rc=$rc)"; fi
}

t_trigger_same() {
    reset
    set_state 3
    export FAKE_FORCE=3
    trigger > /dev/null 2>&1; rc=$?
    if [ $rc -eq 0 ] && ! grep -Eq 'service scale|config (create|rm)' "$FAKE_LOG"; then
        ok "trigger: sem disparo novo (reinício/troca de nó) não sincroniza"
    else nok "trigger sem disparo (rc=$rc)"; fi
}

t_trigger_new() {
    reset
    set_state 3
    export FAKE_FORCE=4
    trigger > /dev/null 2>&1; rc=$?
    s=$(line_of "config create --label force_update=4 $STATE")
    a=$(line_of 'service scale myapp-staging_database=0')
    c=$(line_of 'service scale myapp-staging_database=1')
    if [ $rc -eq 0 ] && [ "$s" -gt 0 ] && [ "$s" -lt "$a" ] && [ "$a" -lt "$c" ]; then
        ok "trigger: disparo novo grava o estado e sincroniza"
    else nok "trigger disparo novo (rc=$rc)"; fi
}

t_trigger_sync_fails() {
    reset
    set_state 3
    export FAKE_FORCE=4 FAKE_COPY_STATE="Failed 1 second ago"
    trigger > "$TMP/out" 2>&1; rc=$?
    if [ $rc -eq 0 ] && grep -q 'terminou com status 1' "$TMP/out" \
        && grep -q 'service scale myapp-staging_database=1' "$FAKE_LOG"; then
        ok "trigger: falha na sincronização não derruba o serviço (sem loop de restart)"
    else nok "trigger com falha (rc=$rc)"; fi
}

t_trigger_term() {
    reset
    set_state 3
    export FAKE_FORCE=4 FAKE_COPY_RUNNING_POLLS=1000 COPY_POLL=1
    sh "$ROOT/trigger-entrypoint.sh" > /dev/null 2>&1 &
    pid=$!
    sleep 2
    kill -TERM "$pid"
    wait "$pid"; rc=$?
    if [ $rc -eq 0 ] && grep -q 'service rm volume-file-sync-copy' "$FAKE_LOG" \
        && grep -q 'service scale myapp-staging_database=1' "$FAKE_LOG"; then
        ok "trigger: TERM no meio da cópia repassa para o sync, que limpa e religa"
    else nok "trigger TERM (rc=$rc)"; fi
}

t_order; t_required; t_trigger_first; t_trigger_same; t_trigger_new; t_trigger_sync_fails; t_trigger_term; t_copy_cmd; t_copy_wait; t_copy_fails; t_term; t_stale_job; t_dry_run; t_cron; t_cron_missing
echo "passed: $PASS  failed: $FAIL"
rm -rf "$TMP"
[ "$FAIL" -eq 0 ]
