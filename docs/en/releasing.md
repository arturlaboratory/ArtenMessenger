# Releasing: publishing the APK

[Back to docs](../README.md) · [Русский](../ru/releasing.md)

Do **not** commit APK files to git — they bloat the repository forever. Use **GitHub Releases**.

## 1. Build

```bash
flutter build apk --release
# output: build/app/outputs/flutter-apk/app-release.apk
```

Users choose the server on the login screen, so one APK serves everyone. To change the default server and presets, edit `lib/utils/net_config.dart` and `lib/screens/login_screen.dart` before building.

## 2. Sign properly

By default the release build is signed with the **debug** key. For a real distribution:

```bash
keytool -genkey -v -keystore arten-release.jks -keyalg RSA -keysize 2048 -validity 10000 -alias arten
```

Configure `android/key.properties` + `android/app/build.gradle` signing config, and **never commit** the keystore (`*.jks`, `*.keystore` are in `.gitignore`).

> **Important:** the in-app updater installs a new APK only if it is signed with the **same key** as the installed one. Changing the key means users must uninstall and reinstall.

## 3. Checksum

```bash
sha256sum app-release.apk
```

Publish the SHA-256 in the release notes. The same hash goes into Admin → *APK update* (`apk_hash`) if you use the in-app updater.

## 4. Create the release

1. GitHub → **Releases → Draft a new release**.
2. Tag: `v1.0.0`. Title and notes (what's new, SHA-256, minimum Android 8.0 / API 26).
3. Attach `app-release.apk` (rename to e.g. `arten-messenger-1.0.0.apk`).
4. State clearly in the notes: *"Push notifications do not work in this build unless you are on the author's server — build from source with your own Firebase keys."*
5. Publish.

With the GitHub CLI:

```bash
gh release create v1.0.0 arten-messenger-1.0.0.apk --title "v1.0.0" --notes-file RELEASE_NOTES.md
```

## 5. Optional: in-app update

Upload the APK somewhere reachable over HTTPS (a GitHub release asset URL works), then in Admin → *Update APK* set `apk_version`, `apk_url`, `apk_hash`. Clients check the SHA-256 and ZIP integrity before installing.

## Future: shared push service

If the project grows, a small notification relay could let prebuilt APKs receive push for third-party servers. That is a roadmap item, not implemented.
