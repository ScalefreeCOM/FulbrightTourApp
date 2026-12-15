/**
 * Tiny UI toolkit for the page: DOM builder, server calls, shared state, view registry.
 * Rules: text always goes through textContent (never innerHTML), and member data is only ever held in memory.
 */

export type Child = Node | string | number | null | undefined | false | Child[];
type Attrs = Record<string, any> | null | undefined;

export function h<K extends keyof HTMLElementTagNameMap>(tag: K, attrs?: Attrs, ...children: Child[]): HTMLElementTagNameMap[K] {
  const el = document.createElement(tag);
  for (const [k, v] of Object.entries(attrs ?? {})) {
    if (v === undefined || v === null || v === false) continue;
    if (k === 'class') el.className = v;
    else if (k.startsWith('on') && typeof v === 'function') el.addEventListener(k.slice(2).toLowerCase(), v);
    else if (k === 'value') (el as any).value = v;
    else if (k === 'checked' || k === 'disabled' || k === 'selected') (el as any)[k] = !!v;
    else el.setAttribute(k, v === true ? '' : String(v));
  }
  append(el, children);
  return el;
}

function append(el: Node, children: Child[]): void {
  for (const c of children) {
    if (c === null || c === undefined || c === false) continue;
    if (Array.isArray(c)) append(el, c);
    else el.appendChild(c instanceof Node ? c : document.createTextNode(String(c)));
  }
}

export function clear(el: Element): void { while (el.firstChild) el.removeChild(el.firstChild); }

// MARK: Server calls

declare const google: { script: { run: any } } | undefined;

let pending = 0;
function setBusy(on: boolean): void {
  pending += on ? 1 : -1;
  const existing = document.getElementById('busy');
  if (pending > 0 && !existing) document.body.appendChild(h('div', { id: 'busy', class: 'busy' }));
  if (pending <= 0 && existing) existing.remove();
}

/** Calls `handlers[name]` on the server. Rejects with the server's readable message. */
export function api<T = any>(name: string, args: Record<string, unknown> = {}): Promise<T> {
  return new Promise<T>((resolve, reject) => {
    if (typeof google === 'undefined') { reject(new Error('Not running inside Google Apps Script.')); return; }
    setBusy(true);
    google.script.run
      .withSuccessHandler((text: string) => {
        setBusy(false);
        try {
          const r = JSON.parse(text);
          if (r.ok) resolve(r.data as T); else reject(new Error(r.error || 'Request failed.'));
        } catch { reject(new Error('The server sent an unreadable answer.')); }
      })
      .withFailureHandler((e: { message?: string }) => { setBusy(false); reject(new Error(e?.message || 'The server could not be reached.')); })
      .callApi(name, JSON.stringify(args));
  });
}

// MARK: Feedback to the user

export function toast(text: string, ms = 4000): void {
  const t = h('div', { class: 'toast' }, text);
  document.body.appendChild(t);
  setTimeout(() => t.remove(), ms);
}

export function notice(text: string, kind: '' | 'warn' | 'err' = ''): HTMLElement {
  return h('div', { class: `notice ${kind}`.trim() }, text);
}

/** Runs a server action from a button: disables it meanwhile, shows the result or the error as a toast. */
export async function act<T>(button: HTMLButtonElement | null, work: () => Promise<T>, done?: (r: T) => string | void): Promise<T | undefined> {
  if (button) button.disabled = true;
  try {
    const r = await work();
    const msg = done?.(r);
    if (msg) toast(msg);
    return r;
  } catch (e) {
    toast((e as Error).message, 8000);
    return undefined;
  } finally {
    if (button) button.disabled = false;
  }
}

// MARK: Shared state

export interface AppState {
  user: string;
  isAdmin: boolean;
  salesforceConnected: boolean;
  configProblems: string[];
  aiConfigured: boolean;
  aiName: string;
  /** Selected program (Campaign). */
  programId: string;
  programName: string;
  programs: { id: string; name: string }[];
}

export const state: AppState = {
  user: '', isAdmin: false, salesforceConnected: false, configProblems: [], aiConfigured: false, aiName: '',
  programId: '', programName: '', programs: [],
};

export function requireProgram(): string | null { return state.programId || null; }

// MARK: Views

export interface View {
  id: string;
  title: string;
  /** Sidebar group. */
  group: 'Tour' | 'Tools' | 'Admin';
  /** Needs a connected Salesforce and a selected program (default true). */
  needsProgram?: boolean;
  render(root: HTMLElement): void | Promise<void>;
}

export const views: View[] = [];
export function registerView(v: View): void { views.push(v); }

/** Link that opens the matching screen and program in the desktop app (URL scheme registered by the desktop app). */
export function desktopLink(screen: string): string {
  const q = [`screen=${encodeURIComponent(screen)}`];
  if (state.programId) q.push(`program=${encodeURIComponent(state.programId)}`);
  return `fulbright-tours://open?${q.join('&')}`;
}

/** "Do this step in the desktop app" with a link that opens it. */
export function desktopNote(what: string, screen: string): HTMLElement {
  return h('div', { class: 'notice' },
    h('div', { class: 'desktop-note' },
      h('span', null, `${what} Do this step in the desktop app.`),
      h('a', { class: 'btn', href: desktopLink(screen) }, 'Open desktop app')),
    h('div', { class: 'small muted' }, 'Nothing happens if the desktop app is not installed on this computer.'));
}

export function field(label: string, input: HTMLElement): HTMLElement {
  return h('div', null, h('label', null, label), input);
}

export function table(headers: string[], rows: Child[][]): HTMLElement {
  return h('table', null,
    h('thead', null, h('tr', null, headers.map((x) => h('th', null, x)))),
    h('tbody', null, rows.map((r) => h('tr', null, r.map((c) => h('td', null, c))))));
}

export function progressBar(fraction: number): HTMLElement {
  return h('div', { class: 'progress' }, h('div', { style: `width:${Math.round(Math.max(0, Math.min(1, fraction)) * 100)}%` }));
}

/** "YYYY-MM-DD" or ISO time → "DD.MM.YYYY" for display. */
export function showDate(s?: string): string {
  if (!s) return '';
  const m = s.match(/^(\d{4})-(\d{2})-(\d{2})/);
  return m ? `${m[3]}.${m[2]}.${m[1]}` : s;
}
