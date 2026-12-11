#!/usr/bin/env bash
# Zurafa builds two sibling repos at pinned commits:
#   zurafa-chat  apps/macos/Package.swift + Package.resolved, the iOS project + its Package.resolved, apps/windows/package.json + lock
#   zurafa-orch  scripts/zurafa-orch.rev
#
#   scripts/pins.sh check        Every copy of a pin agrees; with the sibling checked out beside this repo, the pinned
#                                commit is on its origin/main (pushed) and its newer pushed commits are pinned (CI runs
#                                this without siblings, so only the first part).
#   scripts/pins.sh bump NAME    Pins NAME (chat or orch) to its sibling checkout's HEAD, which must be pushed.
#
# The siblings' post-commit hook pushes a commit on main and runs `bump`; this repo's pre-commit runs `check`
# (scripts/setup-dev.sh turns the hooks on). Build against an unpushed sibling with ZURAFA_CHAT_SRC=<checkout>
# (apps/macos) or ZURAFA_ORCH_SRC=<checkout> (scripts/bundle.sh, scripts/package-windows.sh).
#
# Siblings are looked up as ../zurafa-chat and ../zurafa-orch, or ZURAFA_CHAT_SRC / ZURAFA_ORCH_SRC.
set -euo pipefail
# A hook in a worktree exports this repo's GIT_DIR/GIT_INDEX_FILE, which would turn `git -C <sibling>` back onto this repo.
unset GIT_DIR GIT_INDEX_FILE GIT_WORK_TREE
root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$root"

sha='[0-9a-f]\{40\}'
mac_pkg=apps/macos/Package.swift
mac_resolved=apps/macos/Package.resolved
ios_proj=apps/ios/ZurafaMobile.xcodeproj/project.pbxproj
ios_resolved=apps/ios/ZurafaMobile.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved
win_pkg=apps/windows/package.json
win_lock=apps/windows/package-lock.json
orch_rev=scripts/zurafa-orch.rev

sibling() { # chat|orch -> checkout path, or nothing
  local var dir
  if [ "$1" = chat ]; then var="${ZURAFA_CHAT_SRC:-}"; dir=zurafa-chat; else var="${ZURAFA_ORCH_SRC:-}"; dir=zurafa-orch; fi
  for d in "$var" "$root/../$dir"; do [ -n "$d" ] && [ -d "$d/.git" ] && { (cd "$d" && pwd); return; }; done
  return 0 # none: CI checks out no siblings
}

# Each place a pin is written, as "file: commit".
chat_pins() {
  echo "$mac_pkg: $(grep 'zurafa-chat", revision:' "$mac_pkg" | grep -o "$sha")"
  echo "$mac_resolved: $(grep -A4 '"identity" : "zurafa-chat"' "$mac_resolved" | grep -o "$sha")"
  echo "$ios_proj: $(grep -A6 'XCRemoteSwiftPackageReference "zurafa-chat" \*/ = {' "$ios_proj" | grep -o "$sha")"
  echo "$ios_resolved: $(grep -A4 '"identity" : "zurafa-chat"' "$ios_resolved" | grep -o "$sha")"
  echo "$win_pkg: $(grep -o "zurafa-chat#$sha" "$win_pkg" | grep -o "$sha")"
  echo "$win_lock: $(grep -o "zurafa-chat\(\.git\)\{0,1\}#$sha" "$win_lock" | grep -o "$sha" | sort -u | tr '\n' ' ' | sed 's/ $//')"
}
orch_pins() { echo "$orch_rev: $(grep -o "$sha" "$orch_rev")"; }

fail=0
problem() { echo "pins: $*" >&2; fail=1; }

check_one() { # chat|orch
  local pins pinned dir
  pins="$("$1"_pins)"
  pinned="$(echo "$pins" | awk '{print $2}' | sort -u)"
  if [ "$(echo "$pins" | awk 'NF != 2 || length($2) != 40' | wc -l)" -ne 0 ] || [ "$(echo "$pinned" | wc -l)" -ne 1 ]; then
    problem "zurafa-$1 is pinned to different commits (a local ZURAFA_CHAT_SRC build rewrites Package.resolved: git checkout it):"
    echo "$pins" | sed 's/^/  /' >&2
    return
  fi
  dir="$(sibling "$1")"
  [ -z "$dir" ] && return 0
  [ -z "$(git -C "$dir" status --porcelain --untracked-files=no)" ] || echo "pins: zurafa-$1 has uncommitted changes ($dir): this repo builds without them until they are committed" >&2
  if ! git -C "$dir" merge-base --is-ancestor "$pinned" origin/main 2>/dev/null; then
    problem "zurafa-$1 is pinned to $pinned, which is not on its origin/main: push it ($dir)"
  elif [ "$(git -C "$dir" rev-parse origin/main)" != "$pinned" ]; then
    echo "pins: zurafa-$1 has pushed commits newer than the pin: scripts/pins.sh bump $1" >&2
  fi
}

bump() { # chat|orch
  local dir head old
  dir="$(sibling "$1")"
  [ -n "$dir" ] || { echo "pins: no zurafa-$1 checkout beside this repo (or set ZURAFA_CHAT_SRC / ZURAFA_ORCH_SRC)" >&2; exit 1; }
  [ -z "$(git -C "$dir" status --porcelain --untracked-files=no)" ] || echo "pins: $dir has uncommitted changes, which this pin leaves out" >&2
  git -C "$dir" fetch -q origin main
  head="$(git -C "$dir" rev-parse HEAD)"
  git -C "$dir" merge-base --is-ancestor "$head" origin/main || { echo "pins: $dir's HEAD $head is not pushed: git push" >&2; exit 1; }
  if [ "$1" = orch ]; then
    old="$(grep -o "$sha" "$orch_rev")"
    [ "$old" = "$head" ] && { echo "zurafa-orch already pinned to $head"; return; }
    echo "$head" > "$orch_rev"
  else
    # Every copy moves to HEAD, whichever commit it was on.
    old="$(chat_pins | awk '{print $2}' | sort -u | grep -v "^$head$" | tr '\n' ' ' | sed 's/ $//')"
    [ -z "$old" ] && { echo "zurafa-chat already pinned to $head"; return; }
    for f in "$mac_pkg" "$mac_resolved" "$ios_proj" "$ios_resolved" "$win_pkg" "$win_lock"; do
      for o in $old; do sed -i.bak "s/$o/$head/g" "$f"; done
      rm -f "$f.bak"
    done
    # The commit pins its contents; an old checksum beside a new commit would fail `npm ci` once web/ changes.
    perl -0pi -e 's/("node_modules\/zurafa-chat": \{[^}]*?)\n\s*"integrity": "[^"]*",/$1/' "$win_lock"
  fi
  echo "zurafa-$1 pinned to $head (was $old): commit it with the change that needs it"
}

case "${1:-}" in
  check) check_one chat; check_one orch; exit "$fail" ;;
  bump) [[ "${2:-}" =~ ^(chat|orch)$ ]] || { echo "usage: scripts/pins.sh bump chat|orch" >&2; exit 2; }; bump "$2"; check_one "$2"; exit "$fail" ;;
  *) sed -n '2,15p' "$0" | sed 's/^# \{0,1\}//'; exit 2 ;;
esac
