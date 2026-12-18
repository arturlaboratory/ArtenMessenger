# Server setup and deployment

[Back to docs](../README.md) · [Русский](../ru/server-setup.md)

> **Status of this guide.** Paths, defaults and behaviour below were read from the source code (`server/main.go`, `server/netconfig.go`). I could not compile the server in the environment where this documentation was written, so run through it once on your machine and open an issue if a step does not match.

## 1. Requirements

- **Go** — the version in `server/go.mod` (`go 1.26.2` at the time of writing; Go can download the right toolchain automatically).
- A machine reachable by the people you want to chat with. For calls and push outside your LAN you need a **domain with a TLS certificate**: browsers only allow microphone, camera, service workers and push on `https://` (or `localhost`).
- Optional: **coturn** (TURN relay) for calls behind strict NATs, a **Firebase project** for Android push.

## 2. Get the code and configure

```bash
git clone https://github.com/<your-name>/<repo>.git
cd <repo>
cp server.env.example server.env
```

Edit `server.env`. Only two settings are mandatory — the server refuses to start without them:

| Key | Meaning |
|---|---|
| `SECRET_KEY` | Secret used to sign login tokens. Use a long random value: `openssl rand -hex 32`. Changing it signs everybody out. |
| `DB_FILE` | SQLite file name, e.g. `messenger.db`. Created on first start. |

The file format is plain `KEY=VALUE` per line (no quotes, **no trailing comments**). Real environment variables take priority over the file.

### All settings

| Key | Default | Meaning |
|---|---|---|
| `APP_NAME` | `Messenger` | Application name shown in the UI/PWA |
| `BRAND` | same as `APP_NAME` | Brand text in headers |
| `PORT` | `443` if TLS files exist, else `8000` | Listening port |
| `TLS_CERT` / `TLS_KEY` | `full.pem` / `key.pem` next to the binary | Certificate chain and private key |
| `CORS_ORIGINS` | empty | Comma-separated list of extra web origins allowed to call the API |
| `UPLOAD_DIR` | `neo_media_files` | Where uploaded files are stored |
| `BACKUP_DIR` | `backups` | Where backups are written |
| `MAX_UPLOAD_MB` | `100` | Upload size limit (also editable in the admin panel) |
| `SESSION_MAX_DAYS` | `1095` | How long a session stays valid |
| `MEDIA_PAGE_SIZE`, `EXPORT_PAGE_SIZE` | `100`, `400` | Page sizes in the admin media catalog / export |
| `STUN_URL` | `stun:stun.l.google.com:19302` | STUN server(s), space- or comma-separated |
| `TURN_URL`, `TURN_SECRET` | empty | TURN relay URL(s) and shared secret, see [Calls](calls.md) |
| `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT` | empty | Web Push keys, see [Push](push-notifications.md) |
| `FCM_PROJECT_ID`, `FCM_SERVICE_ACCOUNT_FILE` | empty, `service.json` | Android push, see [Push](push-notifications.md) |

Command-line flags `-port`, `-cert`, `-key` and `-turn-url` override the matching variables.

## 3. Build and run

```bash
cd server
go build -o ../arten-server .
cd ..
./arten-server          # run from the repository root
```

Why from the root? The server reads `server.env`, `web/index.html` and `admin/admin.html` relative to the current directory.

Console output tells you whether it is serving `HTTPS` or plain `HTTP` and on which port.

### First start

- The database and tables are created automatically.
- If no user called `admin` exists, one is created with password **`admin`** and full rights.
- **Sign in at `/` (or `/admin`) and change the password right away.**

## 4. Create people

1. Open `https://your-domain/admin` and sign in as `admin`.
2. **Users → create**: enter a login and a password. New accounts can make calls and cannot edit, send HTML or see live previews until you enable those permissions.
3. Give the person access: either send the login and password, or press the *invite* button next to the user to generate a login link or code (set maximum uses and an expiry date).

## 5. HTTPS options

**Option A — the server terminates TLS.** Put your certificate chain and key next to the binary as `full.pem` and `key.pem` (or set `TLS_CERT` / `TLS_KEY`). The server then listens on 443. Binding port 443 needs root or the capability: `sudo setcap 'cap_net_bind_service=+ep' ./arten-server`.

**Option B — reverse proxy (recommended).** Run the server in plain HTTP on a local port (`PORT=8000`, no `.pem` files) and let nginx/Caddy handle TLS. WebSocket upgrade must be enabled for `/ws`, and the proxy should pass the client IP in `X-Forwarded-For` (the server uses it for rate limiting and the session list).

```nginx
server {
    listen 443 ssl http2;
    server_name chat.example.com;
    ssl_certificate     /etc/letsencrypt/live/chat.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/chat.example.com/privkey.pem;

    client_max_body_size 2g;          # must be >= MAX_UPLOAD_MB

    location / {
        proxy_pass http://127.0.0.1:8000;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 3600s;
        proxy_request_buffering off;
    }
}
```

Caddy equivalent: `chat.example.com { reverse_proxy 127.0.0.1:8000 }` (WebSocket works out of the box).

> Because the server trusts the first `X-Forwarded-For` value, **never expose the plain-HTTP port directly to the internet** when it sits behind a proxy; a client could spoof its IP and bypass the login rate limit.

## 6. Run as a service (systemd)

```ini
# /etc/systemd/system/arten.service
[Unit]
Description=ARTEN Messenger
After=network.target

[Service]
WorkingDirectory=/opt/arten
ExecStart=/opt/arten/arten-server
Restart=always
User=arten

[Install]
WantedBy=multi-user.target
```

```bash
sudo systemctl daemon-reload
sudo systemctl enable --now arten
journalctl -u arten -f
```

`/opt/arten` must contain `arten-server`, `server.env`, `web/`, `admin/` (and later `service.json`, `netconfig.json`, the database and media folder).

## 7. Data, backups and updates

What to back up: the `DB_FILE`, the `UPLOAD_DIR` folder, `server.env`, `netconfig.json`, `service.json`.

- **Admin → Backups** creates a zip in `BACKUP_DIR` containing a consistent database snapshot (SQLite `VACUUM INTO`), all uploaded media, and a copy of **every file in the server's working directory** (`project/...`: binary, `web/`, `admin/`, `server.env`, `netconfig.json`, `service.json`, certificates, …). You can download, restore, import or delete backups there.

  > ⚠️ **Backup archives therefore contain your secrets** (`SECRET_KEY`, the Firebase service-account key, TLS private key). Treat them like passwords: never upload them to public places and store them encrypted.
- **Admin → Export** builds an offline HTML archive of selected conversations.
- To update the server: pull, rebuild, restart. The schema is migrated automatically on start; make a backup first.

## 8. Settings you can change at runtime

*Admin → Parameters* (stored in the database, applied immediately): maximum upload size, session lifetime, inactivity limit, call recording on/off, STUN/TURN, and the Android update info.
*Admin → Server* edits the keys of `server.env`; those changes apply **after a restart**. Secret fields left empty keep their current value.

## Domain failover

*Admin → Network & Domains* writes `netconfig.json` (see `netconfig.example.json`):

```json
{
  "primary": "chat.example.com",
  "domains": ["backup.example.com"],
  "turn": { "stun": "stun:stun.l.google.com:19302", "url": "", "secret": "", "ttl_hours": 24 },
  "ice": []
}
```

- `primary` + `domains` are published at the public `GET /api/netconfig`; clients try them in order and remember the working one. If you change the primary domain, clients follow automatically and keep the old one as a fallback.
- `turn` overrides `TURN_URL`/`TURN_SECRET`/`STUN_URL` from `server.env`.
- `ice` lists extra STUN/TURN servers added as a fallback (`{"urls": "...", "username": "...", "credential": "..."}`).

## Troubleshooting

See the [FAQ](faq.md).
