# swarm-volume-file-sync — Arquitetura e Fluxo

## Arquitetura

```mermaid
flowchart LR
    subgraph Gatilhos
        WH["Webhook do Portainer<br/>POST /api/webhooks/TOKEN"]
        CRON["stack_cron<br/>imagem swarm-volume-file-sync + crond"]
        MAN["Manual<br/>docker service update --force"]
    end

    subgraph Manager["Manager Swarm (node.role == manager)"]
        SYNC["stack_sync<br/>replicated-job<br/>imagem swarm-volume-file-sync:IMAGE_TAG"]
        SOCK[("/var/run/docker.sock")]
    end

    subgraph N["Nó NODE"]
        COPY["volume-file-sync-copy<br/>job one-shot COPY_IMAGE<br/>cp + mv atômico"]
        SVC["STOP_SERVICE<br/>serviço que usa o destino"]
        VSRC[("SRC_VOLUME<br/>FILE_NAME origem")]
        VDST[("DST_VOLUME<br/>FILE_NAME destino")]
    end

    WH -- "force update" --> SYNC
    CRON -- "force update (via socket)" --> SYNC
    MAN -- "force update" --> SYNC
    SYNC --> SOCK
    SOCK -- "scale 0 / scale N" --> SVC
    SOCK -- "service create / rm" --> COPY
    VSRC -- "somente leitura" --> COPY
    COPY -- "escreve" --> VDST
    VDST --- SVC
```

- Tudo roda pela API do Swarm, pelo socket de um manager. Não há SSH nem cron no host.
- Os volumes são `local` no nó `NODE`, então a cópia roda num job fixado nesse nó (`node.hostname`).
- Os scripts estão na imagem `ghcr.io/marcelofmatos/swarm-volume-file-sync`, versionada com SemVer. A versão é escolhida por `IMAGE_TAG`.

## Fluxo

```mermaid
sequenceDiagram
    autonumber
    participant G as Gatilho webhook/cron/manual
    participant S as Job sync no manager
    participant SW as Swarm
    participant D as STOP_SERVICE
    participant C as Job de cópia no NODE

    G->>SW: service update --force stack_sync
    SW->>S: nova execução do job
    S->>S: log da versão e valida variáveis
    S->>SW: config create lock — se já existe com dono ativo, sai sem alterar nada
    S->>S: remove cópia antiga, se houver
    S->>SW: service scale STOP_SERVICE=0
    SW->>D: para a task
    S->>SW: aguarda não haver task Running
    S->>SW: service create volume-file-sync-copy
    SW->>C: executa no NODE
    C->>C: cp FILE_NAME para .tmp e mv atômico
    C-->>SW: task Complete ou Failed
    S->>SW: confere estado da cópia
    Note over S: trap EXIT/TERM — roda sempre, com sucesso ou falha
    S->>SW: service rm volume-file-sync-copy
    S->>SW: service scale STOP_SERVICE=N
    S->>SW: config rm lock
    SW->>D: sobe e aguarda healthy
    S-->>G: log com status e duração
```
