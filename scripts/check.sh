#!/usr/bin/env bash
# Every check that has to pass before a change is done. `zig build test` and
# `zig build` are separate compilations and Zig analyses lazily, so the tests
# can pass while the executable does not compile: run both.
set -euo pipefail
cd "$(dirname "$0")/.."
echo "== zig fmt"
zig fmt --check src build.zig
echo "== zig build test"
zig build test --summary new
echo "== zig build"
zig build
echo "== zig build -Doptimize=ReleaseSafe"
zig build -Doptimize=ReleaseSafe --prefix zig-out/release
echo "== deployment files"
bash -n scripts/setup.sh
if command -v docker >/dev/null 2>&1 && docker compose version >/dev/null 2>&1; then
  docker compose --env-file .env.example config --quiet
fi
echo "== frontend checks"
(cd web && npm run check)
echo "All checks passed."
