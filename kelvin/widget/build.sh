#!/opt/homebrew/bin/bash
# Embed before the host is signed. Ad-hoc builds with no group are previews.
set -euo pipefail
dir="$(cd "$(dirname "$0")" && pwd)"
app="${1:?expected the path to an unsigned macOS .app}"
info="$app/Contents/Info.plist"
read_host() { /usr/bin/plutil -extract "$1" raw -o - "$info"; }
host_id=$(read_host CFBundleIdentifier)
host_group=$(read_host KelvinAppGroup 2>/dev/null || true)
group=${KELVIN_APP_GROUP:-$host_group}
identity=${KELVIN_SIGN_IDENTITY:--}
profile=${KELVIN_WIDGET_PROFILE:-}
arch=${KELVIN_ARCH:-$(uname -m)}
extension_id="$host_id.widget"

if [[ "$group" != "$host_group" ]]; then
  echo "KelvinAppGroup in host Info.plist must match KELVIN_APP_GROUP" >&2
  exit 1
fi
if [[ -n "$group" && ! "$group" =~ ^(group|[A-Z0-9]{10})\.[A-Za-z0-9.-]+$ ]]; then
  echo "Invalid Kelvin App Group" >&2
  exit 1
fi
if [[ "$group" == group.* && -z "$profile" && "$identity" != - ]]; then
  echo "Set KELVIN_WIDGET_PROFILE for a provisioned group.* identifier" >&2
  exit 1
fi

work=$(mktemp -d "${TMPDIR:-/tmp}/kelvin-widget.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
bundle="$work/KelvinUsage.appex"
mkdir -p "$bundle/Contents/MacOS"
plist="$bundle/Contents/Info.plist"
entitlements="$work/entitlements.plist"
plutil -create xml1 "$plist"
plutil -insert CFBundleDevelopmentRegion -string en "$plist"
plutil -insert CFBundleDisplayName -string 'Token Monitor' "$plist"
plutil -insert CFBundleExecutable -string KelvinUsage "$plist"
plutil -insert CFBundleIdentifier -string "$extension_id" "$plist"
plutil -insert CFBundleInfoDictionaryVersion -string 6.0 "$plist"
plutil -insert CFBundleName -string KelvinUsage "$plist"
plutil -insert CFBundlePackageType -string 'XPC!' "$plist"
plutil -insert CFBundleShortVersionString -string "$(read_host CFBundleShortVersionString)" "$plist"
plutil -insert CFBundleVersion -string "$(read_host CFBundleVersion)" "$plist"
plutil -insert LSMinimumSystemVersion -string 14.0 "$plist"
plutil -insert NSExtension -dictionary "$plist"
plutil -insert NSExtension.NSExtensionPointIdentifier -string com.apple.widgetkit-extension "$plist"
plutil -create xml1 "$entitlements"
plutil -insert 'com\.apple\.security\.app-sandbox' -bool true "$entitlements"
if [[ -n "$group" ]]; then
  plutil -insert KelvinAppGroup -string "$group" "$plist"
  plutil -insert 'com\.apple\.security\.application-groups' -array "$entitlements"
  plutil -insert 'com\.apple\.security\.application-groups.0' -string "$group" "$entitlements"
fi
if [[ -n "$profile" ]]; then
  security cms -D -i "$profile" -o "$work/profile.plist"
  team=$(plutil -extract TeamIdentifier.0 raw -o - "$work/profile.plist")
  app_id=$(plutil -extract 'Entitlements.com\.apple\.application-identifier' raw -o - "$work/profile.plist")
  [[ "$app_id" == "$team.$extension_id" ]] || { echo "Wrong widget profile identifier" >&2; exit 1; }
  plutil -extract 'Entitlements.com\.apple\.security\.application-groups' json -o - "$work/profile.plist" |
    grep -Fq "\"$group\"" || { echo "Group missing in widget profile" >&2; exit 1; }
  plutil -insert 'com\.apple\.application-identifier' -string "$app_id" "$entitlements"
  plutil -insert 'com\.apple\.developer\.team-identifier' -string "$team" "$entitlements"
  cp "$profile" "$bundle/Contents/embedded.provisionprofile"
fi

if [[ -d "$app/Contents/Resources/Fonts" ]]; then
  mkdir -p "$bundle/Contents/Resources"
  ditto "$app/Contents/Resources/Fonts" "$bundle/Contents/Resources/Fonts"
fi

xcrun swiftc -O -target "$arch-apple-macos14.0" -parse-as-library -application-extension \
  "$dir/../mac/Model.swift" "$dir/HostBridge.swift" "$dir/KelvinUsage.swift" -o "$bundle/Contents/MacOS/KelvinUsage" \
  -D KELVIN_EXTENSION -Xlinker -e -Xlinker _NSExtensionMain
codesign --force --sign "$identity" --options runtime --entitlements "$entitlements" "$bundle"
codesign --verify --strict "$bundle"
mkdir -p "$app/Contents/PlugIns"
dest="$app/Contents/PlugIns/KelvinUsage.appex"
if [[ -d "$dest" ]]; then mv "$dest" "$work/previous.appex"; fi
mv "$bundle" "$dest"
echo "Embedded $extension_id"
