#!/bin/sh
# db-init.sh: one-shot SQL import for the ForeverCore payload (mysql 8.0).
#
# Runs as an INIT CONTAINER on the worldserver StatefulSet. It receives the
# worldserver data PVC mounted at /data. Idempotency on pod restarts: after
# all imports succeed a marker file /data/.db-import-complete is written; at
# startup, when the marker exists, this script exits 0 immediately and without
# any mysql connection (the worldserver later mounts the SAME volume at
# /opt/forever/server/data, so the marker travels with the server's data
# volume — restarts are instant).
# When /data is missing or not writable (standalone Job / Job re-runs), the
# run falls back to checking the mysql database state instead of the marker.
#
# Env: DB_HOST, DB_PORT, DB_USER, DB_PASSWORD, MYSQL_ROOT_PASSWORD
# (root is used only for CREATE DATABASE/USER, GRANT and FLUSH PRIVILEGES).
set -eu

SQL_ROOT=${FOREVER_SQL_ROOT:-/opt/forever/sql}
DB_HOST=${DB_HOST:-mysql}
DB_PORT=${DB_PORT:-3306}
DB_USER=${DB_USER:-forever}
DB_PASSWORD=${DB_PASSWORD:-}
MYSQL_ROOT_PASSWORD=${MYSQL_ROOT_PASSWORD:-}
REALM_ID=${REALM_ID:-70}
REALM_NAME=${REALM_NAME:-Forever}
PUBLIC_ADDRESS=${PUBLIC_ADDRESS:-127.0.0.1}
# the build the realm lists for (sql/custom/auth sets realmlist.gamebuild; 0.1.45 = 70707)
REALM_GAMEBUILD=${REALM_GAMEBUILD:-70707}

MARKER=${DB_INIT_MARKER:-/data/.db-import-complete}

if [ -f "$MARKER" ]; then
    echo "db-init: marker present, nothing to do"
    exit 0
fi

root_client() {
    # distro mysql client with the payload library path cleared — the bundled
    # libstdc++.so.6 (gcc 13) breaks the client with "GLIBCXX_3.4.32 not found"
    LD_LIBRARY_PATH="" MYSQL_PWD="$MYSQL_ROOT_PASSWORD" mysql -h "$DB_HOST" -P "$DB_PORT" -u root "$@"
}

user_client() {
    LD_LIBRARY_PATH="" MYSQL_PWD="$DB_PASSWORD" mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" "$@"
}

# wait for mysqld: 60 tries x 2 s
i=0
while [ "$i" -lt 60 ]; do
    if root_client -e 'SELECT 1' >/dev/null 2>&1 || user_client -e 'SELECT 1' >/dev/null 2>&1; then
        break
    fi
    i=$((i + 1))
    sleep 2
done
if [ "$i" -ge 60 ]; then
    echo "db-init: mysql at ${DB_HOST}:${DB_PORT} not reachable after 120s" >&2
    exit 1
fi

echo "db-init: mysql available; checking import state"

# already imported? all five databases carry real content (the fully imported
# state is 53+ tables in auth, 300+ in world ... — a schema-only import has
# none/the single stub table): non-empty everywhere = the pipeline finished
if [ "$(user_client -N -B -e "
    SELECT CASE WHEN (
        (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='auth' AND table_name NOT LIKE 'vue_%') > 1 AND
        (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='characters') > 1 AND
        (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='world') > 100 AND
        (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='hotfixes') > 100 AND
        (SELECT COUNT(*) FROM information_schema.tables WHERE table_schema='playerbot') > 10)
    THEN 1 ELSE 0 END" 2>/dev/null)" = "1" ]; then
    # marker written even on a Job re-run, so later pod restarts take the fast path
    if touch "$MARKER" 2>/dev/null; then
        echo "db-init: databases already present, marker written; nothing to do"
    else
        echo "db-init: databases already present; nothing to do (no marker, /data not writable)"
    fi
    exit 0
fi

import() {
    # import <file> <database> <description>
    _file=$1
    _db=$2
    _desc=$3
    echo "db-init: importing ${_desc} into ${_db} ..."
    # The dumps create their views with DEFINER=`trinity`@`localhost` (and similar);
    # as a normal (non-SUPER) user the import aborts with error 1227 unless the
    # DEFINER clause is dropped — the view then belongs to the importing account.
    # Same treatment the forever_docker Dockerfile applies to its TDB dumps.
    sed -E 's#/\*!50013 DEFINER=`[^`]*`@`[^`]*` SQL SECURITY DEFINER \*/##g; s#DEFINER=`[^`]*`@`[^`]*`##g' \
        "$_file" | user_client --database="$_db"
    echo "db-init: ${_desc} done"
}

# 1. Schemas + grants. With MySQL 8 grants do not create accounts, so the
#    user is created first (idempotent via IF NOT EXISTS).
#    SET_USER_ID on *.*: the world/hotfixes dumps create views with explicit
#    DEFINER=`trinity`@`localhost` — importing as trinity@% aborts with
#    error 1227 unless the importer holds SET_USER_ID/SUPER (verified live).
root_client -e "CREATE USER IF NOT EXISTS '${DB_USER}'@'%' IDENTIFIED BY '${DB_PASSWORD}'"
root_client -e "GRANT SET_USER_ID ON *.* TO '${DB_USER}'@'%'"
for db in auth characters world hotfixes playerbot; do
    root_client -e "CREATE DATABASE IF NOT EXISTS \`${db}\` CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
    root_client -e "GRANT ALL ON \`${db}\`.* TO '${DB_USER}'@'%'; FLUSH PRIVILEGES"
done

# 2. Import order (the dumps own the schema names; step 1 only guarantees
#    the empty databases):
#    1) auth schema (base, empty)
#    2) characters schema (base, empty)
#    3) world dump (645 MB full world DB for build 71619)
#    4) hotfixes dump (346 MB)
#    5) playerbot_shared schema (the dump itself runs
#       CREATE DATABASE IF NOT EXISTS playerbot + USE playerbot, verified
#       in the payload; the guard in step 1 makes it a no-op if reached twice)
#    6) playerbot_shared data
import "${SQL_ROOT}/base/auth_database.sql"                        auth        "auth schema"
import "${SQL_ROOT}/base/characters_database.sql"                  characters  "characters schema"
import "${SQL_ROOT}/world.sql"                                     world       "world DB (build 71619)"
import "${SQL_ROOT}/hotfixes.sql"                                  hotfixes    "hotfixes DB"
import "${SQL_ROOT}/playerbot_shared/playerbot_shared_schema.sql"  playerbot   "playerbot shared schema"
import "${SQL_ROOT}/playerbot_shared/playerbot_shared_data.sql"    playerbot   "playerbot shared data"

# 3. Realm row: the base dump seeds realm id 1 'Trinity' only; the release's
#    realm conversion (sql/custom/auth/2026_09_28, applied later by the
#    server's startup auto-updates) renames it to id 70. Do it now so bnetserver's
#    realmlist_update() in the entrypoint and the first client login find the row.
#    IGNORE: id collisions / stale ruleset realms stay harmless.
user_client auth -e "
    UPDATE IGNORE realmlist SET id=${REALM_ID}, Region=${REALM_ID}, Battlegroup=1 WHERE id <> ${REALM_ID} AND name NOT IN ('Forever PvP','Forever RP','Forever Hardcore');
    UPDATE realmlist
        SET name='${REALM_NAME}', address='${PUBLIC_ADDRESS}',
            localAddress='127.0.0.1', port=8085, gamebuild=${REALM_GAMEBUILD}
        WHERE id=${REALM_ID};
" || true

# 4. Final grant on playerbot + flush (the brief's explicit step; a repeat of
#    step 1's grant so a changed DB_USER after a re-run is picked up too).
root_client -e "GRANT ALL ON \`playerbot\`.* TO '${DB_USER}'@'%'; FLUSH PRIVILEGES"

# 5. Marker on the data volume: only reached when every import succeeded (set -e).
if touch "$MARKER" 2>/dev/null; then
    echo "db-init: marker written to $MARKER"
else
    echo "db-init: /data not writable, no marker (Job re-runs take the database-state check)"
fi

echo "DB-INIT-COMPLETE"
