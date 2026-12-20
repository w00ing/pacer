# Pacer

A lightweight macOS menu bar app that shows your AI coding plan limits at a glance: Claude, Codex, Gemini (Antigravity) and OpenCode Go.

For each 5-hour, weekly and monthly window, Pacer shows how much you have used, when it resets, and whether you are on pace to run out before then.

> Status: design phase. See [docs/DESIGN.md](docs/DESIGN.md).

## Why

Existing tools cover dozens of providers and grow heavy doing it (browser cookie scraping, embedded web views, hundreds of megabytes). Pacer covers four providers, reuses the credentials your CLIs already store, and aims for a bundle under 10 MB with near-zero idle CPU.

## Planned features

- Mini bars for all four providers in the menu bar
- Reset countdowns and pace ("at this rate you run out at 17:40")
- Threshold notifications
- `pacer status [--json]` CLI
- Signed, notarized builds with Sparkle auto-update

## License

MIT
