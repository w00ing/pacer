# Pacer design

A lightweight macOS menu bar app that replaces CodexBar. It shows usage limits for Claude, Codex, Gemini (Antigravity) and OpenCode Go at a glance, and tells you how fast you are burning through each limit relative to the time left until it resets (pace).

## Goals and non-goals

**Goals**
- Always-visible percent remaining in the menu bar for each of four providers (their most constrained 5-hour, weekly or monthly limit)
- Reset times and pace ("at this rate you run out at 17:40")
- Threshold notifications
- A `pacer` CLI built on the same core
- Sparkle auto-update, Developer ID signed and notarized releases, open source

**Budget**
- App bundle under 10 MB (CodexBar 0.85.0 is 207 MB)
- Physical memory footprint (the Memory column in Activity Monitor; `footprint <pid>`) under 40 MB, idle CPU near 0%. RSS is not a budget: it counts shared system framework pages (an empty AppKit app with one status item already shows about 59 MB RSS), so it is reported only as context.
- One external dependency: Sparkle

**Non-goals (what we drop from CodexBar)**
- Browser cookie scraping, WKWebView, spawning TUIs in a PTY and parsing them, watchdog processes
- Cost tracking by scanning JSONL logs
- Widgets, multiple accounts, plugin runtime, 140+ providers
- Refreshing other tools' OAuth tokens (we only read them; see below)

## Data sources per provider

Principle: reuse the credentials each tool has already stored, **read-only**, and make a single HTTP call to the official endpoint or the one the tool's own CLI uses. Rotating another tool's refresh token can log that tool out, so we never refresh. When a token has expired we show the last known values greyed out (stale) with a hint such as "run claude once to refresh".

### Claude
- Request: `GET https://api.anthropic.com/api/oauth/usage`
  - Headers: `Authorization: Bearer <accessToken>`, `anthropic-beta: oauth-2025-04-20`, `User-Agent: claude-cli/<version> (external, cli)`
- Credentials: Keychain generic password with service `Claude Code-credentials`. On macOS Claude Code stores them only in the Keychain; `~/.claude/.credentials.json` is a fallback for other setups. When `$CLAUDE_CONFIG_DIR` is set the service name gets a hash suffix.
  - JSON: `claudeAiOauth.{accessToken, expiresAt (ms), subscriptionType, rateLimitTier}`
  - The token needs the `user:profile` scope. Tokens from `claude setup-token` do not work.
- Windows: `five_hour` (5h), `seven_day` (weekly), `seven_day_opus` / `seven_day_sonnet`, per-model weekly limits in `limits[]`, `extra_usage` (monthly extra usage)
  - Fields: `utilization` (percent used), `resets_at` (ISO 8601)
- On 429, honour `Retry-After`.
- Keychain access: Pacer reads the item by running `/usr/bin/security find-generic-password -s <service> -a <user> -w` (then without `-a` if not found), the same reader Claude Code itself uses, so `security` is already on the item's access list and normally no prompt appears. Pacer never uses Security.framework for this foreign item. On failure we go stale quietly and never prompt repeatedly (automatic refresh stops until the user clicks Refresh).
  - The account is the macOS user name. A stale item under another account (for example `root` from an old `sudo claude`) can exist; the user-named one is preferred.
- (To verify) Check whether the Claude Code statusLine input JSON carries rate-limit data. If it does, it is a push source that needs no Keychain access.

### Codex
- Request: `GET https://chatgpt.com/backend-api/wham/usage`
  - Headers: `Authorization: Bearer <access_token>`, `ChatGPT-Account-Id: <account_id>`
  - Use `chatgpt_base_url` from `~/.codex/config.toml` when present.
- Credentials: `tokens.access_token` and `tokens.account_id` in `~/.codex/auth.json` (`$CODEX_HOME` takes precedence)
- Windows: `rate_limit.primary_window`, `secondary_window`, `additional_rate_limits[]`. Classify by `limit_window_seconds`, not position: on the Pro plan (verified 2026-12-21) `primary_window` is the weekly window and `secondary_window` is null.
  - Fields: `used_percent`, `reset_at` (epoch seconds), `limit_window_seconds`
- Fallback when the token has expired: launch `codex -s read-only -a never app-server` and call `account/rateLimits/read` over JSON-RPC. Codex refreshes its own token, so this is safe. Start it briefly and exit right away.

### Gemini (Antigravity)
- Since 2026-06-18, individual Google AI Pro accounts can no longer use the Gemini CLI / Code Assist quota API (`cloudcode-pa ... retrieveUserQuota`). Those users moved to Antigravity.
- Source: an `agy usage --json` subprocess (documented command in agy v1.5.22+)
  - Close stdin, set `AGY_CLI_DISABLE_AUTO_UPDATE=true`, 90 s timeout
  - Response: `command.data.groups[].buckets[]` with `{id, window: "5h"|"weekly", remaining_fraction, reset_time?}`
  - Groups: "Gemini Models" (gemini-5h, gemini-weekly) and "Claude and GPT models" (3p-5h, 3p-weekly)
  - Buckets that have never been used have no `reset_time`.
- Because of the Antigravity terms we do not call the internal language server RPCs or its OAuth directly. Poll no more often than every 5 minutes (no documented rate).

### OpenCode Go
- Request: `GET https://opencode.ai/inference/go/v1/usage` with `Authorization: Bearer <key>` (documented in opencode `console/go.mdx`)
  - Response: `usage.{rolling, weekly, monthly}.{status, percent (integer percent used), resetsAt}`
  - 401 means a bad key; 403 `EntitlementError` means no Go subscription
  - Limit structure: 5-hour = 20% of the monthly allowance, weekly = 50% (resets Monday 00:00 UTC), monthly = billing period
- Credential order:
  1. A Go API key entered in Pacer settings (stored in Pacer's own Keychain item). This is the documented, supported way and the recommended one.
  2. `~/.local/share/opencode/opencode.db` (SQLite, opened read-only), table `credential`, `active=1 AND integration_id IN ('opencode-go','opencode')`, preferring `opencode-go`. Use `key` or `access` from the `value` JSON.
  3. Legacy `~/.local/share/opencode/auth.json`, entry `opencode-go.key`
- The docs do not say whether an OpenCode OAuth access token works on this endpoint. Verified 2026-12-21: it does (HTTP 200).

## Pace

Each window has `used` (0–1), `resetsAt`, and `duration` (5h, 7d, month).

- Elapsed fraction: `elapsed = 1 - (resetsAt - now) / duration`
- Pace: `pace = used / elapsed` (above 1 means burning too fast)
- Projected exhaustion: `now + (1 - used) / (used / elapsedTime)`. If that is before `resetsAt`, show "at this rate you run out at HH:mm".
- Draw a tick on each bar at the `elapsed` position ("where you should be by now") so actual usage can be compared against it.
- No pace for windows without `resetsAt` (unused buckets). Suppress pace warnings in the first 5% of a window.

## UI

### Menu bar item
- One compact item per enabled provider: the provider's logo followed by the percent **remaining**, e.g. `[Claude] 62%  [OpenAI] 88%  [Gemini] 93%  [OpenCode] 40%`. Monospaced digits so the width stays stable.
- Logos are small monochrome template images (about 14 pt) bundled as vector PDFs (`Resources/ProviderLogos`), so they follow the menu bar colour: Claude and OpenAI and Google Gemini marks from Simple Icons (CC0), the OpenCode mark from the opencode repository (MIT). The same logos appear in the popover card headers. Logos belong to their owners and identify the service only.
- Each number is 100 − used of the provider's most constrained window: the minimum remaining across its 5-hour, weekly and monthly windows. Model-specific windows are ignored for this number.
- `–` replaces the number when the provider is stale, errored or not configured.
- Monochrome text that follows the system menu bar colour. A provider's percent text turns orange only when its remaining percent drops under the warning threshold (default 20% left = 80% used), red under the critical threshold (default 5% left). The logo always stays monochrome. The `%` sign stays in both modes.
- Order and visibility are configurable in settings.
- Two display modes (Settings → Menu bar), switched instantly:
  - **Full** (default): logo + remaining percent for every enabled provider.
  - **Compact**: only the provider with the lowest remaining percent (ties go to the first in settings order; unavailable providers are skipped). If no provider has a value, the app glyph with `–`. Meant for crowded menu bars (many items plus the notch push wide items behind the overflow chevron).
- Both modes are kept as narrow as possible: tight logo-to-number spacing, no extra padding. The tooltip always lists every provider.

### Popover (`NSStatusItem` + `NSPopover` hosting SwiftUI)
- Four provider cards, each with the provider logo, plan name, last updated time and one row per window.
- Row: label / bar with pace tick / percent used / "resets in 2h 13m" / when relevant "runs out at 17:40 at this rate"
- Footer: refresh, settings, quit.
- Errors and stale state appear as one line inside the card with the cause and the fix.

### Settings (one small window)
- Enable/disable and reorder providers, menu bar mode (Full / Compact), refresh interval, notification thresholds and toggles, OpenCode Go API key, launch at login (SMAppService), install the command line tool, check for updates.

## Notifications
- macOS notification (UserNotifications) the first time a window crosses a threshold (default 80% and 95%)
- Optional: pace warning ("you will run out before reset at this rate"), reset notification
- At most once per window per reset cycle, keyed by `(provider, windowID, resetsAt, threshold)`.
- When one update crosses several thresholds at once (for example 70% → 97%), a single alert is posted for the highest threshold crossed and every crossed key is marked as fired.
- A key is marked only after the notification was accepted by the system, so alerts held back while permission is pending are delivered later in the same cycle (and dropped if the window has reset meanwhile).

## Refresh policy
- Default interval: 2 minutes for HTTP providers, 5 minutes for agy. Opening the popover refreshes immediately if the last refresh is older than 60 s.
- Pause while asleep, refresh on wake (NSWorkspace notifications). Double the interval in Low Power Mode.
- Exponential backoff on failure (max 30 min). On 429, `Retry-After` replaces the backoff (Gemini's 5-minute minimum still applies).
- Errors that need the user (Keychain read denied, rejected API key, no subscription) stop that provider's automatic refresh. It resumes only on a manual Refresh, a credential change (e.g. saving a new OpenCode Go key), or turning the provider off and on in settings. Other settings changes, such as the refresh interval, do not resume it.
- Providers run independently and in parallel. One slow or failing provider never blocks the others.

## Layout

```
pacer/
  Package.swift               PacerCore, the pacer CLI and the PacerApp executable (SwiftPM; Sparkle for the app only)
  Sources/
    PacerCore/                UI-free core shared by the app and the CLI (no dependencies)
      Model.swift             UsageWindow, ProviderSnapshot, Pace, SnapshotStatus, ProviderError
      Claude/Codex/Gemini/OpenCodeGo.swift   Providers and their pure parsers
      Environment.swift       ProviderEnvironment (injectable HTTP, subprocess runner, clock), HTTP client
      Commands.swift          Subprocess runner, executable lookup, Codex app-server JSON-RPC
      PacerKeychain.swift     Pacer's own Keychain item (OpenCode Go API key)
      Storage.swift           SnapshotCache, PacerSettings, PacerDefaults
      UsageService.swift      Error → snapshot mapping, parallel refresh, CLI report/exit codes
    PacerApp/                 AppKit + SwiftUI app (NSStatusItem + NSPopover)
      StatusItem/             Menu bar title (logo + percent remaining, Full/Compact) and status item controller
      Popover/, Settings/
      Scheduler.swift         Per-provider intervals, sleep/wake, backoff, Retry-After
      Notifier.swift          Threshold, pace and reset notifications
      Updater.swift           Sparkle
    pacer/                    CLI entry point
  Resources/                  Info.plist template, AppIcon.iconset, ProviderLogos (vector PDFs + source SVGs)
  scripts/                    build.sh, notarize.sh, appcast.sh, release.sh
  Tests/PacerCoreTests/       Fixture-based response parsing per provider, pace math, runner, settings, CLI logic
```

**Core types**
```swift
struct UsageWindow { id: String; label: String; used: Double; resetsAt: Date?; duration: TimeInterval?; kind: .session|.weekly|.monthly|.model }
struct ProviderSnapshot { provider: ProviderID; plan: String?; windows: [UsageWindow]; fetchedAt: Date?; attemptedAt: Date; status: SnapshotStatus /* ok|stale|error|notConfigured + message + needsUserAction */; retryAfter: Date? }
protocol UsageProvider { var id: ProviderID { get }; func fetch() async throws -> ProviderSnapshot }
```

**Cache**: `~/Library/Application Support/Pacer/snapshot.json`, written on every refresh, so the app shows the last values immediately at launch.

## CLI
- `pacer status` as a table, `pacer status --json`
- Reads the app's cache by default (avoids duplicate calls and Keychain prompts). `--refresh` fetches directly.
- Shipped inside the bundle at `Contents/MacOS/pacer`; settings offer a button to symlink it to `~/.local/bin/pacer`.
- Exit codes: 0 ok, 1 error, 2 a threshold is exceeded (handy for scripts and statuslines).

## Build and release
- Swift 6, macOS 15+, arm64 only (halves the bundle). Xcode 27.3.
- Everything builds with SwiftPM (no Xcode project). `scripts/build.sh` builds the `PacerApp` and `pacer` products and assembles and signs `build/Pacer.app` by hand (Info.plist, `iconutil` icon, embedded Sparkle.framework thinned to arm64). XcodeGen was dropped because `xcodebuild` needs an admin-only first-launch step and the hand-assembled bundle is simpler.
- Developer ID Application signing, `notarytool` notarization and stapling via local scripts (`scripts/release.sh`, `scripts/notarize.sh`, `scripts/appcast.sh`; see `docs/RELEASING.md`).
- Sparkle: EdDSA key (private key in the login Keychain, account `com.wooyeong.pacer`), appcast.xml and zip published on GitHub Releases; feed URL `https://github.com/w00ing/pacer/releases/latest/download/appcast.xml` (a release asset).
- License: MIT. We do not copy code from CodexBar (MIT); we only use its documentation of the endpoints as a reference.

## Risks
- Every endpoint except OpenCode Go's is unofficial and can change without notice. Parse leniently (ignore unknown or missing fields), isolate failures to the card, and catch shape changes with fixture tests.
- Claude token expiry: data can go stale while Claude Code is not in use. An intentional trade-off.
- `agy usage` may be slow (seconds) or rate-limited.
- The OpenCode OAuth token may be rejected by the Go usage endpoint. If so, guide the user to enter an API key. (Verified 2026-12-21: the OAuth access token from `opencode.db` is accepted.)

## Milestones
1. **M1 core + CLI**: fetch all four providers, pace math, `pacer status`. Confirm real values for all four on a real account.
2. **M2 menu bar app**: icon, popover, scheduler, cache, launch at login.
3. **M3 notifications + settings**.
4. **M4 release**: signing and notarization, Sparkle, README, GitHub Releases.
