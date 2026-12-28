import { defineConfig } from 'astro/config';

const base = '/zig-multiplatform';

// docs/ is built by OpenMint into dist/docs, after Astro (see .github/workflows/pages.yml).
export default defineConfig({
  site: 'https://dbrrt.github.io',
  base,
  trailingSlash: 'always',
  // The pages of the previous site, which are now documentation.
  redirects: {
    '/architecture/': `${base}/docs/object-model/`,
    '/modules/': `${base}/docs/platforms/`,
    '/compoze/': `${base}/docs/compoze/overview/`,
    '/roadmap/': `${base}/docs/status/`,
    '/get-started/': `${base}/docs/quickstart/`,
  },
  // The live demo imports the DOM adapter from compoze/, outside this folder.
  vite: { server: { fs: { allow: ['..'] } } },
});
