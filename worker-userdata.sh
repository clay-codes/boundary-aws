#!/bin/bash
set -e

# Install Boundary Enterprise
sudo dnf install -y dnf-utils shadow-utils
sudo dnf config-manager --add-repo https://rpm.releases.hashicorp.com/AmazonLinux/hashicorp.repo

# Install specific version if specified, otherwise latest
%{ if boundary_version != "" ~}
sudo dnf install -y boundary-enterprise-${boundary_version}
%{ else ~}
sudo dnf install -y boundary-enterprise
%{ endif ~}

# Create boundary directories
sudo mkdir -p /var/lib/boundary /etc/boundary.d /var/log/boundary
sudo chown boundary:boundary /var/lib/boundary /etc/boundary.d /var/log/boundary

# Get the instance's public IP using IMDSv2
echo "Getting worker public IP..."
TOKEN=$(curl -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600" -s)
WORKER_PUBLIC_IP=$(curl -H "X-aws-ec2-metadata-token: $TOKEN" -s http://169.254.169.254/latest/meta-data/public-ipv4)

echo "Using worker public IP: $WORKER_PUBLIC_IP"

# Create ingress worker configuration
sudo tee /etc/boundary.d/boundary.hcl << CONFEOF
disable_mlock = true

listener "tcp" {
  address = "0.0.0.0:9202"
  purpose = "proxy"
  tls_disable = true
}

worker {
  name = "ingress-worker-1"
  description = "Ingress worker for target connections"
  public_addr = "$WORKER_PUBLIC_IP:9202"
  initial_upstreams = [%{ for addr in controller_public_addresses ~}"${addr}"%{ if addr != controller_public_addresses[length(controller_public_addresses)-1] ~}, %{ endif ~}%{ endfor ~}]
  
  tags {
    type = ["worker", "ingress"]
  }
}

events {
  audit_enabled       = true
  sysevents_enabled   = true
  observations_enable = true
  sink "stderr" {
    name = "all-events"
    description = "All events sent to stderr"
    event_types = ["*"]
    format = "cloudevents-json"
  }
}

kms "aead" {
  purpose = "worker-auth"  
  aead_type = "aes-gcm"
  key = "T2gMDJKXvmzF4KXBQ1PvxkMpg4aWrqKJFzN8RTbOeGc="
  key_id = "global_worker-auth"
}
CONFEOF

# Wait for controllers to be available
echo "Waiting for controllers to be available..."
sleep 60

# Start and enable the boundary service
sudo systemctl daemon-reload
sudo systemctl enable boundary
sudo systemctl start boundary

# Wait for worker to start
sleep 30

# Log worker status
echo "Ingress worker startup complete"
echo "Worker configured with IP: $WORKER_PUBLIC_IP"
sudo systemctl status boundary --no-pager
