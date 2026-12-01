#!/usr/bin/env bash
# Cross-builds the Windows daemon and CLI from a Mac: scripts/package-windows.sh <version>
# Needs llvm-mingw (github.com/mstorsjo/llvm-mingw) in PATH.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
version="${1:?usage: package-windows.sh <version>}"
target_dir="${CARGO_TARGET_DIR:-$root/rust/target}"
export CARGO_TARGET_X86_64_PC_WINDOWS_GNULLVM_LINKER=x86_64-w64-mingw32-clang
export CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER=aarch64-w64-mingw32-clang
# No libunwind.dll beside the programs.
export RUSTFLAGS="-C target-feature=+crt-static"
linux=(x86_64-unknown-linux-musl aarch64-unknown-linux-musl)
windows=(x86_64-pc-windows-gnullvm aarch64-pc-windows-gnullvm)
cd "$root/rust"
rustup target add "${linux[@]}" "${windows[@]}" >/dev/null
cargo build --release --locked $(printf -- '--target %s ' "${windows[@]}")
# The daemons remote sessions upload to Linux hosts.
env -u RUSTFLAGS cargo build --release --locked -p zurafa-daemon $(printf -- '--target %s ' "${linux[@]}")
mkdir -p "$root/build"
cd "$root/build"
for t in "${windows[@]}"; do
  name="Zurafa-$version-windows-${t%%-*}-preview"
  rm -rf "$name" "$name.zip"
  mkdir -p "$name/bin"
  cp "$target_dir/$t/release/zurafa.exe" "$target_dir/$t/release/zurafa-daemon.exe" "$name/bin/"
  for l in "${linux[@]}"; do
    mkdir -p "$name/Resources/remote/$l"
    cp "$target_dir/$l/release/zurafa-daemon" "$name/Resources/remote/$l/"
  done
  zip -qr "$name.zip" "$name"
  (cd "$root" && shasum -a 256 "build/$name.zip" > "build/$name.zip.sha256")
done
