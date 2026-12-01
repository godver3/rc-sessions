# RC Sessions for Android

A native Android version of the RC Sessions app (Kotlin + Jetpack Compose, minSdk 26). It talks to the same helper (`../helper/server.js`) as the iOS app and the web app.

## Build

Needs JDK 17 and the Android SDK (set `sdk.dir` in `local.properties` or `ANDROID_HOME`).

```bash
./gradlew assembleDebug
adb install -r app/build/outputs/apk/debug/app-debug.apk
```

The application id is set in one place, `appId` in `app/build.gradle.kts` (default `dev.rcsessions.app`). Change it before publishing your own build.

## Configure

Open the setup link the helper prints when it starts (`rcsessions://configure?server=…&token=…`) on the phone, for example from a note or a message, and the app fills in the server and token. Or type them on the first screen: the server is `host:4748` (your Mac's LAN or tailnet name), the token is the contents of `helper/.token`.

The token is stored encrypted with an Android Keystore key. The helper speaks plain HTTP, so the app allows cleartext traffic; keep port 4748 to your LAN or tailnet.

## What it does

- Session list grouped by folder (or one flat list), with Pinned, Running and New sections, search, the Mac's load, a look-back window (past week by default), unread tracking, hiding and pinning (long-press a session).
- New session sheet: folder, name, first message, screenshots, model, effort and permission mode; asks before trusting a new folder.
- Native chat view polling `/transcript?since=`, with Markdown, tool calls and results (tap to expand), images and videos from `/api/file`, and a composer with screenshots for sessions the helper started.
- Question, permission, terminal menu and settings-dialog cards; a key row (Esc, Enter, arrows, Tab, Shift+Tab, Ctrl+C…); model and effort switching; interrupt; stop background tasks.
- Resume, take over, and "Open in Claude" (`claude://code/session_…`, falling back to claude.ai).
- Usage (plan limits from `/usage`) and the Notifications (notes) list.

## Push notifications (optional)

The app builds and runs without Firebase. To turn pushes on:

1. Create a Firebase project, add an Android app with your `appId`, and download `google-services.json` into `app/`. The build applies the google-services plugin only when that file exists (it is git-ignored).
2. In the Firebase console, Project settings → Service accounts → Generate new private key. Save it as `helper/fcm.json` (git-ignore it; it is a secret).
3. Rebuild and reinstall the app. It asks for notification permission and registers its FCM token with `POST /api/devices` (`platform: "android"`).

`helper/fcm.js` sends through the FCM HTTP v1 API with no dependencies. It sends data-only messages (`title`, `subtitle`, `body`, `sessionId`, `noteId`, `kind`), and the app builds the notification, skipping the chat that's open. Tapping one opens that chat, or the Notifications list for a note.
