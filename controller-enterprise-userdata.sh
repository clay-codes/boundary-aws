#!/bin/bash
set -e

# Install Boundary Enterprise and PostgreSQL client tools
sudo dnf install -y dnf-utils shadow-utils postgresql15
sudo dnf config-manager --add-repo https://rpm.releases.hashicorp.com/AmazonLinux/hashicorp.repo

# Install specific version if specified, otherwise latest
%{ if boundary_version != "" ~}
sudo dnf install -y boundary-enterprise-${boundary_version}
%{ else ~}
sudo dnf install -y boundary-enterprise
%{ endif ~}

# Create boundary directories
sudo mkdir -p /opt/boundary/data /etc/boundary.d /opt/boundary/license
sudo chown boundary:boundary /opt/boundary/data /etc/boundary.d /opt/boundary/license

# Write license file
cat << 'LICEOF' | sudo tee /opt/boundary/license/boundary.hclic
${boundary_license}
LICEOF
sudo chown boundary:boundary /opt/boundary/license/boundary.hclic
sudo chmod 640 /opt/boundary/license/boundary.hclic

# Get the instance's public IP using IMDSv2
echo "Getting controller public IP..."
TOKEN=$(curl -X PUT "http://169.254.169.254/latest/api/token" -H "X-aws-ec2-metadata-token-ttl-seconds: 21600" -s)
CONTROLLER_PUBLIC_IP=$(curl -H "X-aws-ec2-metadata-token: $TOKEN" -s http://169.254.169.254/latest/meta-data/public-ipv4)

echo "Using controller public IP: $CONTROLLER_PUBLIC_IP"

# Create enterprise controller configuration for HA
cat << CONFEOF | sudo tee /etc/boundary.d/boundary.hcl
disable_mlock = true

controller {
  name = "controller-${controller_id}"
  description = "Boundary Enterprise HA controller ${controller_id}"
  public_cluster_addr = "$CONTROLLER_PUBLIC_IP:9201"
  
  # Enterprise license
  license = "file:///opt/boundary/license/boundary.hclic"
  
  # Database URL for postgres
  database {
    url = "postgresql://boundary:boundary@${db_endpoint}/boundary?sslmode=disable"
  }
}

# API listener
listener "tcp" {
  address = "0.0.0.0:9200"
  purpose = "api"
  tls_disable = true
}

# Cluster listener for controller-to-controller communication
listener "tcp" {
  address = "0.0.0.0:9201"
  purpose = "cluster"
  tls_disable = true
}

# Operations listener (Enterprise feature)
listener "tcp" {
  address = "0.0.0.0:9203"
  purpose = "ops"
  tls_disable = true
}

# Use default AEAD keys (no KMS required)
kms "aead" {
  purpose = "root"
  aead_type = "aes-gcm"
  key = "sP1fn+VixYuuqTw8A/kvGUOZjkBiTYhYXO7ZVuaXA7g="
  key_id = "global_root"
}

kms "aead" {
  purpose = "worker-auth"  
  aead_type = "aes-gcm"
  key = "T2gMDJKXvmzF4KXBQ1PvxkMpg4aWrqKJFzN8RTbOeGc="
  key_id = "global_worker-auth"
}

kms "aead" {
  purpose = "recovery"
  aead_type = "aes-gcm" 
  key = "M1x5wLUJIZU5nNv8dJy7X7zYi2H0PiMsKjW1FcY2aD4="
  key_id = "global_recovery"
}

# Enterprise logging configuration
events {
  audit_enabled       = true
  observations_enable = true
  sysevents_enabled   = true
}
CONFEOF

# Wait for database to be available
echo "Waiting for database..."
DB_HOST=$(echo "${db_endpoint}" | cut -d':' -f1)
while ! pg_isready -h $DB_HOST -p 5432 -U boundary; do
  sleep 5
  echo "Still waiting for database..."
done
echo "Database connection available"

# Only initialize database on controller-1 to avoid conflicts
if [ "${controller_id}" = "1" ]; then
  echo "Initializing database on controller-1..."
  sudo -u boundary boundary database init -config /etc/boundary.d/boundary.hcl
  
  # Wait a bit for database initialization to complete
  sleep 15
else
  echo "Controller-${controller_id} waiting for database initialization..."
  # Wait for controller-1 to initialize the database
  sleep 90
fi

# Start and enable the boundary service
sudo systemctl daemon-reload
sudo systemctl enable boundary
sudo systemctl start boundary

# Wait for controller to start
sleep 30

# Log controller status
echo "Controller ${controller_id} startup complete"
echo "Controller configured with public cluster address: $CONTROLLER_PUBLIC_IP:9201"
sudo systemctl status boundary --no-pager

# Write SSH private key to ec2-user's home directory
cat > /home/ec2-user/${ssh_key_name}.pem << 'SSHKEYEOF'
${ssh_private_key}
SSHKEYEOF

# Set proper permissions on SSH key
chmod 600 /home/ec2-user/${ssh_key_name}.pem
chown ec2-user:ec2-user /home/ec2-user/${ssh_key_name}.pem

# Add helpful aliases and environment variables to ec2-user's bashrc
cat >> /home/ec2-user/.bashrc << 'BASHEOF'

# Boundary helper aliases and environment variables
export B_PASS=$(sudo cat /var/log/cloud-init-output.log | grep Password | awk '{print $2}' 2>/dev/null)
alias initlogs="cat /var/log/cloud-init-output.log"
alias adminauth='export BOUNDARY_TOKEN=$(boundary authenticate password -format=json -login-name=admin -password="env://B_PASS" -keyring-type=none | jq -r ".item.attributes.token")'
BASHEOF

# Set proper ownership
chown ec2-user:ec2-user /home/ec2-user/.bashrc
