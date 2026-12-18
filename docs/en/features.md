# Features

[Back to docs](../README.md) · [Русский](../ru/features.md)

A complete tour of what ARTEN Messenger can do, client by client. Everything here was checked against the source code.

## Contents

- [Accounts, login and sessions](#accounts-login-and-sessions)
- [Messaging](#messaging)
- [Markdown, HTML and embeds](#markdown-html-and-embeds)
- [Files, media and voice](#files-media-and-voice)
- [Search](#search)
- [Calls](#calls)
- [Notifications](#notifications)
- [Android app extras](#android-app-extras)
- [Web app and PWA extras](#web-app-and-pwa-extras)
- [Per-user permissions](#per-user-permissions)
- [Admin features at a glance](#admin-features-at-a-glance)

---

## Accounts, login and sessions

- **There is no public sign-up.** Accounts are created by an administrator (*Admin → Users → create*), who sets a login and a password.
- **Invite links / codes.** An administrator can create an invite for an *existing* account. Opening the link (`/?invite=<code>`) or typing the code signs the person in without a password. An invite has a maximum number of uses and an expiry date. This is the easiest way to onboard someone.
- **Sessions.** Every sign-in creates a session that is visible to the user: device, browser/OS, client version, IP address, last activity. The user can sign out any device or all of them (*Settings → Sessions*; on Android *Settings → Devices*).
- **Login protection.** Password login is rate-limited per IP: a burst of 5 attempts, then one every 12 seconds. Passwords are stored as bcrypt hashes.
- **Token lifetime.** Login tokens are JWTs valid for up to 3 years; the effective lifetime is controlled by the server setting *session days* (default 1095) and an optional *inactivity days* limit.
- **Frozen accounts.** An administrator can freeze an account; it can no longer sign in or use the API.

![Sessions in the web client](../screenshots/39-web-sessions.jpg)

## Messaging

| Feature | Web | Android |
|---|---|---|
| Real-time delivery over WebSocket | ✅ | ✅ |
| Typing indicator | ✅ | ✅ (also "recording audio / video", "uploading") |
| Read receipts and delivery state | ✅ | ✅ |
| Reply to a message | ✅ | ✅ (menu and swipe) |
| Edit and delete messages | ✅ | ✅ |
| Forward messages | ✅ | ✅ |
| Select several messages, copy, share | ✅ | ✅ |
| Drafts | – | ✅ |
| Offline queue (messages and actions sent when the connection returns) | – | ✅ (local SQLite) |
| **Silent send** (no push to the recipient) | ✅ | ✅ (long-press the send button) |
| **Live typing preview** (see text before it is sent) | ✅ | ✅ |
| Personal names for contacts (private to you) | ✅ | ✅ |
| Public share links for selected messages | ✅ | ✅ |

**Live typing preview — see the message before it is sent.** While someone types in your chat, you can watch the text appear *live*, before they press Send.

- **How it works.** The sender's client streams the current draft over the WebSocket (`typing_text`, debounced to about 300 ms). The server relays it to the recipient, and the recipient's client shows it in a preview bubble above the input field (web) or a live-preview strip (Android), in italics, up to 3 lines. If the sender stops typing, the preview disappears after about 4 seconds; sending the message, or clearing the field, removes it immediately.
- **Who sees it.** The preview is shown **to the recipient only if that user has the *Preview* permission** (or is an administrator). Enable it per user in *Admin → Users → Preview* (off by default for new accounts). Android additionally shows it only while that chat is open on screen.
- **More than text.** The same channel shows activity statuses: *recording a voice message*, *recording a video message*, *sending a file*.
- **Works on** the web client and the Android app, in both directions.
- **Privacy note.** The sender has **no switch** to opt out: whatever they type is streamed to the recipient (if the recipient has the permission) even if they never send it, and to every administrator (the admin *Chat spy* shows it live). Enable the permission only for people who know about it.

![Live typing preview on Android](../screenshots/45-android-typing-preview.jpg)

**Edit permission.** A user can edit their own messages only if they have the *Edit* permission. Administrators can edit any message.

## Markdown, HTML and embeds

The web client renders messages with `marked` (GitHub-flavored markdown, single newlines become line breaks) and then sanitizes the result with **DOMPurify**. Allowed tags: paragraphs, line breaks, bold/italic/underline/strikethrough, inline code and code blocks, links, ordered and unordered lists, blockquotes, headings h1–h6, tables, horizontal rules, sub/superscript.

| You type | You get |
|---|---|
| `**bold**` `_italic_` `~~strike~~` | **bold** *italic* ~~strike~~ |
| `` `code` `` and fenced blocks | monospaced code |
| `> quote` | block quote |
| `- item`, `1. item` | lists |
| `# Heading` | headings |
| pipe tables | tables |
| `[text](https://…)` | links (open in a new tab) |

- **YouTube and Telegram links** are turned into embedded cards (iframes from youtube.com / t.me). Note that this makes the viewer's browser contact those services.
- **HTML messages.** Messages from a user who has the *HTML* permission are rendered as HTML by the clients. Give this permission only to people you trust.
- The Android app renders markdown natively and HTML through a WebView-capable HTML widget, under the same server-side HTML permission.

![Markdown and date search](../screenshots/03-web-markdown-date-search.jpg)
![Markdown tables](../screenshots/04-web-markdown-tables.jpg)
![Embedded post](../screenshots/02-web-embedded-html.jpg)

## Files, media and voice

- Upload photos, video, audio and arbitrary files. The size limit is a server setting (default **100 MB**, changeable in the admin panel or `MAX_UPLOAD_MB`).
- **Voice messages**: recorded in the browser (MediaRecorder) or on Android (AAC `.m4a`, hold-to-record, slide to cancel).
- **Video messages**: record with the camera directly in the app (front or rear camera on Android).
- **Media compression** before sending can be toggled on Android.
- Uploads run in a background queue on Android with a progress notification and a stall watchdog.
- **Media viewer**: pinch-to-zoom images, video player with a seek bar, share and save.
- **Share links**: select messages and create a public link `/share/<token>`; anyone with the link can view those messages without an account.

![Media in the web chat](../screenshots/25-web-chat-media.jpg)

## Search

- **People**: by display name or login (global search).
- **Inside a conversation**: full-text search of messages.
- **By date**: pick a day on the calendar and jump to the first message on or after it.

## Calls

- Audio and video calls, peer to peer over **WebRTC**.
- Video quality presets **MAX / HD / SD / LD** switchable during the call. The web client requests ideal resolutions of 4K / 1280×720 / 640×480 / 320×240; the Android app uses 1080p30 / 720p30 / 480p30 / 240p15.
- Mute microphone, speaker on/off, camera on/off, front/rear camera flip.
- **Screen sharing** from the web client. The Android app displays a shared screen as the incoming video (see [`21-android-screen-share.jpg`](../screenshots/21-android-screen-share.jpg)); sharing the Android screen is not implemented.
- **Connection info**: the web client shows whether the call is direct (UDP) or relayed through TURN.
- **Call records in the chat** with duration and connection type, and — if the administrator enabled recording — **separate audio tracks for each side** that you can play back.
- Android: full-screen incoming-call screen over the lock screen, ringtone and vibration, Bluetooth headset support, proximity sensor, "large buttons" mode, auto-answer, loudspeaker by default, busy signal for a second call.

More in [Calls](calls.md).

## Notifications

- **Web Push** (VAPID) to browsers and to the installed iOS PWA.
- **Firebase Cloud Messaging** to the Android app: message notifications, incoming-call ringing, missed-call notices, remote read / edit / delete updates.
- Each session has its own push on/off switch (administrators can also toggle it per session).
- Delivery receipts: the app confirms a push was delivered.
- A *push log* in the admin panel helps debug delivery.

More in [Push notifications](push-notifications.md).

## Android app extras

- Chat list with unread counters, global search, share-into-app (`Share to…` from other apps).
- **Customization** (Settings → Calls): loudspeaker by default, large buttons, full-screen calls, auto-answer.
- **Permissions guide** (Settings → Permissions): explains and requests notifications, microphone, camera, Bluetooth, lock-screen calls, background work (battery) and installing updates; every permission is optional.
- **Data and cache** screen with a "clear cache" button.
- **Network statistics**: traffic to the server and via WebRTC.
- **Updates**: Shorebird OTA patches *and* APK updates downloaded from your own server (SHA-256 verified), with silent install where Android allows it.
- **Offline cache** of chats and messages in SQLite.

<table>
  <tr>
    <td><img src="../screenshots/27-android-call-settings.jpg" width="220"></td>
    <td><img src="../screenshots/41-android-permissions.jpg" width="220"></td>
    <td><img src="../screenshots/28-android-app-info.jpg" width="220"></td>
    <td><img src="../screenshots/20-android-data-cache.jpg" width="220"></td>
  </tr>
</table>

## Web app and PWA extras

- Installable **PWA** (manifest + service worker). The service worker caches the app shell for fast starts and handles push notifications and notification clicks.
- **iOS**: add to Home Screen (iOS 16.4+ is required by Apple for Web Push); notifications and the unread badge work from the installed PWA.
- **Failover between domains**: if the primary domain is unreachable the client tries your backup domains and shows a banner when the primary address changes. See [Server setup → Domain failover](server-setup.md#domain-failover).
- All front-end libraries (Vue, Tailwind, marked, DOMPurify, JSZip, icons, fonts) are served from the server itself.
- The interface language is Russian only at the moment (brand name and app name are configurable).

## Per-user permissions

| Permission | What it does |
|---|---|
| **Admin** | Access to the admin panel and its API; can edit any message |
| **Calls** | Enables the calling UI for the user. *The flag is delivered to the clients; I could not find an additional server-side check in the call signalling code, so treat it as a UI-level switch.* |
| **Edit** | The user may edit their own messages |
| **HTML** | Messages from this user are rendered as HTML |
| **Preview** | The user sees other people's live typing preview |

## Admin features at a glance

Users and permissions · chat inspector · files and media catalog · call log and recordings · Android update publishing · offline HTML export · backups · server parameters · network and domains · server environment editor. See the [Admin panel guide](admin-panel.md).
