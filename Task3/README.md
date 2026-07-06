# BionicPRO Sprint 9 - Task 3

Реализовано снижение нагрузки на OLAP БД для сервиса отчётов:

- `source-db` имитирует CRM и telemetry DB;
- Airflow DAG `bionicpro_reports_etl` по расписанию `@hourly` собирает данные из CRM/telemetry и строит витрину `user_reports_mart`;
- ClickHouse используется как OLAP БД для готовой витрины отчётности;
- `reports-api` сначала проверяет готовый отчёт в S3-совместимом MinIO;
- при cache miss `reports-api` читает ClickHouse, сохраняет JSON-отчёт в MinIO и возвращает CDN URL;
- `cdn-nginx` раздаёт отчёты из MinIO через reverse proxy с `proxy_cache`;
- `bionicpro-auth` проксирует `/reports` в `reports-api` только с authenticated user context;
- UI вызывает `/reports` с session cookie и скачивает JSON-отчёт по CDN-ссылке.

## Запуск

```bash
./scripts/deploy.sh
```

После запуска:

- приложение: http://localhost:3000
- Keycloak: http://localhost:8080
- Airflow: http://localhost:8081
- CDN reports: http://localhost:8088
- MinIO console: http://localhost:9003
- админ Keycloak: `admin / admin`
- админ Airflow: `admin / admin`
- MinIO: `minio / minio_password`

## Проверка

```bash
./scripts/check-flow.sh
```

Скрипт выполняет smoke-сценарий: запускает Airflow ETL task, проверяет витрину в ClickHouse, удаляет старый объект отчёта из MinIO, вызывает `reports-api` дважды и проверяет, что первый запрос создаёт объект в S3, второй отдаёт cache hit, а CDN URL раздаёт JSON через nginx.

Успешный результат заканчивается строкой:

```text
Task 3 smoke scenario completed successfully.
```
