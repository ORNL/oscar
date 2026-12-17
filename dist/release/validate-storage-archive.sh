#!/bin/sh
set -eu

# Validate a tar.gz payload before a privileged restore or confirmation bridge
# consumes it. Listing/validation is separate from extraction unless an explicit
# allowlist and private extract directory are supplied for single-pass validated
# extraction via /usr/local/bin/oscar-tar-validate.
validate_storage_archive() (
    label=$1
    archive=$2
    expected_sha=${3:-}
    extract_allowlist=${4:-}
    extract_dir=${5:-}
    scratch_root=${TMPDIR:-/tmp}
    work=
    work_created=false
    tv_pid=
    sha_pid=
    cleanup_validation_scratch() {
        if [ -n "$tv_pid" ]; then
            kill "$tv_pid" >/dev/null 2>&1 || true
            wait "$tv_pid" >/dev/null 2>&1 || true
            tv_pid=
        fi
        if [ -n "$sha_pid" ]; then
            kill "$sha_pid" >/dev/null 2>&1 || true
            wait "$sha_pid" >/dev/null 2>&1 || true
            sha_pid=
        fi
        if [ "$work_created" = true ]; then
            case "$work" in
                "$scratch_root"/oscar-tar-validation.*)
                    [ ! -L "$work" ] && [ -d "$work" ] && rm -rf -- "$work"
                    ;;
            esac
        fi
    }
    work=$(mktemp -d "$scratch_root/oscar-tar-validation.XXXXXX") || {
        echo "$label archive validator cannot create its private scratch directory: $scratch_root" >&2
        return 1
    }
    work_created=true
    names=$work/names
    sorted_names=$work/names.sorted
    sorted_expected=$work/expected.sorted
    expected=$work/expected
    types=$work/types
    records=$work/records
    tar_fifo=$work/tar.fifo
    hash_fifo=$work/hash.fifo
    gz_status=$work/gz.status
    tee_status=$work/tee.status
    tf_status=$work/tf.status
    tv_status=$work/tv.status
    val_status=$work/val.status
    sha_status=$work/sha.status
    actual_sha_file=$work/actual.sha256
    trap cleanup_validation_scratch EXIT
    trap 'exit 1' HUP INT TERM

    [ -f "$archive" ] || {
        echo "$label archive is missing or is not a regular file: $archive" >&2
        return 1
    }
    if [ -n "$expected_sha" ]; then
        case "$expected_sha" in
            *[!0-9a-f]*)
                echo "$label archive expected SHA-256 is malformed" >&2
                return 1
                ;;
        esac
        if [ "${#expected_sha}" -ne 64 ]; then
            echo "$label archive expected SHA-256 is malformed" >&2
            return 1
        fi
    fi
    if [ -n "$extract_allowlist" ] || [ -n "$extract_dir" ]; then
        [ -n "$extract_allowlist" ] && [ -n "$extract_dir" ] || {
            echo "$label archive allowlisted extraction requires both --extract-allowlist and --extract-dir" >&2
            return 1
        }
    fi

    decompress_archive() {
        if command -v pigz >/dev/null 2>&1; then
            pigz -dc "$archive"
        else
            gzip -dc "$archive"
        fi
    }

    decompress_stream() {
        if command -v pigz >/dev/null 2>&1; then
            pigz -dc
        else
            gzip -dc
        fi
    }

    hash_stdin_to_file() {
        if command -v sha256sum >/dev/null 2>&1; then
            sha256sum | awk '{print $1}' >"$actual_sha_file"
        else
            shasum --algorithm 256 | awk '{print $1}' >"$actual_sha_file"
        fi
    }

    # Fast single-pass streaming C header validator built into the OSCAR image:
    # zero FIFO fan-out of uncompressed multi-tens-of-GiB tar streams, zero
    # multi-million-line tmpfs listings, optional pre-decompression tee SHA-256
    # verification, and optional allowlisted extraction in the same disk read.
    if [ -x /usr/local/bin/oscar-tar-validate ]; then
        if [ -n "$expected_sha" ]; then
            mkfifo "$hash_fifo" || return 1
            (
                if hash_stdin_to_file <"$hash_fifo"; then
                    echo 0 >"$sha_status"
                else
                    echo "$?" >"$sha_status"
                    cat <"$hash_fifo" >/dev/null 2>&1 || true
                fi
            ) &
            sha_pid=$!
            (
                if tee "$hash_fifo" <"$archive"; then
                    echo 0 >"$tee_status"
                else
                    echo "$?" >"$tee_status"
                fi
            ) | (
                if decompress_stream; then
                    echo 0 >"$gz_status"
                else
                    echo "$?" >"$gz_status"
                fi
            ) | (
                if [ -n "$extract_allowlist" ]; then
                    if /usr/local/bin/oscar-tar-validate "$label" --extract-allowlist "$extract_allowlist" --extract-dir "$extract_dir"; then
                        echo 0 >"$val_status"
                    else
                        echo "$?" >"$val_status"
                    fi
                else
                    if /usr/local/bin/oscar-tar-validate "$label"; then
                        echo 0 >"$val_status"
                    else
                        echo "$?" >"$val_status"
                    fi
                fi
                cat >/dev/null 2>&1 || true
            )
            sha_wait=0
            wait "$sha_pid" || sha_wait=$?
            sha_pid=
            [ "$sha_wait" -eq 0 ] || return 1
            [ -f "$tee_status" ] && [ "$(cat "$tee_status")" = 0 ] || return 1
            [ -f "$sha_status" ] && [ "$(cat "$sha_status")" = 0 ] || return 1
            [ -f "$gz_status" ] && [ "$(cat "$gz_status")" = 0 ] || return 1
            [ -f "$val_status" ] && [ "$(cat "$val_status")" = 0 ] || return 1
            actual_sha=$(cat "$actual_sha_file" 2>/dev/null || true)
            if [ "$actual_sha" != "$expected_sha" ]; then
                echo "$label archive SHA-256 checksum mismatch" >&2
                return 1
            fi
        else
            (
                if decompress_archive; then
                    echo 0 >"$gz_status"
                else
                    echo "$?" >"$gz_status"
                fi
            ) | (
                if [ -n "$extract_allowlist" ]; then
                    if /usr/local/bin/oscar-tar-validate "$label" --extract-allowlist "$extract_allowlist" --extract-dir "$extract_dir"; then
                        echo 0 >"$val_status"
                    else
                        echo "$?" >"$val_status"
                    fi
                else
                    if /usr/local/bin/oscar-tar-validate "$label"; then
                        echo 0 >"$val_status"
                    else
                        echo "$?" >"$val_status"
                    fi
                fi
                cat >/dev/null 2>&1 || true
            )
            [ -f "$gz_status" ] && [ "$(cat "$gz_status")" = 0 ] || return 1
            [ -f "$val_status" ] && [ "$(cat "$val_status")" = 0 ] || return 1
        fi
        cleanup_validation_scratch
        work_created=false
        trap - EXIT HUP INT TERM
        return 0
    fi

    if [ -n "$extract_allowlist" ]; then
        echo "$label archive allowlisted single-pass extraction requires /usr/local/bin/oscar-tar-validate" >&2
        return 1
    fi

    # POSIX shell fallback when invoked standalone outside the OSCAR container.
    # Decompress the archive once (preferring pigz when installed, with gzip
    # fallback) and fan the uncompressed tar stream out concurrently to
    # tar -tf (member names) and tar -tvf | cut -c1 (member types) via a
    # private FIFO inside $work. When --expected-sha256 is set, tee before
    # decompression so compressed bytes are still read only once from disk.
    mkfifo "$tar_fifo" || return 1
    (
        if tar -tvf -; then
            echo 0 >"$tv_status"
        else
            echo "$?" >"$tv_status"
        fi
        cat >/dev/null 2>&1 || true
    ) <"$tar_fifo" | cut -c1 >"$types" &
    tv_pid=$!

    if [ -n "$expected_sha" ]; then
        hash_tee_status=$work/hash-tee.status
        mkfifo "$hash_fifo" || return 1
        (
            if hash_stdin_to_file <"$hash_fifo"; then
                echo 0 >"$sha_status"
            else
                echo "$?" >"$sha_status"
                cat <"$hash_fifo" >/dev/null 2>&1 || true
            fi
        ) &
        sha_pid=$!
        (
            if tee "$hash_fifo" <"$archive"; then
                echo 0 >"$hash_tee_status"
            else
                echo "$?" >"$hash_tee_status"
            fi
        ) | (
            if decompress_stream; then
                echo 0 >"$gz_status"
            else
                echo "$?" >"$gz_status"
            fi
        ) | (
            if tee "$tar_fifo"; then
                echo 0 >"$tee_status"
            else
                echo "$?" >"$tee_status"
            fi
        ) | (
            if tar -tf - >"$names"; then
                echo 0 >"$tf_status"
            else
                echo "$?" >"$tf_status"
            fi
            cat >/dev/null 2>&1 || true
        )
        sha_wait=0
        wait "$sha_pid" || sha_wait=$?
        sha_pid=
        [ "$sha_wait" -eq 0 ] || return 1
        [ -f "$hash_tee_status" ] && [ "$(cat "$hash_tee_status")" = 0 ] || return 1
        [ -f "$sha_status" ] && [ "$(cat "$sha_status")" = 0 ] || return 1
        actual_sha=$(cat "$actual_sha_file" 2>/dev/null || true)
        if [ "$actual_sha" != "$expected_sha" ]; then
            echo "$label archive SHA-256 checksum mismatch" >&2
            return 1
        fi
    else
        (
            if decompress_archive; then
                echo 0 >"$gz_status"
            else
                echo "$?" >"$gz_status"
            fi
        ) | (
            if tee "$tar_fifo"; then
                echo 0 >"$tee_status"
            else
                echo "$?" >"$tee_status"
            fi
        ) | (
            if tar -tf - >"$names"; then
                echo 0 >"$tf_status"
            else
                echo "$?" >"$tf_status"
            fi
            cat >/dev/null 2>&1 || true
        )
    fi

    cut_status=0
    wait "$tv_pid" || cut_status=$?
    tv_pid=
    [ "$cut_status" -eq 0 ] || return 1
    [ -f "$gz_status" ] && [ "$(cat "$gz_status")" = 0 ] || return 1
    [ -f "$tee_status" ] && [ "$(cat "$tee_status")" = 0 ] || return 1
    [ -f "$tf_status" ] && [ "$(cat "$tf_status")" = 0 ] || return 1
    [ -f "$tv_status" ] && [ "$(cat "$tv_status")" = 0 ] || return 1
    rm -f -- "$tar_fifo" "$hash_fifo" "$gz_status" "$tee_status" "$tf_status" "$tv_status" "$sha_status" "$actual_sha_file"
    [ -s "$names" ] && [ -s "$types" ] || {
        echo "$label archive has no members" >&2
        return 1
    }

    if LC_ALL=C grep -q '[[:cntrl:]]' "$names"; then
        echo "$label archive contains a control character in a member name" >&2
        return 1
    fi

    # GNU tar, BusyBox tar, and bsdtar all begin verbose member rows with the
    # member type. Only regular files and directories are restorable. This
    # rejects links, devices, FIFOs, sockets, and unknown extension records.
    bad_type=$(LC_ALL=C grep -v '^[-d]$' "$types" | head -n 1 || true)
    if [ -n "$bad_type" ]; then
        echo "$label archive contains a forbidden member type ($bad_type)" >&2
        return 1
    fi

    [ "$(wc -l <"$types" | tr -d ' ')" = "$(wc -l <"$names" | tr -d ' ')" ] || {
        echo "$label archive listing/type counts do not agree" >&2
        return 1
    }

    # Validate raw names, canonicalize paths, reject duplicate/aliased entries
    # and file/directory prefix collisions, and enforce target-specific layouts
    # in a single streaming C/awk pass without per-member shell process forks.
    : >"$records"
    paste "$types" "$names" | LC_ALL=C awk -F '\t' -v label="$label" -v records_file="$records" '
        BEGIN {
            hex4 = "[0-9a-f][0-9a-f][0-9a-f][0-9a-f]"
            hex8 = hex4 hex4
            hex12 = hex8 hex4
            uuid_re = hex8 "-" hex4 "-" hex4 "-" hex4 "-" hex12
            cold_file_re = "^datasets/observations/date=[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]/profile=[A-Za-z0-9_-]+/generation-" uuid_re "\\.(parquet|schemas\\.json\\.gz|manifest\\.json)$"
            uhex8 = "[0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F][0-9A-F]"
            uhex24 = uhex8 uhex8 uhex8
            wal_file_re = "^(" uhex24 "|" uhex8 "\\.history|" uhex24 "\\." uhex8 "\\.backup)$"
            emit_records = (label == "deployment-secrets" || label == "release-config")
        }
        function fail(msg) {
            print msg > "/dev/stderr"
            failed = 1
            exit 1
        }
        {
            type = $1
            member = (length($0) >= 2) ? substr($0, 3) : ""

            if (member == "" || member == ".." || substr(member, 1, 1) == "/" ||
                member ~ /^[A-Za-z]:/ || substr(member, 1, 3) == "../" ||
                index(member, "/../") > 0 ||
                (length(member) >= 3 && substr(member, length(member) - 2) == "/..") ||
                index(member, "\\") > 0) {
                fail(label " archive contains an unsafe member name: " member)
            }
            if ((label == "cold-archive" || label == "wal-archive") &&
                index("/" member "/", "/.oscar-storage-root/") > 0) {
                fail(label " archive must not contain a host-local storage-root identity marker")
            }

            if (member == "." || member == "./") {
                canonical = "."
            } else if (substr(member, 1, 2) == "./") {
                canonical = substr(member, 3)
            } else {
                canonical = member
            }

            if (canonical == "" || canonical == ".." ||
                substr(canonical, 1, 3) == "../" ||
                index(canonical, "/../") > 0 ||
                (length(canonical) >= 3 && substr(canonical, length(canonical) - 2) == "/..") ||
                substr(canonical, 1, 2) == "./" ||
                index(canonical, "//") > 0 ||
                index(canonical, "/./") > 0 ||
                (length(canonical) >= 2 && substr(canonical, length(canonical) - 1) == "/.") ||
                index(canonical, "\\") > 0) {
                fail(label " archive contains a noncanonical member name: " member)
            }

            if (substr(canonical, length(canonical), 1) == "/") {
                if (type != "d") {
                    fail(label " archive contains a file with a directory alias: " member)
                }
                canonical = substr(canonical, 1, length(canonical) - 1)
            }
            if (canonical == "." && type != "d") {
                fail(label " archive contains a non-directory root alias")
            }

            if (seen[canonical]++) {
                fail(label " archive contains duplicate or aliased member: " canonical)
            }
            types[canonical] = type
            paths[++count] = canonical

            if (label == "oscar-state") {
                if (canonical == "archive" || substr(canonical, 1, 8) == "archive/" ||
                    canonical == "backups" || substr(canonical, 1, 8) == "backups/") {
                    fail("oscar-state archive contains a reserved live-mount path: " canonical)
                }
            } else if (label == "cold-archive") {
                if (type == "d") {
                    if (canonical == "." || canonical == "datasets" || canonical == "datasets/observations" ||
                        canonical ~ /^datasets\/observations\/date=[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/) {
                        # approved directory
                    } else if (canonical ~ /^datasets\/observations\/date=[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\/profile=/) {
                        profile = canonical
                        sub(/^datasets\/observations\/date=[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]\/profile=/, "", profile)
                        if (profile !~ /^[A-Za-z0-9_-]+$/) {
                            fail("cold-archive directory has an invalid profile component: " canonical)
                        }
                    } else {
                        fail("cold-archive contains a directory outside the approved datasets layout: " canonical)
                    }
                } else if (canonical !~ cold_file_re) {
                    fail("cold-archive contains a file outside the approved generation-object layout: " canonical)
                }
            } else if (label == "wal-archive") {
                if (type == "d") {
                    if (canonical != ".") {
                        fail("wal-archive contains an unexpected directory: " canonical)
                    }
                } else if (canonical !~ wal_file_re) {
                    fail("wal-archive contains an invalid PostgreSQL archive filename: " canonical)
                }
            }

            if (emit_records) {
                printf "%s\t%s\n", type, canonical > records_file
            }
        }
        END {
            if (failed) {
                exit failed
            }
            for (item = 1; item <= count; item++) {
                path = paths[item]
                parent = path
                while (sub("/[^/]+$", "", parent)) {
                    if ((parent in types) && types[parent] != "d") {
                        print label " archive contains a file/directory prefix collision: " parent > "/dev/stderr"
                        bad = 1
                    }
                }
            }
            if (emit_records) {
                close(records_file)
            }
            exit bad
        }
    ' || return 1

    if [ "$label" = deployment-secrets ]; then
        cat >"$expected" <<'EOF'
.env
secrets
secrets/backup-key.txt
secrets/oscar-admin-password.txt
secrets/oscar-db-password.txt
secrets/postgres-bootstrap-password.txt
tls
tls/server.crt
tls/server.key
EOF
        if grep -Fxq -- "$(printf -- '-\ttls/local-ca.crt')" "$records"; then
            printf 'tls/local-ca.crt\n' >>"$expected"
        fi
        if grep -Fxq -- "$(printf -- '-\ttls/local-ca.key')" "$records"; then
            printf 'tls/local-ca.key\n' >>"$expected"
        fi
        if grep -Fxq -- "$(printf 'd\tremote-access')" "$records"; then
            grep -Fxq -- "$(printf -- '-\tremote-access/tunnel.env')" "$records" || {
                echo 'deployment-secrets remote-access directory must contain regular file tunnel.env' >&2
                return 1
            }
            printf 'remote-access\nremote-access/tunnel.env\n' >>"$expected"
            if grep -Fxq -- "$(printf -- '-\tremote-access/tunnel-auth-key.txt')" "$records"; then
                printf 'remote-access/tunnel-auth-key.txt\n' >>"$expected"
            fi
            if grep -Fxq -- "$(printf -- '-\tremote-access/tailscaled.state')" "$records"; then
                printf 'remote-access/tailscaled.state\n' >>"$expected"
            fi
        fi
        cut -f2- "$records" | LC_ALL=C sort >"$sorted_names"
        LC_ALL=C sort "$expected" >"$sorted_expected"
        if ! cmp -s "$sorted_names" "$sorted_expected"; then
            echo 'deployment-secrets archive does not contain exactly the approved credential files' >&2
            return 1
        fi
    fi

    if [ "$label" = release-config ]; then
        cat >"$expected" <<'EOF'
.dockerignore
.env.example
DEPLOYMENT.md
QUICKSTART.md
compose.yaml
docker/gateway/default.conf
docker/oscar/archive-object-helper.sh
docker/oscar/atomic-publish.c
docker/oscar/tar-validate.c
docker/oscar/Dockerfile
docker/oscar/entrypoint.sh
oscar-setup.ps1
oscar-setup.sh
oscar-storage.ps1
oscar-storage.sh
oscar.bat
oscar.sh
postgis/Dockerfile
postgis/archive-wal.sh
postgis/merge-wal-restore.sh
postgis/prepare-restore.sh
postgis/upgrade-pg-cluster.sh
postgis/init-app-role.sh
postgis/init-extensions.sql
validate-storage-archive.sh
EOF
        cut -f2- "$records" | LC_ALL=C sort >"$sorted_names"
        LC_ALL=C sort "$expected" >"$sorted_expected"
        if ! cmp -s "$sorted_names" "$sorted_expected"; then
            echo 'release-config archive does not contain exactly the approved release files' >&2
            return 1
        fi
    fi

    cleanup_validation_scratch
    work_created=false
    trap - EXIT HUP INT TERM
)

if [ "${0##*/}" = validate-storage-archive.sh ]; then
    [ "$#" -ge 2 ] || {
        echo 'usage: validate-storage-archive.sh [--expected-sha256 HEX] [--extract-allowlist FILE --extract-dir DIR] LABEL ARCHIVE [...]' >&2
        exit 2
    }
    while [ "$#" -gt 0 ]; do
        opt_sha=
        opt_allowlist=
        opt_extract_dir=
        while [ "$#" -gt 0 ]; do
            case "$1" in
                --expected-sha256)
                    [ "$#" -ge 2 ] || { echo 'missing value for --expected-sha256' >&2; exit 2; }
                    opt_sha=$2
                    shift 2
                    ;;
                --extract-allowlist)
                    [ "$#" -ge 2 ] || { echo 'missing value for --extract-allowlist' >&2; exit 2; }
                    opt_allowlist=$2
                    shift 2
                    ;;
                --extract-dir)
                    [ "$#" -ge 2 ] || { echo 'missing value for --extract-dir' >&2; exit 2; }
                    opt_extract_dir=$2
                    shift 2
                    ;;
                --)
                    shift
                    break
                    ;;
                --*)
                    echo "unknown option: $1" >&2
                    exit 2
                    ;;
                *)
                    break
                    ;;
            esac
        done
        [ "$#" -ge 2 ] || {
            echo 'usage: validate-storage-archive.sh [--expected-sha256 HEX] [--extract-allowlist FILE --extract-dir DIR] LABEL ARCHIVE [...]' >&2
            exit 2
        }
        validate_storage_archive "$1" "$2" "$opt_sha" "$opt_allowlist" "$opt_extract_dir"
        shift 2
    done
fi
