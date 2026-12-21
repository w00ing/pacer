# Handoff

State as of 2026-12-22. Milestones M1–M4 from [DESIGN.md](DESIGN.md) are done and **0.1.0 is released**: <https://github.com/w00ing/pacer/releases/tag/v0.1.0> (tag `v0.1.0` at `90f6bc1`, build 9).

## Release 0.1.0

- Assets: `Pacer-0.1.0.zip` (1,570,614 bytes, sha256 `76006218ba74b1bfaf4d0cf0cc481a65cb14992cc6feef0c232818a30ad6adbd`) and `appcast.xml`.
- Feed: <https://github.com/w00ing/pacer/releases/latest/download/appcast.xml> resolves publicly (HTTP 200) to the 0.1.0 appcast.
- Verified on the downloaded zip: `codesign --verify --deep --strict` valid, `spctl -a -vv -t exec` accepted (Notarized Developer ID), `stapler validate` ok; the appcast enclosure URL and length match the zip and its EdDSA signature verifies against `SUPublicEDKey` from the app's Info.plist.
- Installed at `/Applications/Pacer.app` on the maintainer's Mac and on the second Mac (`minimi`).
- Update check verified without the GUI: the public appcast lists 0.1.0 (build 9) as its newest item and the installed app has `CFBundleVersion` 9 and the same `SUFeedURL`, so Sparkle has nothing newer to offer. **Still pending:** clicking Settings → Check for Updates in the app and seeing "You're up to date" (skipped so as not to interfere with the user's screen).
- The Sparkle private key is backed up outside the repo at `~/.config/pacer/sparkle-ed25519-private.key` (mode 600, folder 700). The appcast was signed from that file (`SPARKLE_KEY_FILE`), so no Keychain prompt was needed. Keep a second copy somewhere safe (password manager); losing it means existing installs can't verify future updates.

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
- Sparkle 2.11.0, feed `https://github.com/w00ing/pacer/releases/latest/download/appcast.xml`, public key in `Resources/Info.plist`, private key in the login Keychain (account `com.wooyeong.pacer`) and backed up to `~/.config/pacer/sparkle-ed25519-private.key`.
- Notarization uses the existing notarytool keychain profile `Sway` (same team); pass `NOTARY_PROFILE=Sway` or store a `pacer` profile.
- **Decided by the user (2026-12-21):** the memory budget is measured by physical footprint, not RSS; the `%` sign stays in the menu bar; a jump across several thresholds posts one alert for the highest threshold; a provider stopped by an error that needs the user resumes only on manual Refresh, a credential change, or toggling the provider (not on other settings changes).
- Debug launch options (`--snapshot-dir`, `--open-popover`, `--open-settings`) exist only in `scripts/build.sh --debug` builds. The `debugDisableClaudeKeychain` default / `PACER_DISABLE_CLAUDE_KEYCHAIN=1` env var still exist as a developer safety switch; they are unset on this machine and not set by any shipped code.

## Next steps

1. Next release: bump `PacerInfo.version`, commit, seed the cumulative feed with `mkdir -p dist && curl -L -o dist/appcast.xml https://github.com/w00ing/pacer/releases/latest/download/appcast.xml`, then `NOTARY_PROFILE=Sway SPARKLE_KEY_FILE=~/.config/pacer/sparkle-ed25519-private.key scripts/release.sh` and run the printed `gh release create` command. See [RELEASING.md](RELEASING.md). The real Sparkle update path (0.1.0 → newer) is first exercised then.
2. Optional: statusLine push source for Claude (DESIGN.md "to verify").
3. Not exercised at runtime yet: popover scrolling with many windows, CLI-symlink replace confirmation, Settings refresh on reactivation, OpenCode Go API key save/remove in the Keychain.

## How to verify

```sh
swift test                                  # 47 tests
scripts/build.sh && open build/Pacer.app    # signed release build
build/Pacer.app/Contents/MacOS/pacer status # reads the app's cache
```
