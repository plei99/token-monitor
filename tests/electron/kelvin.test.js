'use strict';
const assert = require('node:assert/strict');
const test = require('node:test');
const fs = require('node:fs');
const path = require('node:path');
const { themePalette } = require('../../src/electron/renderer/themePresets');
const fonts = require('../../src/shared/fontSettings');

function luminance(hex) {
  const linear = hex.slice(1).match(/../g).map(pair => parseInt(pair, 16) / 255)
    .map(v => v <= .04045 ? v / 12.92 : ((v + .055) / 1.055) ** 2.4);
  return .2126 * linear[0] + .7152 * linear[1] + .0722 * linear[2];
}

test('history pace and readings have distinct strokes and contrast in both system palettes', () => {
  const css = fs.readFileSync(path.join(__dirname, '../../src/electron/renderer/limits/history.css'), 'utf8');
  const [, light, dark] = css.match(/--pace: light-dark\((#\w+), (#\w+)\)/);
  const guide = css.match(/\.quota-history-trend \.quota-history-guide \{([^}]+)\}/)[1];
  assert.match(guide, /stroke: var\(--pace\)/);
  assert.match(guide, /stroke-dasharray:/);
  assert.ok(parseFloat(guide.match(/stroke-width: ([\d.]+)/)[1]) >= 2);
  assert.doesNotMatch(guide, /opacity/);
  for (const [palette, pace] of [['macGlassLightColors', light], ['macGlassDarkColors', dark]]) {
    const { accent, bg } = themePalette({}, palette);
    assert.notEqual(accent, pace);
    for (const ink of [pace, accent]) {
      const [low, high] = [luminance(ink), luminance(bg)].sort((a, b) => a - b);
      assert.ok((high + .05) / (low + .05) >= 4.5, palette + ' ' + ink);
    }
  }
});

test('existing default display settings migrate while explicit monospace remains available', () => {
  const legacy = '-apple-system, BlinkMacSystemFont, "SF Pro Display", "Segoe UI", sans-serif';
  const resolved = fonts.resolveEffectiveFontSettings({ interfaceFontFamily: '', displayFontFamily: legacy });
  assert.match(resolved.interfaceFont, /^Figtree/);
  assert.match(resolved.displayFont, /Bricolage Grotesque/);
  assert.match(fonts.resolveEffectiveFontSettings({ interfaceFontFamily: 'monospace' }).interfaceFont, /monospace/);
});
