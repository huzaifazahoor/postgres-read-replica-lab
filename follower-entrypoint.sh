#!/bin/bash
set -e

PGDATA="/var/lib/postgresql/18/docker"

# If the data directory is empty, clone from the leader.
# Run the clone as the postgres user so file ownership is correct.
if [ -z "$(ls -A "$PGDATA" 2>/dev/null)" ]; then
    echo ">>> Follower data empty. Waiting for leader to be ready..."
    until pg_isready -h leader -p 5432 -U replicator; do
        echo ">>> Leader not ready yet, retrying in 2s..."
        sleep 2
    done

    echo ">>> Leader is ready. Cloning with pg_basebackup..."
    # gosu drops from root to the postgres user for this command
    gosu postgres pg_basebackup -h leader -p 5432 -U replicator \
        -D "$PGDATA" -Fp -Xs -P -R
    echo ">>> Clone complete."
fi

echo ">>> Handing off to the standard postgres entrypoint..."
exec docker-entrypoint.sh postgres