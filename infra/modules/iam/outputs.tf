# Os ARNs só são entregues depois que as políticas estão anexadas: uma task que
# sobe com a role ainda sem política falha ao ler os segredos ou a fila.

output "instance_profile_name" {
  value      = aws_iam_instance_profile.instance.name
  depends_on = [aws_iam_role_policy_attachment.instance]
}

output "task_exec_role_arn" {
  value      = aws_iam_role.task_exec.arn
  depends_on = [aws_iam_role_policy_attachment.task_exec, aws_iam_role_policy.task_exec_secrets]
}

output "chat_api_task_role_arn" {
  value      = aws_iam_role.chat_api.arn
  depends_on = [aws_iam_role_policy.chat_api]
}

output "order_worker_task_role_arn" {
  value      = aws_iam_role.order_worker.arn
  depends_on = [aws_iam_role_policy.order_worker]
}
