# Pacer design

A lightweight macOS menu bar app that replaces CodexBar. It shows usage limits for Claude, Codex, Gemini (Antigravity) and OpenCode Go at a glance, and tells you how fast you are burning through each limit relative to the time left until it resets (pace).

## Goals and non-goals

**Goals**
- Always-visible mini bars in the menu bar for the 5-hour, weekly and monthly limits of four providers
- Reset times and pace ("at this rate you run out at 17:40")
- Threshold notifications
- A `pacer` CLI built on the same core
- Sparkle auto-update, Developer ID signed and notarized releases, open source

**Budget**
- App bundle under 10 MB (CodexBar 0.85.0 is 207 MB)
- Resident memory under 40 MB, idle CPU near 0%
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
- Keychain access: with Developer ID signing, "Always Allow" survives rebuilds. Claude Code may rewrite the item and drop the grant, which brings the prompt back. On failure we go stale quietly and never prompt repeatedly.
- (To verify) Check whether the Claude Code statusLine input JSON carries rate-limit data. If it does, it is a push source that needs no Keychain access.

### Codex
- Request: `GET https://chatgpt.com/backend-api/wham/usage`
  - Headers: `Authorization: Bearer <access_token>`, `ChatGPT-Account-Id: <account_id>`
  - Use `chatgpt_base_url` from `~/.codex/config.toml` when present.
- Credentials: `tokens.access_token` and `tokens.account_id` in `~/.codex/auth.json` (`$CODEX_HOME` takes precedence)
- Windows: `rate_limit.primary_window` (5h), `secondary_window` (weekly), `additional_rate_limits[]`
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
- The docs do not say whether an OpenCode OAuth access token works on this endpoint. Verify during the first implementation.

## Pace

Each window has `used` (0–1), `resetsAt`, and `duration` (5h, 7d, month).

- Elapsed fraction: `elapsed = 1 - (resetsAt - now) / duration`
- Pace: `pace = used / elapsed` (above 1 means burning too fast)
- Projected exhaustion: `now + (1 - used) / (used / elapsedTime)`. If that is before `resetsAt`, show "at this rate you run out at HH:mm".
- Draw a tick on each bar at the `elapsed` position ("where you should be by now") so actual usage can be compared against it.
- No pace for windows without `resetsAt` (unused buckets). Suppress pace warnings in the first 5% of a window.

## UI

### Menu bar icon
- One NSImage with four columns of mini bars, one per provider. Each column has two rows: 5h on top, weekly below.
- Template image (monochrome) so it follows the system menu bar colour. Only the cells over the threshold (default 80%) or far ahead of pace turn orange/red.
- Providers that are not signed in are hidden. Order and visibility are configurable.

### Popover (MenuBarExtra, `.window` style)
- Four provider cards, each with plan name, last updated time and one row per window.
- Row: label / bar with pace tick / percent used / "resets in 2h 13m" / when relevant "runs out at 17:40 at this rate"
- Footer: refresh, settings, quit.
- Errors and stale state appear as one line inside the card with the cause and the fix.

### Settings (one small window)
- Enable/disable and reorder providers, refresh interval, notification thresholds, OpenCode Go API key, launch at login (SMAppService), check for updates.

## Notifications
- macOS notification (UserNotifications) the first time a window crosses a threshold (default 80% and 95%)
- Optional: pace warning ("you will run out before reset at this rate"), reset notification
- At most once per window per reset cycle, keyed by `(provider, windowID, resetsAt, threshold)`.

## Refresh policy
- Default interval: 2 minutes for HTTP providers, 5 minutes for agy. Opening the popover refreshes immediately if the last refresh is older than 60 s.
- Pause while asleep, refresh on wake (NSWorkspace notifications). Double the interval in Low Power Mode.
- Exponential backoff on failure (max 30 min); `Retry-After` wins on 429.
- Providers run independently and in parallel. One slow or failing provider never blocks the others.

## Layout

```
pacer/
  project.yml                 XcodeGen definition (app target + Sparkle)
  Package.swift               PacerCore and the pacer CLI (SwiftPM)
  Sources/
    PacerCore/                UI-free core shared by the app and the CLI
      Model/                  UsageWindow, ProviderSnapshot, Pace
      Providers/              Claude, Codex, Antigravity, OpenCodeGo
      Credentials/            Keychain reads, JSON files, SQLite (system libsqlite3)
      Cache/                  Snapshot JSON cache
    PacerApp/                 SwiftUI app
      StatusIcon/             Mini bar NSImage renderer
      Popover/, Settings/
      Scheduler.swift         Intervals, sleep/wake, backoff
      Notifier.swift
      Updater.swift           Sparkle
    pacer/                    CLI entry point
  Tests/PacerCoreTests/       Fixture-based response parsing per provider, pace math
```

**Core types**
```swift
struct UsageWindow { id: String; label: String; used: Double; resetsAt: Date?; duration: TimeInterval?; kind: .session|.weekly|.monthly|.model }
struct ProviderSnapshot { provider: ProviderID; plan: String?; windows: [UsageWindow]; fetchedAt: Date; status: .ok|.stale(reason)|.error(reason)|.notConfigured }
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
- The app bundle comes from an Xcode project generated by XcodeGen (with Sparkle); core and CLI are SwiftPM. The `.xcodeproj` is not committed.
- Developer ID Application signing, `notarytool` notarization and stapling via a local `scripts/release.sh`.
- Sparkle: EdDSA key, appcast.xml and zip published on GitHub Releases; feed URL on GitHub Pages or as a release asset.
- License: MIT. We do not copy code from CodexBar (MIT); we only use its documentation of the endpoints as a reference.

## Risks
- Every endpoint except OpenCode Go's is unofficial and can change without notice. Parse leniently (ignore unknown or missing fields), isolate failures to the card, and catch shape changes with fixture tests.
- Claude token expiry: data can go stale while Claude Code is not in use. An intentional trade-off.
- `agy usage` may be slow (seconds) or rate-limited.
- The OpenCode OAuth token may be rejected by the Go usage endpoint. If so, guide the user to enter an API key.

## Milestones
1. **M1 core + CLI**: fetch all four providers, pace math, `pacer status`. Confirm real values for all four on a real account.
2. **M2 menu bar app**: icon, popover, scheduler, cache, launch at login.
3. **M3 notifications + settings**.
4. **M4 release**: signing and notarization, Sparkle, README, GitHub Releases.
