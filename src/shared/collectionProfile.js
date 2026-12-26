// @ts-check
'use strict';

const profile = require('./toolProfile');
const tracking = require('./clientTracking');
const DEFAULT_CLIENTS = profile.CLIENT_IDS.join(',');

/** @param {unknown} [value] */
function clientsCsvForSetting(value, fallback = DEFAULT_CLIENTS) {
  return tracking.clientsCsvForSetting(value, fallback).split(',').filter(profile.supportsClient).join(',');
}

/** @param {unknown} [value] */
function parseLimitProviders(value) {
  const { parseLimitProviders: parse } = require('./limits/collector');
  return parse(value).filter(profile.supportsProvider);
}

module.exports = { DEFAULT_CLIENTS, KNOWN_CLIENTS: DEFAULT_CLIENTS, clientsCsvForSetting, parseLimitProviders };
