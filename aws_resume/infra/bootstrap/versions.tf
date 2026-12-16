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
  # TODO (yours). Add a `backend "s3"` block here:
  #   - bucket:       the state bucket you created in state.tf (literal name;
  #                   backend blocks can't use variables or locals - why?)
  #   - key:          "aws_resume/bootstrap/terraform.tfstate"
  #                   (matches the edge-plan key style in PLAN.md; the main
  #                   stack will get aws_resume/main/terraform.tfstate)
  #   - region:       us-east-1
  #   - encrypt:      true
  #   - use_lockfile: true   (S3-native locking, ADR-0007)

  backend "s3" {
    bucket       = "aws-resume-tfstate-369634474910"
    key          = "aws_resume/bootstrap/terraform.tfstate"
    region       = "us-east-1"
    encrypt      = true
    use_lockfile = true
  }
}



  # Then migrate: `terraform init -migrate-state` (answer "yes" to copying
  # the existing state). Don't delete the local terraform.tfstate until we've
  # checked the remote copy together.
  #
  # Questions for the PR description:
  #   - The CI roles (2b) will be allowed to read/write state in this bucket.
  #     What stops a compromised pipeline from editing bootstrap's state, and
  #     what would it gain if it could? (Hint: overview.md, the apply role's
  #     "State read/write (main key only ...)".)
  #   - If the account were wiped and you rebuilt from scratch, this backend
  #     block points at a bucket that doesn't exist yet. What would you do?

