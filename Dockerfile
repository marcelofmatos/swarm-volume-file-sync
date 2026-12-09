# Imagem do swarm-volume-file-sync: docker CLI (fala com o Swarm pelo socket do manager)
# + os scripts de sync e de agendamento (crond do busybox). Sem estado persistente.
FROM docker:28-cli

ARG APP_VERSION=dev
ENV APP_VERSION=${APP_VERSION}

COPY volume-file-sync.sh /usr/local/bin/volume-file-sync
COPY cron-entrypoint.sh /usr/local/bin/cron-entrypoint
RUN chmod 0555 /usr/local/bin/volume-file-sync /usr/local/bin/cron-entrypoint

# Precisa de root para o socket do Docker. Padrão: executa uma sincronização.
ENTRYPOINT []
CMD ["volume-file-sync"]
