#!/opt/homebrew/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export MACOSX_DEPLOYMENT_TARGET=14.0
blood=${BLOOD:-$(command -v blood || true)}
[[ -n "$blood" ]] || blood="$PWD/tmp/blood-tool/blood"
if [[ "$blood" != /* ]]; then blood=$(command -v "$blood"); fi
if [[ "$blood" != /* ]]; then blood="$PWD/$blood"; fi
export BLOOD="$blood"
(
    cd kelvin/core
    "$BLOOD" check
    "$BLOOD" lint
    "$BLOOD" test
    "$BLOOD" build kelvin --emit staticlib --emit-header "$work/Kelvin.h" -o "$work/libKelvin.a"
)
sources=(kelvin/{daemon,limits,collector}/*.swift kelvin/widget/HostBridge.swift)
compile=(swiftc -swift-version 5 -D KELVIN_TEST -import-objc-header "$work/Kelvin.h"
    "${sources[@]}" "$work/libKelvin.a")
"${compile[@]}" -parse-as-library kelvin/mac/*.swift -o "$work/daemon"
python3 kelvin/daemon/tests/e2e.py "$work/daemon"
for dir in kelvin/tests kelvin/widget/tests; do
    "${compile[@]}" kelvin/mac/{Model,Format}.swift "$dir/main.swift" -o "$work/check"
    "$work/check"
done
python3 kelvin/daemon/tests/test-hub.py
kelvin/collector/tests/run.sh "$@"
kelvin/limits/tests/run.sh
swiftc -swift-version 5 kelvin/limits/*.swift kelvin/limits/tests/additional/main.swift -o "$work/apis"
"$work/apis"
swiftc -swift-version 5 kelvin/limits/ClaudeCLI.swift kelvin/limits/tests/cli/main.swift -o "$work/cli"
"$work/cli"
echo "Kelvin checks passed."
