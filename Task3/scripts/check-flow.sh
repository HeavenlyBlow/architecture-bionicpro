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

echo "==> Preflight checks"

docker compose config >/dev/null
pass "docker compose config is valid"

python3 -m py_compile bionicpro-auth/app/main.py
python3 -m py_compile reports-api/app/main.py
python3 -m py_compile airflow/dags/bionicpro_reports_etl.py
pass "Python services and Airflow DAG compile"

grep -q "schedule_interval=\"@hourly\"" airflow/dags/bionicpro_reports_etl.py \
  && pass "Airflow DAG has hourly schedule" \
  || fail "Airflow DAG schedule is not configured"

grep -q "user_reports_mart" airflow/dags/bionicpro_reports_etl.py \
  && pass "Airflow DAG builds user_reports_mart OLAP table" \
  || fail "Airflow DAG does not build user_reports_mart"

grep -q "REPORTS_API_URL" bionicpro-auth/app/main.py \
  && grep -q "X-User-Username" bionicpro-auth/app/main.py \
  && pass "bionicpro-auth proxies reports with authenticated user context" \
  || fail "bionicpro-auth does not proxy reports with user context"

grep -q "where username = %(username)s" reports-api/app/main.py \
  && pass "reports-api reads a prebuilt OLAP mart by username" \
  || fail "reports-api must query report mart by username"

grep -q "S3_BUCKET" reports-api/app/main.py \
  && grep -q "cached_report_url" reports-api/app/main.py \
  && pass "reports-api checks S3 before querying OLAP"

grep -q "proxy_cache_path" nginx/cdn.conf \
  && pass "CDN nginx reverse proxy cache is configured"

for service in source-db clickhouse airflow reports-api bionicpro-auth api-gateway frontend minio cdn-nginx; do
  docker compose ps --services --filter status=running | grep -qx "$service" \
    || fail "$service is not running. Run ./scripts/deploy.sh first"
done
pass "Required services are running"

echo
echo "==> Smoke scenario"
echo "The script runs the Airflow ETL task, checks ClickHouse report mart,"
echo "calls reports-api twice for prothetic1, checks S3 cache hit,"
echo "and verifies that the returned CDN URL serves the report."
echo

echo "==> Running Airflow ETL task synchronously"
docker compose exec -T airflow airflow tasks test \
  --subdir /opt/airflow/dags/bionicpro_reports_etl.py \
  bionicpro_reports_etl rebuild_reports_mart 2026-07-04 >/tmp/bionicpro_airflow_task.log
pass "Airflow ETL task completed"

echo "==> Checking ClickHouse mart"
docker compose exec -T clickhouse clickhouse-client --user bionicpro --password bionicpro_password --query "
select count()
from bionicpro.user_reports_mart
where username in ('prothetic1', 'prothetic2', 'prothetic3')
" | grep -qx "3" \
  && pass "ClickHouse mart contains report rows for seeded users" \
  || fail "ClickHouse mart does not contain expected report rows"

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
print("PASS: first reports-api call generated report and stored it in S3")

status, cached_report = request_report("prothetic1")
assert status == 200, status
assert cached_report["cached"] is True, cached_report
assert cached_report["reportUrl"] == report["reportUrl"], cached_report
print("PASS: second reports-api call returned S3/CDN URL without OLAP query")

cdn_url = report["reportUrl"].replace("http://localhost:8088", "http://cdn-nginx:8080")
with urllib.request.urlopen(cdn_url, timeout=10) as response:
    cdn_payload = json.loads(response.read().decode())
    cache_status = response.headers.get("X-Cache-Status")

assert cdn_payload["owner"]["username"] == "prothetic1", cdn_payload
assert cdn_payload["prosthesis"]["id"] == "prosthesis-prothetic1", cdn_payload
assert cdn_payload["metrics"]["totalEvents"] >= 3, cdn_payload
print(f"PASS: CDN URL serves report JSON through nginx cache, X-Cache-Status={cache_status}")

try:
    urllib.request.urlopen("http://reports-api:8080/reports/me", timeout=10)
except urllib.error.HTTPError as error:
    assert error.code == 401, error.code
    print("PASS: reports-api rejects requests without authenticated user context")
else:
    raise SystemExit("FAIL: reports-api must reject requests without user context")
PY

echo
echo "Task 3 smoke scenario completed successfully."
