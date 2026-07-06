import os
from typing import Any

import clickhouse_connect
from fastapi import FastAPI, Header, HTTPException


CLICKHOUSE_HOST = os.getenv("CLICKHOUSE_HOST", "clickhouse")
CLICKHOUSE_USER = os.getenv("CLICKHOUSE_USER", "bionicpro")
CLICKHOUSE_PASSWORD = os.getenv("CLICKHOUSE_PASSWORD", "bionicpro_password")
CLICKHOUSE_DATABASE = os.getenv("CLICKHOUSE_DATABASE", "bionicpro")

app = FastAPI(title="BionicPRO Reports API")


def clickhouse_client():
    return clickhouse_connect.get_client(
        host=CLICKHOUSE_HOST,
        username=CLICKHOUSE_USER,
        password=CLICKHOUSE_PASSWORD,
        database=CLICKHOUSE_DATABASE,
    )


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
        from user_reports_mart
        where username = %(username)s
        order by period_end desc
        limit 1
        """,
        parameters={"username": x_user_username},
    )

    if not result.result_rows:
        raise HTTPException(status_code=404, detail="Report is not ready for this user")

    row = dict(zip(result.column_names, result.result_rows[0]))
    return row_to_report(row)
