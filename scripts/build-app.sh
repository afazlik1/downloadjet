#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
cache_dir="${DOWNLOADJET_BUILD_DIR:-$PWD/.build}"
mkdir -p "$cache_dir"
cache_dir="$(cd "$cache_dir" && pwd)"
export CLANG_MODULE_CACHE_PATH="$cache_dir/clang"
export SWIFTPM_MODULECACHE_OVERRIDE="$cache_dir/modules"
args=(--disable-sandbox --cache-path "$cache_dir/cache" --scratch-path "$cache_dir" -Xswiftc -module-cache-path -Xswiftc "$cache_dir/modules")
swift build -c release "${args[@]}"
bin_dir=$(swift build -c release "${args[@]}" --show-bin-path)
app="$PWD/dist/DownloadJet.app"
for legacy_app in "$PWD/dist/IDM.app" "$PWD/dist/Current.app"; do
    if [[ -d "$legacy_app" && ! -e "$app" ]]; then
        mv "$legacy_app" "$app"
    fi
done
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# The VERSION file is the single source of truth for the bundle version and
# the Python engine's user agent.
app_version=$(sed -n '1p' VERSION | tr -d '[:space:]')
app_build=$(sed -n '2p' VERSION | tr -d '[:space:]')
[[ "$app_version" =~ ^[0-9]+(\.[0-9]+)*$ && "$app_build" =~ ^[0-9]+$ ]] || { echo "VERSION file must contain a version and a build number" >&2; exit 1; }
# Ship the Python download engine inside the bundle, stamped with the version.
sed -E "s/^ENGINE_VERSION = .*/ENGINE_VERSION = \"$app_version\"/" \
    "$PWD/Sources/DownloadCore/download_engine.py" > "$app/Contents/Resources/download_engine.py"
chmod 755 "$app/Contents/Resources/download_engine.py"
# Replace the executable by rename so an already-running process keeps its old inode.
cp "$bin_dir/DownloadJet" "$app/Contents/MacOS/.DownloadJet.next"
chmod 755 "$app/Contents/MacOS/.DownloadJet.next"
mv -f "$app/Contents/MacOS/.DownloadJet.next" "$app/Contents/MacOS/DownloadJet"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>DownloadJet</string>
<key>CFBundleIdentifier</key><string>app.downloadjet.downloadmanager</string>
<key>CFBundleName</key><string>DownloadJet</string>
<key>CFBundleDisplayName</key><string>DownloadJet</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key><string>$app_version</string>
<key>CFBundleVersion</key><string>$app_build</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
<key>CFBundleIconFile</key><string>DownloadJetIcon</string>
<key>NSDownloadsFolderUsageDescription</key><string>DownloadJet saves the files you request to your Downloads folder.</string>
</dict></plist>
PLIST
swift -module-cache-path "$cache_dir/modules" scripts/icon.swift "$PWD/assets/AppIcon.png" "$cache_dir/AppIcon.png"
mkdir -p "$cache_dir/AppIcon.iconset"
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$cache_dir/AppIcon.png" --out "$cache_dir/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
    double=$((size * 2))
    sips -z "$double" "$double" "$cache_dir/AppIcon.png" --out "$cache_dir/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$cache_dir/AppIcon.iconset" -o "$app/Contents/Resources/DownloadJetIcon.icns"
# Remove obsolete files retained when an older app bundle was renamed.
rm -f "$app/Contents/MacOS/IDM" "$app/Contents/Resources/IDMIcon.icns" "$app/Contents/MacOS/Current" "$app/Contents/Resources/CurrentIcon.icns" "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
rm -f "$PWD/dist/DownloadJet-macOS.zip"
(cd dist && /usr/bin/zip -qr DownloadJet-macOS.zip DownloadJet.app)
rm -f "$PWD/dist/IDM-macOS.zip" "$PWD/dist/Current-macOS.zip"
printf 'Built %s\n' "$app"
