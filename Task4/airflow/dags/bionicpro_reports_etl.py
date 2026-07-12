from __future__ import annotations

from datetime import datetime, timedelta

import os

import clickhouse_connect
import psycopg2
from airflow import DAG
from airflow.operators.python import PythonOperator


SOURCE_DSN = "host=source-db port=5432 dbname=bionicpro_source user=source_user password=source_password"
CLICKHOUSE_HOST = "clickhouse"
CLICKHOUSE_USER = os.getenv("CLICKHOUSE_USER", "bionicpro")
CLICKHOUSE_PASSWORD = os.getenv("CLICKHOUSE_PASSWORD", "bionicpro_password")
CLICKHOUSE_DATABASE = "bionicpro"


def rebuild_reports_mart() -> None:
    with psycopg2.connect(SOURCE_DSN) as source:
        with source.cursor() as cursor:
            cursor.execute(
                """
                select
                    c.username,
                    c.patient_id,
                    c.full_name,
                    c.email,
                    c.country,
                    c.prosthesis_id,
                    c.prosthesis_model,
                    date_trunc('day', min(t.event_time)) as period_start,
                    date_trunc('day', max(t.event_time)) + interval '1 day' as period_end,
                    count(*) as total_events,
                    round(avg(t.response_time_ms), 2) as avg_response_time_ms,
                    max(t.response_time_ms) as max_response_time_ms,
                    min(t.battery_percent) as min_battery_percent,
                    round(avg(t.signal_quality), 4) as avg_signal_quality,
                    count(*) filter (where t.response_time_ms <= 100) as fast_response_events
                from crm_patients c
                join prosthesis_telemetry t on t.prosthesis_id = c.prosthesis_id
                where c.active = true
                group by
                    c.username,
                    c.patient_id,
                    c.full_name,
                    c.email,
                    c.country,
                    c.prosthesis_id,
                    c.prosthesis_model
                order by c.username;
                """
            )
            rows = cursor.fetchall()

    clickhouse = clickhouse_connect.get_client(
        host=CLICKHOUSE_HOST,
        username=CLICKHOUSE_USER,
        password=CLICKHOUSE_PASSWORD,
    )
    clickhouse.command(f"create database if not exists {CLICKHOUSE_DATABASE}")
    clickhouse.command(
        f"""
        create table if not exists {CLICKHOUSE_DATABASE}.user_reports_mart (
            username String,
            patient_id String,
            full_name String,
            email String,
            country String,
            prosthesis_id String,
            prosthesis_model String,
            period_start DateTime,
            period_end DateTime,
            total_events UInt64,
            avg_response_time_ms Float64,
            max_response_time_ms UInt32,
            min_battery_percent UInt32,
            avg_signal_quality Float64,
            fast_response_events UInt64,
            response_sla_percent Float64,
            updated_at DateTime
        )
        engine = MergeTree
        order by (username, prosthesis_id, period_start)
        """
    )
    clickhouse.command(f"truncate table {CLICKHOUSE_DATABASE}.user_reports_mart")

    prepared_rows = []
    for row in rows:
        total_events = int(row[9])
        fast_response_events = int(row[14])
        response_sla_percent = round((fast_response_events / total_events) * 100, 2) if total_events else 0.0
        prepared_rows.append(
            (
                row[0],
                row[1],
                row[2],
                row[3],
                row[4],
                row[5],
                row[6],
                row[7],
                row[8],
                total_events,
                float(row[10]),
                int(row[11]),
                int(row[12]),
                float(row[13]),
                fast_response_events,
                response_sla_percent,
                datetime.utcnow(),
            )
        )

    if prepared_rows:
        clickhouse.insert(
            f"{CLICKHOUSE_DATABASE}.user_reports_mart",
            prepared_rows,
            column_names=[
                "username",
                "patient_id",
                "full_name",
                "email",
                "country",
                "prosthesis_id",
                "prosthesis_model",
                "period_start",
                "period_end",
                "total_events",
                "avg_response_time_ms",
                "max_response_time_ms",
                "min_battery_percent",
                "avg_signal_quality",
                "fast_response_events",
                "response_sla_percent",
                "updated_at",
            ],
        )


default_args = {
    "owner": "bionicpro",
    "retries": 2,
    "retry_delay": timedelta(minutes=1),
}

with DAG(
    dag_id="bionicpro_reports_etl",
    description="Build user report mart from CRM and prosthesis telemetry",
    default_args=default_args,
    start_date=datetime(2026, 1, 1),
    schedule_interval="@hourly",
    catchup=False,
    tags=["bionicpro", "reports", "etl"],
) as dag:
    PythonOperator(
        task_id="rebuild_reports_mart",
        python_callable=rebuild_reports_mart,
    )
