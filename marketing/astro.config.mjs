import { defineConfig } from "astro/config";
import sitemap from "@astrojs/sitemap";

export default defineConfig({
  // Placeholder until the real domain is registered. Canonical URLs, og:url/og:image and the
  // sitemap are all built from this, so change it here when the domain is final.
  site: "https://tryquicksnap.io",
  integrations: [sitemap()],
  // One page, ~16 KB of CSS: inline it rather than spend a render-blocking request on it.
  build: { inlineStylesheets: "always" },
});
