# Admin panel

[Back to docs](../README.md) · [Русский](../ru/admin-panel.md)

Open `https://your-domain/admin` and sign in with an administrator account (the default one is `admin`). The panel is a single-page app (`admin/admin.html`) that talks to the `/admin/...` JSON API; every call requires an administrator token. A link at the bottom of the sidebar returns you to the messenger.

> Only users with the **Admin** flag can use it. Frozen admins are rejected.

## Users

<img src="../screenshots/14-admin-users.jpg" width="100%">

List of all accounts with a search box and a counter. For each user:

| Control | Action |
|---|---|
| **Login / Calls / Edit / HTML / Preview** checkboxes | *Login* = account is active (unchecking it **freezes** the account); the others are the [per-user permissions](features.md#per-user-permissions) |
| ✏️ *Public name* | Set the display name that everybody sees |
| `</> API` | Create and revoke **API keys** for this user (for bots and scripts — see [API](api.md)) |
| 🖥 *Sessions / devices* | See every signed-in device with IP, client version and last activity; kill one session or toggle push for it |
| 🔗 *Invite links* | Create invite links/codes for this user: maximum uses, expiry date, link or code |
| 🔑 *Change password* | Set a new password |
| ⎋ *End sessions* | Sign the user out everywhere |
| 🗑 *Delete account* | Remove the account (not available for admins) |

Creating an account: enter a login and a password in the form at the top. New accounts have *Calls* on and everything else off.

<table>
  <tr>
    <td><img src="../screenshots/09-admin-sessions.jpg" width="100%"></td>
    <td><img src="../screenshots/10-admin-api-keys.jpg" width="100%"></td>
  </tr>
</table>

## Chat inspector ("Chat spy")

<img src="../screenshots/42-admin-spy.jpg" width="100%">

Pick two accounts and read their conversation. You can filter by type (all, text, photo, video, audio, files), search, jump by date, load 50 messages at a time, **insert a message** before or after any message, and **wipe the whole conversation**.

⚠️ This is full access to private conversations. See [Security](security.md#what-is-not-protected-read-this). Use it only in a setup where all users know about it and agree.

## Files & media

<img src="../screenshots/16-admin-media.jpg" width="100%">

A catalog of every uploaded file with thumbnails, size, date, search by file name, filter by user and sort order. Select files and delete them to free disk space.

## Calls & audio

See [Calls](calls.md#admin-tools-for-calls): call log with participants, duration, connection type, active calls with a **Disconnect** button, recordings with per-side tracks.

## Android update

<img src="../screenshots/13-admin-apk-update.jpg" width="100%">

Upload a new APK, set its version, and the server publishes version, download URL and SHA-256 (`apk_version`, `apk_url`, `apk_hash` in the server settings). Installed apps whose version is lower offer the update. The APK must be signed with the same key as the installed one — see [Android app → Signing and updates](android-app.md#4-signing-and-updates).

## Export chats

<img src="../screenshots/15-admin-export.jpg" width="100%">

Build an **offline HTML archive (ZIP)** of one conversation or several, for all time or a date range. The job runs in the background; you can watch progress, cancel it and download the result.

## Backups

<img src="../screenshots/35-admin-backups.jpg" width="100%">

Create, list, download, delete, **restore** and **import** backups. A backup contains a consistent database snapshot, all uploaded media and a copy of the files in the server's working directory.

> ⚠️ Because the working directory usually contains `server.env`, `service.json` and certificates, **backup archives contain secrets**. Keep them private. Restoring replaces current data — make a fresh backup first.

## Parameters

Runtime settings stored in the database and applied immediately:

| Setting | Meaning |
|---|---|
| Max upload size (MB) | Per-file limit |
| Session max days | Lifetime of a login |
| Inactivity days | Optional automatic sign-out of inactive sessions (0 = off) |
| Record calls | Enable call recording |
| STUN / TURN | Calling infrastructure (see [Calls](calls.md)) |
| APK version / URL / hash | Android update information |

## Network & domains

<img src="../screenshots/31-admin-network.jpg" width="100%">

Edits `netconfig.json`: the **primary domain**, a list of **backup domains**, TURN settings and extra ICE servers. Clients read the public part from `/api/netconfig` and fail over automatically. See [Server setup → Domain failover](server-setup.md#domain-failover). Host names are validated before saving.

## Server

<img src="../screenshots/38-admin-env.jpg" width="100%">

Edit the keys of `server.env` (application name, brand, CORS origins, ports, TLS files, folders, VAPID, FCM, TURN, …) from the browser. **Changes apply after a restart.** Secret fields show "set (hidden)" and an empty value keeps the current secret.

<img src="../screenshots/19-admin-server-params.jpg" width="100%">

## Other endpoints worth knowing

| Endpoint | Purpose |
|---|---|
| `GET /api/maintenance` | Reports maintenance mode (API requests return 503 while it is active) |
| `GET /admin/push_logs` | Push delivery log |
| `POST /admin/calls/end` | Force-end an active call |
