# Security model and known limitations

[Back to docs](../README.md) · [Русский](../ru/security.md)

ARTEN Messenger is a **self-hosted, trusted-server** messenger. It is a portfolio / learning project built with AI assistance and has **not** been independently audited. Read this page before exposing an instance to the internet.

## What is protected

- Passwords are stored as **bcrypt** hashes.
- Sessions are **JWT (HS256)** signed with `SECRET_KEY`. Keep it long and random; changing it signs everyone out.
- Admin endpoints require `IsAdmin` and a non-frozen account.
- Uploads go to a per-file random `uuid` folder and file paths are validated against traversal.
- The web client sanitizes rendered Markdown with DOMPurify (allow-list of tags).
- Login attempts are rate limited per IP.
- TURN credentials are short-purpose HMAC credentials (`<expiry>:<login>`), not the static secret.

## What is NOT protected (read this)

| Topic | Reality | What to do |
|---|---|---|
| **No end-to-end encryption** | The server stores messages in plain text in SQLite. Whoever controls the server and database can read everything. | Run it for people who trust you. Use disk encryption. |
| **Admin "Chat spy"** | An admin can read any dialog, insert messages before/after a message and wipe a dialog. | Only give admin to people you trust; tell your users. |
| **Default account** | First start creates `admin` / `admin` if no admin exists. | Change the password immediately, before opening the port. |
| **Backups contain secrets** | A backup ZIP includes the DB, `uploads/` and a copy of every file in the server working directory (`server.env`, `service.json`, certificates…). | Never upload backups to GitHub or share them; store them encrypted. |
| **`/media/` is unauthenticated** | Files are reachable by anyone who knows the URL. URLs contain a random UUID, so they are unguessable but not secret once shared. | Treat links as capability URLs; don't use it for highly sensitive files. |
| **Tokens in query strings** | `?token=` / `?api_token=` are accepted and can end up in proxy logs and browser history. | Prefer the `Authorization: Bearer` header; scrub logs. |
| **Login rate limit is spoofable** | The limiter keys on the first `X-Forwarded-For` value. If the plain HTTP port is directly exposed, an attacker can fake it. | Put the server behind a reverse proxy that overwrites `X-Forwarded-For`, or don't expose the raw port. |
| **Live typing preview** | Drafts are streamed to the recipient (if they have *Preview*) and to all admins *before* sending, even if the message is never sent. The sender cannot opt out. | Tell users; grant *Preview* deliberately. |
| **"HTML" permission** | Users with `CanHTML` can send messages rendered as HTML in other users' clients. That is scripting-adjacent and risky. | Grant it only to yourself / trusted users. |
| **Third-party embeds** | YouTube / Telegram links render as iframe cards, which makes requests to those services from the viewer's browser. | Be aware of the privacy implications. |
| **"Calls" flag is UI-level** | `CanCall` is returned by `/api/me` and respected by the client; the server does not enforce it in `call_offer`. | Don't rely on it as a security boundary. |
| **Cleartext on Android** | The Android manifest allows cleartext traffic. | Always use HTTPS in production. |
| **Release APK signing** | The release build uses the *debug* signing key by default. | Create your own keystore for real distribution (see [Releasing](releasing.md)). |
| **Call recording** | When enabled by the admin, each side uploads its own audio. | Obtain consent where the law requires it. |

## Hardening checklist

1. Change `admin` / `admin`. Create personal accounts; don't share the admin one.
2. Set a long random `SECRET_KEY` (e.g. `openssl rand -hex 32`).
3. Serve over HTTPS (built-in TLS or, better, a reverse proxy such as nginx/Caddy).
4. Make the proxy set `X-Forwarded-For` itself and close the raw port in the firewall.
5. Keep `server.env`, `service.json`, `*.pem`, `google-services.json`, `netconfig.json` out of git (the provided `.gitignore` already does).
6. Restrict `CORS_ORIGINS` to your own domains.
7. Run the server as an unprivileged user; back up regularly, **encrypted**.
8. Use a TURN server with its own strong secret.
9. Disable *Call recording* unless you need it.
10. Update dependencies (`go get -u`, `flutter pub upgrade`) periodically.

## Reporting a vulnerability

Please do **not** open a public issue with exploit details. Use GitHub's *Security → Report a vulnerability* (private advisory) on the repository, or contact the maintainer privately. Expect a best-effort response; this is a personal project.
