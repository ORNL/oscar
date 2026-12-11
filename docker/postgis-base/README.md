# ORNL Multi-Architecture PostgreSQL 19 + PostGIS 3.7 Image

`ghcr.io/ornl/postgis:19-3.7` is a public, multi-architecture (`linux/amd64` and `linux/arm64`) drop-in replacement for `postgis/postgis:19-3.7`.

Upstream `postgis/postgis:19-3.7` on Docker Hub currently ships `linux/amd64` manifests only, forcing Apple Silicon macOS (`arm64`) and ARM64 Linux hosts into slow `x86_64` emulation. This image builds directly from the official multi-architecture Debian Trixie PostgreSQL image (`postgres:19-trixie`) and installs the official PostgreSQL Global Development Group (PGDG) packages (`postgresql-19-postgis-3` and `postgresql-19-postgis-3-scripts`) natively for both architectures.

## Quick Start

Pull and run natively on Apple Silicon macOS (Colima, OrbStack, Docker Desktop) or ARM64/AMD64 Linux:

```bash
docker pull ghcr.io/ornl/postgis:19-3.7

docker run -d \
  --name pg19-postgis \
  -e POSTGRES_PASSWORD=change-me-before-use \
  -e POSTGRES_DB=gis \
  -p 127.0.0.1:5432:5432 \
  -v pg19_postgis_data:/var/lib/postgresql \
  ghcr.io/ornl/postgis:19-3.7
```

Verify native architecture and PostGIS 3.7 extensions:

```bash
docker exec -u postgres pg19-postgis psql -d gis -c "SELECT version();"
docker exec -u postgres pg19-postgis psql -d gis -c "SELECT PostGIS_Full_Version();"
```

## Important PostgreSQL 18+/19+ Volume Note

Starting with PostgreSQL 18+, the official `postgres` Docker images mount the persistent volume at `/var/lib/postgresql` (with versioned data under `/var/lib/postgresql/19/docker`) rather than `/var/lib/postgresql/data`.

## Published Tags

| Image | Tags | Architectures | Purpose |
| :--- | :--- | :--- | :--- |
| `ghcr.io/ornl/postgis` | `19-3.7`, `19-3.7-trixie`, `19`, `latest` | `linux/amd64`, `linux/arm64` | General-purpose drop-in PostgreSQL 19 + PostGIS 3.7 (`template_postgis`, `postgis`, `postgis_topology`, `update-postgis.sh`). |
| `ghcr.io/ornl/oscar-postgis` | `<release-version>`, `latest`, `main` | `linux/amd64`, `linux/arm64` | OSCAR-hardened PostGIS image built from `dist/release/postgis/Dockerfile` (SCRAM-SHA-256, data checksums, `oscar_app` role bootstrap, and side-by-side upgrade/restore helpers). |

## Building Locally

```bash
docker build -t pg19-postgis:local docker/postgis-base
```
