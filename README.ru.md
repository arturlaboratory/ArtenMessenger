<div align="center">

<img src="docs/logo.png" alt="Логотип ARTEN Messenger" width="160" height="160">

# ARTEN Messenger

**Мессенджер, который вы полностью контролируете: чаты, голосовые и видеозвонки, файлы, markdown, веб-приложение, Android-приложение, PWA для iOS и мощная админ-панель.**

Один бинарник на Go · SQLite · веб-клиент на Vue 3 · Android на Flutter · звонки на WebRTC

![Go](https://img.shields.io/badge/server-Go-00ADD8?logo=go&logoColor=white)
![Vue](https://img.shields.io/badge/web-Vue%203-42b883?logo=vuedotjs&logoColor=white)
![Flutter](https://img.shields.io/badge/android-Flutter-02569B?logo=flutter&logoColor=white)
![WebRTC](https://img.shields.io/badge/calls-WebRTC-333333?logo=webrtc&logoColor=white)
![SQLite](https://img.shields.io/badge/db-SQLite-003B57?logo=sqlite&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-green)

[English](README.md) · **Русский** · [Документация](docs/README.md)

</div>

---

## 📞 Видео- и голосовые звонки, которые просто работают

Прямые WebRTC-звонки между браузером, Android и iOS (PWA) с поддержкой STUN/TURN, переключением качества на лету (**MAX / HD / SD / LD**), сменой камеры, управлением динамиком, демонстрацией экрана из браузера, историей звонков в чате и необязательной записью звонков на сервере.

<table>
  <tr>
    <td colspan="2" align="center">
      <img src="docs/screenshots/video-call-web.png" alt="Видеозвонок в веб-клиенте" width="100%"><br>
      <sub><b>Веб-клиент</b>: видеозвонок на весь экран, индикатор типа соединения (UDP / TURN) и кнопки управления</sub>
    </td>
  </tr>
  <tr>
    <td width="62%" align="center">
      <img src="docs/screenshots/video-call-android-landscape.png" alt="Видеозвонок на Android, горизонтально" width="100%"><br>
      <sub><b>Android</b>: горизонтальный звонок с плавающей панелью управления</sub>
    </td>
    <td width="38%" align="center">
      <img src="docs/screenshots/video-call-android-portrait.png" alt="Видеозвонок на Android, вертикально" width="100%"><br>
      <sub><b>Android</b>: вертикальный звонок с перетаскиваемым превью своей камеры</sub>
    </td>
  </tr>
</table>

Остальные экраны звонков: [входящий](docs/screenshots/17-android-incoming-call.jpg) · [исходящий](docs/screenshots/26-android-outgoing-call.jpg) · [настройки звонков](docs/screenshots/27-android-call-settings.jpg) · [записи звонков в чате](docs/screenshots/23-web-call-recordings.jpg) · [журнал звонков в админке](docs/screenshots/24-admin-calls.jpg)

---

## ✨ Возможности

| | |
|---|---|
| 💬 **Чат в реальном времени** | Доставка по WebSocket, индикатор набора, отметки о прочтении, ответ / правка / удаление / пересылка, черновики, очередь отправки без сети на Android |
| ✍️ **Живое превью набора** | Собеседник видит, как появляется ваше сообщение, **ещё до нажатия «Отправить»**, если ему включено право *Preview* ([скриншот](docs/screenshots/45-android-typing-preview.jpg)) |
| 📝 **Markdown и таблицы** | Жирный, курсив, зачёркнутый, код, цитаты, списки, заголовки, таблицы GFM; вывод очищается через DOMPurify |
| 🔗 **Встраиваемый контент** | Ссылки на YouTube и посты Telegram превращаются в карточки; пользователи с правом HTML могут отправлять HTML-сообщения |
| 📎 **Файлы и медиа** | Фото, видео, аудио, любые файлы; голосовые сообщения; запись видеосообщений; публичные ссылки на вложения |
| 🔕 **Тихая отправка** | Отправка без push-уведомления (долгое нажатие на «Отправить» в Android-приложении) |
| 🔎 **Поиск** | Поиск людей по имени или логину, поиск внутри чата, переход к дате |
| 🏷️ **Личные имена** | Для каждого контакта можно задать своё имя, видимое только вам |
| 📱 **Три клиента** | Веб-приложение, Android-приложение (Flutter), устанавливаемое PWA для iOS и десктопа |
| 🔔 **Push-уведомления** | Web Push (VAPID) для браузеров и PWA на iOS; Firebase Cloud Messaging для Android |
| 🔄 **Самообновление** | Android-приложение обновляется с вашего сервера (APK с проверкой SHA-256) и поддерживает OTA-патчи Shorebird |
| 🌐 **Резервные домены** | Клиенты сами переключаются между основным и запасными доменами |
| 🛠️ **Админ-панель** | Пользователи, права, сессии, API-ключи, каталог медиа, журнал и записи звонков, бэкапы, экспорт в HTML, публикация APK, настройки сервера на лету |
| 🤖 **API для ботов и скриптов** | Отправка и чтение сообщений по API-ключу, например мосты уведомлений ([скриншот](docs/screenshots/11-web-external-bot.jpg)) |
| 🗃️ **Данные ваши** | Один файл SQLite и одна папка с медиа. Бэкапы и офлайн-экспорт из админки |

---

## 🖼️ Скриншоты

> Все личные данные (имена, IP-адреса, домены, ключи, личные сообщения) на скриншотах размыты.

### Веб-клиент

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/03-web-markdown-date-search.jpg" alt="Markdown и поиск по дате"><br><sub>Markdown-форматирование и переход к дате</sub></td>
    <td width="50%"><img src="docs/screenshots/04-web-markdown-tables.jpg" alt="Таблицы markdown"><br><sub>Таблицы GFM в сообщении</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/02-web-embedded-html.jpg" alt="Встроенный пост Telegram"><br><sub>Карточка встроенного поста Telegram</sub></td>
    <td><img src="docs/screenshots/25-web-chat-media.jpg" alt="Фото в чате"><br><sub>Фото и медиа в переписке</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/36-web-video-in-chat.jpg" alt="Видео в чате"><br><sub>Видео в чате</sub></td>
    <td><img src="docs/screenshots/33-web-silent-send.jpg" alt="Параметры отправки"><br><sub>Параметры отправки (тихая отправка)</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/23-web-call-recordings.jpg" alt="Записи звонков в чате"><br><sub>Записи звонков с отдельными дорожками участников</sub></td>
    <td><img src="docs/screenshots/39-web-sessions.jpg" alt="Сеансы"><br><sub>Настройки → Сеансы: все устройства, где выполнен вход</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/08-web-personal-name.jpg" alt="Личное имя"><br><sub>Личное имя контакта, видимое только вам</sub></td>
    <td><img src="docs/screenshots/11-web-external-bot.jpg" alt="Бот внешних уведомлений"><br><sub>Бот-аккаунт, доставляющий внешние уведомления через API</sub></td>
  </tr>
</table>

### Android-приложение

<table>
  <tr>
    <td width="25%"><img src="docs/screenshots/18-android-home.jpg" alt="Главный экран"><br><sub>Главный экран</sub></td>
    <td width="25%"><img src="docs/screenshots/45-android-typing-preview.jpg" alt="Превью набора"><br><sub>Живое превью неотправленного сообщения</sub></td>
    <td width="25%"><img src="docs/screenshots/43-android-chat-calls.jpg" alt="Звонки в чате"><br><sub>Записи звонков в чате</sub></td>
    <td width="25%"><img src="docs/screenshots/34-android-bot-chat.jpg" alt="Чат с ботом"><br><sub>Чат с ботом</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/17-android-incoming-call.jpg" alt="Входящий звонок"><br><sub>Экран входящего звонка</sub></td>
    <td><img src="docs/screenshots/37-android-push.jpg" alt="Push-уведомление"><br><sub>Push-уведомление</sub></td>
    <td><img src="docs/screenshots/30-android-profile.jpg" alt="Профиль"><br><sub>Профиль и права доступа</sub></td>
    <td><img src="docs/screenshots/29-android-sessions.jpg" alt="Сессии"><br><sub>Активные сессии</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/27-android-call-settings.jpg" alt="Настройки звонков"><br><sub>Настройки звонков</sub></td>
    <td><img src="docs/screenshots/41-android-permissions.jpg" alt="Разрешения"><br><sub>Помощник по разрешениям</sub></td>
    <td><img src="docs/screenshots/28-android-app-info.jpg" alt="О приложении и обновления"><br><sub>О приложении, OTA и обновления APK</sub></td>
    <td><img src="docs/screenshots/40-android-network-stats.jpg" alt="Статистика сети"><br><sub>Статистика сети</sub></td>
  </tr>
</table>

### iOS (установленное PWA)

<table>
  <tr>
    <td width="33%"><img src="docs/screenshots/05-ios-pwa-push.jpg" alt="Push на iOS"><br><sub>Web Push на экране блокировки iOS</sub></td>
    <td width="33%"><img src="docs/screenshots/06-ios-pwa-icon-badge.jpg" alt="Бейдж на iOS"><br><sub>Иконка на домашнем экране с бейджем</sub></td>
    <td width="33%"><img src="docs/screenshots/07-ios-pwa-chat.jpg" alt="Чат на iOS"><br><sub>Чат в установленном PWA</sub></td>
  </tr>
</table>

### Админ-панель

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/14-admin-users.jpg" alt="Пользователи"><br><sub>Пользователи и индивидуальные права</sub></td>
    <td width="50%"><img src="docs/screenshots/24-admin-calls.jpg" alt="Звонки"><br><sub>Журнал звонков с записями</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/16-admin-media.jpg" alt="Каталог медиа"><br><sub>Каталог файлов и медиа</sub></td>
    <td><img src="docs/screenshots/35-admin-backups.jpg" alt="Бэкапы"><br><sub>Резервные копии</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/13-admin-apk-update.jpg" alt="Обновление APK"><br><sub>Публикация обновления Android</sub></td>
    <td><img src="docs/screenshots/31-admin-network.jpg" alt="Сеть"><br><sub>Сеть и домены (резервирование, TURN)</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/38-admin-env.jpg" alt="Настройки сервера"><br><sub>Настройки сервера прямо в браузере</sub></td>
    <td><img src="docs/screenshots/10-admin-api-keys.jpg" alt="API-ключи"><br><sub>API-ключи для ботов и скриптов</sub></td>
  </tr>
</table>

Полный набор скриншотов лежит в [`docs/screenshots/`](docs/screenshots/).

---

## 🚀 Быстрый старт

Выберите путь под свою задачу.

### Путь A. Попробовать Android-приложение (2 минуты)

1. Откройте страницу [**Releases**](../../releases) и скачайте `ARTEN-Android-<версия>.apk` (SHA-256 указан в описании релиза).
2. Разрешите установку из неизвестных источников для браузера или файлового менеджера и установите APK.
3. На экране входа нажмите **плашку сервера в правом верхнем углу**, выберите готовый вариант или введите **любой адрес сервера** (например, `https://chat.example.com`), нажмите «Проверить», затем «Применить».
4. Войдите с аккаунтом, созданным администратором этого сервера.

> ℹ️ **Один APK — любой сервер.** На экране входа есть выбор сервера, поэтому готовый APK работает с **вашим собственным сервером ARTEN**: для чата, медиа и звонков пересобирать ничего не нужно. Аккаунты создаёт только администратор сервера; чтобы попробовать демо-сервер автора, создайте issue с заголовком **«Demo access request»**.
>
> ⚠️ **Единственное исключение — push-уведомления.** Они идут через **Firebase-проект автора**, поэтому работают только когда приложение подключено к серверу автора. На любом другом сервере приложение работает, пока открыто, но закрытое приложение уведомлений не получит. Чтобы push работали на вашем сервере, соберите приложение сами со своими ключами Firebase: [Путь C](#путь-c-собрать-android-приложение-со-своими-ключами-firebase-для-push) и [Как работают push](#-как-работают-push-уведомления).

### Путь B. Запустить свой сервер (5 минут)

Нужно: Go (версия указана в `server/go.mod`) и домен с TLS, если вы хотите звонки и push не только в локальной сети.

```bash
git clone https://github.com/<ваш-логин>/<репозиторий>.git
cd <репозиторий>

cp server.env.example server.env
# отредактируйте server.env: задайте SECRET_KEY (openssl rand -hex 32) и DB_FILE

cd server && go build -o ../arten-server . && cd ..
./arten-server            # запускать из корня репозитория (сервер отдаёт ./web и ./admin)
```

Откройте `http://localhost:8000` (или `https://ваш-домен`, если рядом с бинарником лежат `full.pem` и `key.pem`) и войдите как **`admin` / `admin`**. **Сразу смените пароль**: этот аккаунт создаётся автоматически при первом запуске.

Дальше: `/admin` → *Пользователи* → создайте аккаунты → отправьте людям ссылку для входа (*инвайт*) или логин с паролем. Полное руководство: [Установка сервера](docs/ru/server-setup.md).

### Путь C. Собрать Android-приложение со своими ключами Firebase (для push)

```bash
flutter pub get
# 1. создайте свой проект Firebase, добавьте Android-приложение, скачайте google-services.json -> android/app/
# 2. создайте lib/firebase_options.dart из lib/firebase_options.dart.example (или выполните `flutterfire configure`)
# 3. (по желанию) задайте свой сервер по умолчанию в lib/utils/net_config.dart (`defaultMain`) и список в lib/screens/login_screen.dart
# 4. соберите:
flutter build apk --release
```

Пошаговая инструкция со всеми файлами и идентификаторами, которые нужно изменить: [Руководство по Android-приложению](docs/ru/android-app.md).

---

## 🔔 Как работают push-уведомления

Push единственное, что нельзя «поделить» между людьми, поэтому вот как всё устроено на самом деле.

| Клиент | Механизм | Нужен Firebase? | Работает на вашем сервере? |
|---|---|---|---|
| **Android-приложение** | Firebase Cloud Messaging (FCM) | Да: проект Firebase **и** ключ сервисного аккаунта на сервере | Да, если собрать приложение со **своим** проектом Firebase и дать серверу **свой** `service.json` |
| **Веб / десктоп / Chrome на Android** | Web Push (VAPID) | Нет | Да: достаточно сгенерировать VAPID-ключи и вписать их в `server.env` |
| **iOS** | Web Push в установленном PWA (iOS 16.4+) | Нет | Да, с теми же VAPID-ключами |

Почему готовый APK получает push только от сервера автора: токен FCM привязан к проекту Firebase, который вкомпилирован в приложение. Отправить на него может только сервер, у которого есть *приватный ключ именно этого проекта*, а его в репозитории намеренно нет.

Что работает на Android без push: всё, пока приложение открыто (сообщения, набор текста и звонки идут по WebSocket). Push нужен для уведомлений и звонка при закрытом приложении. Подробности и варианты: [Push-уведомления](docs/ru/push-notifications.md).

> Если проект станет популярным, автор планирует небольшой публичный сервис-ретранслятор уведомлений, чтобы готовый APK мог получать push и от чужих серверов.

---

## 🏗️ Архитектура

```mermaid
flowchart LR
    subgraph Clients[Клиенты]
      W[Веб / PWA<br/>Vue 3]
      A[Android<br/>Flutter + Kotlin]
    end
    W <-- HTTPS + WSS --> S
    A <-- HTTPS + WSS --> S
    subgraph S[Сервер на Go - один бинарник]
      API[REST API + WebSocket-хаб]
      ADM[Админ-панель]
      DB[(SQLite)]
      FS[(Папка с медиа)]
      API --- DB
      API --- FS
      ADM --- API
    end
    S -- FCM v1 --> G[Firebase Cloud Messaging]
    S -- Web Push / VAPID --> B[Push-сервисы браузеров]
    W <-. медиа WebRTC .-> A
    W -. STUN / TURN .- T[(coturn)]
    A -. STUN / TURN .- T
```

Подробнее: [Архитектура](docs/ru/architecture.md).

## 🧰 Технологии

| Слой | Технологии |
|---|---|
| Сервер | Go · `net/http` · gorilla/websocket · GORM + SQLite (драйвер на чистом Go) · JWT (HS256) · bcrypt · webpush-go · Google OAuth2 для FCM v1 |
| Веб | Vue 3 · Tailwind · marked + DOMPurify · Service Worker · Web Push · WebRTC (все библиотеки лежат в `web/external`, во время работы CDN не нужен) |
| Android | Flutter (provider, dio, web_socket_channel, flutter_webrtc, sqflite, firebase_messaging, Shorebird) · нативный слой на Kotlin (сервис FCM, foreground-сервис звонка, полноэкранный входящий звонок, установщик APK) |
| Звонки | WebRTC · STUN · TURN с временными ключами (в стиле coturn `use-auth-secret`) |

## 📚 Документация

| Тема | English | Русский |
|---|---|---|
| Возможности | [docs/en/features.md](docs/en/features.md) | [docs/ru/features.md](docs/ru/features.md) |
| Архитектура | [docs/en/architecture.md](docs/en/architecture.md) | [docs/ru/architecture.md](docs/ru/architecture.md) |
| Установка и развёртывание сервера | [docs/en/server-setup.md](docs/en/server-setup.md) | [docs/ru/server-setup.md](docs/ru/server-setup.md) |
| Android: установка, сборка, ребрендинг | [docs/en/android-app.md](docs/en/android-app.md) | [docs/ru/android-app.md](docs/ru/android-app.md) |
| Push-уведомления | [docs/en/push-notifications.md](docs/en/push-notifications.md) | [docs/ru/push-notifications.md](docs/ru/push-notifications.md) |
| Звонки, STUN и TURN | [docs/en/calls.md](docs/en/calls.md) | [docs/ru/calls.md](docs/ru/calls.md) |
| Админ-панель | [docs/en/admin-panel.md](docs/en/admin-panel.md) | [docs/ru/admin-panel.md](docs/ru/admin-panel.md) |
| API для ботов и скриптов | [docs/en/api.md](docs/en/api.md) | [docs/ru/api.md](docs/ru/api.md) |
| Безопасность и приватность | [docs/en/security.md](docs/en/security.md) | [docs/ru/security.md](docs/ru/security.md) |
| FAQ и решение проблем | [docs/en/faq.md](docs/en/faq.md) | [docs/ru/faq.md](docs/ru/faq.md) |
| Выпуск APK (для мейнтейнера) | [docs/en/releasing.md](docs/en/releasing.md) | [docs/ru/releasing.md](docs/ru/releasing.md) |

## 🔒 Безопасность и честность

- Сообщения **не защищены сквозным шифрованием**. В пути их защищает TLS, на сервере они лежат в SQLite в открытом виде.
- У администратора сервера есть **инспектор чатов**: он может читать любые переписки (а также вставлять и стирать сообщения). Запускайте сервер только для людей, которые об этом знают и согласны. Подробнее: [Безопасность](docs/ru/security.md).
- Свежий сервер создаёт `admin` / `admin`. Смените пароль до открытия сервера в интернет.
- **Архивы резервных копий содержат секреты** (`server.env`, `service.json`, сертификаты, база). Никогда не публикуйте их и не передавайте посторонним.
- Это личный учебный проект, а не прошедший аудит продукт. Не используйте его для коммуникаций с высоким риском.

## 🗺️ Планы

- [ ] Публичный ретранслятор push для готовых APK (если проект вырастет)
- [ ] Тесты и CI (Go, Flutter)
- [ ] Разбить `server/main.go` и `web/index.html` на пакеты и компоненты
- [ ] Docker-образ и `docker-compose.yml`
- [ ] Необязательное сквозное шифрование личных чатов

## 🤝 Участие

Issues и pull request приветствуются. Пожалуйста, никогда не публикуйте в issue токены, ключи, `service.json`, `google-services.json`, сертификаты и файлы базы данных.

## Контакты

Есть вопросы, нашли ошибку или хотите обсудить сотрудничество?

**Разработчик:** Artur

**Электронная почта:** [arturdevelop@outlook.com](mailto:arturdevelop@outlook.com)

Буду рад сообщениям об ошибках, предложениям по улучшению проекта и предложениям о сотрудничестве.

## 📄 Лицензия

[MIT](LICENSE)
