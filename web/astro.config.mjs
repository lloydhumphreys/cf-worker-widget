import { defineConfig } from 'astro/config';

export default defineConfig({
  // Astro 7's default ('jsx') drops the space before an inline element on a new line.
  compressHTML: true,
});
