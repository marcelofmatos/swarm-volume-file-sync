# swarm-volume-file-sync — Arquitetura e Fluxo

## Arquitetura

```mermaid
flowchart LR
    subgraph Gatilhos
        WH["Webhook do Portainer<br/>POST /api/webhooks/TOKEN"]
        CRON["stack_cron<br/>crond"]
        MAN["Manual<br/>docker service update --force"]
    end

    subgraph Manager["Manager MANAGER_NODE"]
        SYNC["stack_sync<br/>replicated 1 réplica, stop-first<br/>imagem swarm-volume-file-sync:IMAGE_TAG"]
        STATE[("config volume-file-sync-state<br/>último ForceUpdate")]
        SOCK[("/var/run/docker.sock")]
    end

    subgraph N["Nó NODE"]
        COPY["volume-file-sync-copy<br/>serviço one-shot COPY_IMAGE<br/>1 réplica, sem restart<br/>cp + mv atômico"]
        SVC["STOP_SERVICE<br/>serviço que usa o destino"]
        VSRC[("SRC_VOLUME<br/>FILE_NAME origem")]
        VDST[("DST_VOLUME<br/>FILE_NAME destino")]
    end

    WH -- "force update" --> SYNC
    CRON -- "force update (via socket)" --> SYNC
    MAN -- "force update" --> SYNC
    SYNC --> SOCK
    SYNC -- "lê e grava" --> STATE
    SOCK -- "scale 0 / scale N" --> SVC
    SOCK -- "service create / rm" --> COPY
    VSRC -- "somente leitura" --> COPY
    COPY -- "escreve" --> VDST
    VDST --- SVC
```

- Tudo roda pela API do Swarm, pelo socket de um manager. Não há SSH nem cron no host.
- Nada usa `replicated-job`: neste tipo de cluster ele duplicava tasks e re-executava sem parar.
  O `sync` é um serviço comum que só sincroniza quando o `ForceUpdate` dele muda.
- Os volumes são `local` no nó `NODE`, então a cópia roda num job fixado nesse nó (`node.hostname`).
- Os scripts estão na imagem `ghcr.io/marcelofmatos/swarm-volume-file-sync`, versionada com SemVer. A versão é escolhida por `IMAGE_TAG`.

## Fluxo

```mermaid
sequenceDiagram
    autonumber
    participant G as Gatilho webhook/cron/manual
    participant S as Serviço sync no manager
    participant SW as Swarm
    participant D as STOP_SERVICE
    participant C as Cópia no NODE

    G->>SW: service update --force stack_sync
    SW->>S: para o container atual e sobe um novo, stop-first
    S->>SW: lê o ForceUpdate do serviço e o último processado na config de estado
    Note over S: igual ao último — sem disparo novo, fica ocioso
    S->>SW: grava o novo ForceUpdate na config de estado
    S->>S: remove cópia antiga, se houver
    S->>SW: service scale STOP_SERVICE=0
    SW->>D: para a task
    S->>SW: aguarda não haver task Running
    S->>SW: service create volume-file-sync-copy, replicated 1 réplica
    SW->>C: executa no NODE
    C->>C: cp FILE_NAME para .tmp e mv atômico
    S->>SW: consulta a task até Complete ou Failed
    Note over S: trap EXIT/TERM — roda sempre, com sucesso ou falha
    S->>SW: service rm volume-file-sync-copy
    S->>SW: service scale STOP_SERVICE=N
    SW->>D: sobe e aguarda healthy
    S-->>G: log com status e duração, depois fica ocioso
```
