# Push notifications

[Back to docs](../README.md) · [Русский](../ru/push-notifications.md)

Push is what makes the phone ring and show a notification when the app is closed. This page explains exactly how it works here, why the prebuilt APK has limits, and how to set up push for your own server.

![Push notification on Android](../screenshots/37-android-push.jpg)

## The two mechanisms

| | Web Push | Firebase Cloud Messaging (FCM) |
|---|---|---|
| Used by | Web app in browsers, installed PWA (including iOS 16.4+) | The Android app |
| Server needs | `VAPID_PUBLIC_KEY`, `VAPID_PRIVATE_KEY`, `VAPID_SUBJECT` | `FCM_PROJECT_ID` + a service-account key file (`service.json`) |
| Client needs | Nothing to install — the browser subscribes | A Firebase project compiled into the app (`google-services.json`, `firebase_options.dart`) |
| Tied to a specific project/keys? | Subscriptions are bound to your VAPID key pair | Tokens are bound to the Firebase project inside the app |

## Why the prebuilt APK can only push through the author's server

An FCM device token is issued for **one Firebase project** — the one whose `google-services.json` is built into the APK. To send to that token, a server must authenticate with that same project's **service-account private key**. That key is a secret and is deliberately not in this repository.

Consequences:

| Situation | Messages while app is open | Push while app is closed |
|---|---|---|
| Prebuilt APK + author's server | ✅ | ✅ |
| Prebuilt APK + any other server | ❌ the APK cannot be pointed to another server without recompiling | ❌ |
| APK built by you (your Firebase) + your server with your `service.json` | ✅ | ✅ |
| APK built by you + your server **without** `service.json` | ✅ | ❌ (the server cannot deliver FCM) |
| Browser / PWA + your server with VAPID keys | ✅ | ✅ (no Firebase involved) |

Without push, a closed Android app is not notified: the app has no background connection service. When you open it, it reconnects and fetches new messages.

## Android push with FCM

### On the Firebase side

1. Create a project at the Firebase console.
2. Add an Android app with your package name (`ru.arturnet.mess` unless you rebranded).
3. Download `google-services.json` → `android/app/` and create `lib/firebase_options.dart` (see [Android app guide](android-app.md#33-create-your-firebase-project-needed-to-compile)).
4. Make sure the **Firebase Cloud Messaging API (V1)** is enabled for the project.
5. *Project settings → Service accounts → Generate new private key.* Save the downloaded JSON as `service.json` in the server's working directory.

### On the server

```
FCM_PROJECT_ID=your-firebase-project-id
FCM_SERVICE_ACCOUNT_FILE=service.json
```

Restart the server. The server obtains OAuth2 access tokens from the service account and calls `https://fcm.googleapis.com/v1/projects/<id>/messages:send`.

### What is sent

The server sends **data messages** (not display notifications) so the app can build the notification itself:

- `call` — wakes the device, starts the ringtone and shows the full-screen incoming-call screen; `call_end` stops it.
- `msg`, `edit`, `del`, `read`, `self_read` — the app fetches the actual text from the server (`GET /api/push/latest`, authenticated with the device's own session token) and shows the notification, then acknowledges delivery (`POST /api/push/delivered`).

The FCM payload carries only metadata — sender login, type, call id, display name and your personal nickname for the sender. **Message text is not part of the push payload**, but Google's servers do see that metadata.

### Registration

After login the app obtains its FCM token and sends it to `POST /api/fcm/register`. It re-registers on token refresh and checks every 30 minutes. Logging out deletes the token.

### Make it reliable on the phone

- Allow notifications, full-screen calls and *Display over other apps* (*Settings → Permissions* in the app walks you through it).
- Disable battery optimization for the app — many OEM Android builds (Xiaomi, Huawei, Oppo, Samsung, …) otherwise kill background delivery.

## Web Push (browsers and iOS)

1. Generate a VAPID key pair, for example:
   ```bash
   npx web-push generate-vapid-keys
   ```
2. Put them into `server.env`:
   ```
   VAPID_PUBLIC_KEY=...
   VAPID_PRIVATE_KEY=...
   VAPID_SUBJECT=mailto:you@example.com
   ```
3. Restart the server and open the web app over **HTTPS**. Allow notifications when asked. Each browser/device creates its own subscription, visible under *Settings → Sessions* with an on/off switch.
4. **iOS:** Safari → Share → *Add to Home Screen*, then open the installed app and allow notifications (Apple requires iOS 16.4 or newer for Web Push).

<table>
  <tr>
    <td><img src="../screenshots/05-ios-pwa-push.jpg" width="220"></td>
    <td><img src="../screenshots/06-ios-pwa-icon-badge.jpg" width="220"></td>
  </tr>
</table>

## Silent messages

A message sent with **Silent send** is delivered over the WebSocket and stored, but no push is generated.

## Debugging

- *Admin → Users → a user's sessions* shows each device and lets you toggle push for that session.
- The server keeps a push log (`GET /admin/push_logs`) that shows what was queued and the result.
- Common causes of silence: wrong `FCM_PROJECT_ID`; `service.json` from a different project than the app's `google-services.json`; app force-stopped by the user; battery optimization; a browser with notifications blocked; Web Push on `http://`.

## Roadmap: push for prebuilt APKs on other people's servers

Options under consideration if the project grows:

1. A **small public push relay** operated by the author: your server posts `{token, payload}` to the relay, which holds the FCM key.
2. **UnifiedPush / ntfy** support for Android builds without Google services.
3. A background foreground-service WebSocket mode (higher battery cost, no Google needed).

None of these exist yet.
