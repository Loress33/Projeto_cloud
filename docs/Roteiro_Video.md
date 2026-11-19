# Roteiro do vídeo

Tudo roda em São Paulo (`sa-east-1`) com `infra/scripts/video.sh <parte>`. O script executa os comandos e, entre eles, mostra um quadro **NA TELA** com o link do console e o que falar. Ele espera Enter entre os passos para dar tempo de trocar de janela.

## Antes de gravar

1. Credenciais do SSO válidas (`aws sts get-caller-identity`). Elas expiram em algumas horas: renove antes de começar.
2. Ambiente no ar: `infra/scripts/video.sh estado`. Se não estiver, a parte 6 cria.
3. Logado no console da AWS em **São Paulo** (sa-east-1), com estas abas abertas:
   - ECS > cluster `pokemart` > serviço `chat-api`
   - EC2 > Auto Scaling groups > `pokemart-general` > aba Atividade
   - EC2 > Target groups > `pokemart-api` > aba Destinos
   - CloudWatch > Painéis > `pokemart` e CloudWatch > Alarmes
   - RDS > `pokemart-db`
4. Tela dividida: à esquerda o terminal das partes; à direita o navegador. Um 2º terminal pequeno com `infra/scripts/video.sh monitor` (1 requisição por segundo ao site: mostra que a escala e as falhas não derrubam o serviço).

## Ordem de gravação

A ordem do enunciado termina na criação, mas a criação do zero exige destruir o ambiente antes. Duas opções:

- **Ambiente desligado**: grave a parte 6 primeiro (ela cria tudo) e as partes 1 a 5 depois. Na edição, ponha a parte 6 no fim.
- **Ambiente ligado**: grave 1 a 5 e termine com a 6 respondendo `recriar` (destroy de ~6 min + apply de ~19 min).

Nos dois casos, acelere o `apply` na edição.

## Partes

| # | Comando | Duração | O que fica provado |
|---|---|---|---|
| 1 | `video.sh mvp` | ~5 min | Conversa com o vendedor, pedido gravado no banco, evento no SQS, worker confirma; idempotência |
| 2 | `video.sh tasks` | ~10 min | Carga leva o `chat-api` de 2 a 8 tasks (alarme de requisições por alvo); opcional: `order-worker` de 1 a 4 pela fila |
| 3 | `video.sh instancias` | ~10 min | Tasks que não cabem na frota fazem o capacity provider subir o ASG |
| 4 | `video.sh falhas` | ~8 min | Task morta é reposta pelo ECS; instância morta é trocada pelo ASG; opcional: troca planejada com drenagem |
| 5 | `video.sh persistencia` | ~5 min (+5 com failover) | Todas as tasks trocadas e o pedido continua lá; RDS Multi-AZ com backup; opcional: failover do banco |
| 6 | `video.sh criacao` | ~25 min | Um `terraform apply` cria tudo do zero, com chamadas a Ohio bloqueadas |

### 1. Funcionamento do MVP

- **Navegador** (a URL aparece no terminal): catálogo, detalhe da carta, lista; no chat, peça uma carta, o preço e feche o pedido. Clique no número `PKM-...` para abrir o recibo.
- **Terminal**: a mesma jornada pela API, mostrando o pedido `PENDING` e depois `CONFIRMED` pelo worker.
- **Console**: log group `/ecs/pokemart/order-worker` (procure o número do pedido) e as filas no SQS.
- **Falar**: o vendedor é um LLM (API da NVIDIA) que só usa preço e estoque vindos do banco, por ferramentas; o pedido gera um evento assíncrono que outro serviço processa.

### 2. Escalonamento das tasks

- **Terminal**: carga de 40 conexões por 6 min; depois, linhas com tasks rodando/desejadas até chegar a 8. O alarme leva de 1 a 3 min para disparar.
- **Console**: aba Tarefas do `chat-api` (tasks novas aparecendo), painel `pokemart`, alarme `TargetTracking-...-AlarmHigh` em ALARM.
- **Monitor**: 200 o tempo todo.
- **Falar**: target tracking por requisições por alvo (30) e CPU (60%), de 2 a 8 tasks; o worker escala por mensagens na fila (10 por worker).
- O script devolve o `chat-api` a 2 tasks no fim, para a parte 3 começar do zero.

### 3. Escalonamento das instâncias EC2

- **Terminal**: o script calcula quantas tasks não cabem nas instâncias atuais (3 `chat-api` por `t3.small`), fixa o serviço nesse número e mostra o ASG subindo.
- **Console**: aba Infraestrutura do cluster (tasks em `PROVISIONING` esperando instância) e aba Atividade do ASG (`Launching a new EC2 instance`).
- **Falar**: managed scaling do capacity provider com alvo de 80%; a memória é o recurso que limita; só instâncias vazias são removidas (managed termination protection).
- Se a frota já estiver no máximo (4) por causa da parte 2, o script mostra as atividades recentes e pergunta se deve esperar a redução (15 a 25 min). A redução também é escala de EC2 e pode entrar no vídeo.

### 4. Substituição de componentes defeituosos

- **Task**: o script para uma task do `chat-api`; nos eventos do serviço aparece `has stopped` e `has started`. Monitor: 200 o tempo todo.
- **Instância**: o script termina a instância com mais tasks, sem drenagem. Monitor: alguns `502` ou timeouts por ~35 s, depois 200. Console: alvos `unhealthy`/`draining` no target group e `Launching a new EC2 instance ... in response to an unhealthy instance` no ASG.
- **Falar**: health check do ALB em `/health/ready`, do container em `/health`; ECS mantém o número desejado de tasks, ASG o de instâncias; nenhum dado vivia na instância.

### 5. Persistência de dados

- **Terminal**: o pedido da parte 1 antes e depois de um deploy forçado que troca todas as tasks; tabela do RDS (Multi-AZ, backup de 7 dias, criptografia, ponto de restauração).
- **Console**: RDS > `pokemart-db` > Configuração e Manutenção e backups; Secrets Manager com a senha gerada pelo RDS.
- **Opcional, failover**: o primário muda de zona; o monitor mostra `503` por 1 a 2 min e volta sozinho; o pedido continua igual. Em RDS > Logs e eventos: `Multi-AZ instance failover completed`.

### 6. Criação completa em São Paulo

- **Código** (editor): `infra/modules` e `infra/envs/saopaulo`; o script prova que não há `us-east-2`, IDs nem conta no código.
- **Terminal**: `terraform apply` com toda chamada a Ohio negada (`sem_ohio.sh`), tempo total, `terraform output`, `plan` sem mudanças e `check_deploy.sh` todo verde.
- **Console** durante o apply: VPC (mapa de recursos), RDS sendo criado, ECR com a imagem, cluster ECS subindo.
- **Fim**: abra a URL nova e faça uma compra rápida.
- O script pede a chave da API da NVIDIA sem mostrá-la (ou use `export TF_VAR_llm_api_key=...` antes). Se a sessão não for SSO, rode com `SEM_OHIO=0`.

## Depois de gravar

O ambiente de São Paulo custa enquanto estiver ligado (NAT, ALB, RDS Multi-AZ, EC2). Para desligar:

```bash
cd infra/envs/saopaulo && terraform destroy -var-file=saopaulo.tfvars
```
