// The /tv/ browser player needs the WebAssembly decoder built from src/wasm.
// Fail the build rather than ship a TV app that cannot play anything.
import { existsSync } from 'node:fs';

const decoder = new URL('./public/dvbzig-decoder.wasm', import.meta.url);
if (!existsSync(decoder)) {
	console.error('web/tv/public/dvbzig-decoder.wasm is missing. Run `zig build wasm` in the repository root first.');
	process.exit(1);
}
