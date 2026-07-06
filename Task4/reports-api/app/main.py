import os
import json
from datetime import datetime, timezone
from typing import Any

import boto3
from botocore.exceptions import ClientError
import clickhouse_connect
from fastapi import FastAPI, Header, HTTPException


CLICKHOUSE_HOST = os.getenv("CLICKHOUSE_HOST", "clickhouse")
CLICKHOUSE_USER = os.getenv("CLICKHOUSE_USER", "bionicpro")
CLICKHOUSE_PASSWORD = os.getenv("CLICKHOUSE_PASSWORD", "bionicpro_password")
CLICKHOUSE_DATABASE = os.getenv("CLICKHOUSE_DATABASE", "bionicpro")
S3_ENDPOINT_URL = os.getenv("S3_ENDPOINT_URL", "http://minio:9000")
S3_ACCESS_KEY = os.getenv("S3_ACCESS_KEY", "minio")
S3_SECRET_KEY = os.getenv("S3_SECRET_KEY", "minio_password")
S3_BUCKET = os.getenv("S3_BUCKET", "bionicpro-reports")
CDN_BASE_URL = os.getenv("CDN_BASE_URL", "http://localhost:8088")
REPORT_CACHE_TTL_SECONDS = int(os.getenv("REPORT_CACHE_TTL_SECONDS", "3600"))

app = FastAPI(title="BionicPRO Reports API")


def clickhouse_client():
    return clickhouse_connect.get_client(
        host=CLICKHOUSE_HOST,
        username=CLICKHOUSE_USER,
        password=CLICKHOUSE_PASSWORD,
        database=CLICKHOUSE_DATABASE,
    )


def s3_client():
    return boto3.client(
        "s3",
        endpoint_url=S3_ENDPOINT_URL,
        aws_access_key_id=S3_ACCESS_KEY,
        aws_secret_access_key=S3_SECRET_KEY,
        region_name="us-east-1",
    )


def report_object_key(username: str) -> str:
    return f"reports/{username}/latest.json"


def cdn_url_for_key(key: str) -> str:
    return f"{CDN_BASE_URL.rstrip('/')}/{key}"


def cached_report_url(username: str) -> str | None:
    key = report_object_key(username)
    try:
        metadata = s3_client().head_object(Bucket=S3_BUCKET, Key=key)
    except ClientError as error:
        if error.response.get("Error", {}).get("Code") in {"404", "NoSuchKey", "NotFound"}:
            return None
        raise

    last_modified = metadata["LastModified"].astimezone(timezone.utc)
    age = (datetime.now(timezone.utc) - last_modified).total_seconds()
    if age > REPORT_CACHE_TTL_SECONDS:
        return None
    return cdn_url_for_key(key)


def store_report(username: str, report: dict[str, Any]) -> str:
    key = report_object_key(username)
    body = json.dumps(report, ensure_ascii=False, default=str, indent=2).encode("utf-8")
    s3_client().put_object(
        Bucket=S3_BUCKET,
        Key=key,
        Body=body,
        ContentType="application/json",
        CacheControl="public, max-age=600",
        Metadata={
            "username": username,
            "updated-at": report["updatedAt"],
        },
    )
    return cdn_url_for_key(key)


def row_to_report(row: dict[str, Any]) -> dict[str, Any]:
    return {
        "owner": {
            "username": row["username"],
            "patientId": row["patient_id"],
            "fullName": row["full_name"],
            "email": row["email"],
            "country": row["country"],
        },
        "prosthesis": {
            "id": row["prosthesis_id"],
            "model": row["prosthesis_model"],
        },
        "period": {
            "from": row["period_start"].isoformat(),
            "to": row["period_end"].isoformat(),
        },
        "metrics": {
            "totalEvents": row["total_events"],
            "avgResponseTimeMs": row["avg_response_time_ms"],
            "maxResponseTimeMs": row["max_response_time_ms"],
            "minBatteryPercent": row["min_battery_percent"],
            "avgSignalQuality": row["avg_signal_quality"],
            "responseSlaPercent": row["response_sla_percent"],
        },
        "updatedAt": row["updated_at"].isoformat(),
    }


@app.get("/health")
async def health() -> dict[str, str]:
    return {"status": "ok"}


@app.get("/reports/me")
async def report_for_current_user(
    x_user_username: str | None = Header(default=None),
) -> dict[str, Any]:
    if not x_user_username:
        raise HTTPException(status_code=401, detail="Missing authenticated user context")

    try:
        cached_url = cached_report_url(x_user_username)
    except ClientError:
        raise HTTPException(status_code=502, detail="S3 storage is not available")

    if cached_url:
        return {
            "reportUrl": cached_url,
            "cached": True,
            "storage": "s3",
            "cdn": "nginx",
        }

    client = clickhouse_client()
    result = client.query(
        """
        select
            username,
            patient_id,
            full_name,
            email,
            country,
            prosthesis_id,
            prosthesis_model,
            period_start,
            period_end,
            total_events,
            avg_response_time_ms,
            max_response_time_ms,
            min_battery_percent,
            avg_signal_quality,
            response_sla_percent,
            updated_at
        from user_reports_mart_cdc
        where username = %(username)s
        order by period_end desc
        limit 1
        """,
        parameters={"username": x_user_username},
    )

    if not result.result_rows:
        raise HTTPException(status_code=404, detail="Report is not ready for this user")

    row = dict(zip(result.column_names, result.result_rows[0]))
    report = row_to_report(row)
    try:
        report_url = store_report(x_user_username, report)
    except ClientError:
        raise HTTPException(status_code=502, detail="Cannot store report in S3")

    return {
        "reportUrl": report_url,
        "cached": False,
        "storage": "s3",
        "cdn": "nginx",
    }
