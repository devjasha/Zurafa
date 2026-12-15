#!/usr/bin/env bash
# Cross-builds Zurafa for Linux from a Mac: scripts/package-linux.sh <version> [release tag]
# Writes a .deb and an AppImage for x64 and arm64 to build/, and the update feeds website/dist/linux/<arch>/latest-linux*.yml,
# which point at that GitHub release. Needs Go and npm; the Rust programs are static musl builds linked with rust-lld.
# Not code signed; the feeds are signed with the update key, as in package-windows.sh.
# ZURAFA_ORCH_SRC=<checkout> builds a local zurafa-orch instead of the pinned commit.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
version="${1:?usage: package-linux.sh <version> [release tag]}"
tag="${2:-v$version-linux}"
key="${ZURAFA_UPDATE_KEY:-$HOME/.config/zurafa-release/windows-update.pem}"
[ -r "$key" ] || { echo "no update signing key at $key" >&2; exit 1; }
target_dir="${CARGO_TARGET_DIR:-$root/rust/target}"
# rust/.cargo/config.toml links these with rust-lld; cargo install of zurafa-orch can't see that file.
export CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld
linux=(x86_64-unknown-linux-musl aarch64-unknown-linux-musl)
rustup target add "${linux[@]}" >/dev/null
# Panic messages carry source paths: keep this machine's folders and user name out of the programs.
remap="--remap-path-prefix=$HOME=/home --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo --remap-path-prefix=$root=/zurafa"
(cd "$root/rust" && RUSTFLAGS="$remap" cargo build --release --locked $(printf -- '--target %s ' "${linux[@]}"))
if [ -n "${ZURAFA_ORCH_SRC:-}" ]; then orch_src=(--path "$ZURAFA_ORCH_SRC")
else orch_src=(--git https://github.com/devjasha/zurafa-orch --rev "$(cat "$root/scripts/zurafa-orch.rev")"); fi
rm -rf "$root/build/linux" "$root/build/orch-target-linux" "$root/build/orch-linux"
for t in "${linux[@]}"; do
  RUSTFLAGS="$remap" CARGO_NET_GIT_FETCH_WITH_CLI=true cargo install --quiet --locked --force "${orch_src[@]}" \
    --target "$t" --target-dir "$root/build/orch-target-linux" --root "$root/build/orch-linux/$t" zurafa-orch
done
for t in "${linux[@]}"; do
  case "$t" in x86_64*) arch=x64 goarch=amd64 ;; *) arch=arm64 goarch=arm64 ;; esac
  out="$root/build/linux/$arch"
  mkdir -p "$out/bin"
  cp "$target_dir/$t/release/"{zurafa,zurafa-daemon} "$root/build/orch-linux/$t/bin/zurafa-orch" "$out/bin/"
  (cd "$root/tailscale" && CGO_ENABLED=0 GOOS=linux GOARCH=$goarch go build -trimpath -ldflags="-s -w" -o "$out/bin/zurafa-tailscale" .)
  for l in "${linux[@]}"; do
    mkdir -p "$out/Resources/remote/$l"
    cp "$target_dir/$l/release/zurafa-daemon" "$root/build/orch-linux/$l/bin/zurafa-orch" "$out/Resources/remote/$l/"
  done
done
if LC_ALL=C grep -rlaF -e "$(id -un)" "$root/build/linux"; then
  echo "the programs above contain this machine's user name" >&2
  exit 1
fi
cd "$root/apps/windows"
npm ci --no-audit --no-fund
# The deb target writes resources/package-type (deb) into the shared unpacked folder, which makes electron-updater
# install .debs, and electron-builder builds targets in parallel: so the AppImages get a run of their own, first.
# --publish never: nothing uploads.
for target in AppImage deb; do
  npx electron-builder --linux "$target" --x64 --arm64 --publish never -c.extraMetadata.version="$version" \
    -c.directories.output=../../build/linux/dist
  if [ "$target" = AppImage ] && ls "$root"/build/linux/dist/linux-*unpacked/resources/package-type 2>/dev/null; then
    echo "the AppImage folders above carry package-type, which would make them install .debs" >&2
    exit 1
  fi
done
cd "$root"
# The packed app too: the check above saw only the programs.
if LC_ALL=C grep -rlaF -e "$(id -un)" build/linux/dist/linux-*unpacked; then
  echo "the packed app above contains this machine's user name" >&2
  exit 1
fi
# electron-builder names x64 amd64 in a .deb and x86_64 in an AppImage; build/ and the feeds use x64 for both.
for arch in x64 arm64; do
  for ext in AppImage deb; do
    case "$arch.$ext" in x64.AppImage) from=x86_64 ;; x64.deb) from=amd64 ;; *) from=$arch ;; esac
    f="Zurafa-$version-linux-$arch.$ext"
    cp "build/linux/dist/Zurafa-$version-linux-$from.$ext" "build/$f"
    (cd build && shasum -a 256 "$f" > "$f.sha256")
  done
  # No Windows programs in a Linux package (a top-level extraResources would add build/windows when it exists).
  deb="build/Zurafa-$version-linux-$arch.deb"
  data="$(ar t "$deb" | grep '^data\.tar')" # fails the script if the .deb is missing
  contents="$(ar p "$deb" "$data" | tar -tf -)"
  package_type="$(ar p "$deb" "$data" | tar -xOf - ./opt/Zurafa/resources/package-type)"
  [ "$package_type" = deb ] || { echo "$deb has package-type '$package_type', not deb" >&2; exit 1; }
  if { echo "$contents"; find build/linux/dist/linux-*unpacked; } | grep -E '\.exe$'; then
    echo "the Linux packages above contain Windows programs" >&2
    exit 1
  fi
done
# The packages are too big for the website's git repo, so its feeds point at the release.
# electron-updater picks the AppImage or the .deb from files: by the installed package type.
for arch in x64 arm64; do
  case "$arch" in x64) feed="website/dist/linux/x64/latest-linux.yml" ;; *) feed="website/dist/linux/$arch/latest-linux-$arch.yml" ;; esac
  mkdir -p "$(dirname "$feed")"
  signed=("$version")
  { echo "version: $version"; echo "files:"; } > "$feed"
  for ext in AppImage deb; do
    file="Zurafa-$version-linux-$arch.$ext"
    url="https://github.com/devjasha/Zurafa/releases/download/$tag/$file"
    sha512="$(openssl dgst -sha512 -binary "build/$file" | base64)"
    printf '  - url: %s\n    sha512: %s\n    size: %s\n' "$url" "$sha512" "$(stat -f %z "build/$file")" >> "$feed"
    signed+=("$url" "$sha512")
  done
  cat >> "$feed" <<YML
path: ${signed[1]}
sha512: ${signed[2]}
releaseDate: '$(date -u +%Y-%m-%dT%H:%M:%S.000Z)'
YML
  # Signs what update.js checks: the version, then each file's URL and sha512.
  signature="$(IFS=$'\n'; printf '%s' "${signed[*]}" | node -e 'const c=require("crypto"),fs=require("fs");process.stdout.write(c.sign(null,fs.readFileSync(0),fs.readFileSync(process.argv[1])).toString("base64"))' "$key")"
  echo "signature: $signature" >> "$feed"
done
# The download page and the Linux guide show this release.
python3 scripts/write-downloads.py linux "$version" "$tag" build/Zurafa-"$version"-linux-{x64,arm64}.{deb,AppImage}
