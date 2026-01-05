# Project: AWS qBittorrent Infrastructure

This project deploys a qBittorrent instance on AWS EC2 using Terraform and Ansible.

## Key Commands

- `terraform apply` - Provision AWS infrastructure
- `terraform destroy` - Destroy all resources
- `bin/connect` - SSH into the EC2 instance
- `bin/forward_ports` - Forward qBittorrent web UI port (8080) to localhost
- `bin/sync_downloads [DEST_DIR]` - Sync downloads from EC2 to local directory

## Project Structure

- `ec2.tf` - EC2 instance, security group, and EIP resources
- `master.yaml` - Ansible playbook for Docker and qBittorrent installation
- `variables.tf` - Terraform variables (region, instance type, volume size)
- `rtorrent.rc` - rTorrent configuration (legacy, not currently used)
- `bin/` - Utility scripts for SSH, port forwarding, and file sync

## Configuration

- AWS region: `ap-east-1` (configurable via `aws_region` variable)
- Instance type: `t3.medium` (configurable via `instance_type` variable)
- Root volume: 50 GiB (configurable via `instance_root_block_device_volume_size` variable)
- qBittorrent web UI: port 8080
- Download directory: `/home/ubuntu/qbittorrent/downloads/`

## Notes

- Private key is generated and saved to `torrent-key.pem`
- Ansible playbook installs Docker and runs qBittorrent in a container
- Search plugins are automatically installed for bitsearch, ThePirateBay, and CloudTorrents
- No automated tests or linting configured
