import { createGasPlatform } from '../gasPlatform';
import { AppError, HttpError } from '../platform';
import { createCtx } from './registry';
import { checkAccess, verifySalesforceUser } from './access';
import { handlers } from './handlers';
import { SalesforceClient } from '../services/salesforce';
import { loadConfig, loadMapping } from '../core/config';
import { scanInboxTrigger, installInboxTrigger, removeInboxTrigger } from './triggers';

/**
 * Apps Script entry points. The page itself is one HTML file; all server work goes through `callApi(name, json)`,
 * which looks the name up in `handlers` (never anything else) and answers with JSON text.
 */

const page = (title: string, bodyHtml: string) =>
  HtmlService.createHtmlOutput(`<!DOCTYPE html><html><head><base target="_top"><meta charset="utf-8"><title>${title}</title>
<style>body{font:16px/1.5 system-ui,sans-serif;max-width:34rem;margin:4rem auto;padding:0 1rem;color:#1b2430}a{color:#1f5fa8}</style></head><body>${bodyHtml}</body></html>`).setTitle(title);

const escapeHtml = (s: string) => s.replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c] as string));

function doGet(e: GoogleAppsScript.Events.DoGet): GoogleAppsScript.HTML.HtmlOutput {
  const platform = createGasPlatform();
  const params = e?.parameter ?? {};
  const home = platform.webAppUrl();

  // Return trip of the Salesforce sign-in: ?code=…&state=…  (or ?error=…)
  if (params.error) {
    return page('Salesforce sign-in', `<h2>Salesforce sign-in failed</h2><p>${escapeHtml(params.error_description || params.error)}</p><p><a href="${home}">Back to the app</a></p>`);
  }
  if (params.code && params.state) {
    try {
      const sf = new SalesforceClient(platform, loadConfig(platform), loadMapping(platform));
      sf.completeAuth(params.code, params.state);
      verifySalesforceUser(platform, sf);
      return page('Salesforce connected', `<h2>Salesforce is connected</h2><p>You can close this tab or <a href="${home}">go back to the app</a>.</p>`);
    } catch (err) {
      const msg = err instanceof AppError || err instanceof HttpError ? err.message : 'Unexpected error.';
      return page('Salesforce sign-in', `<h2>Salesforce sign-in failed</h2><p>${escapeHtml(msg)}</p><p><a href="${home}">Back to the app</a></p>`);
    }
  }

  // The page; ?screen=phase4&program=<id> opens a screen and program (same names as the desktop app's links).
  const safeParams = JSON.stringify({ screen: params.screen ?? '', program: params.program ?? '' }).replace(/</g, '\\u003c');
  return HtmlService.createHtmlOutputFromFile('index')
    .append(`<script>window.__PARAMS__=${safeParams};</script>`)
    .setTitle('European Fulbright Study Tours')
    .addMetaTag('viewport', 'width=device-width, initial-scale=1')
    .setXFrameOptionsMode(HtmlService.XFrameOptionsMode.ALLOWALL);
}

/** Called from the page with google.script.run. Always answers with a JSON string: {ok, data} or {ok:false, error}. */
function callApi(name: string, argsJson: string): string {
  const platform = createGasPlatform();
  try {
    if (!Object.prototype.hasOwnProperty.call(handlers, name)) return JSON.stringify({ ok: false, error: 'Unknown request.' });
    const args = argsJson ? JSON.parse(argsJson) : {};
    const ctx = createCtx(platform);
    checkAccess(ctx, name);
    const data = handlers[name](ctx, args);
    return JSON.stringify({ ok: true, data: data === undefined ? null : data });
  } catch (err) {
    if (err instanceof AppError || err instanceof HttpError) return JSON.stringify({ ok: false, error: err.message });
    // Unexpected: log what failed, not the data it was working on.
    platform.log(`callApi ${name} failed: ${err instanceof Error ? err.name : 'error'}`);
    return JSON.stringify({ ok: false, error: `Unexpected error in "${name}". Try again; if it keeps happening, tell the administrators.` });
  }
}

/**
 * Run once from the Apps Script editor (by a script editor, not from the page): makes the person running it the
 * first administrator. Further administrators are listed in the Script Property "admins".
 */
function installFirstAdmin(): void {
  const platform = createGasPlatform();
  if (platform.scriptProps.get('admins')) { console.log('admins is already set.'); return; }
  platform.scriptProps.set('admins', platform.userEmail());
  console.log('Administrator set.');
}

// The build (build.mjs) adds top-level `function doGet(e)` etc. that forward to this object: Apps Script only finds
// entry points that are declared as top-level functions, not ones assigned to globalThis.
Object.assign(globalThis, { __app: { doGet, callApi, installFirstAdmin, scanInboxTrigger, installInboxTrigger, removeInboxTrigger } });
