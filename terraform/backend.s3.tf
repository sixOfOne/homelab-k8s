# S3 backend for the proxmox stack. Values come from backend.hcl
# (copy backend.hcl.example and pass it to terraform init).
#
#   terraform init -backend-config=backend.hcl
#
# The bucket itself is created by ../terraform-state-bootstrap/.

terraform {
  backend "s3" {}
}
