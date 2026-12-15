import { act, api, clear, h, notice, progressBar, registerView, showDate, state, table, toast } from '../lib';
import { chatCard } from '../chatPanel';

interface Item { id: string; subject: string; from: string; date: string; kind: string; important: boolean; answered: boolean; hasDraft: boolean; status: string; topic: string }
interface ScanData { items: Item[]; scanned: number; remaining: number; cursor: string; warnings: string[] }
interface Cand {
  address: string; displayName: string; mails: number; lastSubject: string; firstName: string; lastName: string; title: string; organization: string;
  visitId?: string; reason: string; selected: boolean; hostVisit: string; isFunctionAddress: boolean;
  existing?: { kind: string; id: string; name: string };
}
interface Visit { id: string; name: string; organization: string; declined: boolean; contactIds: string[] }
interface ContactsData { query: string; scannedMails: number; newPeople: Cand[]; unlinked: Cand[]; visits: Visit[]; truncated: boolean; aiRead: number }

const visitLabel = (v: Visit): string => v.organization || v.name;

// MARK: Inbox scan

function scanCard(): HTMLElement {
  const out = h('div');
  const bar = h('div', { style: 'display:none' });
  const button = h('button', { class: 'primary' }, 'Scan inbox') as HTMLButtonElement;
  const items = new Map<string, Item>();

  const renderTable = (): void => {
    clear(out);
    const rows = [...items.values()].sort((a, b) => Number(b.important) - Number(a.important) || (a.date < b.date ? 1 : -1));
    if (rows.length === 0) { out.appendChild(h('p', { class: 'muted' }, 'No mails found for the inbox search in Settings.')); return; }
    out.appendChild(table(['', 'From', 'Subject', 'Date', 'Status', ''], rows.map((i) => [
      i.important ? h('span', { class: 'pill warn' }, 'Important') : '',
      h('div', null, i.from, h('div', { class: 'small muted' }, i.kind)),
      h('div', null, i.subject, i.topic ? h('div', { class: 'small muted' }, i.topic) : null),
      showDate(i.date),
      i.status,
      i.answered || i.hasDraft ? '' : draftButton(i),
    ])));
  };

  const draftButton = (i: Item): HTMLElement => {
    const b = h('button', null, 'Draft reply') as HTMLButtonElement;
    b.addEventListener('click', () => void act(b, () => api<{ gmailUrl: string; status: string }>('draftReply', { programId: state.programId, messageId: i.id }), (r) => {
      i.hasDraft = true; i.status = r.status; renderTable();
      window.open(r.gmailUrl, '_blank', 'noopener');
      return 'Draft saved in Gmail. Review it there and send it yourself.';
    }));
    return b;
  };

  button.addEventListener('click', () => void act(button, async () => {
    items.clear();
    bar.style.display = '';
    let cursor = '';
    let total = 0;
    const warnings = new Set<string>();
    for (let guard = 0; guard < 40; guard++) {
      const r = await api<ScanData>('scanInbox', { programId: state.programId, cursor });
      for (const i of r.items) items.set(i.id, i);
      for (const w of r.warnings ?? []) warnings.add(w);
      total += r.scanned;
      clear(bar);
      bar.appendChild(h('div', { class: 'small muted' }, `${total} mails checked${r.remaining ? `, about ${r.remaining} to go…` : ''}`));
      bar.appendChild(progressBar(r.remaining ? total / (total + r.remaining) : 1));
      renderTable();
      if (r.remaining === 0) break;
      cursor = r.cursor;
    }
    for (const w of warnings) out.insertBefore(notice(w, 'warn'), out.firstChild);
    return total;
  }, (n) => `${n} mails checked`));

  const note = state.aiConfigured ? null : notice('No AI key is set up (Settings): mails are sorted by rules only and no replies are drafted.', 'warn');
  return h('div', { class: 'card' }, h('h2', null, 'Email assistant'),
    h('p', { class: 'muted small' }, 'Highlights mail from officials and urgent mail and prepares reply drafts in Gmail. Nothing is ever sent: you review and send every draft yourself.'),
    note, h('div', { class: 'row' }, button), bar, out);
}

// MARK: Contacts from emails

function contactsCard(): HTMLElement {
  const out = h('div');
  const button = h('button', null, 'Scan the tour\'s emails for contacts') as HTMLButtonElement;
  let data: ContactsData | null = null;

  const field = (c: Cand, key: 'firstName' | 'lastName' | 'organization' | 'title', width: string): HTMLInputElement => {
    const i = h('input', { value: c[key], style: `width:${width}` }) as HTMLInputElement;
    i.addEventListener('input', () => { c[key] = i.value; });
    return i;
  };

  const add = (c: Cand, b: HTMLButtonElement): void => {
    if (!window.confirm(`Add ${c.address} to Salesforce${c.visitId ? ' and link to the host visit' : ' as a lead'}?`)) return;
    void act(b, () => api<{ message: string }>('addContactFromEmail', {
      programId: state.programId, email: c.address, name: c.displayName, firstName: c.firstName, lastName: c.lastName,
      organization: c.organization, title: c.title, visitId: c.visitId ?? '', hostVisit: c.hostVisit, mails: c.mails, lastSubject: c.lastSubject, confirm: true,
    }), (r) => {
      if (data) { data.newPeople = data.newPeople.filter((x) => x !== c); data.unlinked = data.unlinked.filter((x) => x !== c); }
      render();
      return r.message;
    });
  };

  const link = (c: Cand, b: HTMLButtonElement): void => {
    if (!c.visitId) { toast('Choose the host visit first.'); return; }
    if (c.existing?.kind === 'lead') { toast('This is a lead: convert it to a contact in Salesforce first.'); return; }
    if (!window.confirm(`Link ${c.existing?.name ?? c.address} to the chosen host visit?`)) return;
    void act(b, () => api<{ message: string }>('addContactFromEmail', { programId: state.programId, email: c.address, visitId: c.visitId, confirm: true }), (r) => {
      if (data) data.unlinked = data.unlinked.filter((x) => x !== c);
      render();
      return r.message;
    });
  };

  const render = (): void => {
    clear(out);
    if (!data) return;
    out.appendChild(h('p', { class: 'small muted' }, `${data.scannedMails} mails scanned${data.truncated ? ' (only the newest are read)' : ''}${data.aiRead ? `, names read by ${state.aiName}` : ''}.`));
    out.appendChild(h('h3', null, `Not in Salesforce (${data.newPeople.length})`));
    out.appendChild(data.newPeople.length === 0 ? h('p', { class: 'muted' }, 'Everyone from the mails is in Salesforce already.')
      : table(['Address', 'First name', 'Last name', 'Company', 'Mails', ''], data.newPeople.map((c) => {
        const b = h('button', null, 'Add as lead') as HTMLButtonElement;
        b.addEventListener('click', () => add(c, b));
        return [h('div', null, c.address, c.hostVisit ? h('div', { class: 'small muted' }, `Host: ${c.hostVisit}`) : null), field(c, 'firstName', '8rem'), field(c, 'lastName', '8rem'), field(c, 'organization', '12rem'), c.mails, b];
      })));
    out.appendChild(h('h3', null, `Contacts not on a host visit (${data.unlinked.length})`));
    out.appendChild(data.unlinked.length === 0 ? h('p', { class: 'muted' }, 'Nothing to link.')
      : table(['Contact', 'Organization', 'Host visit', ''], data.unlinked.map((c) => {
        const sel = h('select', null, h('option', { value: '' }, 'Choose…'), data!.visits.map((v) => h('option', { value: v.id, selected: v.id === c.visitId }, visitLabel(v)))) as HTMLSelectElement;
        sel.addEventListener('change', () => { c.visitId = sel.value || undefined; });
        const b = h('button', null, 'Link') as HTMLButtonElement;
        b.addEventListener('click', () => link(c, b));
        return [h('div', null, c.existing?.name ?? c.address, h('div', { class: 'small muted' }, `${c.address}${c.reason ? ` (${c.reason})` : ''}`)), c.organization, sel, b];
      })));
    const empty = data.visits.filter((v) => !v.contactIds.length && !v.declined);
    if (empty.length) out.appendChild(h('p', { class: 'small muted' }, `Host visits without contacts: ${empty.map(visitLabel).join(', ')}`));
  };

  button.addEventListener('click', () => void act(button, async () => {
    data = await api<ContactsData>('contactsFromEmails', { programId: state.programId });
    render();
    return data;
  }, (r) => `${r.newPeople.length} not in Salesforce, ${r.unlinked.length} not on a host visit`));

  return h('div', { class: 'card' }, h('h2', null, 'Contacts from emails'),
    h('p', { class: 'muted small' }, 'People the team wrote to about this tour who are missing in Salesforce, or are contacts without a host visit. Nothing is written before you confirm each row.'),
    h('div', { class: 'row' }, button), out);
}

registerView({
  id: 'inbox', title: 'Inbox', group: 'Tools',
  async render(root) {
    root.appendChild(scanCard());
    root.appendChild(contactsCard());
    root.appendChild(await chatCard());
  },
});
