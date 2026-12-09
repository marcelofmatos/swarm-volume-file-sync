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
export FAKE_LOG="$TMP/calls.log" FAKE_STATE="$TMP/state" TASK_ID=task-a
LOCK=volume-file-sync-lock-myapp-staging_database
PASS=0
FAIL=0

reset() {
    : > "$FAKE_LOG"; rm -rf "$FAKE_STATE"; mkdir -p "$FAKE_STATE"
    unset FAKE_COPY_STATE FAKE_STALE_JOB FAKE_COPY_SLEEP FAKE_OWNER_STATE DRY_RUN
}
# Simula lock já existente com dono $1.
hold_lock() { mkdir "$FAKE_STATE/cfg-$LOCK"; echo "$1" > "$FAKE_STATE/cfg-$LOCK/owner"; }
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
        && grep -q 'restart-condition none' "$FAKE_LOG" \
        && grep -q 'cp -f /src/app.fdb /dst/app.fdb.tmp && mv -f /dst/app.fdb.tmp /dst/app.fdb' "$FAKE_LOG"; then
        ok "job de cópia: nó, volumes, sem restart, cópia atômica"
    else nok "parâmetros do job de cópia"; fi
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
    export FAKE_COPY_SLEEP=5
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

t_lock_released() {
    reset
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1; rc=$?
    l=$(line_of "config create --label owner=task-a $LOCK")
    a=$(line_of 'service scale myapp-staging_database=0')
    r=$(line_of "config rm $LOCK")
    c=$(line_of 'service scale myapp-staging_database=1')
    if [ $rc -eq 0 ] && [ "$l" -gt 0 ] && [ "$l" -lt "$a" ] && [ "$r" -gt "$c" ] && [ ! -e "$FAKE_STATE/cfg-$LOCK" ]; then
        ok "lock: adquirido antes de tudo e liberado no fim"
    else nok "lock adquirido/liberado (rc=$rc)"; fi
}

t_lock_busy() {
    reset
    hold_lock task-b
    export FAKE_STALE_JOB=1
    sh "$ROOT/volume-file-sync.sh" > "$TMP/out" 2>&1; rc=$?
    if [ $rc -eq 0 ] && ! grep -Eq 'service (scale|create|rm)|config rm' "$FAKE_LOG" \
        && grep -q 'task-b' "$TMP/out" && [ -e "$FAKE_STATE/cfg-$LOCK" ]; then
        ok "lock ocupado por task ativa: sai 0 sem tocar em nada"
    else nok "lock ocupado (rc=$rc)"; fi
}

t_lock_stale() {
    reset
    hold_lock task-morta
    export FAKE_OWNER_STATE=failed
    sh "$ROOT/volume-file-sync.sh" > /dev/null 2>&1; rc=$?
    r=$(line_of "config rm $LOCK")
    a=$(line_of 'service scale myapp-staging_database=0')
    if [ $rc -eq 0 ] && [ "$r" -gt 0 ] && [ "$r" -lt "$a" ]; then
        ok "lock órfão (task morta): removido e execução segue"
    else nok "lock órfão (rc=$rc)"; fi
}

t_concurrent() {
    reset
    export FAKE_COPY_SLEEP=2
    TASK_ID=task-1 sh "$ROOT/volume-file-sync.sh" > "$TMP/o1" 2>&1 & p1=$!
    TASK_ID=task-2 sh "$ROOT/volume-file-sync.sh" > "$TMP/o2" 2>&1 & p2=$!
    TASK_ID=task-3 sh "$ROOT/volume-file-sync.sh" > "$TMP/o3" 2>&1 & p3=$!
    wait $p1; r1=$?; wait $p2; r2=$?; wait $p3; r3=$?
    n0=$(grep -c 'service scale myapp-staging_database=0' "$FAKE_LOG")
    nc=$(grep -c 'service create --name volume-file-sync-copy' "$FAKE_LOG")
    if [ $((r1 + r2 + r3)) -eq 0 ] && [ "$n0" -eq 1 ] && [ "$nc" -eq 1 ]; then
        ok "3 execuções simultâneas: só uma para o serviço e copia"
    else nok "concorrência (rc=$r1/$r2/$r3 scale0=$n0 create=$nc)"; fi
}

t_order; t_required; t_lock_released; t_lock_busy; t_lock_stale; t_concurrent; t_copy_cmd; t_copy_fails; t_term; t_stale_job; t_dry_run; t_cron; t_cron_missing
echo "passed: $PASS  failed: $FAIL"
rm -rf "$TMP"
[ "$FAIL" -eq 0 ]
