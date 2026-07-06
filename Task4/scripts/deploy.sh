#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT_DIR"

command -v curl >/dev/null 2>&1 || {
  echo "curl is required to register Debezium connector" >&2
  exit 1
}

echo "==> Validating docker compose configuration"
docker compose config >/dev/null

echo "==> Building application images"
docker compose build

echo "==> Starting BionicPRO stack"
docker compose up -d

echo "==> Registering Debezium PostgreSQL connector"
for attempt in {1..30}; do
  if curl -fsS http://localhost:8083/connectors >/dev/null 2>&1; then
    break
  fi
  sleep 2
  if [ "$attempt" -eq 30 ]; then
    echo "Kafka Connect is not ready" >&2
    exit 1
  fi
done

connector_status="$(curl -sS -o /tmp/bionicpro_debezium_register.json -w "%{http_code}" -X POST \
  -H "Content-Type: application/json" \
  --data @"$ROOT_DIR/debezium/postgres-source-connector.json" \
  http://localhost:8083/connectors)"

if [ "$connector_status" != "201" ] && [ "$connector_status" != "200" ] && [ "$connector_status" != "409" ]; then
  cat /tmp/bionicpro_debezium_register.json >&2
  exit 1
fi

echo "==> Reloading API Gateway configuration"
docker compose restart api-gateway

echo "==> Current container status"
docker compose ps

echo
echo "BionicPRO stack is starting."
echo "Frontend and API Gateway: http://localhost:3000"
echo "Keycloak admin console:   http://localhost:8080"
echo "Airflow web UI:           http://localhost:8081"
echo "Kafka Connect REST API:   http://localhost:8083"
echo "CDN reports endpoint:     http://localhost:8088"
echo "MinIO console:            http://localhost:9003"
echo "Keycloak admin login:     admin / admin"
echo "Airflow admin login:      admin / admin"
echo "MinIO login:              minio / minio_password"
echo
echo "Run scripts/check-flow.sh after Keycloak, Kafka Connect and Airflow finish starting."
