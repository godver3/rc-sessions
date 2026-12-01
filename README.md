# RC Sessions

Phone and browser apps for the [Claude Code](https://code.claude.com) sessions on your Mac. It lists every session grouped by folder, newest first. You can start new Remote Control sessions in any folder, resume old ones, and either hand off to the Claude app or chat natively: answer questions and permission prompts, attach screenshots, switch model and effort, and get push notifications when a session finishes or needs you.

There are three clients and one small server:

- **`helper/`**: a dependency-free Node server that runs on the Mac (port 4748). It reads Claude Code's local files and drives the sessions it starts through a pseudo-terminal. It needs no Anthropic credentials.
- **`ios/`**: the SwiftUI iPhone/iPad app (iOS 17+, generated with xcodegen).
- **`android/`**: the Jetpack Compose Android app (Android 8+). See [android/README.md](android/README.md).
- **`helper/web/`**: a browser version served by the helper itself.

> **Unofficial.** This isn't made or endorsed by Anthropic. It relies on Claude Code internals (local session files, hook behaviour, terminal key sequences) that can change with any release. It was last checked against Claude Code 2.1.296. If you only need to drive a session from your phone, Claude Code's built-in [Remote Control](https://code.claude.com/docs/en/remote-control) and the official Claude app may be all you need.

Prior art: [antoniolg/remote-sessions](https://github.com/antoniolg/remote-sessions) and [semenov/hangar](https://github.com/semenov/hangar) (both MIT) use the same pattern: a Mac daemon starts `claude --remote-control` and the phone hands off to the Claude app.

## Security

The helper can start Claude Code in any folder and type into its sessions, so **anyone with the token effectively has a shell on your Mac.**

- The token is generated on first run in `helper/.token` (mode 600). Treat it like an SSH key.
- The helper speaks **plain HTTP** on `0.0.0.0:4748`. Only reach it over your LAN or a private network such as [Tailscale](https://tailscale.com). Never port-forward it to the internet. If you need HTTPS, put it behind `tailscale serve` or a reverse proxy.
- The web app signs in with the same token and keeps it in an `HttpOnly`, `SameSite=Strict` cookie.
- The optional proxy listener (`127.0.0.1:4749`, off by default) trusts a user header set by your reverse proxy. Enable it only if your proxy does its own authentication (see [Web app](#web-app)).
- `/api/file` serves any image or video under your home folder, `/Volumes` or `/tmp` to a client holding the token.

## Setup

Requirements: macOS, Node.js 18+, Claude Code signed in (a plan that includes Remote Control).

```bash
curl -fsSL https://raw.githubusercontent.com/godver3/rc-sessions/main/install.sh | bash
```

This clones the repo into `~/rc-sessions` and runs `helper/install.sh`, which installs a launchd agent (`com.rcsessions.helper`) and prints the phone setup link. Run the same command again to update. From a clone, you can run `helper/install.sh` yourself, remove it with `helper/install.sh uninstall`, or try it without installing with `node helper/server.js`. The installer looks for `claude` on your `PATH` or in `~/.local/bin`. Set `CLAUDE_BIN_DIR`, or `claudePath` in `helper/config.json`, if it's elsewhere.

The log (`helper/.logs/server.log`) prints a link like `rcsessions://configure?server=…&token=…`. Open it on the phone (AirDrop it, or open it from Notes) to set the app up. You can also type the server (`my-mac.local:4748` or your Tailscale name) and token into the app's Settings.

**Prebuilt apps** are attached to each [release](https://github.com/godver3/rc-sessions/releases):

- `RCSessions-<version>.apk`: install it on Android. You may need to allow installs from your browser or file manager.
- `RCSessions-<version>-unsigned.ipa`: sideload it with [AltStore](https://altstore.io) or [Sideloadly](https://sideloadly.io), which sign it with your Apple ID. With a free Apple ID you re-sign it every 7 days.

Prebuilt apps have **no push notifications**: iOS push needs an APNs key from the team that signed the app, and Android push needs your own Firebase project. Everything else works. For push, build from source as below. Maintainers make the prebuilt apps with `./build.sh ipa|apk|release` (the version is in `VERSION`).

**Web:** open `http://<your-mac>:4748/` and paste the token.

**iOS:** you build it yourself with your own Apple developer account:

```bash
cp ios/local.env.example ios/local.env   # set RCS_TEAM_ID and RCS_BUNDLE_ID
cd ios && set -a && . ./local.env && set +a && export RCS_VERSION=$(cat ../VERSION) && xcodegen generate && open RCSessions.xcodeproj
```

`ios/build-device.sh` builds and installs it on a connected iPhone. `ios/build-ota.sh` publishes an over-the-air install page that the helper serves at `/ota/` (pair it with `tailscale serve` for HTTPS).

**Android:** see [android/README.md](android/README.md).

### `helper/config.json` (optional, git-ignored)

```json
{
  "folders": ["~/code/my-app"],
  "claudePath": "~/.local/bin/claude",
  "exclude": ["~/Library/", "/private/", "/tmp/", "/var/folders/"],
  "maxAgeDays": 30,
  "permissionMode": null,
  "gamesJson": null,
  "web": { "trustedUserHeader": null }
}
```

`folders` are always listed, even with no sessions. `gamesJson` points at an optional JSON file with more folders (`{"root": "~", "games": [{"dir": "name"}]}`).

### Push notifications

- **iOS:** create an APNs key at developer.apple.com → Certificates, Identifiers & Profiles → Keys (tick *Apple Push Notifications service*). Put the `.p8` in `helper/` (git ignores `*.p8`) and create `helper/apns.json`:

  ```json
  { "keyId": "<KEYID>", "teamId": "<TEAMID>", "keyPath": "/path/to/helper/AuthKey_<KEYID>.p8", "bundleId": "<your bundle id>" }
  ```

- **Android:** uses Firebase Cloud Messaging. See [android/README.md](android/README.md).

Restart the helper, then use Settings → Notifications → *Send test notification* in the app.

## How the helper works

It reads only local Claude Code state and needs no Anthropic credentials:

- **Sessions:** `~/.claude/projects/*/*.jsonl`. It takes the title from `custom-title`, then `ai-title`, then the first prompt, and the claude.ai id from `bridge-session`. Activity comes from message timestamps. Only files touched within the look-back window are read, and they're read incrementally and cached.
- **Live state:** `~/.claude/sessions/<pid>.json` gives the running process, busy/idle status and the current Remote Control id.
- **`rc` servers:** `bridge-pointer.json` in each project dir marks folders with a running `claude remote-control` server (the green antenna icon).
- **Folders:** every folder with recent sessions, plus `folders` in `helper/config.json`.

New sessions run `claude --remote-control <name> --name <name>` in the folder under a pseudo-terminal (`script(1)`). A separate session is needed because a folder can only have one `claude remote-control` server. "Resume with Remote Control" runs `claude --resume <id> --remote-control`. Spawned sessions keep running after the helper restarts. They exit when you end them, for example with `/exit` from the phone, or once they've been idle for 12 hours (`IDLE_STOP_HOURS`, 0 to turn off). Idle means no message and nothing typed in that time, status idle, nothing pending and no background task. A stopped session stays in the list and Resume brings it back.

Limitation: when a session started by a `claude remote-control` server has ended, its local transcript no longer links to its claude.ai id. These show as "RC ended" and can be resumed but not reopened.

## API

All endpoints except `/api/health`, `/api/login` and `/api/whoami` need `Authorization: Bearer <helper/.token>` (or the web app's cookie, set by `POST /api/login {token}`).

| Method | Path | |
| --- | --- | --- |
| GET | `/api/sessions?days=14&include=<ids>` | `{host, folders:[{path, name, served, sessions:[…]}], system}`; `system` is the Mac's load (CPU %, load average, memory used as Activity Monitor counts it, swap, Claude Code and simulator process counts), sampled every 5 s; `include` lists those sessions however old (the app passes its pinned chats) |
| POST | `/api/sessions` | `{folder, name?, prompt?, permissionMode?, model?, effort?}` → `{remoteId, url}` |
| GET | `/api/models` | `{models:[{id, label, blurb}], macDefault}`, the models the app offers (`models` in config.json replaces the list) |
| GET | `/api/usage?refresh=1` | `{fetchedAt, limits:[{label, percent, resets}]}`, plan usage from Claude Code's `/usage`; without `refresh` the last reading |
| POST | `/api/sessions/:id/model` | `{model}`, switches an idle helper-started session's model for that session only |
| POST | `/api/sessions/:id/effort` | `{effort: low\|medium\|high\|xhigh\|max}`, the same for effort |
| POST | `/api/sessions/:id/stop-background` | Ends the background commands a finished turn left running; `{stopped}` |
| GET | `/api/notes` | `{notes:[{id, title, body, source, url, createdAt}]}`, newest first |
| POST | `/api/notes` | `{title, body, source?, url?}`: push to every phone and keep it → `{id, sent}` |
| DELETE | `/api/notes[/:id]` | Delete one note, or all |
| GET | `/api/file?path=…` | An image or video (mp4/mov/m4v) under home, /Volumes or /tmp; supports Range for streaming |
| GET | `/api/poster?path=…` | A video's first frame as JPEG (ffmpeg, cached) |
| POST | `/api/sessions/:id/form` | `{row, key: left\|right\|enter}`: moves a settings dialog's cursor to that row and presses the key → `{form}` (null once it closes) |
| POST | `/api/sessions/:id/resume` | → `{remoteId, url}` |
| POST | `/api/sessions/:id/takeover` | stops the Mac process holding an idle session (e.g. Claude desktop), then resumes it with Remote Control |
| GET | `/api/sessions/:id/transcript?since=N` | chat items for the native view |
| POST | `/api/sessions/:id/answer` | `{answers:[{selected:[i], other}]}` for a pending question, or `{decision: allow\|always\|deny}` for a permission prompt |
| POST | `/api/sessions/:id/input` | `{text}` or `{key: esc\|enter\|1\|2\|3\|up\|down\|shiftTab\|ctrlC}` — typed into a helper-started session |

## Native view (beta)

Settings → "Open chats in" (also in the list's filter menu) switches taps between the Claude app and a native chat view. The native view polls the transcript from the Mac. For sessions the helper started, resumed or took over, it can also reply: the helper appends to that session's input file, which `tail -f` feeds into its terminal (messages go in as a bracketed paste, then Enter). Other sessions are read-only there, with Take over or Resume buttons. Nothing here uses Anthropic credentials.

### Screenshots

The composer and the New session sheet take screenshots from the photo picker or pasted into the message (a UIKit text view catches image pastes). The app scales them to 2000 px JPEG and sends them base64 with the message (`images` on `/input` and `POST /api/sessions`). The helper saves them in `helper/.uploads` (cleared after 7 days) and pastes each file path into the session, which Claude Code turns into an `[Image #n]` attachment, then types the text and Enter. A new session with images starts without a prompt and gets its first message once it's idle.

### Notifications

The helper watches Claude Code's session statuses (`~/.claude/sessions/*.json`, every 3 s) and pushes to registered phones when a session goes from working to idle after at least 10 s ("finished", with the start of Claude's reply) or starts waiting for input ("needs input", with the question or permission when known). A turn that leaves a background command running (Claude Code reports `shell` with no tool call in progress) isn't finished until that command ends; the app lists it under Running with a teal dot and "Background task". "Stop background tasks" (chat ••• menu or a long press in the list, `POST /api/sessions/:id/stop-background`) ends them once the turn is over: each shell Claude Code's Bash tool started (it sources `~/.claude/shell-snapshots/…`) and everything under it, SIGTERM then SIGKILL after 3 s. Claude usually replies briefly to the task ending. It skips a chat the app currently has open. Tapping a notification opens the chat. The phone registers its APNs token with `POST /api/devices` (stored in `helper/devices.json`).

**Notifications from other agents and scripts** (reminders and alerts not about a chat) go through `node helper/notify.js --title "…" --body "…" [--source name] [--url link]` or `POST /api/notes {title, body, source?, url?}`. They're kept in `helper/.notes/notes.json` (last 300) and listed in the app under the bell (or View options → Notifications); tapping such a notification opens that list. Scripts that call `apns.js` directly are caught too: any push without a `sessionId` is recorded as a note (the same title and body within 2 minutes counts once, since scripts send one push per phone) and gets a `noteId`.

### Models and usage

New sessions take `--model`. A running helper-started session is switched through its `/model` menu: arrow keys onto the model, then `s` ("this session only"). A digit or Enter would also save it as the Mac's default in `~/.claude/settings.json`. Effort works the same way through the `/effort` slider: ← to "low" (it stops there), → to the level, then `s`. The session's current effort is read off its status bar. With a cached conversation, Claude Code asks to confirm either change, and the helper answers 1. The transcript records `Set model to …`, so the session's model comes from there (or from the latest reply). While a switch runs, the session doesn't show as waiting.

Usage is read off a throwaway `claude` started in `~` under a pty, with `/usage` typed into it. `CLAUDE_CODE_CHILD_SESSION=1` keeps it from saving a transcript. A read takes about 10s, so the last result is cached.

### Questions and permission prompts

Helper-started sessions run with hooks (`--settings .run/<dir>/hooks.json`). `PermissionRequest` (which also fires for `AskUserQuestion`) writes the prompt to `pending.json`; `PostToolUse`, `PostToolUseFailure`, `UserPromptSubmit` and `Stop` clear it, and the helper drops it once Claude Code's session status stops being `waiting` (a rejected prompt fires no hook). The transcript endpoint returns it as `pending`, and the app shows a question card or an Allow / Always allow / Deny card. Answers are typed as the terminal expects (worked out against Claude Code 2.1.296): a single-choice question takes the option's number; multiple choice toggles numbers then Tab; "Other" is the extra last option (for multiple choice: tick it, arrow down onto it, type, Tab, Enter); the review screen takes 1. Permission: 1 allows, 2 always allows (only offered when Claude Code suggests a rule), Esc denies.

For a session that's waiting on something no hook described (e.g. one started before hooks), the helper reads the menu off the session's terminal instead. `helper/vt.js` is a small terminal emulator fed from the session's output log; it rebuilds the screen, and `parseMenu` finds the numbered options, their descriptions, checkboxes, the highlighted option and the question text. The app shows that as a menu card; tapping an option sends its number, and Next / Esc send Tab / Esc. New sessions get a 100×50 terminal (older ones use Claude Code's 80×24 default) so fewer menu lines are hidden. The rendered screen is available behind the card's Terminal button. Settings dialogs under a `▔▔▔` border with a "←/→ to change" hint (e.g. "Teach auto mode about your environment?") are read by `parseForm` instead: the app shows them as a form with switches for true/false rows, ‹ › for other values and buttons for action rows like Continue. A numbered list only counts as a menu with a ❯ cursor on it, below the last such border, so lists in Claude's reply aren't mistaken for one.

## Web app

`helper/web/` is a dependency-free browser version of the app for desktop use. It has the session list (Pinned, Running and New folders, the Mac's load, hiding, unread), the native chat with Markdown, images, videos, the question / permission / menu / settings-dialog cards and the key bar. It also does new sessions, model and effort switching, plan usage, the Notifications list, and desktop notifications while the page is open. Pins, hidden items and read state are kept in the browser, separate from the phone.

The helper serves it on its main port, signed in with the token. For access from outside your network, you can instead put it behind a reverse proxy that does its own sign-in (for example Caddy with `forward_auth` to an auth proxy such as tinyauth or Authelia). Set `"web": {"trustedUserHeader": "remote-user"}` in `config.json`, and the helper also serves the app and API on `127.0.0.1:4749` (`WEB_PORT`). That listener trusts the header and doesn't ask for the token. Only the proxy on the same Mac should reach it.

## Tests

The UI tests drive the app against the running helper:

```bash
cd ios
TEST_RUNNER_RCS_TOKEN="$(cat ../helper/.token)" xcodebuild test -project RCSessions.xcodeproj \
  -scheme RCSessions -destination 'platform=iOS Simulator,name=iPhone 18 Pro' -derivedDataPath build
# add TEST_RUNNER_RCS_CREATE_FOLDER=<a scratch folder name> to also start a real session (archive it afterwards)
```

Screenshots go to `/tmp/rcs`.

## License

MIT. See [LICENSE](LICENSE).
