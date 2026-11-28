import { fileURLToPath, URL } from 'node:url';
import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

const backendTarget = process.env.VITE_API_TARGET ?? 'http://127.0.0.1:6565';
const root = fileURLToPath(new URL('.', import.meta.url));
const outDir = fileURLToPath(new URL('../dist/tv', import.meta.url));

export default defineConfig({
  root,
  // Production is mounted by DVBZig at this path.  Keeping the base explicit
  // also lets a platform host load one stable same-origin URL.
  base: '/tv/',
  plugins: [svelte()],
  server: {
    port: 5174,
    proxy: {
      '/api': {
        target: backendTarget,
        changeOrigin: true
      },
      '/healthz': {
        target: backendTarget,
        changeOrigin: true
      },
      '/readyz': {
        target: backendTarget,
        changeOrigin: true
      },
      '/lineup.m3u': {
        target: backendTarget,
        changeOrigin: false
      },
      '/auto': {
        target: backendTarget,
        changeOrigin: false,
        timeout: 0,
        proxyTimeout: 0
      }
    }
  },
  build: {
    outDir,
    // The TV bundle lives below the operations bundle, so it must only clean
    // its own output directory.
    emptyOutDir: true,
    sourcemap: false,
    // This is deliberately a little more conservative than the operations
    // console.  A receiver-specific compatibility target can tighten further
    // when the first Enigma2 browser is chosen and tested.
    target: 'es2020'
  }
});
