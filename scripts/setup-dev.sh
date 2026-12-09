#!/usr/bin/env bash
# Once per machine: turns on the versioned git hooks of this checkout and of its siblings beside it,
# ../zurafa-chat and ../zurafa-orch (see scripts/pins.sh for what they do).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
git -C "$root" config core.hooksPath .githooks
echo "hooks on: $root"
for name in zurafa-chat zurafa-orch; do
  d="$(cd "$root/.." && pwd)/$name"
  if [ ! -d "$d/.git" ]; then
    echo "no $name beside Zurafa: git clone https://github.com/devjasha/$name \"$d\", then run this again"
  elif [ ! -d "$d/.githooks" ]; then
    echo "$d has no .githooks: git pull it"
  else
    git -C "$d" config core.hooksPath .githooks
    echo "hooks on: $d"
  fi
done
