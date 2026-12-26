#!/opt/homebrew/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../../.."
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
scanner=${1:-node_modules/@tokscale/cli-darwin-arm64/bin/tokscale}
blood=${BLOOD:-$(command -v blood || true)}
[[ -n "$blood" ]] || blood="$PWD/tmp/blood-tool/blood"
[[ "$blood" == /* ]] || blood=$(command -v "$blood")
[[ "$blood" == /* ]] || blood="$PWD/$blood"
cp kelvin/core/{package,scanner}.blood "$work/"
(
    cd "$work"
    "$blood" test
    "$blood" build kelvin --emit staticlib --release --emit-header "$work/Scan.h" -o "$work/Scan.a"
)
swiftc -swift-version 5 -import-objc-header "$work/Scan.h" kelvin/collector/*.swift \
    kelvin/collector/tests/main.swift "$work/Scan.a" -o "$work/scan"
"$work/scan" "$scanner" "$work/device.json"

# Validate the native payload against the original Hub merger, entirely in memory.
node - "$work/device.json" <<'JS'
const assert = require('node:assert/strict')
const { normalizeDeviceRecord, mergeDeviceRecord } = require('./src/shared/usage')
const incoming = require(process.argv[2])
const previous = {
  ...incoming,
  trackedClients: ['claude', 'codex'],
  limits: { providers: [{ provider: 'claude', status: 'ok', windows: [{ kind: 'session', remainingPercent: 40 }] }] },
  history: { dailyTotals: [{ date: '2026-03-01', totalTokens: 30 }] }
}
for (const period of ['today', 'month', 'allTime']) {
  previous[period] = {
    totalTokens: 25, costUsd: 2.5, clients: { claude: 5, codex: 20 }, clientCosts: { claude: 0.5, codex: 2 },
    models: { x: 20, y: 5 }, clientModels: { claude: { y: 5 }, codex: { x: 20 } }
  }
}
const old = normalizeDeviceRecord(previous)
const merged = mergeDeviceRecord(previous, incoming)
assert.deepEqual(merged.limits, old.limits)
assert.deepEqual(merged.history, old.history)
for (const period of ['today', 'month', 'allTime']) {
  const p = merged.periods[period]
  assert.equal(p.totalTokens, 56)
  assert.equal(p.clients.claude, 36)
  assert.equal(p.clients.codex, 20)
  assert.equal(p.models.x, 20)
  assert.equal(p.models['claude-sonnet-4-5'], 36)
  assert.equal(p.costUsd, 2 + incoming[period].costUsd)
}
console.log('Hub merge passed (disabled client, limits, history, usage and cost)')
JS
