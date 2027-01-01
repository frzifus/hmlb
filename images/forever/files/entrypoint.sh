#!/bin/sh
# ForeverCore (Karrz1 playerbots) container entrypoint.
#
# Roles (positional argument 1 is authoritative, ROLE env is a fallback):
#   worldserver | bnetserver | extract | extract-data
#
# Renders runtime configs from the shipped .dist files, copies an optional
# local override (/etc/forever/zz-9-local.conf) into the conf.d directory
# (TrinityCore reads *.conf.d/ after the main conf, so the override wins),
# waits for MySQL, and execs the server binary.
#
# Test hooks (not used in production):
#   FOREVER_SERVER_ROOT  - override /opt/forever/server for dry conf rendering
#   FOREVER_ETC          - override /etc/forever
#   FOREVER_RENDER_ONLY  - render configs and exit (no mysql wait, no exec)
set -eu

SERVER_ROOT=${FOREVER_SERVER_ROOT:-/opt/forever/server}
ETC=${FOREVER_ETC:-/etc/forever}

ROLE=${1:-${ROLE:-}}
if [ -n "$1" ]; then
    shift
fi
if [ -z "$ROLE" ]; then
    echo "entrypoint: no role given (positional arg or ROLE env)" >&2
    exit 64
fi

DB_HOST=${DB_HOST:-127.0.0.1}
DB_PORT=${DB_PORT:-3306}
DB_USER=${DB_USER:-forever}
DB_PASSWORD=${DB_PASSWORD:-}
REALM_ID=${REALM_ID:-70}
REALM_NAME=${REALM_NAME:-Forever}
PUBLIC_ADDRESS=${PUBLIC_ADDRESS:-127.0.0.1}
LOGIN_HOSTNAME=${LOGIN_HOSTNAME:-trinity.actual.battle.net}
# REST login URL host: must equal the TLS certificate name (LOGIN_HOSTNAME)
# or clients fail the form fetch with ERROR_HTTP_FAILED (14003).
REST_ADDRESS=${REST_ADDRESS:-$LOGIN_HOSTNAME}
# The build the realm lists for: the last "SET gamebuild=N" in sql/custom/auth
# (replicates repack/ClientBuild.ps1 Get-RealmBuild; 0.1.45 realm = 70707).
REALM_GAMEBUILD=${REALM_GAMEBUILD:-70707}
PAYLOAD_ROOT=${FOREVER_PAYLOAD_ROOT:-/opt/forever}

# Escape sed replacement metacharacters (&, backslash, delimiter).
sed_escape() {
    printf '%s' "$1" | sed -e 's/[\\&|]/\\&/g'
}

# set_kv <file> <key> <value-with-quotes-if-needed>
# TrinityCore conf format: "Key = value". Replaces the line if the key
# exists (commented or active), appends it otherwise. The value is escaped
# for the sed replacement (& would otherwise expand to the whole line).
set_kv() {
    _f=$1
    _k=$2
    _v=$(printf '%s' "$3" | sed -e 's/[\\&|]/\\&/g')
    if grep -Eq "^[[:space:]]*${_k}[[:space:]]*=" "$_f"; then
        sed -i -e "s|^[[:space:]]*${_k}[[:space:]]*=.*$|${_k} = ${_v}|" "$_f"
    else
        echo "entrypoint: warning: key ${_k} not found in $_f, appending" >&2
        printf '%s = %s\n' "${_k}" "${_v}" >> "$_f"
    fi
}

# db_info <dbname>: TrinityCore "host;port;user;password;database" string
# (raw; set_kv escapes sed metacharacters in the replacement).
db_info() {
    printf '"%s;%s;%s;%s;%s"' "$DB_HOST" "$DB_PORT" "$DB_USER" "$DB_PASSWORD" "$1"
}

# render_conf <dist> <out> <role>
render_conf() {
    _dist=$1
    _out=$2
    _role=$3
    cp "$_dist" "$_out"
    case "$_role" in
        worldserver)
            set_kv "$_out" LoginDatabaseInfo     "$(db_info auth)"
            set_kv "$_out" CharacterDatabaseInfo "$(db_info characters)"
            set_kv "$_out" WorldDatabaseInfo     "$(db_info world)"
            set_kv "$_out" HotfixDatabaseInfo    "$(db_info hotfixes)"
            # The realmlist row written/managed by bnetserver carries id REALM_ID;
            # worldserver must start with the same id or it aborts.
            set_kv "$_out" RealmID "$REALM_ID"
            # Extractor output (maps/dbc/vmaps/mmaps) lives in server/data.
            set_kv "$_out" DataDir '"data"'
            set_kv "$_out" LogsDir '"./logs"'
            # SourceDirectory + MySQLExecutable let the server apply sql/custom
            # and sql/updates itself at startup (Updates.EnableDatabases = 15
            # in the dist): the realm conversion to id 70 (gamebuild
            # 70707/71619) lives only in sql/custom/auth, which the shipped
            # dumps do not cover.
            set_kv "$_out" SourceDirectory "\"$PAYLOAD_ROOT\""
            set_kv "$_out" MySQLExecutable "\"$(command -v mysql 2>/dev/null || echo /usr/bin/mysql)\""
            # Clients the realm also accepts (Realm.AlsoAcceptBuilds): every
            # build in repack/client-builds.txt except the realm build — this
            # is how the 71619 client joins the 70707 realm (replicates
            # repack/ClientBuild.ps1 Sync-AlsoAcceptBuilds).
            if [ -f "$PAYLOAD_ROOT/repack/client-builds.txt" ]; then
                _also=$(grep -E '^[0-9]+$' "$PAYLOAD_ROOT/repack/client-builds.txt" \
                    | grep -v "^$REALM_GAMEBUILD\$" | paste -sd, -)
                set_kv "$_out" Realm.AlsoAcceptBuilds "\"$_also\""
            fi
            # worldserver applies its own database updates (all four DBs: bit
            # mask 1|2|4|8 = 15, the dist default) — see the bnetserver note.
            set_kv "$_out" Updates.EnableDatabases "15"
            ;;
        bnetserver)
            set_kv "$_out" LoginDatabaseInfo      "$(db_info auth)"
            set_kv "$_out" CertificatesFile       "\"$SERVER_ROOT/certs/forever.cert.pem\""
            set_kv "$_out" PrivateKeyFile         "\"$SERVER_ROOT/certs/forever.key.pem\""
            # The REST login URL is handed to the client over the 1119 TLS
            # session and is fetched with the client's TLS stack (schannel):
            # the name in the URL must match the certificate's CN/SAN, or the
            # client aborts with ERROR_HTTP_FAILED (14003). The 1119
            # certificate is pinned to LOGIN_HOSTNAME, so the REST URL must
            # use the same pinned name — the public realm address
            # (PUBLIC_ADDRESS, battlenet.klimlive.de) is only for the realm
            # row / game traffic, not for this fetch.
            set_kv "$_out" LoginREST.ExternalAddress "$REST_ADDRESS"
            set_kv "$_out" LoginREST.LocalAddress    "$REST_ADDRESS"
            set_kv "$_out" LogsDir '"./logs"'
            set_kv "$_out" SourceDirectory "\"$PAYLOAD_ROOT\""
            set_kv "$_out" MySQLExecutable "\"$(command -v mysql 2>/dev/null || echo /usr/bin/mysql)\""
            # Same list as worldserver: bnetserver filters the realm list by
            # client build as well.
            if [ -f "$PAYLOAD_ROOT/repack/client-builds.txt" ]; then
                _also=$(grep -E '^[0-9]+$' "$PAYLOAD_ROOT/repack/client-builds.txt" \
                    | grep -v "^$REALM_GAMEBUILD\$" | paste -sd, -)
                set_kv "$_out" Realm.AlsoAcceptBuilds "\"$_also\""
            fi
            # the release writes this on Linux only; the server falls back to
            # 10 anyway, keep it explicit like ClientBuild.ps1 does
            set_kv "$_out" Network.RequestsPerSecond "10"
            # Automatic database updates: the base auth schema in the dumps is
            # older than the server binary expects (battle_tag/authenticator_
            # secret columns ship in sql/updates/auth + sql/custom/auth) —
            # bit 1 = auth (login DB of bnetserver). Without this bnetserver
            # dies on first start: "Could not prepare statements of the
            # Login database".
            set_kv "$_out" Updates.EnableDatabases "1"
            ;;
    esac
}

# tc_mysql: the distro mysql client, run with the payload's bundled library
# path CLEARED. The bundled libstdc++.so.6 (gcc 13) needs GLIBCXX_3.4.32 which
# the distro mysql binary can't resolve — with LD_LIBRARY_PATH active every
# mysql call dies instantly with "GLIBCXX_3.4.32 not found" (silently, the
# way wait_mysql swallows stderr). The TrinityCore SERVER binaries need the
# bundled path; the mysql client needs it gone.
tc_mysql() {
    LD_LIBRARY_PATH="" MYSQL_PWD="$DB_PASSWORD" mysql "$@"
}

wait_mysql() {
    i=0
    while [ "$i" -lt 60 ]; do
        if tc_mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" -e 'SELECT 1' >/dev/null 2>&1; then
            echo "entrypoint: mysql at ${DB_HOST}:${DB_PORT} is up"
            return 0
        fi
        i=$((i + 1))
        sleep 2
    done
    echo "entrypoint: mysql at ${DB_HOST}:${DB_PORT} not reachable after 120s" >&2
    return 1
}

# bnetserver: keep the realmlist row current (name + address). The row is
# created by the db-init pipeline (converted to id 70); if it is missing
# (worldserver/bnetserver first boot race) wait for it, then update.
_check_row() {
    # 1 when the realm row already carries exactly the wanted name+address, else 0
    MYSQL_PWD="$DB_PASSWORD" tc_mysql -N -B -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" \
        -e "SELECT COUNT(*) FROM realmlist WHERE id=${REALM_ID} AND name='${_name}' AND address='${_addr}';" auth 2>/dev/null || echo 0
}

realmlist_update() {
    _name=$(sed_escape "$REALM_NAME")
    _addr=$(sed_escape "$PUBLIC_ADDRESS")
    i=0
    while [ "$i" -lt 60 ]; do
        # already correct? UPDATE would touch 0 rows then (ROW_COUNT()=0), so a
        # plain "did UPDATE affect anything" test would treat success as failure
        # and loop 300s before dying — check the row content first.
        if [ "$(_check_row)" = "1" ]; then
            echo "entrypoint: realmlist row ${REALM_ID} already correct (name=${REALM_NAME}, address=${PUBLIC_ADDRESS})"
            return 0
        fi
        _n=$(MYSQL_PWD="$DB_PASSWORD" tc_mysql -N -B -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" \
            -e "UPDATE realmlist SET name='${_name}', address='${_addr}' WHERE id=${REALM_ID}; SELECT ROW_COUNT();" auth 2>/dev/null || echo 0)
        if [ "${_n:-0}" != "0" ]; then
            echo "entrypoint: realmlist row ${REALM_ID} updated (name=${REALM_NAME}, address=${PUBLIC_ADDRESS})"
            return 0
        fi
        i=$((i + 1))
        sleep 5
    done
    # Fallback: seed the row ourselves if neither the id nor the name exists
    # yet (realm 70 conversion ships in sql/custom/auth, which the server's
    # startup auto-updates apply; gamebuild follows the release's auth SQL).
    MYSQL_PWD="$DB_PASSWORD" tc_mysql -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" auth <<EOF 2>/dev/null || true
INSERT INTO realmlist (id, name, address, localAddress, port, icon, flag, gamebuild, Region, Battlegroup)
SELECT ${REALM_ID}, '${_name}', '${_addr}', '127.0.0.1', 8085, 0, 0, ${REALM_GAMEBUILD}, ${REALM_ID}, 1
WHERE NOT EXISTS (SELECT 1 FROM realmlist WHERE id = ${REALM_ID} OR name = '${_name}');
EOF
    _n=$(MYSQL_PWD="$DB_PASSWORD" tc_mysql -N -B -h "$DB_HOST" -P "$DB_PORT" -u "$DB_USER" \
        -e "UPDATE realmlist SET name='${_name}', address='${_addr}' WHERE id=${REALM_ID}; SELECT ROW_COUNT();" auth 2>/dev/null || echo 0)
    if [ "${_n:-0}" != "0" ]; then
        echo "entrypoint: realmlist row ${REALM_ID} seeded and updated"
        return 0
    fi
    # the INSERT may have written exactly the wanted values: check content instead
    if [ "$(_check_row)" = "1" ]; then
        echo "entrypoint: realmlist row ${REALM_ID} seeded (values already correct)"
        return 0
    fi
    echo "entrypoint: could not write realmlist row ${REALM_ID} after 300s" >&2
    return 1
}

case "$ROLE" in
    worldserver)
        render_conf "$SERVER_ROOT/worldserver.conf.dist" "$SERVER_ROOT/worldserver.conf" worldserver
        if [ -f "$ETC/zz-9-local.conf" ]; then
            mkdir -p "$SERVER_ROOT/worldserver.conf.d"
            cp "$ETC/zz-9-local.conf" "$SERVER_ROOT/worldserver.conf.d/zz-9-local.conf"
            echo "entrypoint: zz-9-local.conf installed into worldserver.conf.d"
        fi
        if [ "${FOREVER_RENDER_ONLY:-0}" != "1" ]; then
            if [ -n "${DB_HOST+x}" ]; then
                wait_mysql
            fi
            exec "$SERVER_ROOT/worldserver" -c "$SERVER_ROOT/worldserver.conf" \
                --config-dir "$SERVER_ROOT/worldserver.conf.d" "$@"
        fi
        echo "entrypoint: RENDER_ONLY worldserver.conf written"
        ;;
    bnetserver)
        render_conf "$SERVER_ROOT/bnetserver.conf.dist" "$SERVER_ROOT/bnetserver.conf" bnetserver
        # REST login debugging (default level 3 = info hides the login SQL details)
        if [ "${BNET_DEBUG:-0}" = "1" ] || [ "${BNET_DEBUG:-0}" = "4" ]; then
            sed -i 's/^Logger.root=3,/Logger.root=4,/; s/^Logger.server.http=3,/Logger.server.http=4,/; s/^Logger.server.http.login=3,/Logger.server.http.login=4,/; s/^Logger.server.http.session.login=3,/Logger.server.http.session.login=4,/; s/^Logger.server.http.dispatcher.login=3,/Logger.server.http.dispatcher.login=4,/' \
                "$SERVER_ROOT/bnetserver.conf"
            echo "entrypoint: bnet debug logging enabled (BNET_DEBUG)"
        fi
        if [ "${FOREVER_RENDER_ONLY:-0}" != "1" ]; then
            if [ -n "${DB_HOST+x}" ]; then
                wait_mysql
                realmlist_update
            fi
            exec "$SERVER_ROOT/bnetserver" -c "$SERVER_ROOT/bnetserver.conf" "$@"
        fi
        echo "entrypoint: RENDER_ONLY bnetserver.conf written"
        ;;
    extract)
        if [ "${FOREVER_RENDER_ONLY:-0}" != "1" ]; then
            # Run the SQL import pipeline (marker/idempotency handled inside).
            sh /usr/local/bin/db-init.sh
            exit $?
        fi
        ;;
    extract-data)
        # Extractor pipeline against the player-provided client (job env):
        # mapextractor -> vmap4extractor -> vmap4assembler -> mmaps_generator,
        # with stage markers + resume handled by the shipped PowerShell script.
        # EXTRACT_LOCALE must match the client's language (column 10 of
        # .build.info, e.g. "deDE text"); a mismatch makes mapextractor fail
        # with "No locales detected". Defaults to enUS.
        CLIENT_PATH=${CLIENT_PATH:?CLIENT_PATH required}
        DATA_PATH=${DATA_PATH:?DATA_PATH required}
        TOOLS_PATH=${TOOLS_PATH:?TOOLS_PATH required}
        exec pwsh -NoProfile -NonInteractive -File /opt/forever/repack/extract_client_data.ps1 \
            -ClientPath "$CLIENT_PATH" -OutputPath "$DATA_PATH" -ToolsPath "$TOOLS_PATH" \
            -Locale "${EXTRACT_LOCALE:-enUS}" \
            -Resume -Threads "${FOREVER_EXTRACT_THREADS:-0}" "$@"
        ;;
    *)
        exec "$@"
        ;;
esac
