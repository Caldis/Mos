---
name: release-preparation
description: Use only when the user has explicit Mos release intent and the task requires a release action: version/build bump, release archive, Developer ID signing, notarization, release zip packaging, changelog generation, Sparkle appcast signing/update, or GitHub release draft creation.
---

# Release Preparation

Full release pipeline: bump version → build → sign → notarize → package zip → generate changelog → sign appcast → create GH draft.

## Maintainer-Only Scope

Official Mos releases (`com.caldis.Mos`, Apple Team `N7Z52F27XK`, cloud-managed Developer ID signing, `com.apple.developer.hid.virtual.device`, Sparkle appcast EdDSA signing, and `Caldis/Mos` GitHub Releases) can **only** be executed by the project maintainer (`@Caldis`) with private credentials.

- **For external contributors / local clones**: Do **not** run this skill or ask contributors to configure release credentials, Developer ID signing, or Sparkle keys. Regular local development and PR verification use the default `Debug` build (`Config/MosDebug.xcconfig`, empty entitlements); restricted capabilities degrade automatically.
- **Trigger guard**: Before starting release actions, verify the user is the maintainer intending an official release (and check that local maintainer credentials exist or the maintainer explicitly asks to bootstrap a new release machine).

## Trigger Rule

Use this skill only when all conditions are true:

- The user is the repository maintainer (`@Caldis`) with explicit Mos release intent.
- The task requires at least one release action: version/build bump, release archive, Developer ID signing, notarization, release zip packaging, changelog generation, Sparkle appcast signing/update, or GitHub release draft creation.

If the task does not require a release artifact or appcast update, stay in the normal development workflow and choose validation based on the changed files.

When this skill is not active, high-risk release confirmations are not part of the final report by default. Mention only checks, blockers, and residual risks that are directly relevant to the request.

## Inputs

| Input | Source |
|-------|--------|
| Mos.app | Built via `xcodebuild archive` + Developer ID export (`Mos Developer ID` profile) + `notarytool` + `stapler` (Step 0) |
| Version / Build | `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION` in `Mos.xcodeproj/project.pbxproj` |
| Channel | User specifies: `stable`, `beta`, or `alpha` |
| Apple Auth (stateless) | App Store Connect API Key (`~/.config/apple/AuthKey_<KEY_ID>.p8` + `~/.config/apple/asc-api.env`, `chmod 600`) — used for both `xcodebuild` provisioning and `xcrun notarytool` |
| Developer ID Signing | 5-year local `Developer ID Application: BIAO CHEN (N7Z52F27XK)` cert + private key imported into `login.keychain-db` (backed up as encrypted `.p12` at `~/.config/apple/DeveloperID-N7Z52F27XK.p12`, valid to 2031) + `Mos Developer ID` (`MAC_APP_DIRECT`) provisioning profile |
| Sparkle EdDSA Key | `~/.config/mos/sparkle_private_key` (`chmod 600`, preferred) or macOS Keychain (`https://sparkle-project.org`, account `ed25519`), matching `SUPublicEDKey` in `Mos/Info.plist` |

## Maintainer New-Machine Bootstrap

When setting up release capability on another Mac owned by `@Caldis`, keep **all** credentials under `~/.config/` (`chmod 600`) — **never** place keys, `.p12`, or `.env` files inside the repository.

1. **App Store Connect API Key (avoids expiring Xcode Apple ID sessions & legacy App-Specific Passwords)**:
   - Place the **Admin** Team API Key (`AuthKey_<KEY_ID>.p8`) and metadata outside the repo:
     ```bash
     mkdir -p ~/.config/apple && chmod 700 ~/.config/apple
     mv ~/Downloads/AuthKey_<KEY_ID>.p8 ~/.config/apple/
     chmod 600 ~/.config/apple/AuthKey_<KEY_ID>.p8
     cat > ~/.config/apple/asc-api.env << 'EOF'
     ASC_API_KEY_ID="<KEY_ID>"
     ASC_API_ISSUER_ID="<ISSUER_UUID>"
     ASC_API_KEY_PATH="$HOME/.config/apple/AuthKey_<KEY_ID>.p8"
     EOF
     chmod 600 ~/.config/apple/asc-api.env
     ```
   - Used statelessly by `xcodebuild` (`-authenticationKeyPath` / `ID` / `IssuerID`) and `xcrun notarytool` (`--key` / `--key-id` / `--issuer`). Never expires unless revoked.
2. **5-Year Local Developer ID Certificate (`.p12`) + `Mos Developer ID` Profile**:
   - Why local `.p12` instead of Apple cloud-managed Developer ID: Apple's App Store Connect API forbids Team API Keys from accessing cloud-managed Developer ID certificates (`403 FORBIDDEN_ERROR, resultCode: 7495`). Pairing a 5-year local `Developer ID Application` `.p12` with the `MAC_APP_DIRECT` profile `Mos Developer ID` and the App Store Connect API Key enables 100% zero-Xcode-login signing and notarization on every Mac.
   - Import the backed-up `.p12` (valid to `2031-03-29`, SHA-1 `A23AFFD4C701B02874A7855F92E832D5D45707E2`) into `login.keychain-db`:
     ```bash
     security import ~/.config/apple/DeveloperID-N7Z52F27XK.p12 \
       -k ~/Library/Keychains/login.keychain-db \
       -T /usr/bin/codesign -T /usr/bin/security
     ```
   - Download the existing `Mos Developer ID` (`MAC_APP_DIRECT`) provisioning profile (includes `com.apple.developer.hid.virtual.device`) into `~/Library/Developer/Xcode/UserData/Provisioning Profiles/<UUID>.provisionprofile` via App Store Connect API (`GET /v1/profiles?filter[name]=Mos Developer ID`) or Apple Developer Portal.
3. **Mos Sparkle EdDSA Private Key**:
   - Place the single-line base64 EdDSA private key matching `SUPublicEDKey` in `Mos/Info.plist` (`zskqekl7thqvIANuR8SLKrfQ4LpqsZckKiDWfcD86JQ=`) at `~/.config/mos/sparkle_private_key`:
     ```bash
     mkdir -p ~/.config/mos && chmod 700 ~/.config/mos
     # Write the 44-byte base64 key (from backup or `generate_keys -x` on an existing release Mac)
     chmod 600 ~/.config/mos/sparkle_private_key
     ```
   - Alternatively, import it into Keychain with Sparkle's `generate_keys -f <key_file>`. `scripts/release/update_appcast.sh` checks `~/.config/mos/sparkle_private_key` first and falls back to Keychain.
4. **GitHub CLI**:
   - Confirm `gh auth status` is authenticated as `Caldis` with write access to `Caldis/Mos`.

## Non-Negotiable Release Gates

- `CURRENT_PROJECT_VERSION` is a release-blocking field, not an optional cleanup item. If the user asks to prepare a release and the channel/version are known or inferable, bump the build before archive/sign/notarize/package work.
- Every release artifact must use a unique `CURRENT_PROJECT_VERSION` in `YYYYMMDD.N` format. Sparkle compares this value as `sparkle:version`; reusing an older build number can make the new update invisible to users.
- The build must change even when `MARKETING_VERSION` stays the same, including hotfixes, re-runs, and same-version releases.
- Choose the build from the release date (`YYYYMMDD.1` by default); if another release/build already uses that value, increment `.N`.
- After editing, verify both `CURRENT_PROJECT_VERSION` occurrences in `Mos.xcodeproj/project.pbxproj` match. Do not phrase this step to the user as optional.

## Knowledge Base Sync (per release)

- For feature-bearing releases, run the `knowledge-sync` skill checklist (`.agents/skills/knowledge-sync/SKILL.md`): user-visible changes need matching KB page updates (en+zh), and CLI registry changes need `scripts/kb/sync-cli-schema.sh`.
- Verify with `cd website && npm run check:kb` before the release commit.

## Absolute Stop: Draft Only

- Agents may create or update a GitHub **draft** release only. Never publish a formal release, undraft a release, or run any command that makes the release public.
- Forbidden autonomous commands include `gh release edit --draft=false`, `gh release edit --latest`, deleting/recreating a public release to simulate publishing, or using any GitHub UI/API path that changes a draft into a published release.
- Pushing release/appcast commits is also a separate user-confirmed step. Do not run `git push` during draft creation.
- After creating and verifying the draft, stop and hand off to the user for GitHub review. Proactively remind the user not to publish the GitHub release before release/version/appcast commits and the release tag have been committed and pushed.

## Flow

```dot
digraph release {
  rankdir=TB;
  node [shape=box];

  "0. Build, sign & notarize" -> "1. Package zip";
  "1. Package zip" -> "2. Generate changelog";
  "2. Generate changelog" -> "3. Interactive confirm";
  "3. Interactive confirm" -> "4. Sign & update appcast";
  "4. Sign & update appcast" -> "5. Commit appcast";
  "5. Commit appcast" -> "6. Create GH draft";
  "6. Create GH draft" -> "7. Verify";
  "7. Verify" -> "8. User-confirmed push + human publish";
}
```

### Step 0: Build, Sign & Notarize

1. **Bump version** in `Mos.xcodeproj/project.pbxproj`:
   - `MARKETING_VERSION` — e.g., `4.0.2` (appears twice, use `replace_all`)
   - `CURRENT_PROJECT_VERSION` — build number in `YYYYMMDD.N` format (appears twice, use `replace_all`).
     **CRITICAL**: Every release MUST have a unique `CURRENT_PROJECT_VERSION`. Sparkle uses this value (`sparkle:version`) to detect updates — if two releases share the same build number, users on the older version will never see the update. Always bump this even for hotfix releases, and treat a stale/unchanged build as a blocker before archive.
   - Verify the project now contains exactly two matching `CURRENT_PROJECT_VERSION` values and the intended `MARKETING_VERSION`.
   - Commit the version bump.

2. **Load Apple Auth (API Key preferred)** and **Archive**:
   ```bash
   ASC_AUTH_ARGS=()
   if [[ -f "$HOME/.config/apple/asc-api.env" ]]; then
     source "$HOME/.config/apple/asc-api.env"
     ASC_AUTH_ARGS=(
       -authenticationKeyPath "$ASC_API_KEY_PATH"
       -authenticationKeyID "$ASC_API_KEY_ID"
       -authenticationKeyIssuerID "$ASC_API_ISSUER_ID"
     )
   fi

   rm -rf /tmp/Mos.xcarchive /tmp/MosUpload /tmp/MosExport
   xcodebuild archive \
     -scheme Debug \
     -project Mos.xcodeproj \
     -configuration Release \
     -destination 'generic/platform=macOS' \
     -archivePath /tmp/Mos.xcarchive \
     -allowProvisioningUpdates \
     "${ASC_AUTH_ARGS[@]}"
   ```
   Note: The scheme is named "Debug" but `-configuration Release` ensures Release build settings.
   `-allowProvisioningUpdates` is required: `Mos/MosRelease.entitlements` contains the managed capability `com.apple.developer.hid.virtual.device` (iPhone Mirroring scroll adapter), so Xcode must fetch a provisioning profile that includes it. Using App Store Connect API Key flags (`ASC_AUTH_ARGS`) avoids Xcode GUI Apple ID session expiration (`Unable to log in with account`).

3. **Export with Local Developer ID Certificate + `Mos Developer ID` Profile**:
   ```bash
   cat > /tmp/ExportOptions.plist << 'PLIST'
   <?xml version="1.0" encoding="UTF-8"?>
   <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
   <plist version="1.0">
   <dict>
     <key>method</key><string>developer-id</string>
     <key>destination</key><string>export</string>
     <key>teamID</key><string>N7Z52F27XK</string>
     <key>signingStyle</key><string>manual</string>
     <key>signingCertificate</key><string>Developer ID Application</string>
     <key>provisioningProfiles</key>
     <dict>
       <key>com.caldis.Mos</key><string>Mos Developer ID</string>
     </dict>
   </dict>
   </plist>
   PLIST

   xcodebuild -exportArchive \
     -archivePath /tmp/Mos.xcarchive \
     -exportOptionsPlist /tmp/ExportOptions.plist \
     -exportPath /tmp/MosExport \
     -allowProvisioningUpdates \
     "${ASC_AUTH_ARGS[@]}"
   ```
   Using `signingStyle=manual` + `Mos Developer ID` avoids Apple's `403 resultCode: 7495` error (Team API Keys cannot use Apple cloud-managed Developer ID signing). Ensure the `Mos Developer ID` profile is present under `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` (fetchable via App Store Connect API `GET /v1/profiles?filter[name]=Mos Developer ID`).

4. **Notarize & Staple (using the same App Store Connect API Key)**:
   ```bash
   # Note: this zip is only for notarization submission, not for distribution.
   # AppleDouble flags (--norsrc --noextattr) are only needed in prepare_zip.sh for the release zip.
   ditto -c -k --keepParent /tmp/MosExport/Mos.app /tmp/Mos-notarize.zip
   xcrun notarytool submit /tmp/Mos-notarize.zip \
     --key "$ASC_API_KEY_PATH" \
     --key-id "$ASC_API_KEY_ID" \
     --issuer "$ASC_API_ISSUER_ID" \
     --wait
   xcrun stapler staple /tmp/MosExport/Mos.app
   ```
   *(No legacy App-Specific Password or `notarytool` Keychain profile is required when passing `--key` / `--key-id` / `--issuer`.)*

5. **Verify**:
   ```bash
   codesign -dvv /tmp/MosExport/Mos.app 2>&1 | grep Authority
   # Should show: Developer ID Application: BIAO CHEN (N7Z52F27XK)
   xcrun stapler validate /tmp/MosExport/Mos.app
   # Should show: The validate action worked!
   spctl --assess --type execute --verbose /tmp/MosExport/Mos.app
   # Should show: accepted, source=Notarized Developer ID
   codesign -d --entitlements - /tmp/MosExport/Mos.app 2>/dev/null | grep hid.virtual.device
   # Should show: com.apple.developer.hid.virtual.device (missing = profile lacks the capability; the scroll adapter silently degrades)
   ```

The notarized app at `/tmp/MosExport/Mos.app` is used for Step 1.

### Step 1: Package Zip

```bash
bash scripts/release/prepare_zip.sh /tmp/MosExport/Mos.app [--channel beta]
```

Returns JSON with `zip_path`, `version`, `build`, `tag`, `zip_name`, `length`.

**IMPORTANT — AppleDouble / Gatekeeper**: The script uses `ditto -c -k --norsrc --noextattr --keepParent` to create the zip. The `--norsrc --noextattr` flags are **mandatory** — without them, `ditto` serializes macOS extended attributes as AppleDouble (`._*`) files inside the zip. When users extract via Finder/Archive Utility (not `ditto -x -k`), these `._*` entries appear as real files in embedded framework root directories (e.g., `Sparkle.framework/._Autoupdate`), causing Gatekeeper to reject with "unsealed contents present in the root directory of an embedded framework". This issue is **not detectable** by `spctl --assess` on the build machine because `ditto -x -k` correctly reconverts `._*` files back to xattrs — only Finder extraction triggers the failure.

After packaging, verify the zip is clean:
```bash
# Must show NO ._* entries
zipinfo -1 "$ZIP_PATH" | grep '/\._' && echo "ERROR: AppleDouble files found!" || echo "OK: no AppleDouble files"
```

### Step 2: Generate Changelog

**This is AI work, not scripted.** Follow these rules:

1. Find last release tag:
   ```bash
   gh release list --repo Caldis/Mos --limit 1 --json tagName,isPrerelease
   git rev-parse <tag>  # get exact commit SHA
   ```
2. Get changes: `git log <last_tag>..HEAD --no-merges --oneline` excluding `website/`, `docs/`, `release/`, `.issues-archive/`, `AGENTS.md`, `CLAUDE.md`, `LOCALIZATION.md`, `.agents/`, `.claude/`, `.codex/`, `.skills/`, `build/`, `packaging/`, `CRASH_FIX_DESIGN*`.
3. Categorize into: 新功能/New Features, 优化/Improvements, 修复/Fixes.
4. Find contributors: cross-reference `git log --format="%an"` with `gh api repos/.../commits/<sha> --jq '.author.login'`. Inline credit in the relevant section (e.g., "修复鼠标中键映射问题, 感谢 @GonzFC"), NOT in a separate section.
5. Match tone of `CHANGELOG.md` — bilingual (Chinese first, `---` separator, then English).
6. Write both formats:
   - **Markdown** → `~/Desktop/release-notes-{version}.md` (for GH release body). Must include wiki links header before each language section:
     ```markdown
     > 如果应用无法启动或遇到权限问题, 请参考 [Wiki: 如果应用无法正常运行](https://github.com/Caldis/Mos/wiki/%E5%A6%82%E6%9E%9C%E5%BA%94%E7%94%A8%E6%97%A0%E6%B3%95%E6%AD%A3%E5%B8%B8%E8%BF%90%E8%A1%8C)

     ## 修复
     - ...

     ---

     > If the application fails to start or encounters permission issues, please refer [Wiki: If the App not work properly](https://github.com/Caldis/Mos/wiki/If-the-App-not-work-properly)

     ## Fixes
     - ...
     ```
   - **HTML** → `/tmp/changelog-{version}.html` (for appcast CDATA). Use `<h2>` + `<ul><li>`, with `<hr/>` separating Chinese and English:
     ```html
     <h2>修复</h2>
     <ul>
     <li>修复平滑滚动导致的崩溃问题</li>
     </ul>

     <hr/>

     <h2>Fixes</h2>
     <ul>
     <li>Fix crash caused by smooth scrolling</li>
     </ul>
     ```

### Step 3: Interactive Confirm

**MUST use the current agent platform's interactive confirmation tool** to confirm changelog items (for example, Claude Code `AskUserQuestion`, or Codex's user-input flow when available). Never list items as text and ask user to type numbers.

After confirmation, sync any user edits from markdown back to HTML. Always keep both formats in sync.

### Step 4: Sign & Update Appcast

```bash
bash scripts/release/update_appcast.sh <zip_path> /tmp/changelog-{version}.html [--tag TAG]
```

Uses Sparkle `sign_update` from Xcode DerivedData. Automatically reads `~/.config/mos/sparkle_private_key` (or `$SPARKLE_KEY_FILE`) via `--ed-key-file` when present, otherwise falls back to Keychain (`account: ed25519`). If missing on a new maintainer Mac, place the backed-up key at `~/.config/mos/sparkle_private_key` (`chmod 600`) or import via `generate_keys`:
```bash
# Find generate_keys tool
find ~/Library/Developer/Xcode/DerivedData -name "generate_keys" -not -path "*/checkouts/*" | head -1
# Import into Keychain: generate_keys -f <key_file>
# Export from another Mac: generate_keys -x ~/.config/mos/sparkle_private_key && chmod 600 ~/.config/mos/sparkle_private_key
```

The script writes to both `build/appcast.xml` and `release/appcast.xml`.

### Step 5: Commit Appcast

Only `release/appcast.xml` is tracked by git (`build/` is gitignored):
```bash
git add release/appcast.xml
git commit -m "chore: update appcast for {version}"
```

### Step 6: Create GitHub Draft

```bash
bash scripts/release/create_gh_draft.sh <tag> <zip_path> ~/Desktop/release-notes-{version}.md [--prerelease]
```

Add `--prerelease` for beta/alpha channels. This creates a **draft** — never publish without user approval.

### Step 7: Verify

```bash
gh release view <tag> --repo Caldis/Mos --json tagName,isDraft,assets \
  --jq '{tag: .tagName, draft: .isDraft, assets: [.assets[] | {name: .name, size: .size}]}'
```

Confirm asset URL matches appcast `<enclosure url="...">`.

### Step 8: User-Confirmed Push + Human Publish + Live Appcast Verification

Stop here and ask the user to review the draft on GitHub. Do not publish the release, run `gh release edit --draft=false`, or run `git push` as part of the autonomous release command sequence.

**Atomic Draft-to-Publish pipeline (`.github/workflows/pages.yml` + `website/scripts/filter-appcast.mjs`)**:
- `Mos` checks updates from `https://mos.caldis.me/appcast.xml` (`SUFeedURL` in `Mos/Info.plist`), built and deployed by `.github/workflows/pages.yml` (`Deploy Pages`).
- `website/scripts/prepare-pages-artifact.mjs` filters `release/appcast.xml` against **published** (`draft == false`) GitHub Releases. While a release is still a GitHub Draft, its `<item>` is automatically hidden from the live `https://mos.caldis.me/appcast.xml` (zero premature updates, zero 404 enclosures).
- `.github/workflows/pages.yml` triggers on both `push` to `master` AND `release: [published, edited, deleted]` (always checking out `ref: master`, with `github-pages` environment allowing tag pattern `*.*.*`).
- Clean zero-split release sequence:
  1. After the user reviews the draft and confirms in the same session, push `master` (containing the version bump and `release/appcast.xml`):
     ```bash
     git push origin master
     ```
     (`Deploy Pages` runs safely while hiding the still-draft release from live `appcast.xml`.)
  2. Whenever the user clicks **Publish release** on GitHub (now or later from any device), GitHub automatically triggers `Deploy Pages` (`release: published`), which exposes the new `<item>` on `https://mos.caldis.me/appcast.xml` and updates the website homepage version automatically — no second `git push` is required.
- If the user already published before pushing `master`, verify remote branch/tag/release alignment and push `master` only with explicit user confirmation.

**Post-publish live verification**:
1. Confirm `.github/workflows/pages.yml` (`Deploy Pages`) succeeded:
   ```bash
   gh run list --repo Caldis/Mos --workflow=pages.yml --limit 3
   gh run watch <run-id> --repo Caldis/Mos --exit-status
   ```
2. Read back the live Sparkle feed and confirm the new version and enclosure URL are served and reachable:
   ```bash
   curl -sS -L "https://mos.caldis.me/appcast.xml" | head -n 95
   curl -sI -L "https://github.com/Caldis/Mos/releases/download/<tag>/<zip_name>" | grep -iE "^HTTP/"
   ```

## Naming Conventions

| | Stable | Beta/Alpha |
|---|---|---|
| Zip | `Mos.Versions.{ver}-{YYYYMMDD.N}.zip` | `Mos.Versions.{ver}-beta-{YYYYMMDD.N}.zip` |
| Tag | `{ver}` | `{ver}-beta-{YYYYMMDD.N}` |
| Download URL | `.../download/{ver}/Mos.Versions...zip` | `.../download/{ver}-beta-.../Mos.Versions...zip` |

## Common Issues

| Problem | Fix |
|---------|-----|
| `Unable to log in with account '...'. The login details ... were rejected.` | Xcode GUI Apple ID session expired in CLI. Load `~/.config/apple/asc-api.env` and pass `-authenticationKeyPath` / `ID` / `IssuerID` instead of interactive Apple ID login |
| `403 FORBIDDEN_ERROR (resultCode: 7495): You haven't been given access to cloud-managed distribution certificates` | Apple forbids App Store Connect Team API Keys from accessing cloud-managed Developer ID certs. Use `signingStyle=manual` + `Mos Developer ID` profile + local 5-year `Developer ID Application` `.p12` in `login.keychain-db` (Step 0.3) |
| `Developer ID Application` missing from `security find-identity` | Import the backed-up 5-year `.p12` (`~/.config/apple/DeveloperID-N7Z52F27XK.p12`) into `login.keychain-db` with `security import ... -T /usr/bin/codesign -T /usr/bin/security` |
| `No profiles for 'com.caldis.Mos' were found` | Download the `Mos Developer ID` (`MAC_APP_DIRECT`) profile via App Store Connect API (`GET /v1/profiles?filter[name]=Mos Developer ID`) into `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` |
| `spctl --assess` rejected after export | Ensure `xcrun notarytool submit ... --wait` returned `Accepted` and `xcrun stapler staple /tmp/MosExport/Mos.app` succeeded |
| `sign_update` not found | Build project in Xcode / `xcodebuild` first to fetch Sparkle SPM package |
| Sparkle signing key missing | Place Mos EdDSA private key at `~/.config/mos/sparkle_private_key` (`chmod 600`), or import via `generate_keys -f <key_file>`. Verify it corresponds to `SUPublicEDKey` in `Mos/Info.plist` |
| Appcast URL mismatch | Verify GH release tag matches appcast `<enclosure>` URL path |
| Changelog out of sync | Always edit markdown first, then regenerate HTML before updating appcast |
| Sparkle update not detected | 1) Confirm `release/appcast.xml` was pushed to `origin/master`, `.github/workflows/pages.yml` (`Deploy Pages`) succeeded, and `curl -sS https://mos.caldis.me/appcast.xml` serves the new `<item>`. 2) Each release MUST have a unique `CURRENT_PROJECT_VERSION` (= `sparkle:version`). Sparkle compares this value, not `MARKETING_VERSION`. If two releases share the same build number, users will never see the update. |
| Gatekeeper rejects downloaded app ("Apple 无法验证") | Zip likely contains AppleDouble `._*` files. Verify with `zipinfo -1 <zip> \| grep '/\._'`. Fix: use `ditto -c -k --norsrc --noextattr --keepParent` (already in `prepare_zip.sh`). Note: `spctl --assess` on build machine won't catch this — only Finder extraction triggers failure. |
| `COPYFILE_DISABLE=1` doesn't work with `ditto` | This env var only works with `cp`, `tar`, etc. For `ditto`, use `--norsrc --noextattr` flags instead. |
