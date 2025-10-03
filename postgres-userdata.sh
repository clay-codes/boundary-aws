#!/bin/bash
set -e

# Update system and install PostgreSQL
dnf update -y
dnf install -y postgresql15-server postgresql15-contrib

# Initialize PostgreSQL
sudo postgresql-setup --initdb

# Create boundary database and user
sudo systemctl start postgresql
sudo systemctl enable postgresql

# Create database and user with proper permissions
sudo -u postgres psql -c "CREATE DATABASE boundary;"
sudo -u postgres psql -c "CREATE USER boundary WITH ENCRYPTED PASSWORD 'boundary';"
sudo -u postgres psql -c "GRANT ALL PRIVILEGES ON DATABASE boundary TO boundary;"
sudo -u postgres psql -c "ALTER USER boundary CREATEDB;"

# Grant schema permissions (needed for PostgreSQL 15+)
sudo -u postgres psql -d boundary -c "GRANT CREATE ON SCHEMA public TO boundary;"
sudo -u postgres psql -d boundary -c "GRANT USAGE ON SCHEMA public TO boundary;"
sudo -u postgres psql -d boundary -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON TABLES TO boundary;"
sudo -u postgres psql -d boundary -c "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT ALL ON SEQUENCES TO boundary;"

# Alternative: Make boundary user owner of the public schema
sudo -u postgres psql -d boundary -c "ALTER SCHEMA public OWNER TO boundary;"

# Configure PostgreSQL to accept connections from VPC
sudo sed -i "s/#listen_addresses = 'localhost'/listen_addresses = '*'/" /var/lib/pgsql/data/postgresql.conf

# Add host-based authentication for your VPC CIDR
echo "host    boundary        boundary        172.31.0.0/16          md5" | sudo tee -a /var/lib/pgsql/data/pg_hba.conf

# Restart PostgreSQL to apply configuration
sudo systemctl restart postgresql

# Verify service is running
sudo systemctl status postgresql

echo "PostgreSQL setup complete - ready for Boundary database init"
