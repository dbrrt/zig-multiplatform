import { defineConfig } from 'astro/config';

export default defineConfig({
  site: 'https://dbrrt.github.io',
  base: '/zig-multiplatform',
  trailingSlash: 'always',
  server: {
    port: 4321,
  },
});
