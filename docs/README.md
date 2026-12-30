# Mos Documentation

This directory stores maintainer architecture notes and archived design/implementation plans.

- `plans/`: archived design specs (`*-design.md`) and implementation plans for both the macOS app and the website. Treat these as historical context rather than the current source of truth.
- `architecture.html`: visual system architecture overview (`MOS-ARCH-2026-06`).

Active development guidelines and agent instructions live in `AGENTS.md` and `.agents/`.

GitHub Pages is not published from this directory. The website and bilingual Knowledge Base live in `website/`, static artifacts build into `website/out/`, and deployment is handled by `.github/workflows/pages.yml`. Sparkle release sources live in `release/` and are copied into the Pages artifact during the website build.
