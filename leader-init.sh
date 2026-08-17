#!/bin/bash
set -e

# Create the replication user
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER replicator WITH REPLICATION LOGIN PASSWORD 'replicapass';
EOSQL

# Allow the replicator user to connect for replication from any address
echo "host replication replicator all scram-sha-256" >> "$PGDATA/pg_hba.conf"
