# Настройка и развёртывание сервера

[К документации](../README.md) · [English](../en/server-setup.md)

> **Статус этого руководства.** Пути, значения по умолчанию и поведение ниже были выяснены по исходному коду (`server/main.go`, `server/netconfig.go`). Мне не удалось скомпилировать сервер в среде, где писалась эта документация, поэтому пройдите руководство один раз на своей машине и создайте issue, если какой-либо шаг не совпадает.

## 1. Требования

- **Go** — версия из `server/go.mod` (на момент написания `go 1.26.2`; Go может автоматически загрузить нужный toolchain).
- Машина, доступная людям, с которыми вы хотите общаться. Для звонков и push вне вашей локальной сети нужен **домен с TLS-сертификатом**: браузеры разрешают микрофон, камеру, service worker и push только на `https://` (или `localhost`).
- Необязательно: **coturn** (ретранслятор TURN) для звонков за строгими NAT, **проект Firebase** для push на Android.

## 2. Получение кода и настройка

```bash
git clone https://github.com/<your-name>/<repo>.git
cd <repo>
cp server.env.example server.env
```

Отредактируйте `server.env`. Обязательны только две настройки — без них сервер отказывается запускаться:

| Ключ | Назначение |
|---|---|
| `SECRET_KEY` | Секрет для подписи токенов входа. Используйте длинное случайное значение: `openssl rand -hex 32`. Его изменение разлогинивает всех. |
| `DB_FILE` | Имя файла SQLite, например `messenger.db`. Создаётся при первом запуске. |

Формат файла — простые строки `KEY=VALUE` (без кавычек, **без комментариев в конце строки**). Реальные переменные окружения имеют приоритет над файлом.

### Все настройки

| Ключ | По умолчанию | Назначение |
|---|---|---|
| `APP_NAME` | `Messenger` | Название приложения, отображаемое в интерфейсе/PWA |
| `BRAND` | то же, что `APP_NAME` | Текст бренда в заголовках |
| `PORT` | `443`, если есть TLS-файлы, иначе `8000` | Порт, который слушает сервер |
| `TLS_CERT` / `TLS_KEY` | `full.pem` / `key.pem` рядом с бинарным файлом | Цепочка сертификатов и закрытый ключ |
| `CORS_ORIGINS` | пусто | Список дополнительных веб-источников (origin) через запятую, которым разрешено обращаться к API |
| `UPLOAD_DIR` | `neo_media_files` | Где хранятся загруженные файлы |
| `BACKUP_DIR` | `backups` | Куда записываются резервные копии |
| `MAX_UPLOAD_MB` | `100` | Ограничение размера загрузки (также редактируется в админ-панели) |
| `SESSION_MAX_DAYS` | `1095` | Сколько времени сессия остаётся действительной |
| `MEDIA_PAGE_SIZE`, `EXPORT_PAGE_SIZE` | `100`, `400` | Размеры страниц в каталоге медиа / экспорте админ-панели |
| `STUN_URL` | `stun:stun.l.google.com:19302` | STUN-сервер(ы), через пробел или запятую |
| `TURN_URL`, `TURN_SECRET` | пусто | URL ретранслятора(ов) TURN и общий секрет, см. [Звонки](calls.md) |
| `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT` | пусто | Ключи Web Push, см. [Push](push-notifications.md) |
| `FCM_PROJECT_ID`, `FCM_SERVICE_ACCOUNT_FILE` | пусто, `service.json` | Push для Android, см. [Push](push-notifications.md) |

Флаги командной строки `-port`, `-cert`, `-key` и `-turn-url` переопределяют соответствующие переменные.

## 3. Сборка и запуск

```bash
cd server
go build -o ../arten-server .
cd ..
./arten-server          # запускайте из корня репозитория
```

Почему из корня? Сервер читает `server.env`, `web/index.html` и `admin/admin.html` относительно текущей директории.

Вывод в консоль сообщает, отдаёт ли сервер `HTTPS` или обычный `HTTP` и на каком порту.

### Первый запуск

- База данных и таблицы создаются автоматически.
- Если пользователя `admin` нет, создаётся пользователь с паролем **`admin`** и полными правами.
- **Войдите на `/` (или `/admin`) и сразу смените пароль.**

## 4. Создание пользователей

1. Откройте `https://your-domain/admin` и войдите как `admin`.
2. **Users → create**: введите логин и пароль. Новые учётные записи могут совершать звонки, но не могут редактировать сообщения, отправлять HTML и видеть живые предпросмотры, пока вы не включите эти права.
3. Предоставьте человеку доступ: либо отправьте ему логин и пароль, либо нажмите кнопку *invite* рядом с пользователем, чтобы сгенерировать ссылку или код для входа (задайте максимальное число использований и срок действия).

## 5. Варианты HTTPS

**Вариант A — TLS завершает сам сервер.** Положите цепочку сертификатов и ключ рядом с бинарным файлом как `full.pem` и `key.pem` (или задайте `TLS_CERT` / `TLS_KEY`). Тогда сервер слушает порт 443. Для привязки к порту 443 нужны права root или capability: `sudo setcap 'cap_net_bind_service=+ep' ./arten-server`.

**Вариант B — обратный прокси (рекомендуется).** Запустите сервер по обычному HTTP на локальном порту (`PORT=8000`, без файлов `.pem`) и поручите TLS nginx/Caddy. Для `/ws` должно быть включено обновление до WebSocket, а прокси должен передавать IP клиента в `X-Forwarded-For` (сервер использует его для ограничения частоты запросов и списка сессий).

```nginx
server {
    listen 443 ssl http2;
    server_name chat.example.com;
    ssl_certificate     /etc/letsencrypt/live/chat.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/chat.example.com/privkey.pem;

    client_max_body_size 2g;          # должно быть >= MAX_UPLOAD_MB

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

Эквивалент для Caddy: `chat.example.com { reverse_proxy 127.0.0.1:8000 }` (WebSocket работает «из коробки»).

> Поскольку сервер доверяет первому значению `X-Forwarded-For`, **никогда не открывайте порт с обычным HTTP напрямую в интернет**, если он стоит за прокси; клиент сможет подделать свой IP и обойти ограничение частоты входа.

## 6. Запуск как службы (systemd)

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

В `/opt/arten` должны находиться `arten-server`, `server.env`, `web/`, `admin/` (а позже — `service.json`, `netconfig.json`, база данных и папка с медиафайлами).

## 7. Данные, резервные копии и обновления

Что копировать: `DB_FILE`, папку `UPLOAD_DIR`, `server.env`, `netconfig.json`, `service.json`.

- **Admin → Backups** создаёт zip в `BACKUP_DIR`, содержащий согласованный снимок базы данных (SQLite `VACUUM INTO`), все загруженные медиафайлы и копию **каждого файла рабочей директории сервера** (`project/...`: бинарный файл, `web/`, `admin/`, `server.env`, `netconfig.json`, `service.json`, сертификаты, …). Там же можно скачивать, восстанавливать, импортировать или удалять резервные копии.

  > ⚠️ **Поэтому архивы резервных копий содержат ваши секреты** (`SECRET_KEY`, ключ сервисного аккаунта Firebase, закрытый ключ TLS). Обращайтесь с ними как с паролями: никогда не выкладывайте их в публичные места и храните в зашифрованном виде.
- **Admin → Export** собирает офлайн-архив HTML из выбранных бесед.
- Чтобы обновить сервер: получите изменения (pull), пересоберите, перезапустите. Схема мигрируется автоматически при запуске; сначала сделайте резервную копию.

## 8. Настройки, которые можно менять во время работы

*Admin → Parameters* (хранятся в базе данных, применяются сразу): максимальный размер загрузки, срок жизни сессии, ограничение по неактивности, включение/выключение записи звонков, STUN/TURN и информация об обновлении Android.
*Admin → Server* редактирует ключи `server.env`; эти изменения применяются **после перезапуска**. Секретные поля, оставленные пустыми, сохраняют текущее значение.

## Резервные домены (failover)

*Admin → Network & Domains* записывает `netconfig.json` (см. `netconfig.example.json`):

```json
{
  "primary": "chat.example.com",
  "domains": ["backup.example.com"],
  "turn": { "stun": "stun:stun.l.google.com:19302", "url": "", "secret": "", "ttl_hours": 24 },
  "ice": []
}
```

- `primary` + `domains` публикуются на публичной конечной точке `GET /api/netconfig`; клиенты пробуют их по порядку и запоминают рабочий. Если вы меняете основной домен, клиенты следуют за ним автоматически и сохраняют старый как запасной.
- `turn` переопределяет `TURN_URL`/`TURN_SECRET`/`STUN_URL` из `server.env`.
- `ice` перечисляет дополнительные серверы STUN/TURN, добавляемые как запасные (`{"urls": "...", "username": "...", "credential": "..."}`).

## Устранение неполадок

См. [FAQ](faq.md).
