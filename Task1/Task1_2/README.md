# BionicPRO Sprint 9

Реализованы задания 2-6:

- добавлен `api-gateway` на nginx;
- добавлен `bionicpro-auth` как BFF/session-сервис: OAuth2 Code + PKCE, серверное хранение access/refresh token, `HttpOnly Secure` cookie, refresh token flow и ротация session id;
- добавлен отдельный `profile-service` на C# ASP.NET Minimal API с PostgreSQL;
- обновлён Keycloak: PKCE, access token 120 секунд, refresh token rotation, обязательный OTP, LDAP federation, Yandex ID broker;
- фронтенд больше не получает токены Keycloak и работает только через session cookie.

## Запуск

```bash
./scripts/deploy.sh
```

После запуска:

- приложение: http://localhost:3000
- Keycloak: http://localhost:8080
- админ Keycloak: `admin / admin`

## Проверка

```bash
./scripts/check-flow.sh
```

Скрипт выполняет smoke-сценарий: создаёт временного пользователя, проходит login + OTP, получает backend session cookie, скачивает защищённый отчёт, проверяет ротацию session id и сохранение профиля в `profile-service`.

Успешный результат заканчивается строкой:

```text
Smoke scenario completed successfully.
```
