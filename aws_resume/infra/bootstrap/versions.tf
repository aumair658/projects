terraform {
  # 1.10+ for S3-native state locking (use_lockfile) in the main stack,
  # ADR-0007. Pinned here too so both configs use the same CLI.
  required_version = ">= 1.10.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Bootstrap creates the state bucket, so its FIRST apply has to use local
  # state. Now that the bucket exists, bootstrap's own state moves into it:
  # bucket versioning then keeps every past state automatically, replacing
  # the manual copy after each apply. Still run by hand with admin (SSO)
  # credentials, never from CI.
  #


  backend "s3" {
    bucket       = "aws-resume-tfstate-369634474910"
    key          = "aws_resume/bootstrap/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}
