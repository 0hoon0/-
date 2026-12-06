#!/usr/bin/env bash
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$root"
if ! command -v node >/dev/null || ! node -e 'process.exit(Number(process.versions.node.split(".")[0]) < 22 ? 1 : 0)'; then
  echo "Node.js 22 or later is required." >&2
  exit 1
fi
if ! command -v ffmpeg >/dev/null; then
  echo "FFmpeg is required for analyzing long recordings." >&2
  exit 1
fi
if [[ -f .env ]]; then
  exec node --env-file=.env server/server.mjs
fi
exec node server/server.mjs
