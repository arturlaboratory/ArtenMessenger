# API для ботов и скриптов

[К документации](../README.md) · [English](../en/api.md)

Используйте внешний API, чтобы отправлять и читать сообщения из скриптов, систем домашней автоматизации, систем оповещений и ботов. На скриншоте ниже показана учётная запись «бота», получающая через него оповещения.

<img src="../screenshots/11-web-external-bot.jpg" width="100%">

## Аутентификация

1. В админ-панели откройте **Users → `</> API`** для учётной записи, от имени которой будет действовать бот. Создайте ключ — он показывается один раз; скопируйте его.
2. Передавайте его с каждым запросом одним из способов:
   - заголовок `Authorization: Bearer <api_key>` (рекомендуется), или
   - параметр запроса `?api_token=<api_key>`.

API-ключ даёт для этих конечных точек те же права, что и собственный вход этого пользователя. Отозвать его можно в том же диалоге в любой момент.

Базовый URL: `https://your-domain`. Тела запросов и ответов — JSON, кроме загрузок.

## Конечные точки

### Список пользователей — `GET /api/ext/users`

```bash
curl -H "Authorization: Bearer $KEY" https://chat.example.com/api/ext/users
```

```json
[{"username":"alice","display_name":"Alice","avatar":"","is_online":true,"last_seen":"2026-12-17T12:00:00Z"}]
```

### Чтение переписки — `GET /api/ext/messages?with=<login>[&before_id=<id>]`

Возвращает до **50** последних неудалённых сообщений между пользователем ключа и `<login>`, от старых к новым. Чтобы листать назад, передайте наименьший известный вам `id` как `before_id`.

```bash
curl -H "Authorization: Bearer $KEY" "https://chat.example.com/api/ext/messages?with=alice"
```

### Отправка сообщения — `POST /api/ext/send`

```bash
curl -X POST https://chat.example.com/api/ext/send \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"to":"alice","text":"Server is back **online**"}'
```

| Поле | Значение |
|---|---|
| `to` (обязательное) | Логин получателя |
| `text` | Текст сообщения (допускается markdown) |
| `media_url`, `media_type` | Прикрепить ранее загруженный файл (`image`, `video`, `audio`, `file`) |

В ответе возвращается сохранённый объект сообщения. Получатель получает его в реальном времени и, в зависимости от настроек, push-уведомление.

### Загрузка файла — `POST /api/ext/upload`

`multipart/form-data` с полем `file`. Ответ — `{"url": "/media/<folder>/<name>"}`; используйте это значение как `media_url` в `send`. Ограничение размера — настройка сервера *max upload*.

```bash
curl -X POST https://chat.example.com/api/ext/upload \
  -H "Authorization: Bearer $KEY" -F "file=@photo.jpg"
```

### Удаление сообщения — `DELETE /api/ext/messages/<id>`

Удаляет сообщение по id (с теми же правилами владения, что и в приложениях).

## Пример на Python

```python
import requests

BASE = "https://chat.example.com"
H = {"Authorization": "Bearer YOUR_API_KEY"}

def say(to, text):
    r = requests.post(f"{BASE}/api/ext/send", headers=H, json={"to": to, "text": text}, timeout=10)
    r.raise_for_status()
    return r.json()

say("alice", "Backup finished ✅")
```

## Другие конечные точки, используемые официальными клиентами

Их вызывают веб- и Android-приложения. Они используют тот же bearer-токен (обычный токен входа). Это не стабильный публичный API, и он может измениться.

| Область | Конечные точки |
|---|---|
| Аутентификация | `POST /api/login`, `POST /api/logout`, `GET /api/me`, `GET/PUT/DELETE /api/sessions`, `GET /api/invite/info`, `POST /api/invite/use` |
| Чаты | `GET /api/chats`, `GET /api/messages/<user>`, `GET /api/chats_media/<user>`, `GET /api/search`, `GET /api/search_messages` |
| Профиль | `PUT /api/profile`, `GET/PUT /api/nickname`, `GET /api/avatar`, `GET /api/canhtml` |
| Файлы | `POST /api/upload`, `GET /media/...`, `POST /api/share`, `GET /share/<token>` |
| Реальное время | `GET /ws?token=…` (WebSocket) |
| Звонки | `GET /api/rtc_config`, `POST /api/calls/link_audio` |
| Push | `GET /api/push/vapid_public_key`, `POST /api/push/subscribe`, `POST /api/fcm/register`, `GET /api/push/latest`, `POST /api/push/delivered` |
| Сеть | `GET /api/netconfig` (публичная) |
| Обновления | `GET /api/server_settings` (читает информацию об обновлении APK) |

## Примечания

- Сообщения, отправленные через API, — обычные сообщения в переписке пользователя, они видны в приложениях и администраторам.
- Ограничение частоты запросов применяется только к входу по паролю; защищайте свой API-ключ как пароль.
- Предпочитайте заголовок `Authorization`: строки запроса обычно попадают в логи прокси и доступа.
