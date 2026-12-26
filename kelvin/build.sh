#!/opt/homebrew/bin/bash
# Build a self-contained Apple Silicon menu bar app. Run from any directory.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
export MACOSX_DEPLOYMENT_TARGET=14.0
export KELVIN_ARCH=arm64

die() { echo "Kelvin: $*" >&2; exit 1; }
blood=${BLOOD:-$(command -v blood || true)}
[[ -n $blood ]] || blood="$root/tmp/blood-tool/blood"
if [[ $blood != /* ]]; then blood=$(command -v "$blood"); fi
[[ $blood == /* ]] || blood="$root/$blood"
[[ -x $blood ]] || die "Install Blood 0.0.19 or set BLOOD to its executable."
identity=${KELVIN_SIGN_IDENTITY:--}
team=${KELVIN_TEAM_ID:-}
group=${KELVIN_APP_GROUP:-}
profile=${KELVIN_HOST_PROFILE:-}
id=$(plutil -extract CFBundleIdentifier raw -o - kelvin/Info.plist)
dest="$root/dist/Token Monitor.app"
if [[ -e $dest || -L $dest ]]; then
    [[ ! -L $dest && $(plutil -extract CFBundleIdentifier raw -o - "$dest/Contents/Info.plist") == "$id" ]] ||
        die "Will not overwrite an unrelated bundle at $dest."
fi
mkdir -p tmp/kelvin-build dist
scratch=$(mktemp -d "$root/tmp/kelvin-build/host.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
app="$scratch/Token Monitor.app"
contents="$app/Contents"
info="$contents/Info.plist"
fonts="$contents/Resources/Fonts"
mkdir -p "$contents/MacOS" "$contents/Helpers" "$fonts"
cp kelvin/Info.plist "$info"

# Build and link only production sources. The tests have separate entry points.
echo "Compiling Blood core"
(
    cd kelvin/core
    "$blood" build kelvin --emit staticlib --release --emit-header "$scratch/Kelvin.h" -o "$scratch/libKelvin.a"
)
echo "Linking native macOS host"
xcrun swiftc -swift-version 5 -O -parse-as-library -target arm64-apple-macos14.0 \
    -import-objc-header "$scratch/Kelvin.h" kelvin/{mac,collector,limits,daemon}/*.swift \
    kelvin/widget/HostBridge.swift "$scratch/libKelvin.a" -o "$contents/MacOS/Token Monitor"

# Prefer the existing vendored helper. A fresh checkout needs no Node installation.
scanner=node_modules/@tokscale/cli-darwin-arm64/bin/tokscale
manifest=scripts/vendor/tokscale.json
read_manifest() { plutil -extract "$1" raw -o - "$manifest"; }
if [[ ! -f $scanner ]]; then
    scanner="$scratch/tokscale"
    curl -fsSL --retry 2 --proto '=https' --proto-redir '=https' \
        "https://github.com/$(read_manifest releaseRepo)/releases/download/$(read_manifest releaseTag)/$(read_manifest platforms.darwin-arm64.asset)" \
        -o "$scanner"
fi
expected=$(read_manifest platforms.darwin-arm64.sha256)
echo "$expected  $scanner" | shasum -a 256 -c - || die "The scanner does not match scripts/vendor/tokscale.json."
install -m 755 "$scanner" "$contents/Helpers/tokscale"
codesign --force --sign "$identity" --options runtime "$contents/Helpers/tokscale"

echo "Bundling fonts and artwork"
python3 - "$fonts" <<'PY'
from pathlib import Path
import sys
from fontTools.ttLib import TTFont

src = Path("src/electron/renderer/fonts")
for source, family in (("figtree", "Figtree"), ("bricolage-grotesque", "BricolageGrotesque")):
    with TTFont(src / (source + ".woff2"), recalcTimestamp=False) as font:
        font.flavor = None
        font.save(Path(sys.argv[1]) / (family + ".ttf"))
PY
cp src/electron/renderer/fonts/{figtree,bricolage-grotesque}-OFL.txt "$fonts/"
icons="$scratch/Kelvin.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
    sips -Z "$size" assets/icon.png --out "$icons/icon_${size}x${size}.png" >/dev/null
    sips -Z "$((size * 2))" assets/icon.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$contents/Resources/TokenMonitor.icns"

# The live desktop panel works with ad-hoc signing. WidgetKit needs an App Group.
sign_args=()
if [[ -n $team || -n $group || -n $profile || -n ${KELVIN_WIDGET_PROFILE:-} ]]; then
    [[ $identity != - && $team =~ ^[A-Z0-9]{10}$ ]] || die "Set KELVIN_SIGN_IDENTITY and KELVIN_TEAM_ID together for WidgetKit."
    group=${group:-$team.$id}
    ent="$scratch/host.entitlements"
    plutil -create xml1 "$ent"
    plutil -insert KelvinAppGroup -string "$group" "$info"
    plutil -insert 'com\.apple\.security\.application-groups' -array "$ent"
    plutil -insert 'com\.apple\.security\.application-groups.0' -string "$group" "$ent"
    if [[ -n $profile ]]; then
        security cms -D -i "$profile" -o "$scratch/profile.plist"
        app_id=$(plutil -extract 'Entitlements.com\.apple\.application-identifier' raw -o - "$scratch/profile.plist")
        [[ $app_id == "$team.$id" ]] || die "Host provisioning profile identifier mismatch."
        plutil -extract 'Entitlements.com\.apple\.security\.application-groups' json -o - "$scratch/profile.plist" |
            grep -Fq "\"$group\"" || die "Host profile is missing the requested App Group."
        plutil -insert 'com\.apple\.application-identifier' -string "$app_id" "$ent"
        plutil -insert 'com\.apple\.developer\.team-identifier' -string "$team" "$ent"
        cp "$profile" "$contents/embedded.provisionprofile"
    elif [[ $group != "$team."* ]]; then
        die "Use a team-prefixed App Group or supply KELVIN_HOST_PROFILE and KELVIN_WIDGET_PROFILE."
    fi
    sign_args=(--entitlements "$ent")
fi
if [[ -n $group || ${KELVIN_WIDGET_PREVIEW:-0} == 1 ]]; then
    KELVIN_SIGN_IDENTITY="$identity" KELVIN_APP_GROUP="$group" kelvin/widget/build.sh "$app"
fi

codesign --force --sign "$identity" --options runtime "${sign_args[@]}" "$app"
codesign --verify --deep --strict "$app"
if [[ -n $team ]]; then
    codesign -dv "$app" 2>&1 | grep -Fxq "TeamIdentifier=$team" || die "Signing identity does not match KELVIN_TEAM_ID."
fi
# Publish only after successful verification. Retain the previous build on failure.
if [[ -d $dest ]]; then mv "$dest" "$scratch/previous.app"; fi
if ! mv "$app" "$dest"; then
    if [[ -d $scratch/previous.app ]]; then mv "$scratch/previous.app" "$dest"; fi
    die "Could not move the finished app into dist."
fi
echo "Built $dest"
