import { api, clear, h, notice, state, toast, views } from './lib';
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

async function start(): Promise<void> {
  try {
    const s = await api<any>('getState');
    state.user = s.user; state.isAdmin = s.isAdmin; state.configProblems = s.configProblems;
    state.salesforceConnected = s.salesforce.connected; state.aiConfigured = s.ai.configured; state.aiName = s.ai.name;
    if (state.salesforceConnected && !state.configProblems.length) await loadPrograms();
    chrome();
    await show(state.configProblems.length || !state.salesforceConnected ? 'settings' : screenFromParams());
  } catch (e) {
    clear(root);
    root.appendChild(h('div', { class: 'main' }, notice((e as Error).message, 'err')));
  }
}

window.addEventListener('load', () => void start());
