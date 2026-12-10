FROM postgis/postgis:19-3.7@sha256:094e684e5fb28521c4a476bb8507653ecfc03bcea54a696cd0d827f4cc08065a

ENV PGDATA=/var/lib/postgresql/19/docker
RUN install -d -o postgres -g postgres -m 0700 /var/lib/postgresql/19 /var/lib/postgresql/19/docker

COPY init-extensions.sql /docker-entrypoint-initdb.d/init-extensions.sql

ENV POSTGRES_INITDB_ARGS="--auth-local=trust --auth-host=scram-sha-256 -c max_parallel_workers_per_gather=0 -c max_parallel_workers=0"
