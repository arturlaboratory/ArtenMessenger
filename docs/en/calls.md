# Calls, STUN and TURN

[Back to docs](../README.md) · [Русский](../ru/calls.md)

<table>
  <tr>
    <td colspan="2"><img src="../screenshots/video-call-web.png" width="100%"></td>
  </tr>
  <tr>
    <td><img src="../screenshots/video-call-android-landscape.png" width="100%"></td>
    <td><img src="../screenshots/video-call-android-portrait.png" width="60%"></td>
  </tr>
</table>

## How calls work

- Calls are **peer to peer WebRTC**. The server only passes signalling messages (`call_offer`, `call_answer`, ICE candidates, `call_meta`, `call_end`); audio and video do not go through it unless a TURN relay is needed.
- When a call starts, each client downloads its ICE configuration from `GET /api/rtc_config`. It contains your STUN servers and — if configured — TURN servers with **temporary credentials** generated per user (`username = <expiry-unix-time>:<login>`, `credential = base64(HMAC-SHA1(secret, username))`, the scheme used by coturn's `use-auth-secret`). Credentials expire after `ttl_hours` (default 24 × 365 hours).
- If the callee's app is closed, a `call` push (FCM) wakes the phone and shows the full-screen incoming call screen. See [Push notifications](push-notifications.md).
- A finished or missed call becomes a **call record** inside the chat (duration, connection type such as `DIRECT` / `TURN`, and optional audio tracks).

## What you need

| Scenario | Needed |
|---|---|
| Both people on the same LAN | Just the server |
| Both on normal home/mobile networks | A STUN server (default `stun:stun.l.google.com:19302`) — works for most pairs |
| Strict NAT, corporate Wi-Fi, mobile carriers with symmetric NAT | A **TURN** relay (coturn) |
| Calls in a browser | **HTTPS** (browsers block camera/microphone on plain HTTP except `localhost`) |

## Setting up TURN with coturn

1. Install coturn on a public server (it can be the same machine as the messenger).
2. `/etc/turnserver.conf`:
   ```ini
   listening-port=3478
   fingerprint
   use-auth-secret
   static-auth-secret=PUT_A_LONG_RANDOM_SECRET_HERE
   realm=turn.example.com
   no-multicast-peers
   # optional TLS (turns:) on 5349
   # tls-listening-port=5349
   # cert=/etc/letsencrypt/live/turn.example.com/fullchain.pem
   # pkey=/etc/letsencrypt/live/turn.example.com/privkey.pem
   # relay port range (open it in the firewall)
   min-port=49152
   max-port=65535
   ```
3. Open in the firewall: `3478/udp`, `3478/tcp` (and `5349/tcp` for TLS), and the relay range `49152-65535/udp`.
4. In the messenger's `server.env` (or *Admin → Network & Domains*):
   ```
   TURN_URL=turn:turn.example.com:3478
   TURN_SECRET=PUT_A_LONG_RANDOM_SECRET_HERE
   ```
   `TURN_URL` may contain several URLs separated by spaces or commas. For a URL without `?transport=…` the server automatically publishes both a `udp` and a `tcp` variant.
5. Restart (or save in the admin panel) and make a test call between two networks. The call record shows `TURN` when the relay was used and `DIRECT` for a direct path.

The *Network & Domains* page can also add **extra ICE servers** (`ice`) as a fallback (any STUN/TURN with a fixed username and credential).

## Quality settings

During a video call you can switch **MAX / HD / SD / LD**:

| Preset | Web (ideal resolution) | Android |
|---|---|---|
| MAX | up to 3840×2160 | 1080p, 30 fps |
| HD | 1280×720 | 720p, 30 fps |
| SD | 640×480 | 480p, 30 fps |
| LD | 320×240 | 240p, 15 fps |

The other side is told about the change (`call_meta`). Quality switching is disabled while screen sharing.

## Controls

Microphone mute, speaker, camera on/off, front/rear camera, hang up; screen sharing in the web client (the Android app shows the shared screen as incoming video). The web client has a connection overlay showing the media path; Android shows the path in the chat record.

Android-specific settings (*Settings → Calls*):

- **Loudspeaker by default**
- **Large buttons** (a simplified mode for older users)
- **Full-screen calls** (open the call over other apps; needs permissions)
- **Auto-answer** (works with full-screen calls)

<img src="../screenshots/27-android-call-settings.jpg" width="260">

## Call recording

*Admin → Parameters → record calls* (off by default). When on, each participant's client records **its own side** and uploads it; the call record in the chat and in *Admin → Calls* then offers a combined player and separate tracks for each person. Administrators can delete the audio of any call. Tell your users if you enable this.

<img src="../screenshots/23-web-call-recordings.jpg" width="100%">

## Admin tools for calls

- *Admin → Calls & Audio*: filter by participant and date, see active calls, **end a call by force**, play and delete recordings.
- User permission **Calls** enables or hides the calling UI for a user.

<img src="../screenshots/24-admin-calls.jpg" width="100%">

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| No camera/microphone prompt in the browser | Not on HTTPS |
| Call connects but there is no audio/video | Strict NAT and no TURN; or TURN ports blocked |
| Call works on Wi-Fi but not on mobile data | Add TURN; check `TURN_SECRET` equals coturn's `static-auth-secret` |
| Phone does not ring when app is closed | Android push not configured, notifications or *display over other apps* not allowed, battery optimization — see [Push](push-notifications.md) |
| `TURN` shown for every call | STUN unreachable or the peers' NAT blocks direct paths — expected on some networks |
