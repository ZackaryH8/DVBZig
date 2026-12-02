import { defineConfig } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

const backendTarget = process.env.VITE_API_TARGET ?? 'http://127.0.0.1:6565';

export default defineConfig({
  plugins: [svelte()],
  server: {
    // Keep browser calls relative in every environment. Vite forwards them to
    // a locally running DVBZig instance during frontend development.
    proxy: {
      // The browser's own Host is kept, so it matches the Origin header
      // DVBZig checks on every sign-in and change (see http/app.zig).
      '/api': {
        target: backendTarget,
        changeOrigin: false
      },
      '/healthz': {
        target: backendTarget,
        changeOrigin: true
      },
      '/readyz': {
        target: backendTarget,
        changeOrigin: true
      },
      // Keep the public hostname intact: the M3U generator uses Host when it
      // writes each channel URL, so a player loading port 5173 is sent back
      // through this same dev-server origin rather than to 127.0.0.1:6565.
      '/lineup.m3u': {
        target: backendTarget,
        changeOrigin: false
      },
      // These are the long-lived transport-stream URLs advertised by the
      // playlist above.  Do not impose a proxy timeout on a live channel.
      '/auto': {
        target: backendTarget,
        changeOrigin: false,
        timeout: 0,
        proxyTimeout: 0
      }
    }
  },
  build: {
    outDir: 'dist',
    emptyOutDir: true,
    rollupOptions: {
      output: {
        entryFileNames: 'app.js',
        assetFileNames: 'app.[ext]'
      }
    }
  }
});
