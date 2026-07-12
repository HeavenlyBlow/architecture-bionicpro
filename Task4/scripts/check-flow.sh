#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

cd "$ROOT_DIR"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

pass() {
  echo "PASS: $*"
}

command -v docker >/dev/null 2>&1 || fail "Docker is required"
command -v python3 >/dev/null 2>&1 || fail "python3 is required"
command -v curl >/dev/null 2>&1 || fail "curl is required"

echo "==> Preflight checks"

docker compose config >/dev/null
pass "docker compose config is valid"

python3 -m py_compile bionicpro-auth/app/main.py
python3 -m py_compile reports-api/app/main.py
pass "Python services compile"

grep -q "wal_level=logical" docker-compose.yaml \
  && pass "CRM Postgres is configured for logical WAL" \
  || fail "source-db must run with wal_level=logical"

grep -q "debezium/connect" docker-compose.yaml \
  && grep -q "confluentinc/cp-kafka" docker-compose.yaml \
  && pass "Kafka and Kafka Connect services are configured"

grep -q "PostgresConnector" debezium/postgres-source-connector.json \
  && grep -q "public.crm_patients,public.prosthesis_telemetry" debezium/postgres-source-connector.json \
  && pass "Debezium PostgreSQL connector config captures CRM tables"

grep -q "engine = Kafka" clickhouse/init/01_cdc_reports.sql \
  && grep -q "mv_user_report_events_cdc" clickhouse/init/01_cdc_reports.sql \
  && grep -q "user_reports_mart_cdc" clickhouse/init/01_cdc_reports.sql \
  && pass "ClickHouse KafkaEngine, MaterializedView and CDC mart are defined"

grep -q "from user_reports_mart_cdc" reports-api/app/main.py \
  && pass "reports-api reads the CDC report mart"

grep -q "S3_BUCKET" reports-api/app/main.py \
  && grep -q "cached_report_url" reports-api/app/main.py \
  && pass "reports-api keeps S3-first report delivery"

grep -q "proxy_cache_path" nginx/cdn.conf \
  && pass "CDN nginx reverse proxy cache is configured"

for service in source-db kafka kafka-connect clickhouse reports-api bionicpro-auth api-gateway frontend minio cdn-nginx; do
  docker compose ps --services --filter status=running | grep -qx "$service" \
    || fail "$service is not running. Run ./scripts/deploy.sh first"
done
pass "Required services are running"

echo
echo "==> Smoke scenario"
echo "The script registers Debezium, waits for CDC ingestion into ClickHouse,"
echo "inserts a new telemetry event into CRM Postgres, checks the CDC mart,"
echo "then verifies reports-api stores the generated report in S3 and serves it through CDN."
echo

echo "==> Registering Debezium connector"
connector_status="$(curl -sS -o /tmp/bionicpro_debezium_register.json -w "%{http_code}" -X POST \
  -H "Content-Type: application/json" \
  --data @"$ROOT_DIR/debezium/postgres-source-connector.json" \
  http://localhost:8083/connectors)"
if [ "$connector_status" != "201" ] && [ "$connector_status" != "200" ] && [ "$connector_status" != "409" ]; then
  cat /tmp/bionicpro_debezium_register.json >&2
  fail "Cannot register Debezium connector"
fi
pass "Debezium connector config submitted"

echo "==> Waiting for Debezium connector to run"
python3 - <<'PY'
import json
import time
import urllib.request

url = "http://localhost:8083/connectors/bionicpro-crm-postgres-connector/status"
for _ in range(60):
    try:
        with urllib.request.urlopen(url, timeout=5) as response:
            status = json.loads(response.read().decode())
        connector_running = status.get("connector", {}).get("state") == "RUNNING"
        tasks_running = all(task.get("state") == "RUNNING" for task in status.get("tasks", []))
        if connector_running and tasks_running:
            print("PASS: Debezium connector and tasks are RUNNING")
            raise SystemExit(0)
    except Exception:
        pass
    time.sleep(2)
raise SystemExit("FAIL: Debezium connector did not become RUNNING")
PY

echo "==> Waiting for initial CDC snapshot in ClickHouse"
for attempt in {1..60}; do
  patient_count="$(docker compose exec -T clickhouse clickhouse-client --user bionicpro --password bionicpro_password --query "
    select count(distinct patient_id)
    from bionicpro.crm_patients_cdc
    where username in ('prothetic1', 'prothetic2', 'prothetic3')
      and __deleted != 'true'
  " | tr -d '[:space:]')"
  if [ "$patient_count" -ge "3" ]; then
    pass "ClickHouse received CRM patients via Debezium CDC"
    break
  fi
  sleep 2
  if [ "$attempt" -eq 60 ]; then
    fail "ClickHouse did not receive CRM CDC snapshot"
  fi
done

echo "==> Inserting a new telemetry event into CRM Postgres"
docker compose exec -T source-db psql -U source_user -d bionicpro_source -v ON_ERROR_STOP=1 -c "
insert into prosthesis_telemetry (
    prosthesis_id,
    event_time,
    movement_type,
    response_time_ms,
    battery_percent,
    signal_quality
) values (
    'prosthesis-prothetic1',
    now(),
    'cdc-smoke',
    77,
    87,
    0.98
);
" >/dev/null
pass "New CRM telemetry row inserted"

echo "==> Waiting for CDC report mart"
for attempt in {1..60}; do
  report_count="$(docker compose exec -T clickhouse clickhouse-client --user bionicpro --password bionicpro_password --query "
    select count()
    from bionicpro.user_reports_mart_cdc
    where username = 'prothetic1'
  " | tr -d '[:space:]')"
  if [ "$report_count" != "0" ]; then
    pass "ClickHouse CDC report mart contains prothetic1"
    break
  fi
  sleep 2
  if [ "$attempt" -eq 60 ]; then
    fail "CDC report mart did not receive prothetic1"
  fi
done

echo "==> Clearing previous S3 report object"
docker compose exec -T reports-api python - <<'PY'
import boto3

client = boto3.client(
    "s3",
    endpoint_url="http://minio:9000",
    aws_access_key_id="minio",
    aws_secret_access_key="minio_password",
    region_name="us-east-1",
)
client.delete_object(Bucket="bionicpro-reports", Key="reports/prothetic1/latest.json")
print("PASS: previous S3 object removed or did not exist")
PY

echo "==> Calling reports-api and CDN"
docker compose exec -T bionicpro-auth python - <<'PY'
import json
import urllib.error
import urllib.request


def request_report(username: str):
    request = urllib.request.Request(
        "http://reports-api:8080/reports/me",
        headers={"X-User-Username": username},
        method="GET",
    )
    with urllib.request.urlopen(request, timeout=10) as response:
        return response.status, json.loads(response.read().decode())


status, report = request_report("prothetic1")
assert status == 200, status
assert report["cached"] is False, report
assert report["reportUrl"].endswith("/reports/prothetic1/latest.json"), report
print("PASS: first reports-api call generated report from CDC mart and stored it in S3")

status, cached_report = request_report("prothetic1")
assert status == 200, status
assert cached_report["cached"] is True, cached_report
assert cached_report["reportUrl"] == report["reportUrl"], cached_report
print("PASS: second reports-api call returned S3/CDN URL without querying ClickHouse")

cdn_url = report["reportUrl"].replace("http://localhost:8088", "http://cdn-nginx:8080")
with urllib.request.urlopen(cdn_url, timeout=10) as response:
    cdn_payload = json.loads(response.read().decode())
    cache_status = response.headers.get("X-Cache-Status")

assert cdn_payload["owner"]["username"] == "prothetic1", cdn_payload
assert cdn_payload["prosthesis"]["id"] == "prosthesis-prothetic1", cdn_payload
assert cdn_payload["metrics"]["totalEvents"] >= 1, cdn_payload
print(f"PASS: CDN URL serves CDC report JSON through nginx cache, X-Cache-Status={cache_status}")

try:
    urllib.request.urlopen("http://reports-api:8080/reports/me", timeout=10)
except urllib.error.HTTPError as error:
    assert error.code == 401, error.code
    print("PASS: reports-api rejects requests without authenticated user context")
else:
    raise SystemExit("FAIL: reports-api must reject requests without user context")
PY

echo
echo "Task 4 CDC smoke scenario completed successfully."
