# FAQ

[Back to docs](../README.md) · [Русский](../ru/faq.md)

## General

**What is ARTEN Messenger?**
A self-hosted messenger: a single Go server, a Vue web client, an admin panel and a Flutter Android app, with text/media chat, voice and video calls and live typing preview.

**Can people register themselves?**
No. Only an admin creates accounts (Admin → Users). Invite links/codes let someone sign in to an *existing* account without typing a password.

**Is it end-to-end encrypted?**
No. See [Security](security.md).

**Is it production-ready?**
It is a working portfolio project. Treat it as beta software.

## Trying it

**Can I just download the APK and try it?**
Yes. Install the APK from Releases, tap the server chip in the top-right corner of the login screen and type the address of **any ARTEN server** (your own, or the author's demo server — for a demo account open an issue "Demo access request"). Chat, media and calls work with any server. Only push notifications are tied to the author's Firebase project — see the next question and [Android app](android-app.md).

**Why don't push notifications work with the prebuilt APK on my server?**
Push uses Firebase Cloud Messaging. A device token is bound to the Firebase project the app was built with, and only that project's service account can send to it. Your server doesn't have the author's key, so it cannot push to the prebuilt APK (even though the app can connect to your server). Build your own APK with your own Firebase project and your own `service.json`. Details: [Push notifications](push-notifications.md).

**Do messages arrive without push?**
Only while the app is open (WebSocket). There is no background connection or polling on Android; a closed app receives nothing without FCM.

**Does the web client work without Firebase?**
Yes. Web uses WebSocket (and optional Web Push with VAPID keys).

## Server

**Which Go version?**
`go.mod` says `go 1.26.2`. Run from the repository root — the server reads `web/` and `admin/` by relative path.

**Which ports?**
8000 by default; 443 if `full.pem` and `key.pem` exist (or `TLS_CERT`/`TLS_KEY`).

**Do I need a TURN server?**
Calls between users on different networks often need one. Configure `turn` in `netconfig.json` or in Admin → Parameters. See [Calls](calls.md).

**Where is data stored?**
SQLite file (`DB_FILE`) plus the `uploads` directory.

**I forgot the admin password.**
Stop the server and either delete the admin row in the SQLite DB (a new `admin/admin` is created on next start if no admin exists) or update the bcrypt hash directly.

## Android

**Why does the app say it can't connect?**
Tap the server chip at the top-right of the login screen, type the correct address, press **Check** to test it and **Apply**. If it is unreachable, check HTTPS/certificate, the port and the firewall.

**Does it support screen sharing from Android?**
Sending a screen is not implemented. Viewing a screen shared from the web works as incoming video.

**Is Picture-in-Picture the system PiP?**
No — it is an in-app draggable overlay.

## Contributing / publishing

**Can I use the code?**
Yes, under the MIT license.

**I accidentally committed a secret. What now?**
Rotate it immediately (new Firebase key, new `SECRET_KEY`, new certificates). Deleting the file in a later commit does **not** remove it from history.
