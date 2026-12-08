provider "aws" {
  region = var.aws_region

  # Tagging standard (ADR-0002): every resource this provider creates gets
  # these tags automatically, so nothing can be forgotten.
  default_tags {
    tags = {
      Project     = "aws-resume"
      Environment = "prod"
      ManagedBy   = "terraform"
      Repo        = "aumair658/projects"
      Stack       = "bootstrap"
    }
  }
}

data "aws_caller_identity" "current" {}

locals {
  account_id = data.aws_caller_identity.current.account_id

  # Everything bootstrap owns is named aws-resume-bootstrap-*. ADR-0009
  # denies the CI apply role any access to that prefix, so a compromised
  # pipeline can't delete its own guardrails.
  bootstrap_prefix = "aws-resume-bootstrap"
}
