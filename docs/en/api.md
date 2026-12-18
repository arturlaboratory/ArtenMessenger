# Bot and script API

[Back to docs](../README.md) · [Русский](../ru/api.md)

Use the external API to send and read messages from scripts, home-automation, alert systems and bots. The screenshot below shows a "bot" account that receives alerts through it.

<img src="../screenshots/11-web-external-bot.jpg" width="100%">

## Authentication

1. In the admin panel open **Users → `</> API`** for the account the bot will act as. Create a key — it is shown once; copy it.
2. Send it with every request, either way:
   - header `Authorization: Bearer <api_key>` (recommended), or
   - query parameter `?api_token=<api_key>`.

An API key has the same rights as that user's own login for these endpoints. Revoke it in the same dialog at any time.

Base URL: `https://your-domain`. Request and response bodies are JSON except uploads.

## Endpoints

### List users — `GET /api/ext/users`

```bash
curl -H "Authorization: Bearer $KEY" https://chat.example.com/api/ext/users
```

```json
[{"username":"alice","display_name":"Alice","avatar":"","is_online":true,"last_seen":"2026-12-17T12:00:00Z"}]
```

### Read a conversation — `GET /api/ext/messages?with=<login>[&before_id=<id>]`

Returns up to **50** latest non-deleted messages between the key's user and `<login>`, oldest first. Pass the smallest `id` you have as `before_id` to page backwards.

```bash
curl -H "Authorization: Bearer $KEY" "https://chat.example.com/api/ext/messages?with=alice"
```

### Send a message — `POST /api/ext/send`

```bash
curl -X POST https://chat.example.com/api/ext/send \
  -H "Authorization: Bearer $KEY" -H "Content-Type: application/json" \
  -d '{"to":"alice","text":"Server is back **online**"}'
```

| Field | Meaning |
|---|---|
| `to` (required) | Recipient login |
| `text` | Message text (markdown allowed) |
| `media_url`, `media_type` | Attach a file previously uploaded (`image`, `video`, `audio`, `file`) |

The response is the stored message object. The recipient gets it in real time and, depending on settings, a push notification.

### Upload a file — `POST /api/ext/upload`

`multipart/form-data` with a field named `file`. The response is `{"url": "/media/<folder>/<name>"}`; use that value as `media_url` in `send`. The size limit is the server's *max upload* setting.

```bash
curl -X POST https://chat.example.com/api/ext/upload \
  -H "Authorization: Bearer $KEY" -F "file=@photo.jpg"
```

### Delete a message — `DELETE /api/ext/messages/<id>`

Deletes a message by id (subject to the same ownership rules as in the apps).

## Python example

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

## Other endpoints used by the official clients

These are what the web and Android apps call. They use the same bearer token (a normal login token). They are not a stable public API and may change.

| Area | Endpoints |
|---|---|
| Auth | `POST /api/login`, `POST /api/logout`, `GET /api/me`, `GET/PUT/DELETE /api/sessions`, `GET /api/invite/info`, `POST /api/invite/use` |
| Chats | `GET /api/chats`, `GET /api/messages/<user>`, `GET /api/chats_media/<user>`, `GET /api/search`, `GET /api/search_messages` |
| Profile | `PUT /api/profile`, `GET/PUT /api/nickname`, `GET /api/avatar`, `GET /api/canhtml` |
| Files | `POST /api/upload`, `GET /media/...`, `POST /api/share`, `GET /share/<token>` |
| Realtime | `GET /ws?token=…` (WebSocket) |
| Calls | `GET /api/rtc_config`, `POST /api/calls/link_audio` |
| Push | `GET /api/push/vapid_public_key`, `POST /api/push/subscribe`, `POST /api/fcm/register`, `GET /api/push/latest`, `POST /api/push/delivered` |
| Network | `GET /api/netconfig` (public) |
| Updates | `GET /api/server_settings` (reads APK update info) |

## Notes

- Messages sent through the API are normal messages in the user's conversation, visible in the apps and to administrators.
- Rate limiting is applied to password login only; protect your API key like a password.
- Prefer the `Authorization` header: query strings tend to end up in proxy and access logs.
