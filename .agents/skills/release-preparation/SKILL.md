---
name: release-preparation
description: >-
  Use only with explicit Mos release intent for a version or build bump, archive, Developer ID signing,
  notarization, release zip, changelog, Sparkle appcast signing or update, or GitHub release draft.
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
| Apple Auth | macOS Keychain: `xcrun notarytool` (`<NOTARY_PROFILE>`) for notarization and `asc` CLI (`<ASC_PROFILE>`) for App Store Connect / provisioning; no plaintext `.p8` files on disk |
| Developer ID Signing | Local `Developer ID Application` cert + private key imported into `login.keychain-db` + `Mos Developer ID` (`MAC_APP_DIRECT`) provisioning profile (or Xcode Apple ID cloud-managed signing without `-authenticationKeyPath`) |
| Sparkle EdDSA Key | macOS Keychain (`https://sparkle-project.org`, account `ed25519`, default for `sign_update`), matching `SUPublicEDKey` in `Mos/Info.plist` (`SPARKLE_KEY_FILE` optional override) |

## Maintainer New-Machine Bootstrap

Keep **all** long-lived credentials in **macOS Keychain** — **never** leave plaintext `.p8`, `.p12`, or `.env` files inside the repository or scattered under `~/`. Refer to your private local operator notes for your Keychain profile names and certificate backup location.

1. **App Store Connect API Key (stored in macOS Keychain via `asc` and `notarytool`)**:
   - Store the **Admin** Team API Key (`AuthKey_<KEY_ID>.p8`) in Keychain for both `asc` and `notarytool`, then delete the temporary `.p8` file from disk:
     ```bash
     asc auth login --name "<ASC_PROFILE>" \
       --key-id "<KEY_ID>" \
       --issuer-id "<ISSUER_UUID>" \
       --private-key "/path/to/AuthKey_<KEY_ID>.p8" \
       --network
     xcrun notarytool store-credentials "<NOTARY_PROFILE>" \
       --key "/path/to/AuthKey_<KEY_ID>.p8" \
       --key-id "<KEY_ID>" \
       --issuer "<ISSUER_UUID>"
     rm -f "/path/to/AuthKey_<KEY_ID>.p8"
     ```
   - Register the Mac's **Provisioning UDID** (not Hardware UUID) if local builds need `com.apple.developer.hid.virtual.device`:
     ```bash
     PROV_UDID=$(system_profiler SPHardwareDataType | awk -F': ' '/Provisioning UDID/{print $2}')
     asc --profile "<ASC_PROFILE>" devices register --name "$(scutil --get ComputerName)" --udid "$PROV_UDID" --platform MAC_OS
     ```
2. **Local Developer ID Certificate (`.p12`) + `Mos Developer ID` Profile**:
   - Why local `.p12` in `login.keychain-db`: Apple's App Store Connect API forbids Team API Keys from accessing cloud-managed Developer ID certificates (`403 FORBIDDEN_ERROR, resultCode: 7495`). Importing the backed-up `Developer ID Application` `.p12` into `login.keychain-db` and deleting the temporary `.p12` enables zero-Xcode-login signing with zero plaintext key files on disk:
     ```bash
     security import /path/to/DeveloperID.p12 \
       -k ~/Library/Keychains/login.keychain-db \
       -T /usr/bin/codesign -T /usr/bin/security
     rm -f /path/to/DeveloperID.p12
     ```
   - Download the existing `Mos Developer ID` (`MAC_APP_DIRECT`, includes `com.apple.developer.hid.virtual.device`) provisioning profile via `asc` into Xcode's profiles directory:
     ```bash
     PROFILE_ID=$(asc --profile "<ASC_PROFILE>" profiles list --output json | python3 -c 'import json,sys; d=json.load(sys.stdin); print(next(x["id"] for x in d["data"] if x["attributes"]["name"]=="Mos Developer ID"))')
     asc --profile "<ASC_PROFILE>" profiles download --id "$PROFILE_ID" --output /tmp/mos-devid.provisionprofile
     PROF_UUID=$(security cms -D -i /tmp/mos-devid.provisionprofile 2>/dev/null | plutil -extract UUID raw -o - -)
     mv /tmp/mos-devid.provisionprofile "$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles/${PROF_UUID}.provisionprofile"
     ```
3. **Mos Sparkle EdDSA Private Key (stored in `login.keychain-db`)**:
   - Import the base64 EdDSA private key matching `SUPublicEDKey` in `Mos/Info.plist` into `login.keychain-db` (`https://sparkle-project.org`, account `ed25519`) via Sparkle's `generate_keys -f <temp_key_file>`, then remove the temporary file.
   - `scripts/release/update_appcast.sh` reads from Keychain by default (and still honors `SPARKLE_KEY_FILE` if explicitly set).
4. **GitHub CLI**:
   - Confirm `gh auth status` is authenticated as `Caldis` with write access to `Caldis/Mos`.

## Non-Negotiable Release Gates

- `CURRENT_PROJECT_VERSION` is a release-blocking field, not an optional cleanup item. If the user asks to prepare a release and the channel/version are known or inferable, bump the build before archive/sign/notarize/package work.
- Every release artifact must use a unique `CURRENT_PROJECT_VERSION` in `YYYYMMDD.N` format. Sparkle compares this value as `sparkle:version`; reusing an older build number can make the new update invisible to users.
- The build must change even when `MARKETING_VERSION` stays the same, including hotfixes, re-runs, and same-version releases.
- Choose the build from the release date (`YYYYMMDD.1` by default); if another release/build already uses that value, increment `.N`.
- After editing, verify both `CURRENT_PROJECT_VERSION` occurrences in `Mos.xcodeproj/project.pbxproj` match. Do not phrase this step to the user as optional.
- Before packaging the exported Release `Mos.app`, run `scripts/qa/audit-release-no-test-leak.sh <path-to-Mos.app>` to verify zero `#if DEBUG` / `MOS_SCROLL_BENCHMARK` test or benchmark symbols leaked into the production binary.
- For releases containing `Mos/ScrollCore/` changes, run `scripts/qa/check-scroll-pipeline.sh --force-tier2 --base <previous-release-tag>` and attach the interactive `regression-report.html` summary before cutting the release.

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

2. **Archive (ephemeral API key exported from Keychain `asc` profile if needed)**:
   ```bash
   TMP_ASC=$(mktemp -d /tmp/mos-asc-XXXXXX)
   chmod 700 "$TMP_ASC"
   trap 'rm -rf "$TMP_ASC"' EXIT

   asc auth export-to-config --confirm \
     --config "$TMP_ASC/config.json" \
     --private-key-dir "$TMP_ASC/keys" >/dev/null
   read -r ASC_KEY_ID ASC_ISSUER_ID ASC_KEY_PATH < <(python3 -c '
   import json, os, sys
   keys = json.load(open(sys.argv[1])).get("keys", [])
   target = os.environ.get("ASC_PROFILE", "")
   e = next((k for k in keys if target and k.get("name") == target), keys[0])
   print(e["key_id"], e["issuer_id"], e["private_key_path"])
   ' "$TMP_ASC/config.json")
   chmod 600 "$ASC_KEY_PATH"

   rm -rf /tmp/Mos.xcarchive /tmp/MosUpload /tmp/MosExport
   xcodebuild archive \
     -scheme Debug \
     -project Mos.xcodeproj \
     -configuration Release \
     -destination 'generic/platform=macOS' \
     -archivePath /tmp/Mos.xcarchive \
     -allowProvisioningUpdates \
     -authenticationKeyPath "$ASC_KEY_PATH" \
     -authenticationKeyID "$ASC_KEY_ID" \
     -authenticationKeyIssuerID "$ASC_ISSUER_ID"
   ```
   Note: The scheme is named "Debug" but `-configuration Release` ensures Release build settings.
   `-allowProvisioningUpdates` is required: `Mos/MosRelease.entitlements` contains the managed capability `com.apple.developer.hid.virtual.device` (iPhone Mirroring scroll adapter), so Xcode must fetch a provisioning profile that includes it. Exporting the Keychain-stored `asc` key into an ephemeral `0700` temp directory (wiped on exit) avoids both expired Xcode Apple ID sessions and persistent plaintext `.p8` files on disk.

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
     -authenticationKeyPath "$ASC_KEY_PATH" \
     -authenticationKeyID "$ASC_KEY_ID" \
     -authenticationKeyIssuerID "$ASC_ISSUER_ID"
   ```
   Using `signingStyle=manual` + `Mos Developer ID` avoids Apple's `403 resultCode: 7495` error (Team API Keys cannot use Apple cloud-managed Developer ID signing). Ensure the `Mos Developer ID` profile is present under `~/Library/Developer/Xcode/UserData/Provisioning Profiles/` (fetchable via `asc --profile "<ASC_PROFILE>" profiles download`).
   *(Fallback when a Mac has no local `Developer ID Application` private key in Keychain: sign in with the team Apple ID in Xcode Settings, switch `signingStyle` to `automatic`, and omit `-authenticationKeyPath` / `ID` / `IssuerID` so Xcode uses cloud-managed Developer ID signing.)*

4. **Notarize & Staple (using Keychain `notarytool` profile)**:
   ```bash
   # Note: this zip is only for notarization submission, not for distribution.
   # AppleDouble flags (--norsrc --noextattr) are only needed in prepare_zip.sh for the release zip.
   ditto -c -k --keepParent /tmp/MosExport/Mos.app /tmp/Mos-notarize.zip
   xcrun notarytool submit /tmp/Mos-notarize.zip \
     --keychain-profile "<NOTARY_PROFILE>" \
     --wait
   xcrun stapler staple /tmp/MosExport/Mos.app
   ```
   *(Fallback if `notarytool` Keychain profile is missing: `asc --profile "<ASC_PROFILE>" notarization submit --file /tmp/Mos-notarize.zip --wait --output json`.)*

5. **Verify**:
   ```bash
   codesign -dvv /tmp/MosExport/Mos.app 2>&1 | grep Authority
   # Should show: Developer ID Application: <Team Name> (N7Z52F27XK)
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

Draft the user-visible changes for this release. For a stable release, compare with the previous published **stable** tag, including changes delivered through intervening betas. For a prerelease, compare with the last published build available to that channel. When retrying a draft, exclude the current tag.

1. Identify the base release and resolve its commit. For a stable release:

   ```bash
   gh release list --repo Caldis/Mos --exclude-drafts --exclude-pre-releases --limit 5 --json tagName
   git rev-parse <previous-stable-tag>
   ```
2. Get changes: `git log <last_tag>..HEAD --no-merges --oneline` excluding `website/`, `docs/`, `release/`, `.issues-archive/`, `AGENTS.md`, `CLAUDE.md`, `LOCALIZATION.md`, `.agents/`, `.claude/`, `.codex/`, `.skills/`, `build/`, `packaging/`, `CRASH_FIX_DESIGN*`. Cross-check against open issues labeled `status: fixed-unreleased` (and `status: in-beta` for stable releases) per [Issue Lifecycle](../issue-lifecycle/SKILL.md). Use native Type and Status to check classification and progress. Use the commit range and release labels to establish release scope.
3. Categorize into: 新功能/New Features, 优化/Improvements, 修复/Fixes.
4. Find contributors: cross-reference `git log --format="%an"` with `gh api repos/.../commits/<sha> --jq '.author.login'`. Inline credit in the relevant section (e.g., "修复鼠标中键映射问题, 感谢 @GonzFC"), NOT in a separate section.
5. Match tone of `CHANGELOG.md` — bilingual (Chinese first, `---` separator, then English).
6. Save one Markdown file at `release/notes/<tag>.md`. Use the tag returned by `prepare_zip.sh`, including the build suffix for a prerelease. Create the directory on the first run. Write Chinese change bullets, a single top-level horizontal rule, then English change bullets. Include the troubleshooting links before each language section. Use explicit Markdown links for issues or PRs that readers should be able to open from Sparkle. GitHub uses this file verbatim and the release tool renders its HTML for Sparkle. Pages assembles older releases automatically.

     ```markdown
     > 如果应用无法启动或遇到权限问题, 请参考 [Wiki: 如果应用无法正常运行](https://github.com/Caldis/Mos/wiki/%E5%A6%82%E6%9E%9C%E5%BA%94%E7%94%A8%E6%97%A0%E6%B3%95%E6%AD%A3%E5%B8%B8%E8%BF%90%E8%A1%8C)

     ## 修复
     - ...

     ---

     > If the application fails to start or encounters permission issues, please refer [Wiki: If the App not work properly](https://github.com/Caldis/Mos/wiki/If-the-App-not-work-properly)

     ## Fixes
     - ...
     ```

### Step 3: Interactive Confirm

**MUST use the current agent platform's interactive confirmation tool** to confirm changelog items (for example, Claude Code `AskUserQuestion`, or Codex's user-input flow when available). Never list items as text and ask user to type numbers.

Check each user-visible change against the comparison range. Have the maintainer confirm coverage, translation meaning and contributor credits. Apply edits to the same Markdown file and use that file for both release commands.

### Step 4: Sign & Update Appcast

```bash
npm ci --prefix website
bash scripts/release/update_appcast.sh "$ZIP_PATH" "release/notes/$TAG.md" --tag "$TAG"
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

Commit the approved notes together with the single-version appcast entry:
```bash
git add release/appcast.xml build/appcast.xml "release/notes/$TAG.md"
git commit -m "chore: update appcast for {version}"
```

### Step 6: Create GitHub Draft

```bash
bash scripts/release/create_gh_draft.sh "$TAG" "$ZIP_PATH" "release/notes/$TAG.md"
```

The script marks beta and alpha archives as prereleases and creates or updates the GitHub draft.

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
- Pages validates published tags against the appcast and renders cumulative HTML for each active update channel. It compares new GitHub release bodies with the approved Markdown. Apply any edits made during GitHub draft review to that file and rerun Steps 4–7. A missing translation, missing release, duplicate build, or GitHub API failure stops the build before deployment. The workflow checks the deployed appcast against the validated artifact.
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
| `Unable to log in with account '...'. The login details ... were rejected.` | Xcode GUI Apple ID session expired in CLI. Export the Keychain-stored `asc` key via `asc auth export-to-config` into a temporary `0700` dir (Step 0.2) and pass `-authenticationKeyPath` / `ID` / `IssuerID` |
| `403 FORBIDDEN_ERROR (resultCode: 7495): You haven't been given access to cloud-managed distribution certificates` | Apple forbids App Store Connect Team API Keys from accessing cloud-managed Developer ID certs. Use `signingStyle=manual` + `Mos Developer ID` profile + local `Developer ID Application` cert in `login.keychain-db` (Step 0.3), or omit `-authenticationKeyPath` when using Xcode Apple ID cloud signing |
| `Developer ID Application` missing from `security find-identity` | Import the backed-up `.p12` into `login.keychain-db` with `security import <temp.p12> -k ~/Library/Keychains/login.keychain-db -T /usr/bin/codesign -T /usr/bin/security` and remove the temporary `.p12` |
| `No profiles for 'com.caldis.Mos' were found` | Download the `Mos Developer ID` (`MAC_APP_DIRECT`) profile via `asc --profile "<ASC_PROFILE>" profiles download` into `~/Library/Developer/Xcode/UserData/Provisioning Profiles/<UUID>.provisionprofile` |
| `spctl --assess` rejected after export | Ensure `xcrun notarytool submit ... --keychain-profile "<NOTARY_PROFILE>" --wait` returned `Accepted` and `xcrun stapler staple /tmp/MosExport/Mos.app` succeeded |
| `sign_update` not found | Build project in Xcode / `xcodebuild` first to fetch Sparkle SPM package |
| Sparkle signing key missing | Import the Mos EdDSA private key into `login.keychain-db` (`https://sparkle-project.org`, account `ed25519`) via `generate_keys -f <temp_key_file>` (or pass `SPARKLE_KEY_FILE`). Verify it corresponds to `SUPublicEDKey` in `Mos/Info.plist` |
| Appcast URL mismatch | Verify GH release tag matches appcast `<enclosure>` URL path |
| Changelog out of sync | Edit the approved `release/notes/<tag>.md`, rerun Step 4 and retry the draft check |
| Sparkle update not detected | 1) Confirm `release/appcast.xml` was pushed to `origin/master`, `.github/workflows/pages.yml` (`Deploy Pages`) succeeded, and `curl -sS https://mos.caldis.me/appcast.xml` serves the new `<item>`. 2) Each release MUST have a unique `CURRENT_PROJECT_VERSION` (= `sparkle:version`). Sparkle compares this value, not `MARKETING_VERSION`. If two releases share the same build number, users will never see the update. |
| Gatekeeper rejects downloaded app ("Apple 无法验证") | Zip likely contains AppleDouble `._*` files. Verify with `zipinfo -1 <zip> \| grep '/\._'`. Fix: use `ditto -c -k --norsrc --noextattr --keepParent` (already in `prepare_zip.sh`). Note: `spctl --assess` on build machine won't catch this — only Finder extraction triggers failure. |
| `COPYFILE_DISABLE=1` doesn't work with `ditto` | This env var only works with `cp`, `tar`, etc. For `ditto`, use `--norsrc --noextattr` flags instead. |
