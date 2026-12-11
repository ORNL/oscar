#!/bin/bash
set -euo pipefail

if [ ! -d "$(pwd)/pgdata" ]; then
  echo "Creating pgdata folder..."
  mkdir -p "$(pwd)/pgdata"
fi

docker build --platform linux/arm64 . --file=Dockerfile-arm64 --tag=oscar-postgis-arm
docker run \
  --platform linux/arm64 \
  -e POSTGRES_DB=gis \
  -e POSTGRES_USER=postgres \
  -e POSTGRES_PASSWORD=postgres \
  -p 5432:5432 \
  -v "$(pwd)/pgdata:/var/lib/postgresql" \
  oscar-postgis-arm
