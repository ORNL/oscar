FROM postgis/postgis:19-3.7@sha256:094e684e5fb28521c4a476bb8507653ecfc03bcea54a696cd0d827f4cc08065a

ARG OSCAR_VERSION=local
LABEL org.opencontainers.image.title="OSCAR PostGIS" \
      org.opencontainers.image.version="${OSCAR_VERSION}" \
      com.botts.oscar.storage-profile="${OSCAR_VERSION}"

ENV OSCAR_STORAGE_PROFILE_VERSION="${OSCAR_VERSION}"
# PostgreSQL 18+/19+ official images store cluster data under the versioned
# /var/lib/postgresql/<major>/docker layout inside the /var/lib/postgresql
# volume. Pre-create the PG 19 directory tree with postgres:postgres 0700
# ownership so fresh named volumes inherit exact copy-up ownership under
# rootless (user: postgres, cap_drop: ALL) boot while future major upgrades
# run side-by-side inside the same volume with zero-copy instant rollback.
ENV PGDATA=/var/lib/postgresql/19/docker
RUN install -d -o postgres -g postgres -m 0700 /var/lib/postgresql /var/lib/postgresql/19 /var/lib/postgresql/19/docker

COPY init-extensions.sql /docker-entrypoint-initdb.d/init-extensions.sql
COPY init-app-role.sh /docker-entrypoint-initdb.d/20-init-app-role.sh
COPY archive-wal.sh /usr/local/bin/oscar-archive-wal
COPY prepare-restore.sh /usr/local/bin/oscar-prepare-restore
COPY merge-wal-restore.sh /usr/local/bin/oscar-merge-wal-restore
COPY upgrade-pg-cluster.sh /usr/local/bin/oscar-upgrade-pg-cluster

RUN chmod 0555 \
    /docker-entrypoint-initdb.d/20-init-app-role.sh \
    /usr/local/bin/oscar-archive-wal \
    /usr/local/bin/oscar-prepare-restore \
    /usr/local/bin/oscar-merge-wal-restore \
    /usr/local/bin/oscar-upgrade-pg-cluster

ENV POSTGRES_INITDB_ARGS="--data-checksums --auth-local=scram-sha-256 --auth-host=scram-sha-256 -c max_parallel_workers_per_gather=0 -c max_parallel_workers=0"
