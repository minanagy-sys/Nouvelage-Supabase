import { config } from '../config.js';

// JSON-RPC client for Odoo.
//
// Credentials come from the environment and nowhere else — a request body can
// never pick the database or the login. The uid and the "Website" utm.source
// id are cached for the life of the process, so a warm server spends one round
// trip per form submission instead of three.
//
// Every call is bounded by a timeout: Odoo being slow must not pin an Express
// worker until the client gives up.

const TIMEOUT_MS = 10_000;

let uid = null;
let websiteSourceId = null;

export function odooConfigured() {
  const { url, db, login, apiKey } = config.odoo;
  return Boolean(url && db && login && apiKey);
}

/** Drop the cached session so the next call re-authenticates. */
export function resetOdooSession() {
  uid = null;
  websiteSourceId = null;
}

async function rpc(service, method, args) {
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  try {
    const response = await fetch(`${config.odoo.url}/jsonrpc`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json' },
      body: JSON.stringify({ jsonrpc: '2.0', method: 'call', params: { service, method, args } }),
      signal: controller.signal,
    });

    if (!response.ok) throw new Error(`Odoo responded ${response.status}`);

    const payload = await response.json();
    if (payload.error) {
      throw new Error(payload.error.data?.message ?? payload.error.message ?? 'Odoo error');
    }
    return payload.result;
  } finally {
    clearTimeout(timer);
  }
}

/** Call a model method, authenticating first if the session is cold. */
export async function odooKw(model, method, args, kwargs = {}) {
  const { db, login, apiKey } = config.odoo;

  if (!uid) {
    uid = await rpc('common', 'authenticate', [db, login, apiKey, {}]);
    if (!uid) throw new Error('Odoo refused the login');
  }

  return rpc('object', 'execute_kw', [db, uid, apiKey, model, method, args, kwargs]);
}

/** The id of the "Website" utm.source, created on first use. */
export async function websiteSource() {
  if (websiteSourceId) return websiteSourceId;

  const found = await odooKw('utm.source', 'search', [[['name', '=', 'Website']]], { limit: 1 });
  websiteSourceId = found[0] ?? (await odooKw('utm.source', 'create', [{ name: 'Website' }]));
  return websiteSourceId;
}
