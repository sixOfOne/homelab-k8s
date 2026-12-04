terraform {
  # 1.10+ is required for S3 native locking (use_lockfile) on the
  # proxmox stack. This bootstrap stack itself uses local state.
  required_version = ">= 1.10"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.0"
    }
  }

  # Local backend on purpose. This stack *creates* the S3 bucket that
  # will hold remote state for everything else, so its own state cannot
  # live in that bucket yet (the chicken-and-egg exception).
}

provider "aws" {
  region = var.aws_region
}
