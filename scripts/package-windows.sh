#!/usr/bin/env bash
# Cross-builds Zurafa for Windows from a Mac: scripts/package-windows.sh <version> [release tag]
# The update feeds it writes to website/dist/windows/<arch>/latest.yml point at that GitHub release.
# Needs llvm-mingw (github.com/mstorsjo/llvm-mingw) in PATH, Go and npm. Not code signed; the feeds are signed with
# the update key (ZURAFA_UPDATE_KEY, default ~/.config/zurafa-release/windows-update.pem), whose public half is in
# apps/windows/update.js: the app installs no update that key didn't sign.
# ZURAFA_ORCH_SRC=<checkout> builds a local zurafa-orch instead of the pinned commit.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
version="${1:?usage: package-windows.sh <version> [release tag]}"
tag="${2:-v$version-windows}"
key="${ZURAFA_UPDATE_KEY:-$HOME/.config/zurafa-release/windows-update.pem}"
[ -r "$key" ] || { echo "no update signing key at $key" >&2; exit 1; }
target_dir="${CARGO_TARGET_DIR:-$root/rust/target}"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER=x86_64-w64-mingw32-clang
export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER=aarch64-w64-mingw32-clang
linux=(x86_64-unknown-linux-musl aarch64-unknown-linux-musl)
windows=(x86_64-pc-windows-gnullvm aarch64-pc-windows-gnullvm)
rustup target add "${linux[@]}" "${windows[@]}" >/dev/null
# Panic messages carry source paths: keep this machine's folders and user name out of the programs.
remap="--remap-path-prefix=$HOME=/home --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo --remap-path-prefix=$root=/zurafa"
static="$remap -C target-feature=+crt-static" # no libunwind.dll beside the programs
(cd "$root/rust"
  RUSTFLAGS="$static" cargo build --release --locked $(printf -- '--target %s ' "${windows[@]}")
  # The daemons remote sessions upload to Linux hosts.
  RUSTFLAGS="$remap" cargo build --release --locked -p zurafa-daemon $(printf -- '--target %s ' "${linux[@]}"))
if [ -n "${ZURAFA_ORCH_SRC:-}" ]; then orch_src=(--path "$ZURAFA_ORCH_SRC")
else orch_src=(--git https://github.com/devjasha/zurafa-orch --rev "$(cat "$root/scripts/zurafa-orch.rev")"); fi
rm -rf "$root/build/windows" "$root/build/orch-target-windows"
for t in "${windows[@]}"; do
  case "$t" in x86_64*) arch=x64 goarch=amd64 ;; *) arch=arm64 goarch=arm64 ;; esac
  out="$root/build/windows/$arch"
  mkdir -p "$out/bin"
  RUSTFLAGS="$static" CARGO_NET_GIT_FETCH_WITH_CLI=true cargo install --quiet --locked --force "${orch_src[@]}" \
    --target "$t" --target-dir "$root/build/orch-target-windows" --root "$root/build/orch-$t" zurafa-orch
  cp "$target_dir/$t/release/"{zurafa,zurafaw,zurafa-daemon}.exe "$root/build/orch-$t/bin/zurafa-orch.exe" "$out/bin/"
  (cd "$root/tailscale" && CGO_ENABLED=0 GOOS=windows GOARCH=$goarch go build -trimpath -ldflags="-s -w" -o "$out/bin/zurafa-tailscale.exe" .)
  for l in "${linux[@]}"; do
    mkdir -p "$out/Resources/remote/$l"
    cp "$target_dir/$l/release/zurafa-daemon" "$out/Resources/remote/$l/"
  done
done
if LC_ALL=C grep -rlaF -e "$(id -un)" "$root/build/windows"; then
  echo "the programs above contain this machine's user name" >&2
  exit 1
fi
cd "$root/apps/windows"
npm ci --no-audit --no-fund
npx electron-builder --win --x64 --arm64 -c.extraMetadata.version="$version"
cd "$root"
# The packed app too: the check above saw only the programs.
if LC_ALL=C grep -rlaF -e "$(id -un)" build/windows/dist/*-unpacked; then
  echo "the packed app above contains this machine's user name" >&2
  exit 1
fi
for f in build/windows/dist/Zurafa-"$version"-windows-*.{exe,zip,exe.blockmap}; do
  cp "$f" build/
  shasum -a 256 "build/$(basename "$f")" > "build/$(basename "$f").sha256"
done
# The installers are too big for the website's git repo, so its feeds point at the release.
for arch in x64 arm64; do
  setup="Zurafa-$version-windows-$arch-setup.exe"
  url="https://github.com/devjasha/Zurafa/releases/download/$tag/$setup"
  sha512="$(openssl dgst -sha512 -binary "build/$setup" | base64)"
  mkdir -p "website/dist/windows/$arch"
  cat > "website/dist/windows/$arch/latest.yml" <<YML
version: $version
files:
  - url: $url
    sha512: $sha512
    size: $(stat -f %z "build/$setup")
path: $url
sha512: $sha512
releaseDate: '$(date -u +%Y-%m-%dT%H:%M:%S.000Z)'
YML
  # Signs what update.js checks: the version, then each file's URL and sha512.
  signature="$(printf '%s\n%s\n%s' "$version" "$url" "$sha512" | node -e 'const c=require("crypto"),fs=require("fs");process.stdout.write(c.sign(null,fs.readFileSync(0),fs.readFileSync(process.argv[1])).toString("base64"))' "$key")"
  echo "signature: $signature" >> "website/dist/windows/$arch/latest.yml"
done
# The download page and the Windows guide show this release.
python3 scripts/write-downloads.py windows "$version" "$tag" build/Zurafa-"$version"-windows-{x64,arm64}{-setup.exe,.zip}
