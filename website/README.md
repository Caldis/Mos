# Mos Website

Next.js static site for `mos.caldis.me`.

## Development

Use `npm` only (enforced by `scripts/only-npm.mjs`).

```bash
npm install
npm run dev
```

## Validation & Build

```bash
npm run check:ai       # Validate public AI-readiness assets
npm run check:i18n     # Validate pre-paint i18n anti-flicker gate
npm run check:motion   # Validate motion hydration guards
npm run check:wheel    # Validate wheel gesture demo behavior
npm run lint           # ESLint
npm run build          # next build + prepare-pages-artifact
```

`npm run build` exports the static site to `website/out/` and copies published Sparkle release artifacts from `../release/` via `scripts/prepare-pages-artifact.mjs`. Deployment to GitHub Pages is handled by `.github/workflows/pages.yml`.

## Directory Notes

- `app/i18n/`: landing page translations.
- `public/AGENTS.md` and `public/.well-known/`: public product discovery metadata for external AI agents (distinct from repository developer instructions in root `AGENTS.md`).
- `server/`: auxiliary Cloudflare Worker backend (`server/README.md`).
