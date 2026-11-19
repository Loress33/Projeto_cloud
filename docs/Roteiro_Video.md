# Roteiro do vídeo de demonstração final: Pokémart TCG

Duração alvo: **~9 min 40 s** (limite de 10 min, com um pouco de folga).

## Divisão

| # | Parte | Quem grava | Tempo | Acumulado |
|---|---|---|---|---|
| 0 | Introdução | Daniel | 0:40 | 0:40 |
| 1 | Funcionamento do MVP | Daniel | 1:30 | 2:10 |
| 2 | Escalonamento das tasks | João | 1:30 | 3:40 |
| 3 | Escalonamento das instâncias EC2 | Bernardo | 1:30 | 5:10 |
| 4 | Substituição de componentes defeituosos | Lorenzo | 1:30 | 6:40 |
| 5 | Persistência de dados | Rafael | 1:15 | 7:55 |
| 6 | Criação completa em SP + encerramento | Rafael | 1:45 | 9:40 |

Daniel abre o vídeo e apresenta o MVP logo em seguida, então a introdução e a parte 1 podem ser gravadas de uma vez. Rafael fecha: faz a persistência (parte 5) e, na sequência, a criação em SP (parte 6), que amarra tudo ("o que vocês viram foi criado por um único `terraform apply`"). Como as duas partes dele são seguidas, dá para gravá-las no mesmo take.

## Preparação (antes de gravar)

- **Ambiente de São Paulo no ar.** Recriar leva ~25 min e custa; só suba antes de gravar. Confira com `AWS_REGION=sa-east-1 infra/scripts/check_deploy.sh`.
- Em todos os terminais:
  ```bash
  export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
  ```
- **Um terminal fixo com `infra/scripts/demo.sh monitor`** (1 requisição por segundo no catálogo) visível em todas as partes técnicas. É a prova de "0 erros".
- Abas abertas: a URL do ALB (`terraform output url`), console AWS em `sa-east-1` (ECS → cluster `pokemart`, EC2 → Auto Scaling Groups → `pokemart-general`, RDS, SQS) e o painel do CloudWatch.
- **Cenários demorados** (`carga` leva 5 min, recriação leva ~25 min): grave antes, corte ou acelere na edição e avise na fala ("acelerado 8x").
- O número de pedido (`PKM-...`) muda a cada ambiente. Use o que o `demo.sh jornada` gerar na gravação.
- Mantenha um mesmo ambiente do início ao fim para as partes 1, 4 e 5, porque o pedido criado na parte 1 reaparece como `CONFIRMED` na parte 5.

---

## 0. Introdução: Daniel (0:40)

**Tela:** diagrama `docs/img/arquitetura.svg`, depois a página do Ash.

> Somos o grupo do Pokémart TCG: Daniel, Bernardo, João, Lorenzo e Rafael. O projeto é uma loja de cartas Pokémon em que o cliente conversa com o Ash, um vendedor de IA generativa que consulta o catálogo real, monta orçamento e registra o pedido no banco.
>
> A arquitetura roda na AWS, em São Paulo: um Application Load Balancer na frente, o `chat-api` e o `order-worker` como serviços ECS sobre EC2, banco PostgreSQL no RDS Multi-AZ, fila SQS com DLQ, e observabilidade no CloudWatch.
>
> Nos próximos minutos vamos mostrar seis pontos: o MVP funcionando, o escalonamento das tasks e das instâncias, a substituição de componentes que falham, a persistência dos dados e, por fim, como tudo isso é criado do zero com Terraform.

---

## 1. Funcionamento do MVP: Daniel (1:30)

**Tela:** navegador na URL do ALB, depois terminal.

1. **Chat (~40 s).** Abra a URL. Pergunte: "Vocês têm o Charizard ex Double Rare da coleção 151?". Mostre o Ash respondendo com a carta real e o preço do banco. Peça: "Quero 1 unidade, quanto fica?" (orçamento calculado no backend, com desconto progressivo se couber). Feche: "Pode fechar. Meu nome é Cliente Demo, email demo@example.com. Confirmo o pedido."
2. **Pedido (~20 s).** Clique no número do pedido para abrir o recibo. Status `PENDING`, e logo depois `CONFIRMED`.
3. **Fluxo assíncrono (~20 s).** Explique: ao criar o pedido, a API publica `order.created` no SQS, e o `order-worker` consome e confirma. Mostre no console o SQS `pokemart-order-events` ou os logs do worker.
4. **Robustez (~10 s).** Cite: preço, desconto e estoque são sempre calculados pelo backend, nunca pelo modelo; a baixa de estoque é condicional (sem venda acima do estoque); a mesma mensagem repetida devolve a resposta gravada (`replayed: true`) sem chamar o modelo de novo.

**Comando de apoio (alternativa ao chat manual):** `infra/scripts/demo.sh jornada`. Para a idempotência: `infra/scripts/demo.sh idempotencia`.

> O modelo é a API da NVIDIA (nemotron), porque a conta não tinha cota de GPU; em CPU a resposta levava ~54 s, pela API leva de 2 a 6 s.

---

## 2. Escalonamento das tasks: João (1:30)

**Tela:** terminal com o monitor, console ECS (serviço `chat-api`), painel CloudWatch.

1. **Política (~25 s).** O `chat-api` escala de 2 a 8 tasks por *target tracking*: requisições por target (alvo 30/min) e CPU (60%). O `order-worker` escala de 1 a 4 pela profundidade da fila SQS (alvo de 10 mensagens visíveis por worker).
2. **Carga no chat-api (~40 s).** Rode `infra/scripts/demo.sh carga 40 300` (gravado antes e acelerado). Mostre as tasks do serviço indo de 2 para 8. Resultado medido: 147.010 requisições, 490 req/s, p95 de 0,17 s, 0 erros, 8 tasks rodando em 30 s depois da decisão.
3. **Worker pela fila (~25 s).** `infra/scripts/demo.sh fila PKM-XXXXXXXX 60000`. A fila vai a 60.000 mensagens, o worker passa de 1 para 4, e a vazão sobe de ~50 para ~190 mensagens/s.

**Pontos para citar:**
- A escala demorou ~6 min para reagir no teste em degraus: o target tracking espera 3 pontos de 1 min acima do alvo.
- O teste em degraus achou um gargalo real: o banco (`db.t3.micro`, ~80 conexões). Com o pool padrão (15 por task), 8 tasks esgotavam o banco; o pool passou a 5+3 por task e os erros caíram de 786 para 15 no degrau de 80 conexões.

---

## 3. Escalonamento das instâncias EC2: Bernardo (1:30)

**Tela:** console EC2 → Auto Scaling Groups → `pokemart-general`, aba ECS → Capacity providers, terminal.

1. **Como funciona (~25 s).** Launch Template + ASG de `t3.small` (2 a 4) + capacity provider com managed scaling (alvo 80%), termination protection e draining gerenciado. Cada `t3.small` tem 1913 MiB no ECS, e a **memória** é o limite: cabem 3 `chat-api` e 1 worker por instância.
2. **Inclusão (~35 s).** `infra/scripts/demo.sh capacidade 11`. 11 tasks não cabem em 3 instâncias, e o capacity provider sobe o ASG de 3 para 4. Mostre o desejado do ASG mudando e as tasks `RUNNING`. Depois `infra/scripts/demo.sh normal`.
3. **Remoção (~30 s).** Explique o `binpack`: as tasks se concentram, sobram instâncias vazias, e só uma instância **vazia** pode ser removida. Mostre o resultado já gravado: ASG de 4 para 3 pelo alarme de baixa (o scale-in leva ~15 min, então não dá para esperar ao vivo).

**Ponto para citar:** o alvo de 80% deixa uma `t3.small` de folga; custa um pouco, mas as 6 tasks novas subiram em 30 s sem esperar uma instância nascer (3 a 5 min).

---

## 4. Substituição de componentes defeituosos: Lorenzo (1:30)

**Tela:** terminal com o monitor (sempre visível), console ECS e EC2.

1. **Task (~30 s).** `infra/scripts/demo.sh falha-task`. Para uma task do `chat-api`; o ECS repõe em ~30 s, a outra réplica (em outra zona) segura o tráfego. Monitor: 0 erros.
2. **Instância com drenagem (~30 s).** `infra/scripts/demo.sh drenar`. As tasks saem da instância em ~45 s, o ASG a substitui, e 112 requisições terminam com 0 erros.
3. **Instância derrubada sem aviso (~30 s).** `infra/scripts/demo.sh falha-instancia`. Aqui aparecem erros: 5 de 65 requisições (3 `502` e 2 timeouts) em uma janela de ~23 s, até o ALB tirar o alvo morto. O ASG lança a substituta em ~32 s e os serviços voltam ao desejado em ~65 s. Cite o ajuste do health check de 15 s×3 para 10 s×2, que reduziu a janela de ~35 s para ~23 s.

**Se sobrar tempo (10 s):** mensagem inválida vai 3 vezes e cai na DLQ com alarme (`demo.sh dlq`); modelo fora responde `503` amigável e o catálogo segue em `200` (`demo.sh llm-fora` e `llm-volta`).

---

## 5. Persistência de dados: Rafael (1:15)

**Tela:** console RDS, terminal.

1. **Onde está o estado (~25 s).** As tasks são stateless: conversas, mensagens, catálogo, estoque e pedidos ficam no **RDS PostgreSQL Multi-AZ**, em sub-redes de dados sem rota para a internet. Criptografado em repouso, com backup de 7 dias. A senha é gerada e guardada pelo RDS no Secrets Manager.
2. **Prova (~30 s).** Logo depois da `falha-instancia`, consulte `curl http://<ALB>/api/orders/<PKM-...>` e mostre o pedido da parte 1 ainda `CONFIRMED` com o mesmo total. As tasks morreram e foram recriadas; os dados continuaram.
3. **Mensageria durável (~20 s).** A fila SQS é criptografada, o worker só apaga a mensagem depois de processar, e a confirmação é idempotente. Se o evento se perder (`demo.sh evento-perdido`), a reconciliação confirma o pedido `PENDING` após 5 min e dispara o alarme.

**Atenção:** o failover do banco (`demo.sh failover-db`, 60 a 120 s) **não foi medido em São Paulo**, só em Ohio (44 s de failover, ~22 s de erros, sem perda de pedidos). Para mostrá-lo na fala sem falsear, use um destes caminhos: rode o cenário em SP antes de gravar e inclua a gravação (verificando o IP do endpoint antes e depois com `getent hosts`), ou diga claramente que a medição foi feita em Ohio.

---

## 6. Criação completa em SP + encerramento: Rafael (1:45)

**Tela:** editor com `infra/`, terminal com `terraform`, gravação acelerada do `apply`.

1. **Organização (~30 s).** `infra/modules/` tem 8 módulos que não sabem a região (`network`, `data`, `iam`, `ecr`, `alb`, `ecs_fleet`, `ecs_service`, `observability`); `infra/envs/saopaulo/` só os compõe. O que muda entre ambientes fica em `saopaulo.tfvars` e `backend.hcl`. Estado remoto no S3, criado por `bootstrap-state.sh`.
2. **Do zero (~50 s).** Mostre (gravado e acelerado) o `apply`:
   ```bash
   cd infra/envs/saopaulo
   export TF_VAR_llm_api_key=<chave>
   ../../scripts/sem_ohio.sh terraform apply -auto-approve -var-file=saopaulo.tfvars
   ```
   Um só `apply` cria rede, banco, fila, IAM, ALB, ECR, **constrói e publica a imagem**, sobe a frota, **carrega o catálogo** com uma task avulsa, sobe os serviços e a observabilidade.
3. **Provas (~25 s).** Mostre os números: `destroy` de 106 recursos em 6 min 10 s; `apply` do zero de 108 recursos em 18 min 57 s **com `us-east-2` bloqueado** (role temporária com `Deny` por `aws:RequestedRegion`), sem passo manual; `terraform plan` depois: "No changes". Varredura por `us-east-2`, IDs de AMI/VPC/SG e conta no código: vazia.

**Encerramento (~15 s):**

> Resumindo: o MVP vende, as tasks e as instâncias escalam sozinhas, o que falha é substituído, os dados vivem no RDS, e o ambiente inteiro nasce de um único `terraform apply`. Obrigado!

---

## Checklist final

- [ ] São Paulo no ar e `check_deploy.sh` com tudo ✔
- [ ] Monitor visível nas partes 2 a 5
- [ ] Trechos longos gravados antes e marcados como acelerados (`carga`, `fila`, `apply`)
- [ ] Failover em SP gravado, ou a fala deixa claro que foi medido em Ohio
- [ ] Cada membro grava a própria parte com o mesmo ambiente (o pedido da parte 1 reaparece na parte 5)
- [ ] Cada parte dentro do tempo; soma ≤ 10 min
- [ ] `terraform destroy` depois da gravação (São Paulo custa mais que Ohio)
