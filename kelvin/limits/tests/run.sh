#!/opt/homebrew/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
swiftc -swift-version 5 LiveLimits.swift ClaudeCLI.swift tests/main.swift -o "$work/limits-test"
"$work/limits-test" "$@"
