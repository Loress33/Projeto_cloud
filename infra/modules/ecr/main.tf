# Repositório ECR na região do ambiente e publicação da imagem a partir do
# código-fonte. Nada vem do ECR de outra região: a imagem é reconstruída aqui.
# A tag é o hash do conteúdo que entra na imagem: mudou o código, muda a tag,
# e o Terraform publica de novo e atualiza as task definitions.

resource "aws_ecr_repository" "this" {
  name         = "${var.name}/${var.repository}"
  force_delete = true # destroy apaga o repositório mesmo com imagens
  image_scanning_configuration {
    scan_on_push = true
  }
}

locals {
  # __pycache__ fica de fora (o .dockerignore também tira): rodar os testes não muda a tag.
  matched = [for f in fileset(var.source_dir, var.source_glob) : f if !strcontains(f, "__pycache__")]
  files   = sort(concat(local.matched, var.extra_files))
  tag     = substr(sha1(join("", [for f in local.files : filesha1("${var.source_dir}/${f}")])), 0, 12)
}

resource "terraform_data" "push" {
  input            = "${aws_ecr_repository.this.repository_url}:${local.tag}"
  triggers_replace = [aws_ecr_repository.this.repository_url, local.tag]

  provisioner "local-exec" {
    command = join(" ", [
      "${path.module}/../../scripts/push_image.sh",
      var.region,
      aws_ecr_repository.this.repository_url,
      local.tag,
      var.source_dir,
      "${var.source_dir}/${var.dockerfile}",
    ])
  }
}
