import type { NextConfig } from "next";
import { createMDX } from "fumadocs-mdx/next";

const nextConfig: NextConfig = {
  output: 'export',
  // GitHub Pages (static hosting) serves /foo/ as /foo/index.html; avoid /foo.html URLs.
  trailingSlash: true,
  images: { unoptimized: true },
  // Dev-only proxy so the wall's debug "Live data" toggle can read the production
  // API (mos-api.caldis.me) without CORS. `output: export` drops rewrites in the
  // production build, and we return none there anyway, so this stays local-only.
  async rewrites() {
    if (process.env.NODE_ENV !== "development") return [];
    return [
      { source: "/__live/:path*", destination: "https://mos-api.caldis.me/:path*" },
      // KB 开发期草稿 sidecar (kb-dev-sidecar.mjs), 同源代理免 CORS
      { source: "/__kb-draft/:path*", destination: "http://127.0.0.1:3210/:path*" },
    ];
  },
};

// Knowledge Base MDX pipeline (content/kb via source.config.ts)
const withMDX = createMDX();

export default withMDX(nextConfig);
