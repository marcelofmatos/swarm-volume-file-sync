# swarm-volume-file-sync

Copia um arquivo entre dois volumes Docker locais de um nó Swarm, com o serviço que usa o
volume de destino **parado durante a cópia**. Um uso típico é atualizar o banco de um ambiente
de homologação/staging (um `.fdb` do Firebird, por exemplo) com o arquivo de produção.

Fluxo:

1. para o serviço de destino (`STOP_SERVICE`, scale 0);
2. copia `SRC_VOLUME/FILE_NAME` para `DST_VOLUME/FILE_NAME` num serviço de cópia one-shot no nó `NODE`,
   gravando num `.tmp` e depois fazendo `mv` atômico (se falhar no meio, o arquivo antigo fica intacto);
3. sobe o serviço de novo (scale `STOP_SERVICE_REPLICAS`). Isso acontece **sempre**, mesmo se a
   cópia falhar ou o job for interrompido.

O serviço de origem **não** é parado, então a cópia é feita a quente. Para bancos com escrita
intensa, avalie se uma cópia a quente é aceitável no seu caso.

Arquitetura e fluxo, com diagramas: [docs/ARQUITETURA.md](docs/ARQUITETURA.md).

## Como disparar

| Forma | Como |
|---|---|
| **Webhook** | `curl -X POST https://<portainer>/api/webhooks/<TOKEN>` (webhook do serviço `<stack>_sync` no Portainer) |
| **Agendado** | serviço `<stack>_cron`, no horário de `CRON_SCHEDULE` (**UTC**) |
| **Manual** | num manager: `docker service update --force <stack>_sync` |

Todas as formas fazem a mesma coisa: forçam o update do serviço `<stack>_sync`, o que
incrementa o contador `ForceUpdate` dele e recria o container.

**Como o disparo é detectado:** o `sync` é um serviço comum (`replicated`, 1 réplica). Ao
iniciar, ele compara o `ForceUpdate` do próprio serviço com o último valor processado, guardado
no label de uma config Swarm (`volume-file-sync-state-<STOP_SERVICE>`). Se mudou, grava o novo
valor e sincroniza. Se não mudou, não faz nada. Depois, em qualquer caso, fica ocioso.
Por isso **deploy, reinício do container ou troca de nó não sincronizam**. O primeiro start só
registra o estado.

**Execução única:** com 1 réplica e `update_config.order: stop-first`, nunca existem dois
containers do `sync` ao mesmo tempo. Um disparo no meio de uma sincronização para o container
atual: o `trap` remove a cópia e religa o serviço. Depois o novo container sincroniza de novo.

> **Por que não `replicated-job`:** num cluster Docker 28.1.1, um `replicated-job` com
> `TotalCompletions=1` criou 3 tasks ao mesmo tempo e continuou re-executando sem parar. As
> cópias paralelas no mesmo arquivo o corromperam. Por isso nem o `sync` nem a cópia usam job.

Para acompanhar: `docker service logs -f <stack>_sync` (num manager).

> A URL do webhook permite disparar o job (e parar o serviço de destino). Trate-a como segredo.

## Arquivos

| Arquivo | Papel |
|---|---|
| `Dockerfile` | imagem `ghcr.io/marcelofmatos/swarm-volume-file-sync` (base `docker:28-cli` + scripts) |
| `docker-compose.yml` | stack Swarm: `sync` e `cron` (ambos `replicated`), com a imagem acima |
| `trigger-entrypoint.sh` | serviço `sync`: detecta disparo novo e chama a sincronização (`trigger-entrypoint` na imagem, comando padrão) |
| `volume-file-sync.sh` | uma sincronização: scale 0 → cópia → scale de volta (`volume-file-sync` na imagem) |
| `cron-entrypoint.sh` | gera o crontab e roda o `crond` (`cron-entrypoint` na imagem) |
| `.github/workflows/release-and-build.yml` | testes, tag SemVer, GitHub Release e push da imagem no GHCR |
| `.env.example` | modelo das variáveis. Copie para `.env` (que não é versionado) |
| `tests/run.sh` | testes com `docker` falso |

### Variáveis

| Variável | Obrigatória | Padrão | Uso |
|---|---|---|---|
| `IMAGE_TAG` | não | `latest` | tag da imagem (fixe uma versão `x.y.z` em produção) |
| `MANAGER_NODE` | sim | — | hostname do manager onde rodam `sync` e `cron` (precisam do socket de um manager) |
| `CRON_SCHEDULE` | sim | — | agenda em UTC, ex.: `0 6 * * *` |
| `CRON_REPLICAS` | não | `1` | `0` desativa o agendamento (webhook e disparo manual continuam) |
| `SYNC_SERVICE` | sim | — | `<nome-da-stack>_sync` (o serviço que o cron dispara) |
| `STOP_SERVICE` | sim | — | serviço parado durante a cópia |
| `STOP_SERVICE_REPLICAS` | não | `1` | réplicas ao religar |
| `NODE` | sim | — | hostname do nó Swarm onde estão os volumes |
| `SRC_VOLUME` / `DST_VOLUME` | sim | — | volumes de origem e destino (driver `local`) |
| `FILE_NAME` | sim | — | arquivo copiado |
| `COPY_IMAGE` | não | `alpine:3` | imagem do job de cópia (só usa `sh`/`cp`/`mv`) |
| `DRY_RUN` | não | `false` | `true` só imprime os comandos `docker` |
| `SELF_SERVICE` | sim | — | nome do próprio serviço `sync`. Na stack vem de `{{.Service.Name}}` |
| `STATE_NAME` | não | `volume-file-sync-state-<STOP_SERVICE>` | config Swarm com o último `ForceUpdate` processado |

## Deploy

1. Copie `.env.example` para `.env` e preencha.
2. Faça o deploy da stack com as variáveis do `.env`, pelo Portainer (stack Swarm) ou com
   `docker stack deploy -c docker-compose.yml <stack>` num manager.
   O deploy **não** sincroniza: o primeiro start do `sync` só registra o estado. Para sincronizar,
   dispare (webhook, cron ou `docker service update --force <stack>_sync`).
3. (Opcional) No Portainer, ative o **Service webhook** do serviço `<stack>_sync`.

### Versões, release e rollback

A imagem é versionada com SemVer. A versão rodando aparece na 1ª linha do log
(`volume-file-sync-trigger x.y.z iniciando`).

- **Release:** em *Actions → 🚀 Release and build → Run workflow*, escolha `patch`/`minor`/`major`.
  O workflow roda os testes, cria a tag e o GitHub Release, e publica a imagem com as tags
  `x.y.z`, `x.y`, `x` e `latest` (a versão entra pelo build-arg `APP_VERSION`).
- **Atualizar:** aponte `IMAGE_TAG` para a nova versão e atualize a stack.
- **Rollback:** volte `IMAGE_TAG` para a versão anterior. As tags de versão nunca são sobrescritas.

Build local: `docker build --build-arg APP_VERSION=dev -t swarm-volume-file-sync:dev .`

## Testes

```bash
docker run --rm -v "$PWD":/app -w /app alpine:3 sh tests/run.sh
```

Os testes usam o mesmo `sh` busybox do `docker:cli`, com um `docker` falso e valores fictícios.
Eles cobrem:

- a ordem scale 0 → cópia → scale 1;
- a falha sem tocar no cluster quando falta uma variável obrigatória;
- o serviço voltar quando a cópia falha ou o script recebe TERM;
- o serviço de cópia ser `replicated` com 1 réplica, e a espera até a task de cópia terminar;
- o disparo: o 1º start só registra o estado, um restart sem disparo novo não sincroniza, um
  disparo novo grava o estado e sincroniza, uma falha não derruba o `sync`, e um TERM no meio da
  cópia é repassado ao sync;
- a remoção de um job de cópia antigo;
- o `DRY_RUN`;
- o crontab gerado.
