terraform {
  # 1.11: argumentos write-only (a chave do modelo não fica no estado)
  required_version = ">= 1.11"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Bucket, chave e região vêm de backend.hcl + -backend-config=bucket=...
  # (ver infra/scripts/bootstrap-state.sh). Trava nativa no S3, sem DynamoDB.
  backend "s3" {}
}

provider "aws" {
  region = var.region
  default_tags {
    tags = {
      Project     = var.name
      Environment = var.environment
      ManagedBy   = "terraform"
    }
  }
}
