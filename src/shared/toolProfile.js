// @ts-check
'use strict';

// The desktop and headless agent share a collection boundary. Keep the Hub's
// wire catalogs intact so older devices and imported usage remain readable.
(function expose(root, factory) {
  if (typeof module === 'object' && module.exports) {
    module.exports = factory(require('./clientCatalog'), require('./limits/providers'));
  } else if (root) {
    root.TokenMonitorToolProfile = factory(root.TokenMonitorClientCatalog, root.TokenMonitorLimitProviders);
  }
})(typeof window === 'undefined' ? null : /** @type {any} */ (window),
/**
 * @param {{KNOWN_CLIENT_LIST: readonly {id:string, label:string}[]}} clients
 * @param {{limitProviderForClient: (id:string) => string|null, LIMIT_PROVIDER_LABELS: Readonly<Record<string,string>>, LIMIT_PROVIDER_CATALOG: readonly {id:string, label:string}[]}} limits
 */
function createToolProfile(clients, limits) {
  const tools = new Set([
    'claude', 'codex', 'opencode', 'hermes', 'antigravity',
    'kimi', 'copilot', 'pi', 'zcode', 'dsh'
  ]);
  const providers = new Set([...tools].map(id => limits.limitProviderForClient(id)));
  // Benchmark API sources aren't local CLI installations.
  for (const id of ['gemini', 'mimo', 'openrouter']) providers.add(id);
  const KNOWN_CLIENT_LIST = clients.KNOWN_CLIENT_LIST.filter(({ id }) => tools.has(id));
  const CLIENT_IDS = KNOWN_CLIENT_LIST.map(({ id }) => id);
  const LIMIT_PROVIDER_CATALOG = limits.LIMIT_PROVIDER_CATALOG.filter(({ id }) => providers.has(id));
  const LIMIT_PROVIDER_IDS = LIMIT_PROVIDER_CATALOG.map(({ id }) => id);
  const serviceIds = new Set(['claude', 'openai', 'opencode', 'kimi', 'github', 'deepseek']);
  return {
    KNOWN_CLIENT_LIST, CLIENT_IDS, DEFAULT_CLIENT_IDS: CLIENT_IDS,
    LIMIT_PROVIDER_CATALOG, LIMIT_PROVIDER_IDS,
    // Older Hub rows still need the original names when displayed.
    LIMIT_PROVIDER_LABELS: limits.LIMIT_PROVIDER_LABELS,
    supportsClient: /** @param {string} id */ id => tools.has(id),
    supportsService: /** @param {{id:string}} service */ ({ id }) => serviceIds.has(id),
    supportsProvider: /** @param {string} id */ id => providers.has(id)
  };
});
