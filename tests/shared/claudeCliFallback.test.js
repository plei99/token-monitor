'use strict';

const assert = require('node:assert/strict');
const test = require('node:test');
const { fetchClaudeLimits, refreshClaudeCredentials } = require('../../src/shared/providers/claude/limits');

const quota = { five_hour: { utilization: 10 }, seven_day: { utilization: 20 } };
const profile = { account: { uuid: 'account', email: 'owner@example.com' }, organization: { uuid: 'org' } };
const response = (body) => ({ ok: true, json: async () => body });

function depsWithCliCounter(platform = 'darwin') {
  const calls = { auth: 0, usage: 0, status: 0, spawn: 0 };
  return {
    calls,
    deps: {
      platform,
      env: { CLAUDE_CODE_OAUTH_TOKEN: 'test-token' },
      isClaudeCliAuthenticated: async () => { calls.auth++; return true; },
      runClaudeUsageCli: async () => { calls.usage++; return 'Current session\n90% left\nCurrent week\n80% left'; },
      touchClaudeAuthPath: async () => { calls.status++; },
      spawn: () => { calls.spawn++; throw new Error('Unexpected subprocess'); }
    }
  };
}

for (const platform of ['darwin', 'win32', 'linux']) {
  test(`disabled Claude CLI fallback preserves OAuth failures without CLI calls on ${platform}`, async () => {
    for (const failure of [429, 503, 'timeout']) {
      const { calls, deps } = depsWithCliCounter(platform);
      deps.fetchTimeoutMs = 1;
      deps.fetch = async (_url, { signal }) => {
        if (failure === 'timeout') {
          return new Promise((_resolve, reject) => {
            signal.addEventListener('abort', () => reject(signal.reason), { once: true });
          });
        }
        return { ok: false, status: failure };
      };
      await assert.rejects(fetchClaudeLimits({ claudeCliFallbackEnabled: false }, deps), (error) => {
        assert.equal(error.status, failure === 429 ? 'sourceRateLimited' : 'unavailable');
        if (failure === 'timeout') assert.equal(error.code, 'REQUEST_TIMEOUT');
        return true;
      });
      assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
    }
  });
}

test('disabled Claude CLI fallback does not probe auth when credentials are missing', async () => {
  const { calls, deps } = depsWithCliCounter();
  Object.assign(deps, {
    env: {}, readMacKeychain: false,
    stat: async () => { throw Object.assign(new Error('missing'), { code: 'ENOENT' }); }
  });
  await assert.rejects(fetchClaudeLimits({ claudeCliFallbackEnabled: false }, deps), { status: 'notConfigured' });
  assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
});

for (const failedEndpoint of ['usage', 'profile']) {
  test(`disabled Claude CLI fallback skips delegated macOS refresh after ${failedEndpoint} auth failure`, async () => {
    const { calls, deps } = depsWithCliCounter();
    deps.fetch = async (url) => url.includes(`/api/oauth/${failedEndpoint}`)
      ? { ok: false, status: 401 } : response(quota);
    await assert.rejects(fetchClaudeLimits({ claudeCliFallbackEnabled: false }, deps));
    assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
  });
}

test('disabled Claude CLI fallback still returns successful OAuth quota', async () => {
  const { calls, deps } = depsWithCliCounter();
  deps.fetch = async (url) => response(url.includes('/profile') ? profile : quota);
  const result = await fetchClaudeLimits({ claudeCliFallbackEnabled: false }, deps);
  assert.equal(result.source, 'oauth');
  assert.equal(result.windows[0].usedPercent, 10);
  assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
});

test('disabled Claude CLI fallback still returns Web quota', async () => {
  const { calls, deps } = depsWithCliCounter();
  deps.claudeWebFetch = async (url) => response(url.includes('/organizations/') ? quota
    : url.endsWith('/organizations') ? [{ uuid: 'org', capabilities: ['chat'] }] : profile.account);
  const result = await fetchClaudeLimits({
    claudeCliFallbackEnabled: false, claudeWebCookie: 'sk-ant-test', claudePrepaidBalanceEnabled: false
  }, deps);
  assert.equal(result.source, 'web');
  assert.equal(result.windows[0].usedPercent, 10);
  assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
});

test('Claude CLI fallback remains enabled by default and when explicitly enabled', async () => {
  for (const options of [{}, { claudeCliFallbackEnabled: true }]) {
    const { calls, deps } = depsWithCliCounter();
    deps.fetch = async () => ({ ok: false, status: 503 });
    const result = await fetchClaudeLimits(options, deps);
    assert.equal(result.source, 'cli');
    assert.equal(calls.auth, 1);
    assert.equal(calls.usage, 1);
  }
});


test('disabled Claude CLI fallback retains direct OAuth refresh on non-macOS platforms', async () => {
  for (const platform of ['linux', 'win32']) {
    const { calls, deps } = depsWithCliCounter(platform);
    deps.fetch = async (url, options) => {
      assert.equal(url, 'https://console.anthropic.com/v1/oauth/token');
      assert.equal(new URLSearchParams(options.body).get('refresh_token'), 'test-refresh');
      return response({ access_token: 'renewed-token', refresh_token: 'renewed-refresh', expires_in: 3600 });
    };
    const result = await refreshClaudeCredentials(
      { accessToken: 'old-token', refreshToken: 'test-refresh' }, deps, { claudeCliFallbackEnabled: false }
    );
    assert.equal(result.accessToken, 'renewed-token');
    assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
  }
});

test('Claude delegated refresh remains enabled by default', async () => {
  const { calls, deps } = depsWithCliCounter();
  deps.env = { CLAUDE_CODE_OAUTH_TOKEN: 'renewed-token' };
  const result = await refreshClaudeCredentials({ accessToken: 'old-token' }, deps);
  assert.equal(result.accessToken, 'renewed-token');
  assert.equal(calls.status, 1);
});

test('disabled macOS CLI fallback rereads externally refreshed credentials after 401', async () => {
  const { calls, deps } = depsWithCliCounter();
  let reads = 0;
  let requests = 0;
  Object.assign(deps, {
    env: {}, stat: async () => ({ mtimeMs: 1 }),
    readFile: async () => JSON.stringify({ claudeAiOauth: { accessToken: ++reads === 1 ? 'old-token' : 'fresh-token' } }),
    fetch: async (url, options) => {
      requests++;
      if (options.headers.authorization === 'Bearer old-token') return { ok: false, status: 401 };
      assert.equal(options.headers.authorization, 'Bearer fresh-token');
      return response(url.includes('/profile') ? profile : quota);
    }
  });
  const result = await fetchClaudeLimits({ claudeCliFallbackEnabled: false }, deps);
  assert.equal(result.source, 'oauth');
  assert.equal(requests, 3);
  assert.equal(reads, 2);
  assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
});

test('disabled macOS CLI refresh reports unavailable when credentials have not changed', async () => {
  const { calls, deps } = depsWithCliCounter();
  await assert.rejects(refreshClaudeCredentials({ accessToken: deps.env.CLAUDE_CODE_OAUTH_TOKEN }, deps,
    { claudeCliFallbackEnabled: false }), { status: 'unavailable' });
  assert.deepEqual(calls, { auth: 0, usage: 0, status: 0, spawn: 0 });
});

const cliLogin = { loggedIn: true, authMethod: 'claude.ai', orgId: 'org', email: 'Owner@example.com', subscriptionType: 'max' };
const localProfile = { organizationUuid: 'org', accountUuid: 'account', emailAddress: 'owner@example.com' };
function cliFixture(login = cliLogin, account = localProfile) {
  const calls = [];
  const deps = {
    platform: 'darwin',
    env: { HOME: require('node:os').homedir() },
    readMacKeychain: false,
    stat: async () => { throw Object.assign(new Error('missing'), { code: 'ENOENT' }); },
    runClaudeAuthStatus: async () => { calls.push('status'); return JSON.stringify(login); },
    runClaudeUsageCli: async () => { calls.push('usage'); return 'Current session\n90% left\nCurrent week\n80% left'; },
    readFile: async file => {
      calls.push(file);
      if (!account) throw new Error('no profile');
      return JSON.stringify({ oauthAccount: account });
    }
  };
  return { calls, deps };
}

test('a verified CLI fallback and OAuth share a portable account key across devices', async () => {
  const { fetchClaudeAccountsLimits, mapClaudeCliUsageToProvider } = require('../../src/shared/providers/claude/limits');
  const { aggregateLimits } = require('../../src/shared/limits/core');
  const { calls, deps } = cliFixture();
  const old = mapClaudeCliUsageToProvider('Current session\n90% left');
  const rows = await fetchClaudeAccountsLimits({ previousLimits: { providers: [old] } }, deps);
  const cli = rows.find(row => row.source === 'cli');
  assert.ok(rows.some(row => row.accountKey === old.accountKey && row.removed));
  assert.deepEqual(calls, ['status', 'usage', require('node:path').join(deps.env.HOME, '.claude.json')]);
  const oauth = await fetchClaudeLimits({}, {
    env: { CLAUDE_CODE_OAUTH_TOKEN: 'test-token' },
    fetch: async url => response(url.includes('/profile') ? profile : quota)
  });
  assert.equal(cli.accountKey, oauth.accountKey);
  assert.equal(cli.accountLabel, 'Max');
  const devices = [cli, oauth].map((row, i) => ({ deviceId: String(i), limits: { providers: [row] } }));
  assert.equal(aggregateLimits(devices).providers.length, 1);
  const other = await fetchClaudeLimits({}, cliFixture({ ...cliLogin, orgId: 'team' }, { ...localProfile, organizationUuid: 'team' }).deps);
  devices.push({ deviceId: 'third', limits: { providers: [other] } });
  assert.equal(aggregateLimits(devices).providers.length, 2, 'identical percentages on another team stay separate');
});

test('mismatched, missing and inactive profiles never bind an anonymous CLI reading', async () => {
  const { mapClaudeCliUsageToProvider } = require('../../src/shared/providers/claude/limits');
  const anonymous = mapClaudeCliUsageToProvider('Current session\n90% left');
  for (const [auth, local] of [
    [cliLogin, null],
    [cliLogin, { ...localProfile, accountUuid: '' }],
    [cliLogin, { ...localProfile, organizationUuid: 'team' }],
    [cliLogin, { ...localProfile, emailAddress: 'different@example.com' }],
    [{ ...cliLogin, authMethod: 'apiKey' }, localProfile],
    [{ ...cliLogin, configDirectory: '/unexpected-profile' }, localProfile]
  ]) {
    const cli = await fetchClaudeLimits({}, cliFixture(auth, local).deps);
    assert.equal(cli.accountKey, anonymous.accountKey);
    assert.equal(cli.accountEmail, '');
  }
});

test('a configured Claude directory scopes the local profile lookup', async () => {
  const { calls, deps } = cliFixture();
  deps.env.CLAUDE_CONFIG_DIR = require('node:path').join(deps.env.HOME, '.claude-work');
  await fetchClaudeLimits({}, deps);
  assert.equal(calls.at(-1), require('node:path').join(deps.env.CLAUDE_CONFIG_DIR, '.claude.json'));
});

test('an OAuth profile cached for a different organization cannot label the CLI reading', async () => {
  const { deps } = cliFixture({ ...cliLogin, orgId: 'another-team' });
  deps.env.CLAUDE_CODE_OAUTH_TOKEN = 'test-cache-key';
  deps.providerRuntimeState = new Map();
  deps.fetch = async url => response(url.includes('/profile') ? profile : quota);
  const first = await fetchClaudeLimits({}, deps);
  deps.fetch = async () => ({ ok: false, status: 503 });
  const cli = await fetchClaudeLimits({}, deps);
  assert.equal(first.source, 'oauth');
  assert.equal(cli.source, 'cli');
  assert.notEqual(cli.accountKey, first.accountKey);
  assert.equal(cli.accountEmail, '');
});
