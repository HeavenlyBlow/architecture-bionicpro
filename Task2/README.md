# BionicPRO Sprint 9 - Task 2

Реализован сервис отчётов:

- `source-db` имитирует CRM и telemetry DB;
- Airflow DAG `bionicpro_reports_etl` по расписанию `@hourly` собирает данные из CRM/telemetry и строит витрину `user_reports_mart`;
- ClickHouse используется как OLAP БД для готовой витрины отчётности;
- `reports-api` возвращает отчёт из OLAP без тяжёлых вычислений на запросе;
- `bionicpro-auth` проксирует `/reports` в `reports-api` только с authenticated user context;
- UI вызывает `/reports` с session cookie и скачивает JSON-отчёт.

## Запуск

```bash
./scripts/deploy.sh
```

После запуска:

- приложение: http://localhost:3000
- Keycloak: http://localhost:8080
- Airflow: http://localhost:8081
- админ Keycloak: `admin / admin`
- админ Airflow: `admin / admin`

## Проверка

```bash
./scripts/check-flow.sh
```

Скрипт выполняет smoke-сценарий: запускает Airflow ETL task, проверяет витрину в ClickHouse, вызывает `reports-api` для пользователя `prothetic1` и проверяет отказ без user context.

Успешный результат заканчивается строкой:

```text
Task 2 smoke scenario completed successfully.
```
