# Архитектура

[К документации](../README.md) · [English](../en/architecture.md)

## Обзор

```mermaid
flowchart TB
    subgraph Clients
      W[Web app / PWA<br/>web/index.html + sw.js]
      A[Android app<br/>Flutter lib/ + Kotlin android/]
      AD[Admin panel<br/>admin/admin.html]
      BOT[Bots and scripts<br/>API key]
    end
    subgraph Server[Go server - server/main.go, server/netconfig.go]
      HTTP[HTTP + WebSocket on one port]
      HUB[WebSocket hub<br/>messages, typing, call signalling]
      PUSH[Push queue<br/>FCM v1 + Web Push]
      DBL[(SQLite via GORM)]
      MEDIA[(media folder)]
    end
    W --> HTTP
    A --> HTTP
    AD --> HTTP
    BOT --> HTTP
    HTTP --> HUB
    HUB --> DBL
    HTTP --> MEDIA
    HUB --> PUSH
    PUSH --> FCM[Firebase Cloud Messaging]
    PUSH --> WP[Browser push services]
    W <-. WebRTC .-> A
```

Весь бэкенд — это **одна программа на Go**, которая обслуживает:

- REST API (`/api/...`),
- конечную точку WebSocket (`/ws`),
- веб-клиент (`/` → `web/index.html`, статические файлы из `web/` и `web/external/`),
- админ-панель (`/admin`, `/admin/network`, а также JSON API `/admin/...`),
- загруженные медиафайлы (`/media/...`) и публичные страницы (`/share/<token>`).

Состояние хранится в **SQLite** (один файл, `DB_FILE`) и в **папке с медиафайлами** (`UPLOAD_DIR`). Внешней базы данных, очереди или кэша нет.

## Структура репозитория

```
server/          Go server (main.go, netconfig.go, go.mod)
web/             Web client: index.html (Vue 3 SPA), sw.js (service worker),
                 netcore.js (domain failover), external/ (vendored libraries)
admin/           admin.html (admin panel), network.html (network & domains)
lib/             Flutter app (screens, services, models, widgets, utils)
android/         Native Android layer (Kotlin) and Gradle project
docs/            This documentation and screenshots
server.env.example, netconfig.example.json   configuration templates
```

Сервер загружает `web/` и `admin/` по **относительному пути**, поэтому его нужно запускать из корня репозитория (или из папки развёртывания с такой же структурой).

## Сервер

| Задача | Реализация |
|---|---|
| HTTP-маршрутизация | Шаблоны `ServeMux` из Go 1.22+ (`GET /api/...`) |
| База данных | GORM + `glebarez/sqlite` (SQLite на чистом Go, без CGO) |
| Аутентификация | JWT (HS256), подписанный `SECRET_KEY`; сессии хранятся в базе данных, поэтому их можно просматривать и отзывать; API-ключи — это долгоживущие сессии, помеченные как API-токены |
| Реальное время | `gorilla/websocket`; один хаб хранит онлайн-соединения каждого пользователя |
| Push | Буферизованная очередь и воркер; FCM HTTP v1 с сервисным аккаунтом Google (OAuth2) и Web Push с VAPID |
| Звонки | Сервер только ретранслирует сигнализацию (offer, answer, ICE, метаданные); медиа идёт напрямую между участниками или через TURN |
| Конфигурация | Файл `server.env` + переменные окружения + настройки, хранящиеся в базе данных и редактируемые в админ-панели |
| Резервные копии | Снимок SQLite `VACUUM INTO`, папка с медиафайлами **и файлы рабочей директории сервера**, упакованные вместе в zip (см. предупреждение в разделе [Настройка сервера](server-setup.md#7-данные-резервные-копии-и-обновления)) |

### Модель данных (основные таблицы)

`User` (флаги: admin, frozen, can_call, can_edit, can_html, can_preview), `Message`, `AuthSession` (используется и для API-ключей), `InviteCode`/`InviteUse`, `Nickname` (личные имена контактов), `SharedLink`, `CallLog`, `PushLog`, `ServerSetting` (ключ/значение).

### Поток сообщения

1. Клиент отправляет `{"type":"msg", ...}` по WebSocket (или сначала `POST /api/upload` для вложений, затем сообщение с `media_url`).
2. Сервер сохраняет его и рассылает событие `msg` на открытые соединения получателя (и на другие устройства отправителя). Об отклонённом сообщении сообщается событием `msg_failed`.
3. Если сообщение отправлено не тихо, в очередь ставится push-задача: FCM для Android-сессий, Web Push для браузерных сессий.
4. Состояние прочтения передаётся событиями `read`; отправитель видит двойные галочки.

### Поток звонка

1. Звонящий отправляет `call_offer`; сервер создаёт запись в журнале звонков, пересылает offer и ставит в очередь push `call` (FCM), который будит телефон адресата и показывает полноэкранный входящий звонок.
2. Адресат отвечает `call_answer`; обе стороны обмениваются ICE-кандидатами и выполняют рукопожатие WebRTC. Клиенты получают ICE-серверы через `GET /api/rtc_config`; учётные данные TURN генерируются для каждого пользователя как HMAC от общего секрета и имеют срок действия.
3. Метаданные, например смена качества, ретранслируются через `call_meta`. Завершение звонка или пропущенный звонок записывает результат в чат как запись о звонке.

## Веб-клиент

Одностраничное приложение на **Vue 3** в одном файле (`web/index.html`) без этапа сборки. Библиотеки лежат в `web/external`. `sw.js` — это service worker (кэш + push). `netcore.js` загружается первым и оборачивает `fetch`/WebSocket, чтобы запросы переключались на резервные домены.

## Android-приложение

- **Flutter** (Dart) для интерфейса и логики: `provider` для состояния, `dio`/`http` для REST, `web_socket_channel` для реального времени, `flutter_webrtc` для звонков, `sqflite` для офлайн-кэша, `flutter_secure_storage` для токена, `firebase_messaging` для push.
- Нативный слой на **Kotlin**: `MessagingService` (обрабатывает data-сообщения FCM, будит устройство и показывает экран входящего звонка), `CallForegroundService`, установщик пакетов для тихих обновлений и method channel `ru.arturnet.mess/system` для моста между Dart и нативным кодом.
- **Shorebird** обеспечивает OTA-патчи Dart-кода «по воздуху» для релизных сборок, сделанных с помощью Shorebird CLI.

## Конечная точка сетевой конфигурации

`GET /api/netconfig` возвращает `{ "primary": "...", "domains": [...] }` и является публичной (секреты TURN она никогда не раскрывает). Клиенты опрашивают её, чтобы узнавать о резервных доменах и смене основного домена. Android-приложение **требует** наличия этой конечной точки на своём сервере. Настройте её в *Admin → Network & Domains* или отредактируйте `netconfig.json`.
