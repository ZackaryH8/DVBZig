import { existsSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath, URL } from 'node:url';
import { defineConfig, type Plugin } from 'vite';
import { svelte } from '@sveltejs/vite-plugin-svelte';

const backendTarget = process.env.VITE_API_TARGET ?? 'http://127.0.0.1:6565';
const root = fileURLToPath(new URL('.', import.meta.url));
const outDir = fileURLToPath(new URL('../dist/tv', import.meta.url));
const localFontDir = join(root, 'public/fonts/local');

// The optional receiver font in public/fonts/local/ is git-ignored and may be
// any of .woff2/.ttf/.otf, or absent.  app.css lists every candidate; this
// drops the ones that are not on disk (and a whole @font-face with none left)
// so the browser never requests a missing file.  Without it the dev server's
// SPA fallback answers with index.html and Firefox logs "rejected by
// sanitizer"; production 404s log "download failed".
function localFonts(): Plugin {
  const urlPattern = /url\('\/tv\/fonts\/local\/([^']+)'\)/;
  const prune = (css: string) =>
    css.replace(/@font-face\s*\{[^}]*\/tv\/fonts\/local\/[^}]*\}/g, (rule) => {
      const src = /src:\s*([^;]+);/.exec(rule);
      if (!src) return rule;
      const kept = src[1]
        .split(/,\s*(?=url\()/)
        .filter((entry) => {
          const file = urlPattern.exec(entry)?.[1];
          return file === undefined || existsSync(join(localFontDir, file));
        });
      return kept.length === 0 ? '' : rule.replace(src[1], kept.join(', '));
    });
  return {
    name: 'dvbzig-local-fonts',
    enforce: 'pre',
    transform(code, id) {
      if (!id.split('?')[0].endsWith('/src/app.css')) return null;
      return { code: prune(code), map: null };
    },
    configureServer(server) {
      // Adding or removing a font file re-evaluates app.css.
      server.watcher.add(localFontDir);
      const refresh = (file: string) => {
        if (!file.startsWith(localFontDir)) return;
        for (const mod of server.moduleGraph.idToModuleMap.values()) {
          if (mod.id?.split('?')[0].endsWith('/src/app.css')) server.moduleGraph.invalidateModule(mod);
        }
        server.ws.send({ type: 'full-reload' });
      };
      server.watcher.on('add', refresh);
      server.watcher.on('unlink', refresh);
    }
  };
}

export default defineConfig({
  root,
  // Production is mounted by DVBZig at this path.  Keeping the base explicit
  // also lets a platform host load one stable same-origin URL.
  base: '/tv/',
  plugins: [localFonts(), svelte()],
  server: {
    port: 5174,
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
