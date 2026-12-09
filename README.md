# swarm-volume-file-sync

Copia um arquivo entre dois volumes Docker locais de um nó Swarm, com o serviço que usa o
volume de destino **parado durante a cópia**. Um uso típico é atualizar o banco de um ambiente
de homologação/staging (um `.fdb` do Firebird, por exemplo) com o arquivo de produção.

Fluxo:

1. para o serviço de destino (`STOP_SERVICE`, scale 0);
2. copia `SRC_VOLUME/FILE_NAME` para `DST_VOLUME/FILE_NAME` num job one-shot no nó `NODE`,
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

Todas as formas fazem a mesma coisa: forçam o update do serviço-job `<stack>_sync`, e o Swarm re-executa o job.
**Execução única:** o script pega um lock atômico antes de mexer em qualquer coisa, uma config
Swarm `volume-file-sync-lock-<STOP_SERVICE>` com a task dona no label. Se outra execução ativa
já tem o lock, a nova sai com status 0 sem alterar nada. Um lock deixado por uma task que morreu
é removido automaticamente. O lock protege contra disparos repetidos e também contra o Swarm
criar mais de uma task para o mesmo job (já observado com `replicated-job`).
Se o update do job interromper uma execução em andamento, o `trap` remove a cópia, sobe o
serviço e libera o lock. Nesse caso, dispare de novo.

> O Portainer CE mostra serviços em modo job como **"global"**. O modo real é `replicated-job`
> (`docker service inspect <stack>_sync`).

Para acompanhar: `docker service logs -f <stack>_sync` (num manager).

> A URL do webhook permite disparar o job (e parar o serviço de destino). Trate-a como segredo.

## Arquivos

| Arquivo | Papel |
|---|---|
| `Dockerfile` | imagem `ghcr.io/marcelofmatos/swarm-volume-file-sync` (base `docker:28-cli` + scripts) |
| `docker-compose.yml` | stack Swarm: `sync` (replicated-job) e `cron`, ambos com a imagem acima |
| `volume-file-sync.sh` | script do job (`volume-file-sync` na imagem, comando padrão) |
| `cron-entrypoint.sh` | gera o crontab e roda o `crond` (`cron-entrypoint` na imagem) |
| `.github/workflows/release-and-build.yml` | testes, tag SemVer, GitHub Release e push da imagem no GHCR |
| `.env.example` | modelo das variáveis. Copie para `.env` (que não é versionado) |
| `tests/run.sh` | testes com `docker` falso |

### Variáveis

| Variável | Obrigatória | Padrão | Uso |
|---|---|---|---|
| `IMAGE_TAG` | não | `latest` | tag da imagem (fixe uma versão `x.y.z` em produção) |
| `CRON_SCHEDULE` | sim | — | agenda em UTC, ex.: `0 6 * * *` |
| `SYNC_SERVICE` | sim | — | `<nome-da-stack>_sync` (o serviço que o cron dispara) |
| `STOP_SERVICE` | sim | — | serviço parado durante a cópia |
| `STOP_SERVICE_REPLICAS` | não | `1` | réplicas ao religar |
| `NODE` | sim | — | hostname do nó Swarm onde estão os volumes |
| `SRC_VOLUME` / `DST_VOLUME` | sim | — | volumes de origem e destino (driver `local`) |
| `FILE_NAME` | sim | — | arquivo copiado |
| `COPY_IMAGE` | não | `alpine:3` | imagem do job de cópia (só usa `sh`/`cp`/`mv`) |
| `DRY_RUN` | não | `false` | `true` só imprime os comandos `docker` (não pega o lock) |
| `TASK_ID` | não | hostname | dono do lock. Na stack vem de `{{.Task.ID}}` |
| `LOCK_NAME` | não | `volume-file-sync-lock-<STOP_SERVICE>` | nome da config usada como lock |

## Deploy

1. Copie `.env.example` para `.env` e preencha.
2. Faça o deploy da stack com as variáveis do `.env`, pelo Portainer (stack Swarm) ou com
   `docker stack deploy -c docker-compose.yml <stack>` num manager.
   **Atenção:** o deploy já executa o job uma vez, então o serviço de destino fica fora por alguns minutos.
3. (Opcional) No Portainer, ative o **Service webhook** do serviço `<stack>_sync`.

### Versões, release e rollback

A imagem é versionada com SemVer. A versão rodando aparece na 1ª linha do log
(`volume-file-sync x.y.z iniciando`).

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
- o lock: adquirido antes de tudo e liberado no fim, lock ocupado (sai sem tocar em nada), lock órfão;
- 3 execuções simultâneas, em que só uma para o serviço e copia;
- a remoção de um job de cópia antigo;
- o `DRY_RUN`;
- o crontab gerado.
