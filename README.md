# PostgreSQL Read Replica with Docker

A hands-on setup of PostgreSQL streaming replication using Docker. One container acts as the **leader** (primary), another as the **follower** (read replica). You can test both **async** and **sync** replication, watch replication lag in real time, and run PostgreSQL's built-in monitoring views.

The follower clones itself from the leader automatically on first boot using `pg_basebackup`, then streams changes live. No manual base backup needed.

---

## Requirements

- Docker and Docker Compose installed
- About 2 GB free disk space (the 5 million row test needs room)
- Ports 5432 and 5433 free on your machine

---

## Project structure

```
postgres-read-replica/
├── docker-compose.yml
├── leader-init.sh
└── follower-entrypoint.sh
```

---

## The files

### docker-compose.yml

```yaml
services:
  leader:
    image: postgres:18
    container_name: pg_leader
    environment:
      POSTGRES_USER: admin
      POSTGRES_PASSWORD: secret
      POSTGRES_DB: appdb
    ports:
      - "5432:5432"
    volumes:
      - leader_data:/var/lib/postgresql
      - ./leader-init.sh:/docker-entrypoint-initdb.d/leader-init.sh
    command: >
      postgres
      -c wal_level=replica
      -c max_wal_senders=10
      -c max_replication_slots=10
      -c listen_addresses=*
      -c shared_preload_libraries=pg_stat_statements
    networks:
      - pgnet

  follower:
    image: postgres:18
    container_name: pg_follower
    environment:
      PGPASSWORD: replicapass
    ports:
      - "5433:5432"
    volumes:
      - follower_data:/var/lib/postgresql
      - ./follower-entrypoint.sh:/follower-entrypoint.sh
    entrypoint: ["/bin/bash", "/follower-entrypoint.sh"]
    depends_on:
      - leader
    networks:
      - pgnet

volumes:
  leader_data:
  follower_data:

networks:
  pgnet:
```

### leader-init.sh

Runs once when the leader first starts. It creates the replication user and lets that user connect for replication.

```bash
#!/bin/bash
set -e

# Create the replication user
psql -v ON_ERROR_STOP=1 --username "$POSTGRES_USER" --dbname "$POSTGRES_DB" <<-EOSQL
    CREATE USER replicator WITH REPLICATION LOGIN PASSWORD 'replicapass';
EOSQL

# Allow the replicator user to connect for replication from any address
echo "host replication replicator all scram-sha-256" >> "$PGDATA/pg_hba.conf"
```

### follower-entrypoint.sh

Runs every time the follower starts. If its data folder is empty, it waits for the leader, clones from it with `pg_basebackup`, then hands off to the normal Postgres startup.

```bash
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
```

---

## Quick start

Start both containers:

```bash
docker compose up -d
```

Check they are both up:

```bash
docker ps
```

You should see `pg_leader` and `pg_follower` running.

> **Note:** `docker compose down` keeps your data. `docker compose down -v` wipes the volumes. If you wipe them, the follower re-clones from scratch on the next start, which is fine.

---

## Connecting

Open a psql shell on the leader:

```bash
docker exec -it pg_leader psql -U admin -d appdb
```

Open a psql shell on the follower:

```bash
docker exec -it pg_follower psql -U admin -d appdb
```

---

## Step 1: Confirm replication works

On the **leader**:

```sql
SELECT client_addr, state, sync_state FROM pg_stat_replication;
```

Expected: one row, `state = streaming`, `sync_state = async`.

Create a table and add a row on the **leader**:

```sql
CREATE TABLE users (id SERIAL PRIMARY KEY, name TEXT, email TEXT);
INSERT INTO users (name, email) VALUES ('test', 'test@example.com');
```

Check it copied to the **follower**:

```sql
SELECT * FROM users;
```

The row should be there.

---

## Step 2: Async replication and real lag

Watch lag live from the **leader** side. Run this loop in a terminal (PowerShell on Windows):

```powershell
while ($true) {
  docker exec pg_leader psql -U admin -d appdb -t -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS lag_bytes, replay_lag FROM pg_stat_replication;"
  Start-Sleep -Seconds 1
}
```

On Linux or Mac:

```bash
while true; do
  docker exec pg_leader psql -U admin -d appdb -t -c "SELECT pg_wal_lsn_diff(pg_current_wal_lsn(), replay_lsn) AS lag_bytes, replay_lag FROM pg_stat_replication;"
  sleep 1
done
```

In a **second terminal**, insert 5 million rows on the leader:

```bash
docker exec pg_leader psql -U admin -d appdb -c "INSERT INTO users (name, email) SELECT 'user' || i, 'user' || i || '@example.com' FROM generate_series(1, 5000000) AS i;"
```

Watch the first terminal. `lag_bytes` climbs as the follower falls behind, then drops back to 0 as it catches up. On a laptop the peak is around 127 MB and about 2 seconds. Over a real network the gap would be much larger.

---

## Step 3: Sync replication and the tradeoff

Switch to sync mode on the **leader**:

```sql
ALTER SYSTEM SET synchronous_standby_names = 'ANY 1 (*)';
SELECT pg_reload_conf();
```

Confirm it switched:

```sql
SELECT client_addr, state, sync_state FROM pg_stat_replication;
```

`sync_state` now reads `quorum`. The leader waits for the follower to confirm before committing.

Now the key test. Stop the follower in a separate terminal:

```bash
docker stop pg_follower
```

Try to insert on the **leader**:

```sql
INSERT INTO users (name, email) VALUES ('hangtest', 'hang@example.com');
```

The insert **hangs forever**. No replica means no confirmation. Press `Ctrl+C` to cancel. You will see:

```
WARNING:  canceling wait for synchronous replication due to user request
DETAIL:  The transaction has already committed locally, but might not have been replicated to the standby.
```

**The tradeoff:** sync keeps data safer, but if you lose your only replica, the leader stops taking writes.

Bring the follower back and switch to async when you are done:

```bash
docker start pg_follower
```

```sql
ALTER SYSTEM SET synchronous_standby_names = '';
SELECT pg_reload_conf();
```

---

## Step 4: The index test (1000x faster)

Run a query with no index on the **leader**:

```sql
EXPLAIN ANALYZE SELECT * FROM users WHERE email = 'user4999999@example.com';
```

You get a `Parallel Seq Scan` that reads all 5 million rows. Around 162 ms.

Add an index:

```sql
CREATE INDEX idx_users_email ON users (email);
```

Run the same query again:

```sql
EXPLAIN ANALYZE SELECT * FROM users WHERE email = 'user4999999@example.com';
```

Now it is an `Index Scan` touching 4 buffers. Around 0.13 ms. Over 1000 times faster from a single index.

---

## Step 5: Monitoring views

All on the **leader** unless noted.

**Replication status:**

```sql
SELECT * FROM pg_stat_replication;
```

**WAL receiver (run on the FOLLOWER):**

```sql
SELECT status, sender_host, slot_name, written_lsn, latest_end_lsn FROM pg_stat_wal_receiver;
```

**Replication slots:**

```sql
SELECT slot_name, slot_type, active, wal_status FROM pg_replication_slots;
```

**Database health (commits, rollbacks, cache hits):**

```sql
SELECT datname, numbackends, xact_commit, xact_rollback, blks_read, blks_hit, deadlocks
FROM pg_stat_database WHERE datname = 'appdb';
```

**Slowest queries (needs the extension, already preloaded in compose):**

```sql
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

SELECT query, calls, total_exec_time, mean_exec_time
FROM pg_stat_statements ORDER BY total_exec_time DESC LIMIT 5;
```

**Table activity (scans, bloat):**

```sql
SELECT relname, seq_scan, idx_scan, n_live_tup, n_dead_tup FROM pg_stat_user_tables;
```

**Table cache efficiency:**

```sql
SELECT relname, heap_blks_read, heap_blks_hit FROM pg_statio_user_tables;
```

**Index usage:**

```sql
SELECT indexrelname, idx_scan, idx_tup_read, idx_tup_fetch FROM pg_stat_user_indexes;
```

**Index cache efficiency:**

```sql
SELECT indexrelname, idx_blks_read, idx_blks_hit FROM pg_statio_user_indexes;
```

**Active connections:**

```sql
SELECT pid, usename, client_addr, state, query FROM pg_stat_activity;
```

Easy order to remember: **Replication → Connection → Query → Table/Index I/O → Maintenance**

---

## Cleanup

Stop the containers but keep the data:

```bash
docker compose down
```

Stop and wipe everything:

```bash
docker compose down -v
```

---

## Notes on the config

| Setting | Why it's there |
|---|---|
| `wal_level=replica` | Enables the write-ahead log detail needed for streaming |
| `max_wal_senders=10` | How many replicas can stream at once |
| `max_replication_slots=10` | Room for replication slots if you add them |
| `listen_addresses=*` | Lets the follower connect from another container |
| `shared_preload_libraries=pg_stat_statements` | Loads the query stats extension at startup |

The follower uses `pg_basebackup -R`, which writes the connection settings and standby signal for you. That is why it starts replicating with no extra config. It also means no named replication slot exists, so `pg_replication_slots` comes back empty. That is expected here.