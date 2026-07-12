create database if not exists bionicpro;

create table if not exists bionicpro.crm_patients_cdc
(
    patient_id String,
    username String,
    full_name String,
    email String,
    country String,
    prosthesis_id String,
    prosthesis_model String,
    active Bool,
    __deleted String default 'false',
    __op String default '',
    __source_ts_ms Nullable(Int64),
    __ts_ms Nullable(Int64),
    cdc_ingested_at DateTime default now()
)
engine = ReplacingMergeTree(cdc_ingested_at)
order by patient_id;

create table if not exists bionicpro.prosthesis_telemetry_cdc
(
    event_id Int64,
    prosthesis_id String,
    event_time String,
    movement_type String,
    response_time_ms Int32,
    battery_percent Int32,
    signal_quality Float64,
    __deleted String default 'false',
    __op String default '',
    __source_ts_ms Nullable(Int64),
    __ts_ms Nullable(Int64),
    cdc_ingested_at DateTime default now()
)
engine = ReplacingMergeTree(cdc_ingested_at)
order by event_id;

create table if not exists bionicpro.crm_patients_kafka
(
    patient_id String,
    username String,
    full_name String,
    email String,
    country String,
    prosthesis_id String,
    prosthesis_model String,
    active Bool,
    __deleted String,
    __op String,
    __source_ts_ms Nullable(Int64),
    __ts_ms Nullable(Int64)
)
engine = Kafka
settings
    kafka_broker_list = 'kafka:9092',
    kafka_topic_list = 'bionicpro.public.crm_patients',
    kafka_group_name = 'clickhouse_crm_patients_cdc',
    kafka_format = 'JSONEachRow',
    kafka_num_consumers = 1,
    kafka_handle_error_mode = 'stream';

create table if not exists bionicpro.prosthesis_telemetry_kafka
(
    event_id Int64,
    prosthesis_id String,
    event_time String,
    movement_type String,
    response_time_ms Int32,
    battery_percent Int32,
    signal_quality Float64,
    __deleted String,
    __op String,
    __source_ts_ms Nullable(Int64),
    __ts_ms Nullable(Int64)
)
engine = Kafka
settings
    kafka_broker_list = 'kafka:9092',
    kafka_topic_list = 'bionicpro.public.prosthesis_telemetry',
    kafka_group_name = 'clickhouse_prosthesis_telemetry_cdc',
    kafka_format = 'JSONEachRow',
    kafka_num_consumers = 1,
    kafka_handle_error_mode = 'stream';

create materialized view if not exists bionicpro.mv_crm_patients_cdc
to bionicpro.crm_patients_cdc
as
select
    patient_id,
    username,
    full_name,
    email,
    country,
    prosthesis_id,
    prosthesis_model,
    active,
    __deleted,
    __op,
    __source_ts_ms,
    __ts_ms,
    now() as cdc_ingested_at
from bionicpro.crm_patients_kafka;

create materialized view if not exists bionicpro.mv_prosthesis_telemetry_cdc
to bionicpro.prosthesis_telemetry_cdc
as
select
    event_id,
    prosthesis_id,
    event_time,
    movement_type,
    response_time_ms,
    battery_percent,
    signal_quality,
    __deleted,
    __op,
    __source_ts_ms,
    __ts_ms,
    now() as cdc_ingested_at
from bionicpro.prosthesis_telemetry_kafka;

create table if not exists bionicpro.user_report_events_cdc
(
    username String,
    patient_id String,
    full_name String,
    email String,
    country String,
    prosthesis_id String,
    prosthesis_model String,
    event_id Int64,
    event_time DateTime,
    movement_type String,
    response_time_ms Int32,
    battery_percent Int32,
    signal_quality Float64,
    updated_at DateTime
)
engine = ReplacingMergeTree(updated_at)
order by (username, prosthesis_id, event_id);

create materialized view if not exists bionicpro.mv_user_report_events_cdc
to bionicpro.user_report_events_cdc
as
select
    anyLast(p.username) as username,
    anyLast(p.patient_id) as patient_id,
    anyLast(p.full_name) as full_name,
    anyLast(p.email) as email,
    anyLast(p.country) as country,
    t.prosthesis_id,
    anyLast(p.prosthesis_model) as prosthesis_model,
    t.event_id,
    coalesce(parseDateTimeBestEffortOrNull(t.event_time), now()) as event_time,
    t.movement_type,
    t.response_time_ms,
    t.battery_percent,
    t.signal_quality,
    now() as updated_at
from bionicpro.prosthesis_telemetry_cdc as t
inner join bionicpro.crm_patients_cdc as p
    on p.prosthesis_id = t.prosthesis_id
where p.active = true
  and p.__deleted != 'true'
  and t.__deleted != 'true'
group by
    t.event_id,
    t.prosthesis_id,
    t.event_time,
    t.movement_type,
    t.response_time_ms,
    t.battery_percent,
    t.signal_quality;

create view if not exists bionicpro.user_reports_mart_cdc
as
select
    username,
    anyLast(patient_id) as patient_id,
    anyLast(full_name) as full_name,
    anyLast(email) as email,
    anyLast(country) as country,
    prosthesis_id,
    anyLast(prosthesis_model) as prosthesis_model,
    toStartOfDay(min(event_time)) as period_start,
    toStartOfDay(max(event_time)) + interval 1 day as period_end,
    count() as total_events,
    round(avg(response_time_ms), 2) as avg_response_time_ms,
    max(response_time_ms) as max_response_time_ms,
    min(battery_percent) as min_battery_percent,
    round(avg(signal_quality), 4) as avg_signal_quality,
    countIf(response_time_ms <= 100) as fast_response_events,
    round(countIf(response_time_ms <= 100) / count() * 100, 2) as response_sla_percent,
    max(updated_at) as updated_at
from bionicpro.user_report_events_cdc
group by username, prosthesis_id;
