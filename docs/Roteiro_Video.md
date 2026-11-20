# Roteiro do vídeo de demonstração final: Pokémart TCG

## Divisão

| # | Parte | Quem grava | Comando |
|---|---|---|---|
| 0 | Introdução | Daniel | `bash infra/scripts/video.sh intro` |
| 1 | Funcionamento do MVP | Daniel | `bash infra/scripts/video.sh mvp` |
| 2 | Escalonamento das tasks | João | `bash infra/scripts/video.sh tasks` |
| 3 | Escalonamento das instâncias EC2 | Bernardo | `bash infra/scripts/video.sh instancias` |
| 4 | Substituição de componentes defeituosos | Lorenzo | `bash infra/scripts/video.sh falhas` |
| 5 | Persistência de dados | Rafael | `bash infra/scripts/video.sh persistencia` |
| 6 | Criação completa em SP + encerramento | Rafael | `bash infra/scripts/video.sh criacao` |

Rode da raiz do repositório. Cada parte executa os comandos dela e para entre os passos (Enter continua), mostrando um quadro NA TELA com o link do console e o que falar. Grave a parte 3 antes da 2: a carga da parte 2 pode deixar a frota no máximo de 4 instâncias, e aí não dá para mostrar o ASG subindo.

Daniel abre o vídeo e apresenta o MVP logo em seguida, então a introdução e a parte 1 podem ser gravadas de uma vez. Rafael fecha: faz a persistência (parte 5) e, na sequência, a criação em SP (parte 6), que amarra tudo ("o que vocês viram foi criado por um único `terraform apply`"). Como as duas partes dele são seguidas, dá para gravá-las no mesmo take.

## Preparação (antes de gravar)

- **Ambiente de São Paulo no ar.** Recriar leva ~25 min e custa; só suba antes de gravar. Confira com `bash infra/scripts/video.sh preparar`, que também lista as abas do console.
- Cada pessoa precisa de credenciais válidas da conta na própria máquina (`aws sts get-caller-identity`). O `video.sh` já usa São Paulo; não precisa exportar nada.
- **Um terminal fixo com `bash infra/scripts/video.sh monitor`** (1 requisição por segundo no catálogo) visível em todas as partes técnicas. É a prova de "0 erros".
- Abas abertas: a URL do ALB (`terraform output url`), console AWS em `sa-east-1` (ECS → cluster `pokemart`, EC2 → Auto Scaling Groups → `pokemart-general`, RDS, SQS) e o painel do CloudWatch.
- **Cenários demorados** (`carga` leva 5 min, failover 1 a 2 min, recriação ~25 min): podem ser acelerados na edição; se forem, avise na fala ("acelerado 8x").
- O número de pedido (`PKM-...`) muda a cada ambiente. As partes 2 e 5 usam sozinhas o último pedido confirmado (lido dos logs do worker); para escolher outro, passe o número: `bash infra/scripts/video.sh persistencia PKM-XXXXXXXX`.
- Mantenha um mesmo ambiente do início ao fim para as partes 1, 4 e 5, porque o pedido criado na parte 1 reaparece como `CONFIRMED` na parte 5.

---

## 0. Introdução: Daniel

**Tela:** diagrama `docs/img/arquitetura.svg`, depois a página do Ash.

> Somos o grupo do Pokémart TCG: Daniel, Bernardo, João, Lorenzo e Rafael. O projeto é uma loja de cartas Pokémon em que o cliente conversa com o Ash, um vendedor de IA generativa que consulta o catálogo real, monta orçamento e registra o pedido no banco.
>
> A arquitetura roda na AWS, em São Paulo: um Application Load Balancer na frente, o `chat-api` e o `order-worker` como serviços ECS sobre EC2, banco PostgreSQL no RDS Multi-AZ, fila SQS com DLQ, e observabilidade no CloudWatch.
>
> Nos próximos minutos vamos mostrar seis pontos: o MVP funcionando, o escalonamento das tasks e das instâncias, a substituição de componentes que falham, a persistência dos dados e, por fim, como tudo isso é criado do zero com Terraform.

---

## 1. Funcionamento do MVP: Daniel

**Tela:** navegador na URL do ALB, depois terminal.

1. **Chat.** Abra a URL. Pergunte: "Vocês têm o Charizard ex Double Rare da coleção 151?". Mostre o Ash respondendo com a carta real e o preço do banco. Peça: "Quero 1 unidade, quanto fica?" (orçamento calculado no backend, com desconto progressivo se couber). Feche: "Pode fechar. Meu nome é Cliente Demo, email demo@example.com. Confirmo o pedido."
2. **Pedido.** Clique no número do pedido para abrir o recibo. Status `PENDING`, e logo depois `CONFIRMED`.
3. **Fluxo assíncrono.** Explique: ao criar o pedido, a API publica `order.created` no SQS, e o `order-worker` consome e confirma. Mostre no console o SQS `pokemart-order-events` ou os logs do worker.
4. **Robustez.** Cite: preço, desconto e estoque são sempre calculados pelo backend, nunca pelo modelo; a baixa de estoque é condicional (sem venda acima do estoque); a mesma mensagem repetida devolve a resposta gravada (`replayed: true`) sem chamar o modelo de novo.

Depois do chat no navegador, o script roda a mesma jornada pela API (`demo.sh jornada`) e a idempotência (`demo.sh idempotencia`).

> O modelo é a API da NVIDIA (nemotron), porque a conta não tinha cota de GPU; em CPU a resposta levava ~54 s, pela API leva de 2 a 6 s.

---

## 2. Escalonamento das tasks: João

**Tela:** terminal com o monitor, console ECS (serviço `chat-api`), painel CloudWatch.

1. **Política.** O `chat-api` escala de 2 a 8 tasks por *target tracking*: requisições por target (alvo 30/min) e CPU (60%). O `order-worker` escala de 1 a 4 pela profundidade da fila SQS (alvo de 10 mensagens visíveis por worker).
2. **Carga no chat-api.** Rode o script roda `demo.sh carga 40 300` e acompanha a escala. Mostre as tasks do serviço indo de 2 para 8. Resultado medido: 147.010 requisições, 490 req/s, p95 de 0,17 s, 0 erros, 8 tasks rodando em 30 s depois da decisão.
3. **Worker pela fila.** o script roda `demo.sh fila <último pedido> 60000`. No fim ele volta o `chat-api` a 2 tasks. A fila vai a 60.000 mensagens, o worker passa de 1 para 4, e a vazão sobe de ~50 para ~190 mensagens/s.

**Pontos para citar:**
- A escala demorou ~6 min para reagir no teste em degraus: o target tracking espera 3 pontos de 1 min acima do alvo.
- O teste em degraus achou um gargalo real: o banco (`db.t3.micro`, ~80 conexões). Com o pool padrão (15 por task), 8 tasks esgotavam o banco; o pool passou a 5+3 por task e os erros caíram de 786 para 15 no degrau de 80 conexões.

---

## 3. Escalonamento das instâncias EC2: Bernardo

**Tela:** console EC2 → Auto Scaling Groups → `pokemart-general`, aba ECS → Capacity providers, terminal.

1. **Como funciona.** Launch Template + ASG de `t3.small` (2 a 4) + capacity provider com managed scaling (alvo 80%), termination protection e draining gerenciado. Cada `t3.small` tem 1913 MiB no ECS, e a **memória** é o limite: cabem 3 `chat-api` e 1 worker por instância.
2. **Inclusão.** O script fixa o `chat-api` em uma task a mais do que cabe na frota atual (com 3 instâncias, 10 tasks), e o capacity provider sobe o ASG de 3 para 4. Mostre o desejado do ASG mudando e as tasks `RUNNING`. Depois ele devolve os limites de 2 a 8.
3. **Remoção.** Explique o `binpack`: as tasks se concentram, sobram instâncias vazias, e só uma instância **vazia** pode ser removida. O script lista o histórico do ASG; mostre uma redução registrada (ASG de 4 para 3 pelo alarme de baixa). Se a frota já começar no máximo, o script espera a redução ao vivo (15 a 25 min) antes de subir de novo.

**Ponto para citar:** o alvo de 80% deixa uma `t3.small` de folga; custa um pouco, mas as 6 tasks novas subiram em 30 s sem esperar uma instância nascer (3 a 5 min).

---

## 4. Substituição de componentes defeituosos: Lorenzo

**Tela:** terminal com o monitor (sempre visível), console ECS e EC2.

1. **Task.** `demo.sh falha-task`. Para uma task do `chat-api`; o ECS repõe em ~30 s, a outra réplica (em outra zona) segura o tráfego. Monitor: 0 erros.
2. **Instância com drenagem.** `demo.sh drenar`. As tasks saem da instância em ~45 s, o ASG a substitui, e 112 requisições terminam com 0 erros.
3. **Instância derrubada sem aviso.** `demo.sh falha-instancia`. Aqui aparecem erros: 5 de 65 requisições (3 `502` e 2 timeouts) em uma janela de ~23 s, até o ALB tirar o alvo morto. O ASG lança a substituta em ~32 s e os serviços voltam ao desejado em ~65 s. Cite o ajuste do health check de 15 s×3 para 10 s×2, que reduziu a janela de ~35 s para ~23 s.

4. **Mensagem inválida.** `demo.sh dlq`: a mensagem vai 3 vezes e cai na DLQ, e o alarme `pokemart-dlq-not-empty` dispara. O script esvazia a DLQ depois.
5. **Modelo fora.** `demo.sh llm-fora` e `llm-volta`: o chat responde `503` amigável (mande uma mensagem no navegador) e o catálogo segue em `200`.

---

## 5. Persistência de dados: Rafael

**Tela:** console RDS, terminal.

1. **Onde está o estado.** As tasks são stateless: conversas, mensagens, catálogo, estoque e pedidos ficam no **RDS PostgreSQL Multi-AZ**, em sub-redes de dados sem rota para a internet. Criptografado em repouso, com backup de 7 dias. A senha é gerada e guardada pelo RDS no Secrets Manager.
2. **Prova.** O script consulta o pedido da parte 1: continua `CONFIRMED` com o mesmo total, mesmo depois de as tasks e uma instância morrerem na parte 4. Em seguida ele troca todas as tasks dos dois serviços e consulta de novo.
3. **Mensageria durável.** A fila SQS é criptografada, o worker só apaga a mensagem depois de processar, e a confirmação é idempotente. Se o evento se perder (`demo.sh evento-perdido`), a reconciliação confirma o pedido `PENDING` após 5 min e dispara o alarme.

4. **Failover do banco.** O script roda `demo.sh failover-db` em São Paulo e mostra o IP do endpoint antes e depois, a zona nova do primário e o pedido intacto. O monitor mostra `503` por 1 a 2 min. Como é a primeira medição em São Paulo, fale os números que aparecerem; a referência de Ohio foi 44 s de failover, ~22 s de erros, sem perda de pedidos.

---

## 6. Criação completa em SP + encerramento: Rafael

**Tela:** editor com `infra/`, terminal com `terraform`, `apply` acelerado na edição.

1. **Organização.** `infra/modules/` tem 8 módulos que não sabem a região (`network`, `data`, `iam`, `ecr`, `alb`, `ecs_fleet`, `ecs_service`, `observability`); `infra/envs/saopaulo/` só os compõe. O que muda entre ambientes fica em `saopaulo.tfvars` e `backend.hcl`. Estado remoto no S3, criado por `bootstrap-state.sh`.
2. **Do zero.** O script roda o `apply` (destrói antes se você digitar `recriar`):
   ```bash
   cd infra/envs/saopaulo
   export TF_VAR_llm_api_key=<chave>
   ../../scripts/sem_ohio.sh terraform apply -auto-approve -var-file=saopaulo.tfvars
   ```
   Um só `apply` cria rede, banco, fila, IAM, ALB, ECR, **constrói e publica a imagem**, sobe a frota, **carrega o catálogo** com uma task avulsa, sobe os serviços e a observabilidade.
3. **Provas.** Mostre os números: `destroy` de 106 recursos em 6 min 10 s; `apply` do zero de 108 recursos em 18 min 57 s **com `us-east-2` bloqueado** (role temporária com `Deny` por `aws:RequestedRegion`), sem passo manual; `terraform plan` depois: "No changes". Varredura por `us-east-2`, IDs de AMI/VPC/SG e conta no código: vazia.

**Encerramento:**

> Resumindo: o MVP vende, as tasks e as instâncias escalam sozinhas, o que falha é substituído, os dados vivem no RDS, e o ambiente inteiro nasce de um único `terraform apply`. Obrigado!

---

## Checklist final

- [ ] São Paulo no ar e `check_deploy.sh` com tudo ✔
- [ ] Monitor visível nas partes 2 a 5
- [ ] Trechos acelerados avisados na fala (`carga`, `fila`, failover, `apply`)
- [ ] Cada membro grava a própria parte com o mesmo ambiente (o pedido da parte 1 reaparece na parte 5)
- [ ] `terraform destroy` depois da gravação (São Paulo custa mais que Ohio)
