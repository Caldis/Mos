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

## Knowledge base publication

`npm run dev` reads the complete bilingual source in `content/kb`. During `npm run build`, `scripts/prepare-kb.mjs` stages the public edition in `.kb-public`. The site, search index, sitemap and Markdown exports share this edition. `npm run check:ai` checks the exported files before deployment

The built-in CLI, dependent guides and scroll scene settings share one publication rule. A published, non-prerelease GitHub Release must have a tag containing commit `7d004944`. The Pages workflow rebuilds on release events. Local builds with incomplete Git history keep the content hidden

For this feature group, wrap inline MDX or whole sections in `{/* cli-scenes */}` and `{/* end-cli-scenes */}`. Register standalone guides in `scripts/kb-publication.mjs`. Keep the CLI schema synchronized with the registry. For later features, check the corresponding release and use a separate release condition

## Directory Notes

- `app/i18n/`: landing page translations.
- `public/AGENTS.md` and `public/.well-known/`: public product discovery metadata for external AI agents (distinct from repository developer instructions in root `AGENTS.md`).
- `server/`: auxiliary Cloudflare Worker backend (`server/README.md`).
