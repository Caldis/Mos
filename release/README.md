# Release

For each new release, review one bilingual Markdown file at
`notes/<tag>.md`. Use Chinese change bullets, a horizontal rule, and English
change bullets. GitHub uses that file as its release body. The release script
renders it into the signed archive's entry in `appcast.xml`. The draft check
matches the Markdown, tag, build, filename and size against that entry.

The tracked `appcast.xml` keeps each version's original notes. Pages first
filters out unpublished GitHub releases, then generates cumulative HTML for
the latest stable update and any newer prerelease channels. Each section is
marked with its exact `CFBundleVersion`. Sparkle hides the installed section
and earlier releases. Other channels supply empty markers so a user upgrading
from a beta still sees the correct range.

The published history starts at 4.0.0. Through 4.4.1 the original inline
HTML is sufficient. An unknown installed build sees the full retained history
for its target channel. The `release-notes/` directory is copied to Pages for
existing public links. The `notes/` authoring directory is outside that copy.

`npm run test:appcast` in `website/` exercises the release and Pages paths.
Pages checks the published inventory and compares each new GitHub release's
body and prerelease flag with its approved source. After deployment it reads
the update URL configured in Mos and verifies the feed checksum. See the
[release preparation workflow](../.agents/skills/release-preparation/SKILL.md)
for the release commands and maintainer approvals.
