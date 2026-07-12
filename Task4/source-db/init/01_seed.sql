create table if not exists crm_patients (
    patient_id text primary key,
    username text not null unique,
    full_name text not null,
    email text not null,
    country text not null,
    prosthesis_id text not null,
    prosthesis_model text not null,
    active boolean not null default true
);

alter role source_user with replication;

create table if not exists prosthesis_telemetry (
    event_id bigserial primary key,
    prosthesis_id text not null,
    event_time timestamptz not null,
    movement_type text not null,
    response_time_ms integer not null,
    battery_percent integer not null,
    signal_quality numeric(5, 2) not null
);

insert into crm_patients (
    patient_id,
    username,
    full_name,
    email,
    country,
    prosthesis_id,
    prosthesis_model,
    active
)
values
    ('patient-001', 'prothetic1', 'Prothetic One', 'prothetic1@example.com', 'RU', 'prosthesis-prothetic1', 'BionicPRO Arm v2', true),
    ('patient-002', 'prothetic2', 'Prothetic Two', 'prothetic2@example.com', 'RU', 'prosthesis-prothetic2', 'BionicPRO Arm v2', true),
    ('patient-003', 'prothetic3', 'Prothetic Three', 'prothetic3@example.com', 'RU', 'prosthesis-prothetic3', 'BionicPRO Hand v1', true)
on conflict (patient_id) do nothing;

insert into prosthesis_telemetry (
    prosthesis_id,
    event_time,
    movement_type,
    response_time_ms,
    battery_percent,
    signal_quality
)
values
    ('prosthesis-prothetic1', now() - interval '5 hour', 'grip', 82, 91, 0.95),
    ('prosthesis-prothetic1', now() - interval '4 hour', 'release', 88, 88, 0.93),
    ('prosthesis-prothetic1', now() - interval '3 hour', 'rotate', 91, 84, 0.90),
    ('prosthesis-prothetic2', now() - interval '5 hour', 'grip', 96, 76, 0.88),
    ('prosthesis-prothetic2', now() - interval '4 hour', 'release', 101, 73, 0.84),
    ('prosthesis-prothetic2', now() - interval '3 hour', 'rotate', 94, 70, 0.89),
    ('prosthesis-prothetic3', now() - interval '5 hour', 'grip', 74, 65, 0.97),
    ('prosthesis-prothetic3', now() - interval '4 hour', 'release', 79, 63, 0.96),
    ('prosthesis-prothetic3', now() - interval '3 hour', 'pinch', 83, 61, 0.94);
