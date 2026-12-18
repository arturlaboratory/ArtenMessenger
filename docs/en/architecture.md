# Architecture

[Back to docs](../README.md) · [Русский](../ru/architecture.md)

## Overview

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

The whole backend is **one Go program** that serves:

- the REST API (`/api/...`),
- the WebSocket endpoint (`/ws`),
- the web client (`/` → `web/index.html`, static files from `web/` and `web/external/`),
- the admin panel (`/admin`, `/admin/network`, plus the `/admin/...` JSON API),
- uploaded media (`/media/...`) and public share pages (`/share/<token>`).

State lives in **SQLite** (one file, `DB_FILE`) and in a **media folder** (`UPLOAD_DIR`). There is no external database, queue or cache.

## Repository layout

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

The server loads `web/` and `admin/` by **relative path**, so it must be started from the repository root (or a deployment folder with the same layout).

## Server

| Concern | Implementation |
|---|---|
| HTTP routing | Go 1.22+ `ServeMux` patterns (`GET /api/...`) |
| Database | GORM + `glebarez/sqlite` (pure-Go SQLite, no CGO) |
| Auth | JWT (HS256) signed with `SECRET_KEY`; sessions stored in the database so they can be listed and revoked; API keys are long-lived sessions flagged as API tokens |
| Real time | `gorilla/websocket`; one hub keeps online connections per user |
| Push | A buffered queue and worker; FCM HTTP v1 using a Google service account (OAuth2) and Web Push using VAPID |
| Calls | The server only relays signalling (offers, answers, ICE, metadata); media flows peer to peer or through TURN |
| Config | `server.env` file + environment variables + settings stored in the database and editable in the admin panel |
| Backups | SQLite `VACUUM INTO` snapshot, the media folder **and the files of the server's working directory** zipped together (see the warning in [Server setup](server-setup.md#7-data-backups-and-updates)) |

### Data model (main tables)

`User` (flags: admin, frozen, can_call, can_edit, can_html, can_preview), `Message`, `AuthSession` (also used for API keys), `InviteCode`/`InviteUse`, `Nickname` (personal contact names), `SharedLink`, `CallLog`, `PushLog`, `ServerSetting` (key/value).

### Message flow

1. The client sends `{"type":"msg", ...}` over the WebSocket (or `POST /api/upload` first for attachments, then a message with `media_url`).
2. The server stores it and broadcasts a `msg` event to the open connections of the recipient (and the sender's other devices). A rejected message is reported with `msg_failed`.
3. Unless the message is sent silently, a push job is queued: FCM for Android sessions, Web Push for browser sessions.
4. Read state travels in `read` events; the sender sees double checks.

### Call flow

1. Caller sends `call_offer`; the server creates a call log entry, forwards the offer and queues a `call` push (FCM) that wakes the callee's phone and shows a full-screen incoming call.
2. Callee replies with `call_answer`; both sides exchange ICE candidates and run the WebRTC handshake. Clients fetch ICE servers from `GET /api/rtc_config`; TURN credentials are generated per user with an HMAC of a shared secret and expire.
3. Metadata such as quality changes is relayed with `call_meta`. Hang-up or a missed call writes the result into the chat as a call record.

## Web client

A single-file **Vue 3** application (`web/index.html`) without a build step. Libraries are vendored in `web/external`. `sw.js` is the service worker (cache + push). `netcore.js` is loaded first and wraps `fetch`/WebSocket so that requests fail over to backup domains.

## Android app

- **Flutter** (Dart) for UI and logic: `provider` for state, `dio`/`http` for REST, `web_socket_channel` for realtime, `flutter_webrtc` for calls, `sqflite` for the offline cache, `flutter_secure_storage` for the token, `firebase_messaging` for push.
- **Kotlin** native layer: `MessagingService` (handles FCM data messages, wakes the device and shows the incoming-call screen), `CallForegroundService`, a package installer for silent updates, and a method channel `ru.arturnet.mess/system` for the Dart ↔ native bridge.
- **Shorebird** provides over-the-air Dart code patches for release builds made with the Shorebird CLI.

## Network configuration endpoint

`GET /api/netconfig` returns `{ "primary": "...", "domains": [...] }` and is public (it never exposes TURN secrets). Clients poll it to learn about backup domains and a changed primary domain. The Android app **requires** this endpoint on its server. Configure it in *Admin → Network & Domains* or by editing `netconfig.json`.
