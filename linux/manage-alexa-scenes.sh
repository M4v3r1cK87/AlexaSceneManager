#!/usr/bin/env bash
set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v node >/dev/null 2>&1; then
    printf '%s\n' 'Error: Node.js 20 or newer is required.' >&2
    exit 1
fi

if ! node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 20 ? 0 : 1)'; then
    printf '%s\n' 'Error: Node.js 20 or newer is required.' >&2
    exit 1
fi

exec env DEBUG= PWDEBUG=0 node "$script_dir/manage-alexa-scenes.mjs" "$@"
