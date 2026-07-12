#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT_DIR"

echo "==> Validating docker compose configuration"
docker compose config >/dev/null

echo "==> Building application images"
docker compose build

echo "==> Starting BionicPRO stack"
docker compose up -d

echo "==> Reloading API Gateway configuration"
docker compose restart api-gateway

echo "==> Current container status"
docker compose ps

echo
echo "BionicPRO stack is starting."
echo "Frontend and API Gateway: http://localhost:3000"
echo "Keycloak admin console:   http://localhost:8080"
echo "Airflow web UI:           http://localhost:8081"
echo "CDN reports endpoint:     http://localhost:8088"
echo "MinIO console:            http://localhost:9003"
echo "Keycloak admin login:     admin / admin"
echo "Airflow admin login:      admin / admin"
echo "MinIO login:              minio / minio_password"
echo
echo "Run scripts/check-flow.sh after Keycloak and Airflow finish starting."
