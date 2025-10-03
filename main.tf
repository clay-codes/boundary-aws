# Variables
variable "vpc_id" {
  description = "Existing VPC ID to deploy into"
  type        = string
}

variable "create_ssh_target" {
  description = "Whether to create the SSH target instance"
  type        = bool
  default     = true
}

variable "vpc_cidr" {
  description = "VPC CIDR block (needed to create subnets)"
  type        = string
  default     = "172.31.0.0/16"
}

variable "key_pair_name" {
  description = "EC2 Key Pair name (will be created)"
  type        = string
  default     = "boundary-enterprise-key"
}

variable "boundary_license" {
  description = "Boundary Enterprise license key"
  type        = string
  sensitive   = true
}

variable "controller_count" {
  description = "Number of Boundary controllers to deploy (1-3)"
  type        = number
  default     = 3
  validation {
    condition     = var.controller_count >= 1 && var.controller_count <= 3
    error_message = "Controller count must be between 1 and 3."
  }
}

variable "boundary_version" {
  description = "Boundary Enterprise version to install (leave empty for latest)"
  type        = string
  default     = ""
}

# Data sources
data "aws_vpc" "existing" {
  id = var.vpc_id
}

data "aws_availability_zones" "available" {
  state = "available"
}

data "aws_ami" "amazon_linux" {
  most_recent = true
  owners      = ["amazon"]

  filter {
    name   = "name"
    values = ["al2023-ami-*-x86_64"]
  }
}

data "aws_region" "current" {}

# Generate SSH key pair
resource "tls_private_key" "boundary_ssh_key" {
  algorithm = "RSA"
  rsa_bits  = 4096
}

# Create AWS key pair
resource "aws_key_pair" "boundary_key_pair" {
  key_name   = var.key_pair_name
  public_key = tls_private_key.boundary_ssh_key.public_key_openssh

  tags = {
    Name = var.key_pair_name
  }
}

# Save private key to local file
resource "local_file" "private_key" {
  content         = tls_private_key.boundary_ssh_key.private_key_pem
  filename        = "${var.key_pair_name}.pem"
  file_permission = "0600"
}

# Create exactly 3 subnets - always
resource "aws_subnet" "boundary_postgres" {
  vpc_id                  = var.vpc_id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, 80)
  availability_zone       = data.aws_availability_zones.available.names[0]
  map_public_ip_on_launch = true

  tags = {
    Name = "boundary-postgres"
    Tier = "Public"
    Purpose = "PostgreSQL Database"
  }
}

resource "aws_subnet" "boundary_controller" {
  vpc_id                  = var.vpc_id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, 81)
  availability_zone       = data.aws_availability_zones.available.names[1]
  map_public_ip_on_launch = true

  tags = {
    Name = "boundary-controller"
    Tier = "Public"
    Purpose = "Controllers"
  }
}

resource "aws_subnet" "boundary_worker" {
  vpc_id                  = var.vpc_id
  cidr_block              = cidrsubnet(var.vpc_cidr, 8, 82)
  availability_zone       = data.aws_availability_zones.available.names[2]
  map_public_ip_on_launch = true

  tags = {
    Name = "boundary-worker"
    Tier = "Public"
    Purpose = "Workers"
  }
}

# Get or create internet gateway
data "aws_internet_gateway" "existing" {
  filter {
    name   = "attachment.vpc-id"
    values = [var.vpc_id]
  }
}

# Create internet gateway if it doesn't exist
resource "aws_internet_gateway" "boundary_igw" {
  count  = length(data.aws_internet_gateway.existing.id) > 0 ? 0 : 1
  vpc_id = var.vpc_id

  tags = {
    Name = "boundary-igw"
  }
}

locals {
  internet_gateway_id = length(data.aws_internet_gateway.existing.id) > 0 ? data.aws_internet_gateway.existing.id : aws_internet_gateway.boundary_igw[0].id
  
  # Map controller index to subnet - distributes controllers across different subnets
  controller_subnet_map = {
    0 = aws_subnet.boundary_controller.id    # Controller-1 goes to controller subnet
    1 = aws_subnet.boundary_worker.id        # Controller-2 goes to worker subnet  
    2 = aws_subnet.boundary_postgres.id      # Controller-3 goes to postgres subnet
  }
}

# Create route table for public subnets
resource "aws_route_table" "boundary_public" {
  vpc_id = var.vpc_id

  route {
    cidr_block = "0.0.0.0/0"
    gateway_id = local.internet_gateway_id
  }

  tags = {
    Name = "boundary-public-rt"
  }
}

# Associate all 3 subnets with public route table
resource "aws_route_table_association" "boundary_postgres" {
  subnet_id      = aws_subnet.boundary_postgres.id
  route_table_id = aws_route_table.boundary_public.id
}

resource "aws_route_table_association" "boundary_controller" {
  subnet_id      = aws_subnet.boundary_controller.id
  route_table_id = aws_route_table.boundary_public.id
}

resource "aws_route_table_association" "boundary_worker" {
  subnet_id      = aws_subnet.boundary_worker.id
  route_table_id = aws_route_table.boundary_public.id
}

# Security Groups
resource "aws_security_group" "boundary_controller" {
  name        = "boundary-controller"
  description = "Security group for Boundary controller"
  vpc_id      = var.vpc_id

  # API ports for direct access
  ingress {
    from_port   = 9200
    to_port     = 9200
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  ingress {
    from_port       = 9201
    to_port         = 9201
    protocol        = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # Cluster port for controller-to-controller communication
  ingress {
    from_port = 9201
    to_port   = 9201
    protocol  = "tcp"
    self      = true
  }

  # Operations port (Enterprise)
  ingress {
    from_port   = 9203
    to_port     = 9203
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # SSH
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "boundary-controller"
  }
}

resource "aws_security_group" "boundary_postgres" {
  name        = "boundary-postgres"
  description = "Security group for Boundary PostgreSQL EC2"
  vpc_id      = var.vpc_id

  ingress {
    from_port       = 5432
    to_port         = 5432
    protocol        = "tcp"
    security_groups = [aws_security_group.boundary_controller.id]
  }

  # SSH access
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "boundary-postgres"
  }
}

resource "aws_security_group" "boundary_worker" {
  name        = "boundary-worker"
  description = "Security group for Boundary workers"
  vpc_id      = var.vpc_id

  # Worker proxy port
  ingress {
    from_port   = 9202
    to_port     = 9202
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  # SSH access
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "boundary-worker"
  }
}

# PostgreSQL EC2 instance - always in postgres subnet
resource "aws_instance" "boundary_postgres" {
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.medium"
  key_name               = aws_key_pair.boundary_key_pair.key_name
  subnet_id              = aws_subnet.boundary_postgres.id
  vpc_security_group_ids = [aws_security_group.boundary_postgres.id]

  user_data_base64 = base64encode(file("${path.module}/postgres-userdata.sh"))

  tags = {
    Name = "boundary-postgres"
  }
}

# Controllers - distributed across different subnets
resource "aws_instance" "boundary_controller" {
  count                  = var.controller_count
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.large"
  key_name               = aws_key_pair.boundary_key_pair.key_name
  subnet_id              = local.controller_subnet_map[count.index]
  vpc_security_group_ids = [aws_security_group.boundary_controller.id]

  user_data_base64 = base64encode(templatefile("${path.module}/controller-enterprise-userdata.sh", {
    db_endpoint      = "${aws_instance.boundary_postgres.private_ip}:5432"
    controller_id    = count.index + 1
    boundary_license = var.boundary_license
    boundary_version = var.boundary_version
    ssh_private_key  = tls_private_key.boundary_ssh_key.private_key_pem
    ssh_key_name     = var.key_pair_name
  }))

  depends_on = [aws_instance.boundary_postgres]

  tags = {
    Name = "boundary-controller-${count.index + 1}"
  }
}

# Boundary Ingress Worker - always in worker subnet
resource "aws_instance" "boundary_ingress_worker" {
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.small"
  key_name               = aws_key_pair.boundary_key_pair.key_name
  subnet_id              = aws_subnet.boundary_worker.id
  vpc_security_group_ids = [aws_security_group.boundary_worker.id]

  user_data_base64 = base64encode(templatefile("${path.module}/worker-userdata.sh", {
    controller_public_addresses = [for controller in aws_instance.boundary_controller : "${controller.public_ip}:9201"]
    boundary_version            = var.boundary_version
  }))

  depends_on = [aws_instance.boundary_controller]

  tags = {
    Name = "boundary-ingress-worker"
  }
}

# Outputs
output "subnet_info" {
  value = {
    postgres_subnet = {
      id   = aws_subnet.boundary_postgres.id
      cidr = aws_subnet.boundary_postgres.cidr_block
      az   = aws_subnet.boundary_postgres.availability_zone
    }
    controller_subnet = {
      id   = aws_subnet.boundary_controller.id
      cidr = aws_subnet.boundary_controller.cidr_block
      az   = aws_subnet.boundary_controller.availability_zone
    }
    worker_subnet = {
      id   = aws_subnet.boundary_worker.id
      cidr = aws_subnet.boundary_worker.cidr_block
      az   = aws_subnet.boundary_worker.availability_zone
    }
  }
}

output "network_info" {
  value = {
    vpc_id              = var.vpc_id
    vpc_cidr            = var.vpc_cidr
    internet_gateway_id = local.internet_gateway_id
  }
}

output "ssh_private_key_file" {
  value       = "${var.key_pair_name}.pem"
  description = "Path to the SSH private key file"
}

output "controller_info" {
  value = {
    for i in range(var.controller_count) : "controller_${i + 1}" => {
      public_ip   = aws_instance.boundary_controller[i].public_ip
      private_ip  = aws_instance.boundary_controller[i].private_ip
      api_url     = "http://${aws_instance.boundary_controller[i].public_ip}:9200"
      ssh_command = "ssh -i ${var.key_pair_name}.pem ec2-user@${aws_instance.boundary_controller[i].public_ip}"
    }
  }
  description = "Controller connection information"
}

output "postgres_private_ip" {
  value = aws_instance.boundary_postgres.private_ip
}

output "controller_api_urls" {
  value = [
    for i in range(var.controller_count) : 
    "http://${aws_instance.boundary_controller[i].public_ip}:9200"
  ]
}

output "ingress_worker_ip" {
  value = {
    public  = aws_instance.boundary_ingress_worker.public_ip
    private = aws_instance.boundary_ingress_worker.private_ip
  }
}

output "ingress_worker_info" {
  value = {
    ssh_command = "ssh -i ${var.key_pair_name}.pem ec2-user@${aws_instance.boundary_ingress_worker.public_ip}"
    proxy_url   = "http://${aws_instance.boundary_ingress_worker.public_ip}:9202"
  }
  description = "Intermediate worker connection information"
}

# Security group for SSH target
resource "aws_security_group" "boundary_ssh_target" {
  count       = var.create_ssh_target ? 1 : 0
  name        = "boundary-ssh-target"
  description = "Security group for Boundary SSH target"
  vpc_id      = var.vpc_id

  # SSH access from worker
  ingress {
    from_port       = 22
    to_port         = 22
    protocol        = "tcp"
    security_groups = [aws_security_group.boundary_worker.id]
  }

  # Optional: Direct SSH access for troubleshooting
  ingress {
    from_port   = 22
    to_port     = 22
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "boundary-ssh-target"
  }
}

# SSH target EC2 instance
resource "aws_instance" "boundary_ssh_target" {
  count                  = var.create_ssh_target ? 1 : 0
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.nano"  # Smallest instance
  key_name               = aws_key_pair.boundary_key_pair.key_name
  subnet_id              = aws_subnet.boundary_worker.id  # Using existing worker subnet
  vpc_security_group_ids = [aws_security_group.boundary_ssh_target[0].id]

  # Basic user data to ensure SSH is ready
  user_data = <<-EOF
    #!/bin/bash
    yum update -y
  EOF

  tags = {
    Name = "boundary-ssh-target"
    Purpose = "Boundary SSH target"
  }
}

# Additional outputs for the SSH target
output "ssh_target_info" {
  value = var.create_ssh_target ? {
    public_ip  = aws_instance.boundary_ssh_target[0].public_ip
    private_ip = aws_instance.boundary_ssh_target[0].private_ip
    ssh_command = "ssh -i ${var.key_pair_name}.pem ec2-user@${aws_instance.boundary_ssh_target[0].public_ip}"
  } : null
  description = "SSH target connection information"
}
# Add these variables to your existing variables section
variable "intermediate_worker_count" {
  description = "Number of intermediate workers to deploy"
  type        = number
  default     = 0
  validation {
    condition     = var.intermediate_worker_count >= 0 && var.intermediate_worker_count <= 5
    error_message = "Intermediate worker count must be between 0 and 5."
  }
}

variable "egress_worker_count" {
  description = "Number of egress workers to deploy"
  type        = number
  default     = 0
  validation {
    condition     = var.egress_worker_count >= 0 && var.egress_worker_count <= 10
    error_message = "Egress worker count must be between 0 and 10."
  }
}

# Intermediate Workers
resource "aws_instance" "boundary_intermediate_worker" {
  count                  = var.intermediate_worker_count
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.small"
  key_name               = aws_key_pair.boundary_key_pair.key_name
  subnet_id              = aws_subnet.boundary_worker.id
  vpc_security_group_ids = [aws_security_group.boundary_worker.id]

  user_data_base64 = base64encode(templatefile("${path.module}/intermediate-worker-userdata.sh", {
    ingress_worker_public_ip = aws_instance.boundary_ingress_worker.public_ip
    worker_id               = count.index + 1
    boundary_version        = var.boundary_version
  }))

  depends_on = [aws_instance.boundary_ingress_worker]

  tags = {
    Name = "boundary-intermediate-worker-${count.index + 1}"
  }
}

# Egress Workers
resource "aws_instance" "boundary_egress_worker" {
  count                  = var.egress_worker_count
  ami                    = data.aws_ami.amazon_linux.id
  instance_type          = "t3.small"
  key_name               = aws_key_pair.boundary_key_pair.key_name
  subnet_id              = aws_subnet.boundary_worker.id
  vpc_security_group_ids = [aws_security_group.boundary_worker.id]

  user_data_base64 = base64encode(templatefile("${path.module}/egress-worker-userdata.sh", {
    upstream_addresses = var.intermediate_worker_count > 0 ? [for worker in aws_instance.boundary_intermediate_worker : "${worker.public_ip}:9202"] : ["${aws_instance.boundary_ingress_worker.public_ip}:9202"]
    worker_id       = count.index + 1
    boundary_version = var.boundary_version
  }))

  depends_on = [
    aws_instance.boundary_ingress_worker,
    aws_instance.boundary_intermediate_worker
  ]

  tags = {
    Name = "boundary-egress-worker-${count.index + 1}"
  }
}

# Update outputs to include new worker information
output "intermediate_worker_info" {
  value = {
    for i in range(var.intermediate_worker_count) : "intermediate_worker_${i + 1}" => {
      public_ip   = aws_instance.boundary_intermediate_worker[i].public_ip
      private_ip  = aws_instance.boundary_intermediate_worker[i].private_ip
      ssh_command = "ssh -i ${var.key_pair_name}.pem ec2-user@${aws_instance.boundary_intermediate_worker[i].public_ip}"
    }
  }
  description = "Intermediate worker connection information"
}

output "egress_worker_info" {
  value = {
    for i in range(var.egress_worker_count) : "egress_worker_${i + 1}" => {
      public_ip   = aws_instance.boundary_egress_worker[i].public_ip
      private_ip  = aws_instance.boundary_egress_worker[i].private_ip
      ssh_command = "ssh -i ${var.key_pair_name}.pem ec2-user@${aws_instance.boundary_egress_worker[i].public_ip}"
    }
  }
  description = "Egress worker connection information"
}
output "worker_topology" {
  value = {
    ingress_worker = aws_instance.boundary_ingress_worker.public_ip
    intermediate_workers = [for worker in aws_instance.boundary_intermediate_worker : worker.public_ip]
    egress_workers = [for worker in aws_instance.boundary_egress_worker : worker.public_ip]
    topology = var.intermediate_worker_count > 0 ? "ingress -> intermediate -> egress" : "ingress -> egress"
  }
  description = "Worker chain topology"
}
