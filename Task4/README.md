# BionicPRO Sprint 9 - Task 4

Реализовано разделение OLTP-нагрузки CRM и отчётных выгрузок через CDC:

- `source-db` запускается с `wal_level=logical` для logical replication;
- `kafka` и `kafka-connect` добавлены в `docker-compose.yaml`;
- Debezium PostgreSQL connector описан в `debezium/postgres-source-connector.json`;
- Debezium пишет изменения CRM в Kafka topics `bionicpro.public.crm_patients` и `bionicpro.public.prosthesis_telemetry`;
- ClickHouse init SQL в `clickhouse/init/01_cdc_reports.sql` создаёт KafkaEngine-таблицы, CDC-таблицы, MaterializedView и витрину `user_reports_mart_cdc`;
- `reports-api` переведён на чтение `user_reports_mart_cdc`;
- S3/MinIO и CDN-nginx из Task3 сохранены: повторные запросы отчётов не нагружают ClickHouse.

## Запуск

```bash
./scripts/deploy.sh
```

После запуска:

- приложение: http://localhost:3000
- Keycloak: http://localhost:8080
- Airflow: http://localhost:8081
- Kafka Connect REST API: http://localhost:8083
- CDN reports: http://localhost:8088
- MinIO console: http://localhost:9003
- админ Keycloak: `admin / admin`
- админ Airflow: `admin / admin`
- MinIO: `minio / minio_password`

`deploy.sh` поднимает стек и регистрирует Debezium connector через Kafka Connect REST API.

## Проверка

```bash
./scripts/check-flow.sh
```

Скрипт выполняет smoke-сценарий: регистрирует Debezium connector, ждёт CDC snapshot в ClickHouse, вставляет новую telemetry-строку в CRM Postgres, ждёт появления данных в `user_reports_mart_cdc`, затем проверяет генерацию отчёта через `reports-api`, сохранение в S3 и раздачу JSON через CDN-nginx.

Успешный результат заканчивается строкой:

```text
Task 4 CDC smoke scenario completed successfully.
```
