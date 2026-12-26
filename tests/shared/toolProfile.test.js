'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const profile = require('../../src/shared/toolProfile');
const { clientsCsvForSetting, parseLimitProviders } = require('../../src/shared/collectionProfile');
const { desktopSettings } = require('../fixtures/desktopSettings');
const { rendererSettings } = require('../fixtures/rendererSettings');

test('desktop and agent accept the same ten harnesses, including explicit exceptions', () => {
  const expected = 'claude,codex,opencode,hermes,antigravity,kimi,copilot,pi,zcode,dsh';
  assert.equal(desktopSettings().clients, expected);
  assert.equal(clientsCsvForSetting(), expected);
  assert.equal(profile.KNOWN_CLIENT_LIST.map(row => row.id).join(','), expected);
  assert.equal(clientsCsvForSetting(' Cursor , KIMI, dsh,zcode,kimi,omp,synthetic'), 'kimi,dsh,zcode');
  assert.equal(clientsCsvForSetting(''), '');
  assert.equal(desktopSettings({ TOKEN_MONITOR_CLIENTS: 'cursor,pi' }).clients, 'pi');
});

test('limits include benchmark APIs independently of installed local scanners', () => {
  assert.deepEqual(parseLimitProviders('cursor,zai,deepseek,kimi,openrouter,mimo,gemini,zed'),
    ['zai', 'deepseek', 'kimi', 'openrouter', 'mimo', 'gemini']);
  assert.equal(clientsCsvForSetting('openrouter,mimo,gemini'), '');
  assert.deepEqual(parseLimitProviders(''), []);
  const settings = rendererSettings(desktopSettings());
  assert.deepEqual(settings.limitConnectionSources.map(row => row.id), profile.LIMIT_PROVIDER_IDS);
  assert.ok(settings.limitAccountForms.every(form => profile.supportsProvider(form.id)));
});

test('runtime rejects unsupported sources in legacy settings and retains plugin quotas', () => {
  const { usageConfigFromSettings, limitsConfigFromSettings } = require('../../src/electron/runtimeConfig');
  const settings = { clients: 'cursor,claude,zcode', limitProviders: 'cursor,plugin:demo:quota,claude,zai' };
  assert.equal(usageConfigFromSettings(settings, {}).clients, 'claude,zcode');
  assert.equal(limitsConfigFromSettings(settings, { env: {} }).limitProviders, 'plugin:demo:quota,claude,zai');
});
