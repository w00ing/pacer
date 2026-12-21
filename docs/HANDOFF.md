# Handoff

State as of 2026-12-21, version 0.1.0 (unreleased). Milestones M1–M4 from [DESIGN.md](DESIGN.md) are implemented; nothing is published yet.

## What exists

| Area | State |
|---|---|
| M1 core + CLI | `PacerCore` fetches Claude, Codex, Gemini (agy) and OpenCode Go read-only; pace math; snapshot cache; `pacer status [--json] [--refresh] [--threshold]`. 47 fixture/unit tests. |
| M2 app | `NSStatusItem` + `NSPopover` (SwiftUI). Menu bar shows provider logo + percent remaining, Full or Compact mode. Per-provider scheduler with backoff, Retry-After, sleep/wake, Low Power. Cache loaded at launch. Launch at login (SMAppService). |
| M3 | Threshold notifications (80/95%), optional pace and reset notifications; Settings window (providers order/visibility, menu bar mode, interval, thresholds, OpenCode Go API key, launch at login, CLI symlink, Sparkle check). |
| M4 | `scripts/build.sh` (SwiftPM build, hand-assembled arm64 bundle, Developer ID signing), `scripts/notarize.sh`, `scripts/appcast.sh`, `scripts/release.sh`, `docs/RELEASING.md`. Notarization was run once successfully on a copy of the build (Accepted, stapled, `spctl`: Notarized Developer ID). |

## Measured (2026-12-21, macOS 27.2.1, M-series)

- Bundle: 3.4 MB (`du -sh build/Pacer.app`), budget 10 MB.
- Idle: CPU 0.0%, physical footprint 14–15 MB against the 40 MB budget (the budget is measured by footprint, Activity Monitor's Memory column, `footprint <pid>`). For context only: RSS is 70–79 MB, dominated by shared system framework pages (an empty AppKit app with one status item shows about 59 MB RSS / 10 MB footprint here).
- Status item width: Full mode with four providers 198.5 pt, Compact 49.5 pt (each includes the 16 pt the system adds).

## Decisions taken during implementation

- **SwiftPM instead of XcodeGen/xcodebuild.** `xcodebuild` on this machine needs an admin-only first-launch step; a hand-assembled bundle is simpler and has no Xcode project.
- **Claude Keychain read through `/usr/bin/security`**, the reader Claude Code itself uses, so no prompt appears and nothing attaches to Pacer's signature. Verified: the app and the CLI (`--refresh`) both read it with no dialog. Rebuilds don't matter.
- **The live Claude item is under the macOS user name** (`koooo`); a stale 2025 item under `root` also exists. Pacer tries `-a $USER` first, then any account.
- **OpenCode OAuth token works** on `/inference/go/v1/usage` (HTTP 200), so no API key is needed today. The Settings key overrides it.
- **Codex Pro returns only a weekly window** (in `primary_window`); windows are classified by `limit_window_seconds`.
- **Claude currently returns `five_hour: null`** for this account; only weekly + model-scoped weekly windows show. Precise fields (`utilization_precise`, `percent_precise`) are preferred.
- **The CLI never reads Pacer's own Keychain item** (it would prompt, since the item's ACL trusts only Pacer.app); `--refresh` falls back to OpenCode's own credentials.
- Bundle id `com.wooyeong.pacer`; app executable `PacerApp` (so it can't collide with `pacer` on a case-insensitive disk).
- Sparkle 2.11.0, feed `https://github.com/w00ing/pacer/releases/latest/download/appcast.xml`, public key in `Resources/Info.plist`, private key in the login Keychain (account `com.wooyeong.pacer`).
- **Decided by the user (2026-12-21):** the memory budget is measured by physical footprint, not RSS; the `%` sign stays in the menu bar; a jump across several thresholds posts one alert for the highest threshold; a provider stopped by an error that needs the user resumes only on manual Refresh, a credential change, or toggling the provider (not on other settings changes).
- Debug launch options (`--snapshot-dir`, `--open-popover`, `--open-settings`) exist only in `scripts/build.sh --debug` builds. The `debugDisableClaudeKeychain` default / `PACER_DISABLE_CLAUDE_KEYCHAIN=1` env var still exist as a developer safety switch; they are unset on this machine and not set by any shipped code.

## Next steps

1. First release (not yet approved; no tags, releases or appcast exist): store a notarytool profile named `pacer` (or pass `NOTARY_PROFILE=...`), then `scripts/release.sh`. The first appcast signing shows a one-time Keychain prompt for the Sparkle key. Then run the printed `gh release create` command. See [RELEASING.md](RELEASING.md).
2. Back up the Sparkle private key (`generate_keys --account com.wooyeong.pacer -x <file>`, keep it out of the repo).
3. Optional: statusLine push source for Claude (DESIGN.md "to verify").
4. Not exercised at runtime yet: popover scrolling with many windows, CLI-symlink replace confirmation, Settings refresh on reactivation, Sparkle update flow against a real appcast, OpenCode Go API key save/remove in the Keychain.

## How to verify

```sh
swift test                                  # 47 tests
scripts/build.sh && open build/Pacer.app    # signed release build
build/Pacer.app/Contents/MacOS/pacer status # reads the app's cache
```
