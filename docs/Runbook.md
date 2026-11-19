# Runbook: Pokémart (Ohio e São Paulo)

Uma página para quem estiver de plantão: **alarme disparou → onde olhar → como mitigar**. Os alarmes avisam o tópico SNS `pokemart-alarms`, e o painel do CloudWatch `pokemart` mostra tudo junto.

Os dois ambientes têm a mesma arquitetura e os mesmos alarmes; mudam os nomes de alguns recursos:

| | Ohio (`us-east-2`, etapa 1) | São Paulo (`sa-east-1`, etapa 2) |
|---|---|---|
| ALB / target group | `ProjELB` / `ProjectGroup` | `pokemart` / `pokemart-api` |
| Banco | `database-projeto` | `pokemart-db` |
| Senha do banco | SSM `/pokemart/db-password` | Segredo gerenciado pelo RDS no Secrets Manager (`rds!db-...`) |
| Role de execução | `pokemart-task-exec-role` | `pokemart-sa-east-1-task-exec-role` |
| Como mudar a configuração | AWS CLI / console | **Só pelo Terraform** (`infra/envs/saopaulo`). Um ajuste de emergência pela CLI vale, mas depois leve-o ao código ou rode `terraform apply` para desfazer: senão o próximo `apply` reverte ou o `plan` mostra diferença |

Primeiro passo em qualquer incidente:

```bash
# Ohio
infra/scripts/check_deploy.sh     # o que está de pé, com ✔/✘
infra/scripts/demo.sh estado      # tasks, instâncias e alvos do ALB
# São Paulo
export AWS_REGION=sa-east-1 ALB_NAME=pokemart TG_NAME=pokemart-api DB_ID=pokemart-db
infra/scripts/check_deploy.sh && infra/scripts/demo.sh estado
```

Nos comandos abaixo, `<banco>` e os nomes do ALB seguem a tabela; `--region` vem de `AWS_REGION`.

## Alarmes

| Alarme | O que significa | Onde olhar | Como mitigar |
|---|---|---|---|
| `alb-5xx`, `alb-latency-p95` | O app está devolvendo erro ou ficou lento | Logs Insights → consulta salva `pokemart/erros-recentes`; o painel "LLM (NVIDIA)" mostra se a lentidão vem do modelo | Se for o LLM, veja `LLMErrors`. Se for o banco, veja `rds-*`. Se foi um deploy recente: `aws ecs update-service --cluster pokemart --service chat-api --task-definition pokemart-chat-api:<revisão anterior>` |
| `alb-unhealthy` | Uma cópia do `chat-api` não responde `/health/ready` (que testa o banco) | `aws elbv2 describe-target-health`; `aws logs tail /ecs/pokemart/chat-api --since 15m \| grep readiness_failed` | Se todas estiverem `unhealthy`, o problema é o banco (veja `rds-*`). Se for só uma, o ECS substitui a task sozinho |
| `api-running-tasks`, `worker-running-tasks` | O serviço tem menos tasks que o mínimo | `aws ecs describe-services --cluster pokemart --services chat-api --query 'services[0].events[:5].message'` | "unable to place a task": falta máquina (veja `cp-general-full`). `CannotPullContainerError`: imagem ou NAT. "unable to pull secrets": parâmetro `/pokemart/*`, segredo do banco (São Paulo) ou role de execução. Em São Paulo, se a senha do banco foi girada (`rotate-secret`), as tasks antigas ainda têm a senha anterior: `aws ecs update-service --cluster pokemart --service chat-api --force-new-deployment` (e o mesmo para `order-worker`) |
| `cluster-cpu`, `cluster-mem`, `cp-general-full` | O cluster está ficando sem espaço para novas tasks | Painel "Reserva do cluster" e "Instâncias EC2" | O capacity provider sobe máquinas até o máximo do ASG (4). Se já estiver em 4: `aws autoscaling update-auto-scaling-group --auto-scaling-group-name pokemart-general --max-size 6` (em São Paulo, depois ajuste `general_max_size` no Terraform) |
| `asg-general-insvc` | Há menos de 2 máquinas saudáveis | `aws autoscaling describe-scaling-activities --auto-scaling-group-name pokemart-general --max-items 5` | O ASG repõe sozinho em 3 a 5 min. Se falhar sempre, a mensagem da atividade diz o porquê (cota, AMI, subnet) |
| `rds-cpu`, `rds-storage` | O banco está sobrecarregado ou com pouco disco | Console RDS → `<banco>` → Monitoring / Performance Insights | Disco: `aws rds modify-db-instance --db-instance-identifier <banco> --allocated-storage <maior> --apply-immediately`. CPU: veja que consultas estão pesando antes de trocar a classe |
| `sqs-depth`, `sqs-age` | Pedidos estão se acumulando na fila: o worker parou ou está lento | `aws logs tail /ecs/pokemart/order-worker --since 15m` | Se o worker estiver parado: `aws ecs update-service --cluster pokemart --service order-worker --desired-count 1`. O auto scaling já sobe até 4 workers pela profundidade da fila |
| `dlq-not-empty` | Uma mensagem falhou 3 vezes e foi isolada | `aws sqs receive-message --queue-url <url da DLQ> --visibility-timeout 0`; Logs Insights → `pokemart/erros-recentes` (`worker_message_failed`) | Corrija a causa. Se a mensagem for válida: `aws sqs start-message-move-task --source-arn <arn da DLQ>`. Se for lixo: `infra/scripts/demo.sh limpar-dlq` |
| `AppErrors`, `WorkerErrors` | 5 ou mais erros em 5 min | Logs Insights → `pokemart/erros-recentes` e depois `pokemart/rastrear-request-id` com o `request_id` do erro | Depende do erro. O `request_id` liga o log do ALB, do `chat-api` e da chamada ao modelo |
| `OrderEventMissing` | O worker confirmou um pedido pela reconciliação: o evento `order.created` não chegou à fila (publicação falhou após o pedido ser gravado) | `aws logs tail /ecs/pokemart/chat-api --since 30m \| grep event_publish_failed` mostra o erro do envio | Os pedidos não ficam presos: o worker confirma em até ~6 min. A causa costuma ser SQS ou permissão `sqs:SendMessage` da role do `chat-api`; se for permanente, os pedidos continuam sendo confirmados, só que atrasados |
| `LLMErrors` | A API da NVIDIA está falhando (fora do ar, chave inválida, limite de uso) | Logs Insights → `pokemart/latencia-llm`; `aws logs tail /ecs/pokemart/chat-api --since 15m \| grep llm_error` | O chat responde 503 amigável e o resto do site continua no ar. Chave expirada: gere outra na NVIDIA e grave em `/pokemart/llm-api-key` (em São Paulo: `export TF_VAR_llm_api_key=<nova>`, aumente `llm_api_key_version` e rode `terraform apply`), depois `aws ecs update-service --cluster pokemart --service chat-api --force-new-deployment`. NVIDIA fora: troque `LLM_BASE_URL`/`LLM_MODEL` para outro provedor compatível com a API da OpenAI |

## Diagnóstico pelo request_id

Toda requisição recebe do ALB um `request_id` (`Root=1-...`) que aparece em todas as linhas de log dela. No CloudWatch → Logs Insights, abra a consulta salva `pokemart/rastrear-request-id`, troque `COLE_O_REQUEST_ID` e rode: aparece a requisição inteira em ordem (chamadas ao modelo com latência, ferramentas executadas, evento publicado, status HTTP).

## Auditoria

Quem mudou o quê: CloudTrail → Event history (90 dias, por região), ou as trilhas `pokemart-trail`:

- Ohio: trilha de todas as regiões, bucket `pokemart-cloudtrail-<conta>` (expira em 90 dias).
- São Paulo: trilha só da região, criada pelo Terraform, bucket `pokemart-cloudtrail-<conta>-sa-east-1`. Ela é apagada junto com o ambiente no `terraform destroy`.
