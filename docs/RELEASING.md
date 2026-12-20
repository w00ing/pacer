# Releasing Pacer

Run the examples from the repository root. The scripts prepare artifacts locally;
only a maintainer runs the final GitHub command.

## Prerequisites

- Apple silicon, macOS 15+, full Xcode selected with `xcode-select`, Swift 6,
  XcodeGen, and GitHub CLI (`brew install xcodegen gh`). Sign in with `gh auth login`
  using an account with release access to `w00ing/pacer`.
- Install the **Developer ID Application** certificate and its private key for team
  `4Q3P74F236`. Check with `security find-identity -v -p codesigning`.
- Save a notary profile once. Enter the Apple ID and app-specific password at
  the prompts, not in shell history:

  ```sh
  xcrun notarytool store-credentials pacer --team-id 4Q3P74F236
  ```

  Set `NOTARY_PROFILE` to use another saved profile.
- Sparkle 2.11.0: set `SPARKLE_BIN` to the absolute path of its `bin` directory,
  or let `scripts/appcast.sh` download and cache it under `build/sparkle-tools`.
  The login Keychain should contain the **existing** Sparkle private key under
  account `com.wooyeong.pacer`. With the tools on `PATH`, check that
  `generate_keys --account com.wooyeong.pacer -p` matches the app's `SUPublicEDKey`.
  Do not generate a replacement for an existing release line.

### Back up the Sparkle key

On a trusted machine, use `generate_keys --account com.wooyeong.pacer -x <file>`
with a new file on encrypted storage **outside the repository**. For example:

```sh
(umask 077; generate_keys --account com.wooyeong.pacer -x /Volumes/EncryptedBackup/pacer.edkey)
```

Never log, commit, or upload this file. On a new machine, restore it with
`generate_keys --account com.wooyeong.pacer -f <file>`, or set `SPARKLE_KEY_FILE`
to its absolute path to sign directly from the file instead of the Keychain.
Because `generate_keys` created the item, expect a one-time Keychain access
prompt on first use of `generate_appcast` or `sign_update`. Verify the requesting
tool before granting access.

## Prepare and publish

1. Use a full, up-to-date checkout of `main`. Fetch tags (`git fetch --tags`),
   bump `PacerInfo.version` in `Sources/PacerCore/Version.swift` to `x.y.z`,
   run `swift test`, and commit and push the reviewed changes. Confirm that
   `git rev-list --count HEAD` exceeds the previous build number. The script
   rejects a dirty tree or an existing local `vX.Y.Z` tag.
2. Start with a fresh `dist/` directory. **Except on the very first release**,
   seed it with the latest published feed. Stop if the download fails:

   ```sh
   mkdir -p dist
   gh release download --repo w00ing/pacer --pattern appcast.xml --dir dist
   ```

   Optionally add `dist/Pacer-X.Y.Z.md` or `dist/Pacer-X.Y.Z.html` (choose one).
   Sparkle embeds these notes in new items. Other archives in `dist/` are
   ignored: only the current ZIP, matching notes and existing feed are staged.
3. Run `scripts/release.sh`. It builds and signs `build/Pacer.app`, submits
   a temporary ZIP to Apple, staples and validates the ticket, checks Gatekeeper,
   then creates `dist/Pacer-X.Y.Z.zip` and signs the update with Sparkle.
   For a rehearsal, use `DIST_DIR=dist/rehearsal scripts/release.sh --skip-notarize`
   after seeding that directory the same way. This still signs the app and update.
   **Never publish rehearsal artifacts.**
4. Verify the app and inspect `dist/appcast.xml`. Confirm the new build number,
   version-specific ZIP URL, `sparkle:edSignature`, notes and all previous items.

   ```sh
   codesign --verify --deep --strict build/Pacer.app
   xcrun stapler validate build/Pacer.app
   spctl -a -vv -t exec build/Pacer.app
   ```

   Expect successful validation and `accepted` with a notarized Developer ID.
   Do not modify or re-zip the signed archive after generating the feed.
5. Run the printed `gh release create` command yourself, from the repository
   root, after confirming its target commit is on GitHub. It creates the tag
   and uploads **both** the ZIP and the full cumulative `appcast.xml` as assets.
   Verify that the latest feed resolves and the new download works. Test
   **Check for Updates…** from the preceding release.

## How the feed works

`SUFeedURL` is `https://github.com/w00ing/pacer/releases/latest/download/appcast.xml`.
GitHub redirects it to the asset on the latest stable release, not a merge of
older feeds. Every release must carry the complete feed. Each enclosure instead
points to `https://github.com/w00ing/pacer/releases/download/vX.Y.Z/Pacer-X.Y.Z.zip`.
Keep old release assets available. `scripts/appcast.sh X.Y.Z` updates the local
feed without pruning old items or generating delta files. `DIST_DIR` defaults
to `dist/`; relative environment paths resolve from the repository root.

## Troubleshooting

- **Notarization failed:** the script prints the submission ID and requests
  Apple's log when an ID is available. Retry with
  `xcrun notarytool log <id> --keychain-profile pacer`. If no ID was returned,
  check `xcrun notarytool history --keychain-profile pacer` and profile access.
  Resolve signing or entitlement errors before rebuilding. To rerun only
  notarization on a signed bundle, use `scripts/notarize.sh build/Pacer.app`.
- **No new item or bad signature:** verify the signing account, public key,
  and increasing build number. On retries, start with the last **published**
  feed, not an earlier rehearsal. Regenerate the feed from the exact final ZIP.
- **Feed missing or stale:** check that the release is marked latest, not
  draft or prerelease, and the asset is named exactly `appcast.xml`. Recover
  missing history from the preceding release before publishing a correction.
