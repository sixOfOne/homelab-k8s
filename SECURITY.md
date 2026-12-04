# Security

## Reporting a vulnerability

Please open a private vulnerability report on this GitHub repository
(Security > Report a vulnerability), or email the maintainer through
the address on their GitHub profile. Do not file a public issue that
includes secrets.

## Secrets never belong in git

This project is a homelab pattern, not a production cluster, but the
same rule applies:

- API tokens, kubeconfigs, SSH private keys, and Terraform state stay
  on your machine (or in a remote backend), never in the repo.
- Copy `terraform.tfvars.example`, `backend.hcl.example`,
  `ansible/inventory.ini.example`, and `ansible/group_vars/all.yml.example`
  to the untracked names (without `.example`) and fill in your values.
- Terraform credentials come from the environment
  (`PROXMOX_VE_ENDPOINT`, `PROXMOX_VE_API_TOKEN`), not from `.tf` files.
- The k3s join token is generated into `ansible/.k3s-token`, which is
  gitignored. Do not commit it.
- Do not commit GPU option-ROM / VBIOS files (`*.rom` is gitignored).
  Use a vendor file as a QEMU `romfile` only; never flash a card from
  this repo.

GitHub secret scanning and push protection are enabled on the public
repository. A gitleaks pre-commit hook and the CI workflow also scan
commits. If a scan flags something you already pushed, rotate the
credential first, then remove it from git history.
