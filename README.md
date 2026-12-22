# Pacer

A lightweight macOS menu bar app that shows your AI coding plan limits at a glance: Claude, Codex, Gemini (Antigravity) and OpenCode Go.

The menu bar shows each provider's logo and the percent you have left on its tightest limit. Click it for the details: for each 5-hour, weekly and monthly window, how much you have used, when it resets, and whether you are on pace to run out before then.

| Menu bar · Full | Menu bar · Compact |
| :--- | :--- |
| <img src="docs/assets/menubar-full.png" height="39" alt="Pacer menu bar in Full mode showing every enabled provider's logo and percent remaining"> | <img src="docs/assets/menubar-compact.png" height="39" alt="Pacer menu bar in Compact mode showing only the provider closest to its limit"> |

<picture>
  <source media="(prefers-color-scheme: light)" srcset="docs/assets/popover-light.png">
  <img src="docs/assets/popover.png" alt="Pacer popover showing percent used, pace ticks, reset countdowns, and exhaustion estimates" width="336">
</picture>

- **Menu bar** — each provider's logo and **percent remaining** on its tightest limit: every enabled provider in **Full** mode, or the tightest one only in **Compact** mode.
- **Popover** — each 5-hour, weekly and monthly window with **percent used**, a pace tick, reset countdown and projected exhaustion time ("runs out at 17:40 at this rate").
- **Read-only** — reuses the logins Claude Code, Codex, the Antigravity CLI (`agy`) and OpenCode already store, and never refreshes or rewrites their tokens.

## Install

Requires macOS 15 or later on Apple Silicon.

1. Download `Pacer-<version>.zip` from the [latest release](https://github.com/w00ing/pacer/releases/latest).
2. Unzip it and move `Pacer.app` to `/Applications`.
3. Open it. Pacer lives in the menu bar (no Dock icon). Builds are signed and notarized, and Pacer updates itself through Sparkle (Settings → Check for Updates).

Pacer uses the CLIs you are already signed in to: Claude Code, Codex, the Antigravity CLI (`agy`) and OpenCode. Providers you don't use show `–` and can be hidden in Settings. For OpenCode Go you can also paste a Go API key in Settings.

Design notes: [docs/DESIGN.md](docs/DESIGN.md). Releasing: [docs/RELEASING.md](docs/RELEASING.md).

## Why

Existing tools cover dozens of providers and grow heavy doing it (browser cookie scraping, embedded web views, hundreds of megabytes). Pacer covers four providers, reuses the credentials your CLIs already store (read-only, never refreshed or rewritten), and keeps the bundle around 3 MB with near-zero idle CPU.

## Features

- Percent remaining per provider in the menu bar, colored only when you are running low
- Full and Compact menu bar modes: every enabled provider, or just the tightest one
- Popover with every window: usage bar, pace tick, reset countdown and "runs out at 17:40 at this rate"
- Threshold notifications (80% and 95% by default), optional pace and reset notifications
- `pacer status [--json] [--refresh]` CLI with script-friendly exit codes
- Developer ID signed, notarized builds with Sparkle auto-update

## Where the data comes from

| Provider | Source | Credentials (read-only) |
|---|---|---|
| Claude | `api.anthropic.com/api/oauth/usage` | Claude Code's Keychain item, read via `/usr/bin/security` |
| Codex | `chatgpt.com/backend-api/wham/usage` | `~/.codex/auth.json` |
| Gemini | `agy usage --json` (Antigravity CLI) | handled by `agy` |
| OpenCode Go | `opencode.ai/inference/go/v1/usage` | API key in Pacer settings, else OpenCode's own sign-in |

## Building

Requires macOS 15+, Apple Silicon and Swift 6 (Xcode Command Line Tools).

```sh
swift test            # core and CLI tests
scripts/build.sh      # signed build/Pacer.app (set PACER_SIGN_IDENTITY to use another identity)
```

Releasing is documented in [docs/RELEASING.md](docs/RELEASING.md).

## CLI

```sh
pacer status            # table from the app's cache
pacer status --json     # machine-readable
pacer status --refresh  # fetch directly instead of reading the cache
```

Exit codes: `0` ok, `1` no data or every provider failed, `2` a window is over the warning threshold. Settings → "Install command line tool" links it to `~/.local/bin/pacer`.

## Trademarks

Claude, Anthropic, OpenAI, Codex, Gemini, Google and OpenCode are trademarks of their respective owners. Their logos are shown only to identify each service; Pacer is not affiliated with or endorsed by any of them. Logo sources: [Simple Icons](https://simpleicons.org) (CC0) and the [opencode](https://github.com/anomalyco/opencode) repository (MIT).

## License

MIT
