import { act, api, clear, h, notice, state, toast, views } from './lib';
import type { View } from './lib';
import './views';

declare global { interface Window { __PARAMS__?: { screen?: string; program?: string } } }

const root = document.getElementById('app')!;
let current = '';
let contentEl: HTMLElement;

function screenFromParams(): string {
  const wanted = window.__PARAMS__?.screen ?? '';
  return views.some((v) => v.id === wanted) ? wanted : 'overview';
}

async function selectProgram(id: string): Promise<void> {
  state.programId = id;
  state.programName = state.programs.find((p) => p.id === id)?.name ?? '';
  await show(current);
}

async function loadPrograms(): Promise<void> {
  try {
    state.programs = await api<{ id: string; name: string }[]>('listPrograms');
    const wanted = window.__PARAMS__?.program ?? '';
    const match = wanted && state.programs.find((p) => p.id.slice(0, 15) === wanted.slice(0, 15));
    if (match) { state.programId = match.id; state.programName = match.name; }
    else if (!state.programId && state.programs.length === 1) { state.programId = state.programs[0].id; state.programName = state.programs[0].name; }
  } catch (e) { toast((e as Error).message, 8000); }
}

function chrome(): void {
  clear(root);
  const groups: View['group'][] = ['Tour', 'Tools', 'Admin'];
  const nav = h('nav', { class: 'nav' }, h('h1', null, 'Study Tours'),
    groups.flatMap((g) => {
      const items = views.filter((v) => v.group === g && (g !== 'Admin' || state.isAdmin));
      return items.length ? [h('div', { class: 'group' }, g), ...items.map((v) => h('button', { id: `nav-${v.id}`, onClick: () => void show(v.id) }, v.title))] : [];
    }));
  const select = h('select', { onChange: (e: Event) => void selectProgram((e.target as HTMLSelectElement).value) },
    h('option', { value: '' }, state.programs.length ? 'Choose a study tour…' : 'No tours loaded'),
    state.programs.map((p) => h('option', { value: p.id, selected: p.id === state.programId }, p.name)));
  contentEl = h('div', { id: 'content' });
  root.appendChild(h('div', { class: 'layout' }, nav,
    h('div', { class: 'main' },
      h('div', { class: 'topbar' }, select, h('div', { class: 'spacer' }), h('span', { class: 'small muted' }, state.user)),
      contentEl)));
}

async function show(id: string): Promise<void> {
  const v = views.find((x) => x.id === id) ?? views.find((x) => x.id === 'overview')!;
  current = v.id;
  document.querySelectorAll('.nav button').forEach((b) => b.classList.toggle('active', b.id === `nav-${v.id}`));
  clear(contentEl);
  contentEl.appendChild(h('h1', null, v.title));
  if (v.needsProgram !== false) {
    if (state.configProblems.length) { contentEl.appendChild(notice('The organisation settings are incomplete. An administrator needs to finish them under Settings.', 'warn')); return; }
    if (!state.salesforceConnected) { contentEl.appendChild(notice('Connect Salesforce first (Settings).', 'warn')); return; }
    if (!state.programId) { contentEl.appendChild(notice('Choose a study tour above.')); return; }
  }
  const body = h('div');
  contentEl.appendChild(body);
  try { await v.render(body); } catch (e) { body.appendChild(notice((e as Error).message, 'err')); }
}

/** Anyone with a Google account can open the page; they get nothing but this until Salesforce confirms them. */
function signInScreen(): void {
  clear(root);
  const connect = h('button', { class: 'primary' }, 'Sign in with Salesforce') as HTMLButtonElement;
  connect.addEventListener('click', () => void act(connect, () => api<{ url: string }>('salesforceConnectUrl'), (r) => { window.open(r.url, '_top'); }));
  root.appendChild(h('div', { class: 'main' }, h('div', { class: 'card' },
    h('h1', null, 'European Fulbright Study Tours'),
    h('p', null, `You are signed in with Google as ${state.user || 'an unknown account'}. Only people who are active users in Salesforce with this same email address can use the app.`),
    h('div', { class: 'row' }, connect))));
}

async function start(): Promise<void> {
  try {
    const s = await api<any>('getState');
    state.user = s.user; state.isAdmin = s.isAdmin; state.configProblems = s.configProblems;
    state.salesforceConnected = s.salesforce.connected && s.authorized; state.aiConfigured = s.ai.configured; state.aiName = s.ai.name;
    if (!s.authorized && !s.isAdmin) { signInScreen(); return; }
    if (state.salesforceConnected && !state.configProblems.length) await loadPrograms();
    chrome();
    await show(state.configProblems.length || !state.salesforceConnected ? 'settings' : screenFromParams());
  } catch (e) {
    clear(root);
    root.appendChild(h('div', { class: 'main' }, notice((e as Error).message, 'err')));
  }
}

// Apps Script shows this page inside a sandbox iframe, where "load" may already have fired: start right away.
function boot(): void {
  (window as unknown as { __appStarted: boolean }).__appStarted = true;
  // The "Loading…" paragraph that index.html starts with. Once the app has drawn anything, it is gone and these
  // messages must never replace the app again.
  const loadingEl = root.firstElementChild;
  const loading = (): boolean => !!loadingEl && loadingEl.parentElement === root;
  const fail = (text: string): void => { if (loading()) { clear(root); root.appendChild(h('div', { class: 'main' }, notice(text, 'err'))); } };
  window.addEventListener('error', (e) => fail(`The page could not start: ${e.message}`));
  window.addEventListener('unhandledrejection', (e) => fail(`The page could not start: ${(e.reason as Error)?.message ?? e.reason}`));
  const timer = setTimeout(() => fail('The server did not answer within 30 seconds. Reload the page; if this repeats, an administrator can look at the failed runs under Executions in the Apps Script editor.'), 30000);
  void start().finally(() => clearTimeout(timer));
}
if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', boot); else boot();
