#!/bin/sh
set -eu

STATE_DIR=/var/lib/oscar
CONFIG_FILE="${STATE_DIR}/config.json"
DEFAULT_CONFIG=/opt/oscar/config.json
ADMIN_PASSWORD_FILE="${INITIAL_ADMIN_PASSWORD_FILE:-/run/secrets/oscar_admin_password}"
DB_PASSWORD_FILE="${OSCAR_DB_PASSWORD_FILE:-/run/secrets/oscar_db_password}"
NATIVE_TMP_DIR=/run/oscar-native
READY_FILE=/tmp/oscar-ready
readonly NATIVE_TMP_DIR
readonly READY_FILE

umask 077

# OpenJDK appends _JAVA_OPTIONS after command-line options. Reject it so an
# ambient environment override cannot undo the managed temp-path separation.
if [ -n "${_JAVA_OPTIONS:-}" ]; then
    echo "ERROR: _JAVA_OPTIONS is not supported; use OSCAR_JAVA_OPTS" >&2
    exit 1
fi

is_tmpfs_mount() {
    awk -v target="$1" '
        $5 == target {
            for (field = 7; field <= NF; field++) {
                if ($field == "-" && $(field + 1) == "tmpfs") found = 1
            }
        }
        END { exit found ? 0 : 1 }
    ' /proc/self/mountinfo
}

mount_has_option() {
    awk -v target="$1" -v required="$2" '
        $5 == target {
            count = split($6, options, ",")
            for (option = 1; option <= count; option++) {
                if (options[option] == required) found = 1
            }
        }
        END { exit found ? 0 : 1 }
    ' /proc/self/mountinfo
}

if ! is_tmpfs_mount /tmp \
    || ! mount_has_option /tmp rw \
    || ! mount_has_option /tmp noexec \
    || ! mount_has_option /tmp nosuid \
    || ! mount_has_option /tmp nodev; then
    echo "ERROR: /tmp must be a dedicated rw,noexec,nosuid,nodev tmpfs" >&2
    exit 1
fi

# Docker can restart the JVM in the same container. Remove any marker left by
# an ungraceful prior process before the HTTP server has a chance to accept
# traffic; the OSCAR service republishes it only after every top-level
# auto-start module is started and its nested members complete their startup
# attempt, including devices that explicitly settle offline.
if ! rm -f -- "${READY_FILE}" "${READY_FILE}.tmp"; then
    echo "ERROR: cannot clear the OSCAR application-readiness marker" >&2
    exit 1
fi
if ! is_tmpfs_mount "${NATIVE_TMP_DIR}" \
    || ! mount_has_option "${NATIVE_TMP_DIR}" rw \
    || ! mount_has_option "${NATIVE_TMP_DIR}" nosuid \
    || ! mount_has_option "${NATIVE_TMP_DIR}" nodev; then
    echo "ERROR: ${NATIVE_TMP_DIR} must be a dedicated rw,nosuid,nodev tmpfs for JVM native libraries" >&2
    exit 1
fi

expected_native_tmp_metadata="$(id -u):$(id -g):700"
actual_native_tmp_metadata="$(stat -c '%u:%g:%a' "${NATIVE_TMP_DIR}")"
if [ "${actual_native_tmp_metadata}" != "${expected_native_tmp_metadata}" ]; then
    echo "ERROR: ${NATIVE_TMP_DIR} must be owned by the OSCAR runtime user with mode 0700" >&2
    exit 1
fi

# A directory can have search permission while its mount still forbids native
# code mappings. Execute a private disposable probe so a bad Compose override
# fails at startup instead of hours later in the archive worker.
native_exec_probe="${NATIVE_TMP_DIR}/.exec-probe.$$"
if ! cp /bin/true "${native_exec_probe}" \
    || ! chmod 0500 "${native_exec_probe}" \
    || ! "${native_exec_probe}"; then
    rm -f -- "${native_exec_probe}"
    echo "ERROR: ${NATIVE_TMP_DIR} must permit execution for JVM native libraries" >&2
    exit 1
fi
if ! rm -f -- "${native_exec_probe}"; then
    echo "ERROR: cannot remove the JVM native-directory startup probe" >&2
    exit 1
fi

for directory in db files logs hivemq-config hivemq-data .moduledata; do
    mkdir -p "${STATE_DIR}/${directory}"
done

for path in lib web rules models documentation trusted_certificates config logback.xml; do
    if [ -e "/opt/oscar/${path}" ] && [ ! -e "${STATE_DIR}/${path}" ]; then
        ln -s "/opt/oscar/${path}" "${STATE_DIR}/${path}"
    elif [ -L "${STATE_DIR}/${path}" ] && [ ! -e "/opt/oscar/${path}" ]; then
        rm -f "${STATE_DIR}/${path}"
    fi
done

if [ ! -f "${CONFIG_FILE}" ]; then
    if [ ! -s "${ADMIN_PASSWORD_FILE}" ]; then
        echo "ERROR: initial OSCAR administrator password secret is missing or empty" >&2
        exit 1
    fi
    if grep -q '^# CONSUMED_AT_INIT' "${ADMIN_PASSWORD_FILE}"; then
        echo "ERROR: secrets/oscar-admin-password.txt was already consumed by a prior init; write a fresh initial password before initializing an empty state volume" >&2
        exit 1
    fi
    if [ ! -s "${DB_PASSWORD_FILE}" ]; then
        echo "ERROR: OSCAR database password secret is missing or empty" >&2
        exit 1
    fi

    cp "${DEFAULT_CONFIG}" "${CONFIG_FILE}"
    chmod 0600 "${CONFIG_FILE}"
    sed -i \
        -e 's|"url": "localhost:5432"|"url": "postgres:5432"|' \
        -e 's|"passwordFile": ""|"passwordFile": "/run/secrets/oscar_db_password"|' \
        "${CONFIG_FILE}"

    if grep -q '^# PBKDF2_PREENCODED:' "${ADMIN_PASSWORD_FILE}"; then
        encoded_password="$(sed -n 's/^# PBKDF2_PREENCODED://p' "${ADMIN_PASSWORD_FILE}" | head -n 1)"
    else
        encoded_password="$(java -classpath '/opt/oscar/lib/*' com.botts.impl.security.PBKDF2CredentialProvider < "${ADMIN_PASSWORD_FILE}" | tail -n 1)"
    fi
    if [ -z "${encoded_password}" ]; then
        echo "ERROR: failed to encode the initial OSCAR administrator password" >&2
        exit 1
    fi
    escaped_password="$(printf '%s' "${encoded_password}" | sed 's/[&|\\]/\\&/g')"
    sed -i "s|__INITIAL_ADMIN_PASSWORD__|${escaped_password}|" "${CONFIG_FILE}"
fi

if [ "${OSCAR_SANDBOX_MODE:-false}" = "true" ]; then
    chmod 0600 "${CONFIG_FILE}" || true
    if [ -f "${STATE_DIR}/.moduledata/sandbox-auth-seed.json" ]; then
        java -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -Xms16m -Xmx64m \
            -classpath '/opt/oscar/lib/*' \
            com.botts.impl.service.oscar.sandbox.SandboxAuthConfigSeeder \
            apply "${STATE_DIR}/.moduledata/sandbox-auth-seed.json" "${CONFIG_FILE}"
        rm -f -- "${STATE_DIR}/.moduledata/sandbox-auth-seed.json"
    fi
    if [ "${OSCAR_ACADEMY_MODE:-false}" = "true" ] && [ -s /run/secrets/academy_tunnel_secret ]; then
        java -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -Xms16m -Xmx64m \
            -classpath '/opt/oscar/lib/*' \
            com.botts.impl.service.oscar.sandbox.SandboxAuthConfigSeeder \
            configure-academy "${CONFIG_FILE}" /run/secrets/academy_tunnel_secret "${OSCAR_ACADEMY_TRAINEE_ROLE:-admin}"
    fi
    awk '
        /"objClass": "org.sensorhub.impl.datastore.postgis.archive.TieredArchiveConfig"/ { in_archive = 1 }
        in_archive && /"enabled": true/ { sub(/"enabled": true/, "\"enabled\": false"); in_archive = 0 }
        /"deploymentName": "OSCAR / && !/\(Training Sandbox\)/ {
            if (sub(/",[ \t]*$/, " (Training Sandbox)\",") == 0) {
                sub(/"[ \t]*$/, " (Training Sandbox)\"")
            }
        }
        { print }
    ' "${CONFIG_FILE}" > "${CONFIG_FILE}.sandbox" && mv "${CONFIG_FILE}.sandbox" "${CONFIG_FILE}"
fi

# The image copy is deliberately read-only. Combined with the restrictive
# umask, a plain cp seeds the state volume as 0400 even though this runtime
# configuration is expected to be writable by its owner. Normalize new files
# and repair existing affected volumes without granting group/world access.
if ! chmod 0600 "${CONFIG_FILE}"; then
    echo "ERROR: OSCAR configuration is not writable by the runtime user" >&2
    exit 1
fi

# Strip retired Vaadin 8 AdminUIConfig entries from upgraded or restored pre-4.5
# config.json files before SensorHub loads module classes (idempotent, preserves
# deploymentName on OSCARServiceConfig, writes a 0600 backup before mutating).
if [ -f "${CONFIG_FILE}" ] && grep -q 'AdminUI' "${CONFIG_FILE}" 2>/dev/null; then
    java -XX:TieredStopAtLevel=1 -XX:+UseSerialGC -Xms16m -Xmx64m \
        -classpath '/opt/oscar/lib/*' \
        com.botts.impl.service.oscar.admin.LegacyAdminConfigMigrator \
        "${CONFIG_FILE}"
fi

# Enforce owner-only permissions on rotated config.json backups, temporary files,
# and identity metadata so secrets stored in config.json.bak* are never group- or
# world-readable across upgrades or restores (defense-in-depth alongside umask 077).
chmod 0700 "${STATE_DIR}/.moduledata" 2>/dev/null || true
for sensitive_file in \
    "${STATE_DIR}"/config.json.bak* \
    "${STATE_DIR}"/config.json.tmp* \
    "${STATE_DIR}/.moduledata"/oscar-identity.json*; do
    if [ -f "${sensitive_file}" ] && [ ! -L "${sensitive_file}" ]; then
        if ! chmod 0600 "${sensitive_file}"; then
            echo "ERROR: could not restrict permissions on ${sensitive_file}" >&2
            exit 1
        fi
    fi
done

if grep -q '__INITIAL_ADMIN_PASSWORD__' "${CONFIG_FILE}"; then
    echo "ERROR: OSCAR configuration still contains an unset administrator password" >&2
    exit 1
fi

# JAVA_OPTS is intentionally word-split so administrators can provide normal JVM options.
# The managed temporary-directory settings follow JAVA_OPTS so native extraction
# cannot be redirected to /tmp and user-controlled data cannot enter the executable mount.
# shellcheck disable=SC2086
exec java ${JAVA_OPTS:-} \
    --enable-native-access=ALL-UNNAMED \
    -Duser.timezone="${TZ:-UTC}" \
    -Djava.io.tmpdir="${NATIVE_TMP_DIR}" \
    -Dorg.bytedeco.javacpp.cachedir="${NATIVE_TMP_DIR}/javacpp" \
    -Doscar.data.tmpdir=/tmp \
    -DOSCAR_LOG_DIR="${STATE_DIR}/logs" \
    -Dlogback.configurationFile=/opt/oscar/logback.xml \
    -cp '/opt/oscar/lib/*' \
    -Djava.system.class.loader=org.sensorhub.utils.NativeClassLoader \
    -Djava.library.path=/opt/oscar/nativelibs \
    org.sensorhub.impl.SensorHub "${CONFIG_FILE}" "${STATE_DIR}/db"
