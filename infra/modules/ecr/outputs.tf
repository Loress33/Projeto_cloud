# Vem do terraform_data: quem usa a imagem só é criado depois do push.
output "image" {
  value = terraform_data.push.output
}

output "repository_url" {
  value = aws_ecr_repository.this.repository_url
}
