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

  # Intentionally LOCAL state. Bootstrap creates the remote-state bucket
  # itself, so it can't store its own state there before it exists.
  # Run by hand with admin (SSO) credentials, never from CI. The state file
  # is gitignored - keep a copy somewhere safe (see README.md).
}
