#!/usr/bin/env bash
# Builds an ad-hoc signed local app bundle: the SwiftUI app plus zurafa-daemon next to it.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
variant="${ZURAFA_BUILD_VARIANT:-development}"
case "$variant" in
  development|dev|local)
    app_name="zurafa-development"
    executable_name="zurafa-development"
    bundle_identifier="app.zurafa.zurafa-development"
    app_support_name="ZurafaDevelopment"
    offers_cli_install="false"
    feed=""
    ;;
  release|production|prod)
    app_name="Zurafa"
    executable_name="Zurafa"
    bundle_identifier="app.zurafa.Zurafa"
    app_support_name="Zurafa"
    offers_cli_install="true"
    feed="<key>SUFeedURL</key><string>https://zurafa-website.vercel.app/appcast.xml</string>"
    ;;
  *)
    echo "unknown ZURAFA_BUILD_VARIANT: $variant (expected development or release)" >&2
    exit 1
    ;;
esac
app="$root/build/$app_name.app"

# Panic messages and debug info carry source paths: keep this machine's folders and user name out of the app.
export RUSTFLAGS="--remap-path-prefix=$HOME=/home --remap-path-prefix=${CARGO_HOME:-$HOME/.cargo}=/cargo --remap-path-prefix=$root=/zurafa"
# Universal: one download for Apple silicon and Intel Macs.
mac_targets=(aarch64-apple-darwin x86_64-apple-darwin)
(cd "$root/rust" && rustup target add "${mac_targets[@]}" >/dev/null &&
  cargo build --release $(printf -- '--target %s ' "${mac_targets[@]}"))
mkdir -p "$root/build"
for b in zurafa-daemon zurafa; do
  lipo -create -output "$root/build/$b" "$root/rust/target/"{aarch64,x86_64}"-apple-darwin/release/$b"
done
# zurafa-orch (chats, new agents) lives in its own repo; the app ships the commit pinned in
# zurafa-orch.rev. ZURAFA_ORCH_SRC=<checkout> builds a local one instead, to try unpushed changes.
if [ -n "${ZURAFA_ORCH_SRC:-}" ]; then orch_src=(--path "$ZURAFA_ORCH_SRC")
else orch_src=(--git https://github.com/devjasha/zurafa-orch --rev "$(cat "$root/scripts/zurafa-orch.rev")"); fi
# Cargo takes a build of another commit for this one: it never checks the files of a git source.
rm -rf "$root/build/orch-target"
for t in "${mac_targets[@]}"; do
  # The CLI git fetch uses the machine's GitHub credentials; the repo is private.
  CARGO_NET_GIT_FETCH_WITH_CLI=true cargo install --quiet --locked --force "${orch_src[@]}" \
    --target "$t" --target-dir "$root/build/orch-target" --root "$root/build/orch-$t" zurafa-orch
done
lipo -create -output "$root/build/zurafa-orch" "$root/build/orch-"{aarch64,x86_64}"-apple-darwin/bin/zurafa-orch"
remote_targets=(x86_64-unknown-linux-musl aarch64-unknown-linux-musl)
(cd "$root/rust" && rustup target add "${remote_targets[@]}" >/dev/null &&
  cargo build --release -p zurafa-daemon $(printf -- '--target %s ' "${remote_targets[@]}"))
# zurafa-orch for the remote daemon, which follows the host's agent chats. Linked like the daemon
# (rust/.cargo/config.toml), which cargo install can't see from here.
for t in "${remote_targets[@]}"; do
  CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER=rust-lld \
  CARGO_NET_GIT_FETCH_WITH_CLI=true cargo install --quiet --locked --force "${orch_src[@]}" \
    --target "$t" --target-dir "$root/build/orch-target" --root "$root/build/orch-$t" zurafa-orch
done
# The app's own Tailscale device (Settings → Server), a Go program because tsnet is Go.
# cgo otherwise targets the build machine's macOS, and the helper would not launch on older systems.
for a in arm64 amd64; do
  (cd "$root/tailscale" && CGO_CFLAGS=-mmacosx-version-min=14.0 CGO_LDFLAGS=-mmacosx-version-min=14.0 CGO_ENABLED=1 GOARCH=$a go build -trimpath -ldflags="-s -w" -o "$root/build/zurafa-tailscale-$a" .)
done
lipo -create -output "$root/build/zurafa-tailscale" "$root/build/zurafa-tailscale-"{arm64,amd64}
swift_arch=(-c release --arch arm64 --arch x86_64 -Xswiftc -file-prefix-map -Xswiftc "$root=/zurafa")
(cd "$root/apps/macos" && swift build "${swift_arch[@]}")
bin="$(cd "$root/apps/macos" && swift build "${swift_arch[@]}" --show-bin-path)"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Frameworks"
cp "$bin/Zurafa" "$app/Contents/MacOS/$executable_name"
# SwiftPM records the deployment target as the SDK version, and macOS keeps apps "built" against
# an SDK older than 26 on the pre-Liquid Glass look. Record the SDK this was really built with.
vtool -set-build-version macos 14.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace \
  -output "$app/Contents/MacOS/$executable_name" "$app/Contents/MacOS/$executable_name"
strip -S "$app/Contents/MacOS/$executable_name"
cp -R "$bin/Sparkle.framework" "$app/Contents/Frameworks/Sparkle.framework"
if ! otool -l "$app/Contents/MacOS/$executable_name" | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "$app/Contents/MacOS/$executable_name"
fi
cp -R "$root/apps/macos/Sources/Zurafa/Resources/brands" "$app/Contents/Resources/brands"
cp -R "$root/apps/macos/Sources/Zurafa/Resources/AppIcons" "$app/Contents/Resources/AppIcons"
cp "$root/apps/macos/Sources/Zurafa/Resources/zurafa-star.png" "$app/Contents/Resources/zurafa-star.png"
cp "$root/apps/macos/Sources/Zurafa/Resources/zurafa-menubar.png" "$app/Contents/Resources/zurafa-menubar.png"
cp "$root/apps/macos/Sources/Zurafa/Resources/SymbolsNerdFontMono-Regular.ttf" "$app/Contents/Resources/SymbolsNerdFontMono-Regular.ttf"
cp "$root/apps/macos/Sources/Zurafa/Resources/SymbolsNerdFont-LICENSE.txt" "$app/Contents/Resources/SymbolsNerdFont-LICENSE.txt"
cp -R "$root/apps/macos/Sources/Zurafa/Resources/themes" "$app/Contents/Resources/themes"
cp "$root/apps/macos/Sources/Zurafa/Resources/Themes-LICENSE.txt" "$app/Contents/Resources/Themes-LICENSE.txt"
cp "$root/apps/macos/Sources/Zurafa/Resources/Ghostty-LICENSE.txt" "$app/Contents/Resources/Ghostty-LICENSE.txt"
# Highlightr's Bundle.module looks in Contents/Resources and fatalErrors if its bundle is missing.
cp -R "$bin/Highlightr_Highlightr.bundle" "$app/Contents/Resources/Highlightr_Highlightr.bundle"
cp -R "$bin/AgentChat_AgentChat.bundle" "$app/Contents/Resources/AgentChat_AgentChat.bundle"
# Same for SwiftMath: its math fonts live in the bundle, and rendering a formula without them crashes.
cp -R "$bin/SwiftMath_SwiftMath.bundle" "$app/Contents/Resources/SwiftMath_SwiftMath.bundle"
# Its fonts ship executable; signing them adds xattrs that Sparkle cannot diff, so no deltas get built.
find "$app/Contents/Resources/SwiftMath_SwiftMath.bundle" -type f -exec chmod a-x {} +
cp "$root/build/zurafa-daemon" "$app/Contents/MacOS/zurafa-daemon"
cp "$root/build/zurafa-tailscale" "$app/Contents/MacOS/zurafa-tailscale"
# Resources, not MacOS: a "zurafa" file there would collide with the "Zurafa" app
# executable on the case-insensitive APFS volumes macOS ships by default.
cp "$root/build/zurafa" "$app/Contents/Resources/zurafa"
cp "$root/build/zurafa-orch" "$app/Contents/Resources/zurafa-orch"
# Daemons uploaded to Linux hosts for remote sessions. Not executable here: the release
# script signs every executable in Resources, and xattr signatures on ELF files break Sparkle deltas.
for target in "${remote_targets[@]}"; do
  mkdir -p "$app/Contents/Resources/remote/$target"
  install -m 644 "$root/rust/target/$target/release/zurafa-daemon" "$app/Contents/Resources/remote/$target/zurafa-daemon"
  install -m 644 "$root/build/orch-$target/bin/zurafa-orch" "$app/Contents/Resources/remote/$target/zurafa-orch"
done

# The app loads AppIcon via Bundle.main, so the SwiftPM resource bundle is not needed (codesign rejects it at the .app root).
icon_work="$(mktemp -d)"
trap 'rm -rf "$icon_work"' EXIT
icon_source="$icon_work/AppIcon.png"
swift "$root/scripts/make-icon.swift" "$root/apps/macos/Sources/Zurafa/Resources/Zurafa-iOS-Default-1024@1x.png" "$icon_source"
iconset="$icon_work/AppIcon.iconset"
mkdir "$iconset"
for s in 16 32 128 256 512; do
  sips -z $s $s "$icon_source" --out "$iconset/icon_${s}x${s}.png" >/dev/null
  sips -z $((s * 2)) $((s * 2)) "$icon_source" --out "$iconset/icon_${s}x${s}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$app/Contents/Resources/AppIcon.icns"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>$bundle_identifier</string>
  <key>CFBundleName</key><string>$app_name</string>
  <key>CFBundleDisplayName</key><string>$app_name</string>
  <key>CFBundleExecutable</key><string>$executable_name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleShortVersionString</key><string>0.1.0</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>UTExportedTypeDeclarations</key><array><dict>
    <key>UTTypeIdentifier</key><string>dev.zurafa.pane</string>
    <key>UTTypeDescription</key><string>Zurafa pane</string>
    <key>UTTypeConformsTo</key><array><string>public.data</string></array>
  </dict></array>
  $feed
  <key>SUPublicEDKey</key><string>Ck60GZlfckjuZg1qeMfyvfWzsEVAHlkGHdDyX0hG630=</string>
  <key>ZURAFAApplicationSupportName</key><string>$app_support_name</string>
  <key>ZURAFAOffersCLIInstall</key><$offers_cli_install/>
</dict>
</plist>
PLIST

codesign --force --deep -s - "$app"
codesign --verify --deep --strict "$app"
echo "built $app"
