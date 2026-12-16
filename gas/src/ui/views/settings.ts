import { act, api, clear, field, h, notice, registerView, state, toast } from '../lib';

interface SettingsData { config: Record<string, any>; letterSampleText: string; mappingOverride: string; maxPropertyChars: number }

type Kind = 'text' | 'list' | 'number' | 'provider';
const CONFIG_FIELDS: { key: string; label: string; kind: Kind; help?: string }[] = [
  { key: 'salesforceURL', label: 'Salesforce My Domain URL', kind: 'text', help: 'https://… .my.salesforce.com, no path' },
  { key: 'salesforceConsumerKey', label: 'Salesforce Consumer Key (External Client App)', kind: 'text' },
  { key: 'driveParentFolderId', label: 'Shared Drive folder for all tours (id or link)', kind: 'text' },
  { key: 'agendaTemplateId', label: 'Agenda template (Google Slides, id or link)', kind: 'text' },
  { key: 'knowledgeBaseURL', label: 'Default knowledge base (Google Doc)', kind: 'text' },
  { key: 'feedbackFormTemplateId', label: 'Feedback form template (Google Form)', kind: 'text' },
  { key: 'invitationLetterTemplateId', label: 'Invitation letter template (Google Doc)', kind: 'text' },
  { key: 'reportTemplateId', label: 'Report template (Google Doc)', kind: 'text' },
  { key: 'invitationLetterSigners', label: 'Default letter signers (names or emails, one per line)', kind: 'list' },
  { key: 'invitationLetterContact', label: 'Letter contact person for scheduling', kind: 'text', help: 'Exactly as it should appear, e.g. Ms. Jane Doe. Empty: the person in the sample text stays.' },
  { key: 'googleChatSpace', label: 'Team chat space ("spaces/…" or link)', kind: 'text' },
  { key: 'calendarGuests', label: 'Calendar guests (emails, one per line)', kind: 'list' },
  { key: 'defaultCountryCallingCode', label: 'Default country calling code', kind: 'text', help: 'e.g. +49' },
  { key: 'aiProvider', label: 'AI provider', kind: 'provider' },
  { key: 'geminiModel', label: 'Gemini model', kind: 'text' },
  { key: 'claudeModel', label: 'Claude model', kind: 'text' },
  { key: 'reportPhotoCandidates', label: 'Preview photos sent to the AI per report', kind: 'number' },
];

function connectionCard(redirectURI: string): HTMLElement {
  const card = h('div', { class: 'card' }, h('h2', null, 'Salesforce'));
  if (state.configProblems.length) {
    card.appendChild(notice('Finish the organisation settings first (an administrator does this below).', 'warn'));
    return card;
  }
  const status = h('p', null, state.salesforceConnected ? h('span', { class: 'ok' }, 'Connected with your Salesforce user.') : 'Not connected.');
  const connect = h('button', { class: 'primary' }, state.salesforceConnected ? 'Reconnect' : 'Connect Salesforce') as HTMLButtonElement;
  connect.addEventListener('click', () => void act(connect, () => api<{ url: string }>('salesforceConnectUrl'), (r) => { window.open(r.url, '_top'); }));
  card.appendChild(status);
  card.appendChild(h('div', { class: 'row' }, connect));
  if (state.salesforceConnected) {
    const out = h('button', null, 'Disconnect') as HTMLButtonElement;
    out.addEventListener('click', () => void act(out, () => api('salesforceDisconnect'), () => { state.salesforceConnected = false; location.reload(); }));
    card.appendChild(h('div', { class: 'row' }, out));
  }
  if (state.isAdmin) card.appendChild(h('p', { class: 'small muted' }, `Callback URL to register in the Salesforce External Client App: ${redirectURI}`));
  return card;
}

function configCard(data: SettingsData): HTMLElement {
  const inputs: Record<string, HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement> = {};
  const grid = h('div', { class: 'grid2' });
  for (const f of CONFIG_FIELDS) {
    const v = data.config[f.key];
    let el: HTMLInputElement | HTMLTextAreaElement | HTMLSelectElement;
    if (f.kind === 'list') el = h('textarea', { rows: 3, style: 'min-height:4rem' }, Array.isArray(v) ? v.join('\n') : '');
    else if (f.kind === 'provider') {
      el = h('select', null, h('option', { value: 'gemini', selected: v === 'gemini' }, 'Gemini'), h('option', { value: 'claude', selected: v === 'claude' }, 'Claude'));
    } else el = h('input', { type: f.kind === 'number' ? 'number' : 'text', value: v ?? '' });
    inputs[f.key] = el;
    grid.appendChild(h('div', null, field(f.label, el), f.help ? h('div', { class: 'small muted' }, f.help) : null));
  }
  const sample = h('textarea', { rows: 8 }, data.letterSampleText);
  const save = h('button', { class: 'primary' }, 'Save organisation settings') as HTMLButtonElement;
  save.addEventListener('click', () => {
    const config: Record<string, unknown> = {};
    for (const f of CONFIG_FIELDS) {
      const raw = inputs[f.key].value;
      config[f.key] = f.kind === 'list' ? raw.split('\n').map((s) => s.trim()).filter(Boolean) : f.kind === 'number' ? Number(raw) || 0 : raw;
    }
    void act(save, () => api<{ problems: string[] }>('saveSettings', { config, letterSampleText: sample.value }), (r) => {
      if (r.problems.length) return `Saved. Still missing: ${r.problems.join('; ')}`;
      state.configProblems = []; return 'Saved. Reload the page to connect Salesforce.';
    });
  });
  return h('div', { class: 'card' }, h('h2', null, 'Organisation settings'), grid,
    h('div', { style: 'margin-top:.75rem' }, field(`Sample text of the meeting-request letters (max. ${data.maxPropertyChars} characters)`, sample)),
    h('div', { class: 'row' }, save));
}

/** The person's own API keys. They are kept in this person's own account storage and are used only for their requests. */
function myKeysCard(have: Record<string, boolean>): HTMLElement {
  const card = h('div', { class: 'card' }, h('h2', null, 'My API keys'),
    h('p', { class: 'small muted' }, 'Your own keys, kept in your own Google account and used only for your requests. Nobody else, including administrators, can read them, and they are never shown again after saving. Leave a field empty to keep the key; type a single "-" to remove it.'));
  for (const [name, label] of [['gemini', 'Gemini API key'], ['claude', 'Claude API key'], ['stripe', 'Stripe API key (optional)'], ['pandadoc', 'PandaDoc API key (optional)']] as const) {
    const input = h('input', { type: 'password', autocomplete: 'off', placeholder: have[name] ? 'saved (not shown)' : 'not set' });
    const b = h('button', null, 'Save') as HTMLButtonElement;
    b.addEventListener('click', () => {
      const v = input.value.trim();
      if (v === '') { toast('Nothing to save.'); return; }
      void act(b, () => api('saveMyKey', { name, value: v === '-' ? '' : v }), () => { input.value = ''; input.placeholder = v === '-' ? 'not set' : 'saved (not shown)'; return v === '-' ? 'Key removed.' : 'Key saved.'; });
    });
    card.appendChild(h('div', { class: 'row' }, field(label, input), b));
  }
  return card;
}

function mappingCard(data: SettingsData): HTMLElement {
  const ta = h('textarea', { rows: 6, placeholder: '{ "member": { "birthDate": "Birth_Date__c" } }' }, data.mappingOverride);
  const b = h('button', null, 'Save mapping override') as HTMLButtonElement;
  b.addEventListener('click', () => void act(b, () => api('saveMappingOverride', { text: ta.value }), (r: any) => (r.saved ? 'Override saved.' : 'Override removed.')));
  return h('div', { class: 'card' }, h('h2', null, 'Salesforce field mapping'),
    h('p', { class: 'small muted' }, 'Only for an org that is configured differently: the entries that differ, in the shape of config/salesforce-mapping.default.json.'),
    ta, h('div', { class: 'row' }, b));
}

registerView({
  id: 'settings', title: 'Settings', group: 'Tools', needsProgram: false,
  async render(root) {
    clear(root);
    const s = await api<any>('getState');
    state.salesforceConnected = s.salesforce.connected;
    root.appendChild(connectionCard(s.salesforce.redirectURI));
    root.appendChild(h('div', { class: 'card' }, h('h2', null, 'AI'), h('p', null,
      s.ai.configured ? `${s.ai.name} is ready.` : `You have no API key for ${s.ai.name} yet. Add your own below.`)));
    root.appendChild(myKeysCard(s.secrets ?? {}));
    if (!state.isAdmin) {
      root.appendChild(notice('The organisation settings and the field mapping are managed by administrators.'));
      return;
    }
    const data = await api<SettingsData>('getSettings');
    root.appendChild(configCard(data));
    root.appendChild(mappingCard(data));
  },
});
