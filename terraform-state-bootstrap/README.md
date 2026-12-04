# terraform-state-bootstrap

This tiny stack creates the S3 bucket that will hold Terraform state for the
homelab. Set a globally unique `bucket_name` in `terraform.tfvars` (see
`terraform.tfvars.example`).

## Why this stack uses *local* state (the chicken-and-egg exception)

Remote state lives in an S3 bucket. This stack is what *creates* that bucket,
so it cannot store its own state there until the bucket exists. The state file
`terraform.tfstate` therefore stays on your machine, is gitignored (`*.tfstate`
in the repo root), and is the one exception to "state lives in S3."

Keep a backup of this local state in a directory that is not this repository.
If you lose it, Terraform will no longer know it already owns the bucket.

Do not add a `backend "s3"` block here.

## What it creates

- Versioned S3 bucket, SSE-S3 (AES256), all four public-access blocks on
- BucketOwnerEnforced ownership (no ACLs)
- Bucket policy denying any request that is not TLS (`aws:SecureTransport=false`)
- Lifecycle: expire noncurrent versions after 90 days; abort incomplete
  multipart uploads after 7 days
- `prevent_destroy` on the bucket, so `terraform destroy` will refuse it
- Tags: `Project=homelab-k8s`, `ManagedBy=terraform`

## Commands

```bash
cd terraform-state-bootstrap
cp terraform.tfvars.example terraform.tfvars   # then edit bucket_name
terraform init
terraform validate
terraform plan -out=tfplan
# Review the plan. When you are ready:
terraform apply tfplan
```

The proxmox stack backend is configured with `terraform/backend.hcl.example`.
After the bucket exists, run `terraform init -backend-config=backend.hcl`
in `terraform/` (add `-migrate-state` if you are moving off local state).
