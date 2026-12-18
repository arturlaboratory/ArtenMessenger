<div align="center">

<img src="docs/logo.png" alt="ARTEN Messenger logo" width="160" height="160">

# ARTEN Messenger

**A self-hosted messenger you fully own — chats, voice & video calls, files, markdown, a web app, an Android app, an iOS-ready PWA and a powerful admin panel.**

Single Go binary · SQLite · Vue 3 web client · Flutter Android app · WebRTC calls

![Go](https://img.shields.io/badge/server-Go-00ADD8?logo=go&logoColor=white)
![Vue](https://img.shields.io/badge/web-Vue%203-42b883?logo=vuedotjs&logoColor=white)
![Flutter](https://img.shields.io/badge/android-Flutter-02569B?logo=flutter&logoColor=white)
![WebRTC](https://img.shields.io/badge/calls-WebRTC-333333?logo=webrtc&logoColor=white)
![SQLite](https://img.shields.io/badge/db-SQLite-003B57?logo=sqlite&logoColor=white)
![License](https://img.shields.io/badge/license-MIT-green)

**English** · [Русский](README.ru.md) · [Documentation](docs/README.md)

</div>

---

## 📞 Video & voice calls that just work

Peer-to-peer WebRTC calls between browser, Android and iOS (PWA), with STUN/TURN support, live quality switching (**MAX / HD / SD / LD**), camera flip, speaker control, screen sharing from the browser, call history inside the chat and optional server-side call recording.

<table>
  <tr>
    <td colspan="2" align="center">
      <img src="docs/screenshots/video-call-web.png" alt="Video call in the web client" width="100%"><br>
      <sub><b>Web client</b> — full-screen video call with a live connection indicator (UDP / TURN) and call controls</sub>
    </td>
  </tr>
  <tr>
    <td width="62%" align="center">
      <img src="docs/screenshots/video-call-android-landscape.png" alt="Video call on Android, landscape" width="100%"><br>
      <sub><b>Android</b> — landscape call with a floating control rail</sub>
    </td>
    <td width="38%" align="center">
      <img src="docs/screenshots/video-call-android-portrait.png" alt="Video call on Android, portrait" width="100%"><br>
      <sub><b>Android</b> — portrait call with a draggable self-view preview</sub>
    </td>
  </tr>
</table>

More call screens: [incoming call](docs/screenshots/17-android-incoming-call.jpg) · [outgoing call](docs/screenshots/26-android-outgoing-call.jpg) · [call customization](docs/screenshots/27-android-call-settings.jpg) · [call recordings in chat](docs/screenshots/23-web-call-recordings.jpg) · [admin call log](docs/screenshots/24-admin-calls.jpg)

---

## ✨ Highlights

| | |
|---|---|
| 💬 **Real-time chat** | WebSocket delivery, typing indicators, read receipts, reply / edit / delete / forward, drafts, offline queue on Android |
| ✍️ **Live typing preview** | The recipient can watch your message appear **live, before you press Send** — if the *Preview* permission is enabled for them ([screenshot](docs/screenshots/45-android-typing-preview.jpg)) |
| 📝 **Markdown & tables** | Bold, italic, strikethrough, inline code, quotes, lists, headings, GFM tables — sanitized with DOMPurify |
| 🔗 **Rich embeds** | YouTube and Telegram post links become embedded cards; users with the HTML permission can send HTML messages |
| 📎 **Files & media** | Photos, video, audio, any file; voice messages; in-app video-message recording; public share links |
| 🔕 **Silent send** | Send without a push notification (long-press on Send in the Android app) |
| 🔎 **Search** | Find people by name or login, search inside a chat, jump to a date |
| 🏷️ **Personal names** | Give every contact your own private display name |
| 📱 **Three clients** | Web app, native-feeling Android app (Flutter), installable PWA for iOS / desktop |
| 🔔 **Push notifications** | Web Push (VAPID) for browsers & iOS PWA; Firebase Cloud Messaging for Android |
| 🔄 **Self-updating** | Android app updates itself from your server (APK with SHA-256 check) and supports Shorebird OTA patches |
| 🌐 **Domain failover** | Clients automatically switch between your primary and backup domains |
| 🛠️ **Admin panel** | Users, permissions, sessions, API keys, media catalog, call log & recordings, backups, HTML export, APK publishing, live server settings |
| 🤖 **Bot / script API** | Send and read messages with an API key — e.g. alert bridges ([screenshot](docs/screenshots/11-web-external-bot.jpg)) |
| 🗃️ **Own your data** | One SQLite file + one media folder. Backups and offline HTML export from the admin panel |

---

## 🖼️ Screenshots

> All personal data (names, IPs, domains, keys, private messages) was blurred in these screenshots.

### Web client

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/03-web-markdown-date-search.jpg" alt="Markdown and date search"><br><sub>Markdown formatting and jump-to-date search</sub></td>
    <td width="50%"><img src="docs/screenshots/04-web-markdown-tables.jpg" alt="Markdown tables"><br><sub>GFM tables inside a message</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/02-web-embedded-html.jpg" alt="Embedded Telegram post"><br><sub>Embedded Telegram post card</sub></td>
    <td><img src="docs/screenshots/25-web-chat-media.jpg" alt="Photos and media in chat"><br><sub>Photos and media in a conversation</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/36-web-video-in-chat.jpg" alt="Video in chat"><br><sub>Video messages in chat</sub></td>
    <td><img src="docs/screenshots/33-web-silent-send.jpg" alt="Send options"><br><sub>Send options (silent send)</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/23-web-call-recordings.jpg" alt="Call records in chat"><br><sub>Call records with per-participant audio tracks</sub></td>
    <td><img src="docs/screenshots/39-web-sessions.jpg" alt="Sessions"><br><sub>Settings → Sessions: all signed-in devices</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/08-web-personal-name.jpg" alt="Personal name"><br><sub>Private personal name for a contact</sub></td>
    <td><img src="docs/screenshots/11-web-external-bot.jpg" alt="External notifications bot"><br><sub>A bot account delivering external notifications through the API</sub></td>
  </tr>
</table>

### Android app

<table>
  <tr>
    <td width="25%"><img src="docs/screenshots/18-android-home.jpg" alt="Home"><br><sub>Home</sub></td>
    <td width="25%"><img src="docs/screenshots/45-android-typing-preview.jpg" alt="Typing preview"><br><sub>Live preview of an unsent message</sub></td>
    <td width="25%"><img src="docs/screenshots/43-android-chat-calls.jpg" alt="Calls in chat"><br><sub>Call records in a chat</sub></td>
    <td width="25%"><img src="docs/screenshots/34-android-bot-chat.jpg" alt="Bot chat"><br><sub>Bot chat</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/17-android-incoming-call.jpg" alt="Incoming call"><br><sub>Incoming call screen</sub></td>
    <td><img src="docs/screenshots/37-android-push.jpg" alt="Push notification"><br><sub>Push notification</sub></td>
    <td><img src="docs/screenshots/30-android-profile.jpg" alt="Profile"><br><sub>Profile & permissions</sub></td>
    <td><img src="docs/screenshots/29-android-sessions.jpg" alt="Sessions"><br><sub>Active sessions</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/27-android-call-settings.jpg" alt="Call customization"><br><sub>Call customization</sub></td>
    <td><img src="docs/screenshots/41-android-permissions.jpg" alt="Permissions"><br><sub>Permissions guide</sub></td>
    <td><img src="docs/screenshots/28-android-app-info.jpg" alt="App and updates"><br><sub>App info, OTA & APK updates</sub></td>
    <td><img src="docs/screenshots/40-android-network-stats.jpg" alt="Network stats"><br><sub>Network statistics</sub></td>
  </tr>
</table>

### iOS (installed PWA)

<table>
  <tr>
    <td width="33%"><img src="docs/screenshots/05-ios-pwa-push.jpg" alt="iOS push"><br><sub>Web Push on the iOS lock screen</sub></td>
    <td width="33%"><img src="docs/screenshots/06-ios-pwa-icon-badge.jpg" alt="iOS badge"><br><sub>Home-screen icon with unread badge</sub></td>
    <td width="33%"><img src="docs/screenshots/07-ios-pwa-chat.jpg" alt="iOS chat"><br><sub>Chat in the installed PWA</sub></td>
  </tr>
</table>

### Admin panel

<table>
  <tr>
    <td width="50%"><img src="docs/screenshots/14-admin-users.jpg" alt="Users"><br><sub>Users and per-user permissions</sub></td>
    <td width="50%"><img src="docs/screenshots/24-admin-calls.jpg" alt="Calls"><br><sub>Call log with recordings</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/16-admin-media.jpg" alt="Media catalog"><br><sub>Files & media catalog</sub></td>
    <td><img src="docs/screenshots/35-admin-backups.jpg" alt="Backups"><br><sub>Backups</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/13-admin-apk-update.jpg" alt="APK update"><br><sub>Publish an Android update</sub></td>
    <td><img src="docs/screenshots/31-admin-network.jpg" alt="Network"><br><sub>Network & domains (failover, TURN)</sub></td>
  </tr>
  <tr>
    <td><img src="docs/screenshots/38-admin-env.jpg" alt="Server settings"><br><sub>Edit server settings from the browser</sub></td>
    <td><img src="docs/screenshots/10-admin-api-keys.jpg" alt="API keys"><br><sub>API keys for bots and scripts</sub></td>
  </tr>
</table>

The full list of screenshots lives in [`docs/screenshots/`](docs/screenshots/).

---

## 🚀 Quick start

Pick the path that matches what you want to do.

### Path A — Try the Android app (2 minutes)

1. Open the [**Releases**](../../releases) page and download `ARTEN-Android-<version>.apk` (check the SHA-256 listed in the release notes).
2. Allow "Install unknown apps" for your browser/file manager and install it.
3. On the login screen tap the **server chip in the top-right corner**, choose a preset or type **any server address** (e.g. `https://chat.example.com`), tap *Check*, then *Apply*.
4. Sign in with an account created by that server's admin.

> ℹ️ **One APK, any server.** The login screen has a built-in server selector, so the prebuilt APK can talk to **your own ARTEN server** — you don't need to rebuild anything for chat, media and calls. Accounts are created only by the server admin; to try the author's demo server, open an issue titled **"Demo access request"**.
>
> ⚠️ **Push notifications are the one exception.** They are delivered through the **author's Firebase project**, so they only work when the app is connected to the author's server. On any other server the app works while it is open, but a closed app gets no notifications. For push on your own server, build the app yourself with your own Firebase keys — see [Path C](#path-c--build-the-android-app-with-your-own-firebase-keys-for-push) and [Push notifications explained](#-push-notifications-explained).

### Path B — Run your own server (5 minutes)

Requirements: Go (version from `server/go.mod`), a domain with TLS if you want calls and push from outside your LAN.

```bash
git clone https://github.com/<your-name>/<repo>.git
cd <repo>

cp server.env.example server.env
# edit server.env: set SECRET_KEY (openssl rand -hex 32) and DB_FILE

cd server && go build -o ../arten-server . && cd ..
./arten-server            # run from the repository root (it serves ./web and ./admin)
```

Open `http://localhost:8000` (or `https://your-domain` if `full.pem` / `key.pem` are next to the binary) and sign in as **`admin` / `admin`**. **Change that password immediately** — the account is created automatically on first start.

Then: open `/admin` → *Users* → create accounts → send people a login link (*invite*) or credentials. Full guide: [Server setup](docs/en/server-setup.md).

### Path C — Build the Android app with your own Firebase keys (for push)

```bash
flutter pub get
# 1. create your Firebase project, add an Android app, download google-services.json -> android/app/
# 2. create lib/firebase_options.dart from lib/firebase_options.dart.example (or run `flutterfire configure`)
# 3. (optional) set your own default server in lib/utils/net_config.dart (`defaultMain`) and the presets in lib/screens/login_screen.dart
# 4. build:
flutter build apk --release
```

Step-by-step with every file and identifier you need to change: [Android app guide](docs/en/android-app.md).

---

## 🔔 Push notifications explained

Push is the one part that cannot be "shared" between people, so here is exactly how it works.

| Client | Mechanism | Needs Firebase? | Works on your own server? |
|---|---|---|---|
| **Android app** | Firebase Cloud Messaging (FCM) | Yes — a Firebase project **and** its service-account key on the server | Yes, if you build the app with **your** Firebase project and give the server **your** `service.json` |
| **Web app / desktop / Android Chrome** | Web Push (VAPID) | No | Yes — just generate VAPID keys and put them in `server.env` |
| **iOS** | Web Push in the installed PWA (iOS 16.4+) | No | Yes — same VAPID keys |

Why the prebuilt APK can only push through the author's server: an FCM token is bound to the Firebase project that is compiled into the app. Only a server that holds *that project's* private service-account key can send to it, and that key is deliberately **not** in this repository.

What still works without push on Android: everything while the app is open (messages, typing, calls arrive over the WebSocket). What needs push: notifications and ringing for incoming calls while the app is closed. Details and options: [Push notifications](docs/en/push-notifications.md).

> If this project gets popular, the author plans a small public notification relay so that the prebuilt APK can deliver push for other people's servers too.

---

## 🏗️ Architecture

```mermaid
flowchart LR
    subgraph Clients
      W[Web app / PWA<br/>Vue 3]
      A[Android app<br/>Flutter + Kotlin]
    end
    W <-- HTTPS + WSS --> S
    A <-- HTTPS + WSS --> S
    subgraph S[Go server - single binary]
      API[REST API + WebSocket hub]
      ADM[Admin panel]
      DB[(SQLite)]
      FS[(Media folder)]
      API --- DB
      API --- FS
      ADM --- API
    end
    S -- FCM v1 --> G[Firebase Cloud Messaging]
    S -- Web Push / VAPID --> B[Browser push services]
    W <-. WebRTC media .-> A
    W -. STUN / TURN .- T[(coturn)]
    A -. STUN / TURN .- T
```

More in [Architecture](docs/en/architecture.md).

## 🧰 Tech stack

| Layer | Technology |
|---|---|
| Server | Go · `net/http` · gorilla/websocket · GORM + SQLite (pure-Go driver) · JWT (HS256) · bcrypt · webpush-go · Google OAuth2 for FCM v1 |
| Web | Vue 3 · Tailwind · marked + DOMPurify · Service Worker · Web Push · WebRTC (all libraries are vendored in `web/external`, no CDN at runtime) |
| Android | Flutter (provider, dio, web_socket_channel, flutter_webrtc, sqflite, firebase_messaging, Shorebird) · Kotlin native layer (FCM service, call foreground service, full-screen incoming call, silent APK installer) |
| Calls | WebRTC · STUN · TURN with time-limited credentials (coturn `use-auth-secret` style) |

## 📚 Documentation

| Topic | English | Русский |
|---|---|---|
| Features | [docs/en/features.md](docs/en/features.md) | [docs/ru/features.md](docs/ru/features.md) |
| Architecture | [docs/en/architecture.md](docs/en/architecture.md) | [docs/ru/architecture.md](docs/ru/architecture.md) |
| Server setup & deployment | [docs/en/server-setup.md](docs/en/server-setup.md) | [docs/ru/server-setup.md](docs/ru/server-setup.md) |
| Android app: install, build, rebrand | [docs/en/android-app.md](docs/en/android-app.md) | [docs/ru/android-app.md](docs/ru/android-app.md) |
| Push notifications | [docs/en/push-notifications.md](docs/en/push-notifications.md) | [docs/ru/push-notifications.md](docs/ru/push-notifications.md) |
| Calls, STUN & TURN | [docs/en/calls.md](docs/en/calls.md) | [docs/ru/calls.md](docs/ru/calls.md) |
| Admin panel | [docs/en/admin-panel.md](docs/en/admin-panel.md) | [docs/ru/admin-panel.md](docs/ru/admin-panel.md) |
| Bot / script API | [docs/en/api.md](docs/en/api.md) | [docs/ru/api.md](docs/ru/api.md) |
| Security & privacy model | [docs/en/security.md](docs/en/security.md) | [docs/ru/security.md](docs/ru/security.md) |
| FAQ & troubleshooting | [docs/en/faq.md](docs/en/faq.md) | [docs/ru/faq.md](docs/ru/faq.md) |
| Releasing the APK (maintainers) | [docs/en/releasing.md](docs/en/releasing.md) | [docs/ru/releasing.md](docs/ru/releasing.md) |

## 🔒 Security & honesty

- Messages are **not end-to-end encrypted**. They are protected in transit by TLS and stored in plain form in the server's SQLite database.
- The server admin has a **chat inspector** that can read any conversation (and insert or wipe messages). Only run this for people who know and agree to that. Details: [Security](docs/en/security.md).
- A fresh server creates `admin` / `admin`. Change it before exposing the server.
- **Backup ZIPs contain secrets** (`server.env`, `service.json`, certificates, the database). Never publish or share them.
- This is a personal / learning project, not an audited product. Do not rely on it for high-risk communication.

## 🗺️ Roadmap

- [ ] Public push relay for prebuilt APKs (if the project grows)
- [ ] Tests and CI (Go, Flutter)
- [ ] Split `server/main.go` and `web/index.html` into packages / components
- [ ] Docker image and `docker-compose.yml`
- [ ] Optional end-to-end encryption for private chats

## 🤝 Contributing

Issues and pull requests are welcome. Please never post tokens, keys, `service.json`, `google-services.json`, certificates or database files in issues.
## Contact

Have questions, found a bug, or want to discuss collaboration?

**Developer:** Artur

**Email:** [arturdevelop@outlook.com](mailto:arturdevelop@outlook.com)

Feel free to contact me regarding bug reports, suggestions, improvements, or collaboration opportunities.

---

## 📄 License

[MIT](LICENSE)
