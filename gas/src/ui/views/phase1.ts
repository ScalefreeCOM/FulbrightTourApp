import { act, api, clear, desktopNote, field, h, notice, registerView, showDate, state, table, toast } from '../lib';
import { checklistCard } from '../checklist';

/** Phase 1: host visits (Opportunities on the program) and the invitation letters. State lives in Salesforce. */

interface SalesforceFile { id: string; documentId: string; title: string; fileExtension: string }
interface HostVisitRow {
  id: string; name: string; organization: string; stage: string; stageLabel: string; declined: boolean;
  visitStart?: string; visitEnd?: string; location: string; speakers: string[]; documents: SalesforceFile[];
}
interface Addressee { id: string; name: string; salutation: string; title: string; greeting: string; email: string; accountName: string; lastModified?: string }
interface Concern { kind: string; message: string; blocking: boolean }
interface LetterItem {
  visitId: string; name: string; organization: string; visitStart?: string;
  status: string; statusLabel: string; stepIndex: number; documentUrl: string;
  addressees: Addressee[]; addressee: Addressee | null; concerns: Concern[]; confirmed: boolean; checkedAt?: string;
}
interface Signer { id: string; name: string; email: string; role: string; organization: string }
interface Overview {
  programId: string; cityProblem: { message: string; suggestion: string; blocking: boolean } | null; dateProblem: { message: string; blocking: boolean } | null; topic: string; topicDetails: string; topicDetailsAvailable: boolean; signers: Signer[]; signersSaved: boolean; missingFields: string[];
  templateConfigured: boolean; folderConfigured: boolean; folderName: string; sampleTextSet: boolean;
  aiConfigured: boolean; aiName: string; items: LetterItem[];
}
interface AiAnswer { contactId: string; provider: string; status: string; isCurrent: boolean; explanation: string; currentHolder: string; sources: { title: string; url: string }[]; note: string }

const STEPS = ['Draft', 'In review', 'Accepted', 'Sent for signature', 'Signed'];

const when = (iso?: string): string => (iso ? new Date(iso).toLocaleString(undefined, { dateStyle: 'medium', timeStyle: 'short' }) : '');

/** Value for <input type="datetime-local"> (browser time) from an ISO time. */
function localInput(iso?: string): string {
  if (!iso) return '';
  const d = new Date(iso);
  const p = (n: number): string => String(n).padStart(2, '0');
  return `${d.getFullYear()}-${p(d.getMonth() + 1)}-${p(d.getDate())}T${p(d.getHours())}:${p(d.getMinutes())}`;
}

// MARK: Host visits

function visitTable(visits: HostVisitRow[], reload: () => void): HTMLElement {
  const card = h('div', { class: 'card' }, h('h2', null, 'Host institutions'));
  card.appendChild(h('p', { class: 'small muted' }, 'Stages: Identified, Letter sent, In discussion, Confirmed, Declined. The visits are Opportunities on this program; create and link them in Salesforce.'));
  const reloadBtn = h('button', null, 'Reload') as HTMLButtonElement;
  reloadBtn.addEventListener('click', reload);
  card.appendChild(h('div', { class: 'row' }, reloadBtn));
  if (visits.length === 0) { card.appendChild(h('p', { class: 'muted' }, 'No host visits are linked to this program yet.')); return card; }
  card.appendChild(table(['Host', 'Stage', 'Visit time', 'Address', 'Speakers', 'Documents', ''], visits.map((v) => [
    h('strong', null, v.organization || v.name),
    h('span', { class: `pill ${v.declined ? 'err' : v.stageLabel === 'Confirmed' ? 'ok' : ''}`.trim() }, v.stageLabel),
    v.visitStart ? when(v.visitStart) + (v.visitEnd ? ` – ${new Date(v.visitEnd).toLocaleTimeString(undefined, { timeStyle: 'short' })}` : '') : h('span', { class: 'muted' }, 'not set'),
    v.location || h('span', { class: 'muted' }, 'no address'),
    v.speakers.length ? v.speakers.map((s) => h('div', null, s)) : h('span', { class: 'warn small' }, 'No speakers: link the officials to the visit as contact role "Official".'),
    v.documents.length ? v.documents.map((d) => h('div', null, `${d.title}${d.fileExtension ? '.' + d.fileExtension : ''}`)) : '',
    timeEditor(v, reload),
  ])));
  return card;
}

function timeEditor(v: HostVisitRow, reload: () => void): HTMLElement {
  const start = h('input', { type: 'datetime-local', value: localInput(v.visitStart) }) as HTMLInputElement;
  const end = h('input', { type: 'datetime-local', value: localInput(v.visitEnd) }) as HTMLInputElement;
  const location = h('input', { type: 'text', value: v.location }) as HTMLInputElement;
  const save = h('button', { class: 'primary' }, 'Save') as HTMLButtonElement;
  save.addEventListener('click', () => {
    if (!start.value || !end.value) { toast('Enter the start and the end of the visit.'); return; }
    void act(save, () => api('updateVisitTime', { visitId: v.id, start: new Date(start.value).toISOString(), end: new Date(end.value).toISOString(), location: location.value }), () => { reload(); return 'Visit saved'; });
  });
  return h('details', null, h('summary', null, 'Edit'),
    field('Start', start), field('End', end), field('Meeting address', location), h('div', { class: 'row' }, save));
}

// MARK: Invitation letters

function letterCard(onChange: () => void): { card: HTMLElement; load: () => Promise<void> } {
  const card = h('div', { class: 'card' });
  const body = h('div');
  const aiAnswers = new Map<string, AiAnswer>();
  interface Approval { status: string; approved: boolean; summary: string }
  const comments = new Map<string, string[]>();
  interface Research { facts: { text: string; url: string }[]; quotes: { text: string; speaker: string; url: string }[]; sources: { title: string; url: string }[]; unconfirmed: number }
  const researches = new Map<string, Research>();
  interface FactCheck { claims: { text: string; verdict: 'wrong' | 'unclear' | 'confirmed'; note: string; url: string }[]; sources: { title: string; url: string }[]; incomplete: string; summary: string }
  const factChecks = new Map<string, FactCheck>();
  const approvals = new Map<string, Approval | null>();
  const notes = new Map<string, string>();

  async function load(): Promise<void> {
    const [o, users] = await Promise.all([
      api<Overview>('letterOverview', { programId: state.programId }),
      api<{ users: Signer[] }>('listSigners', { programId: state.programId }),
    ]);
    render(o, users.users);
  }

  function reloadAll(): void { void load().catch((e) => toast((e as Error).message, 8000)); }

  function render(o: Overview, users: Signer[]): void {
    clear(body);
    body.appendChild(h('p', { class: 'small muted' }, `For each visit: check the VIP who receives the letter (currently in office?), create the letter from the template in the tour folder → “${o.folderName}”, review it in Google Docs and accept it. Sending for signature stays in the desktop app.`));
    if (o.missingFields.length) body.appendChild(notice(`Missing in Salesforce: ${o.missingFields.join(', ')}. Deploy the Salesforce metadata package first.`, 'warn'));
    if (!o.templateConfigured) body.appendChild(notice('No letter template is set up (an administrator chooses the Google Doc under Settings).', 'warn'));
    if (!o.folderConfigured) body.appendChild(notice('The program has no Drive folder yet (Setup phase).', 'warn'));
    if (!o.sampleTextSet) body.appendChild(notice('No sample text is set up: the letters get no body text.', 'warn'));
    if (o.dateProblem) body.appendChild(h('p', { class: `small ${o.dateProblem.blocking ? 'err' : 'warn'}` }, o.dateProblem.message));
    if (o.cityProblem) body.appendChild(cityBox(o.cityProblem));
    body.appendChild(topicBox(o));
    body.appendChild(signerBox(o, users));
    if (o.items.length === 0) body.appendChild(h('p', { class: 'muted' }, 'No host visits yet.'));
    for (const item of o.items) body.appendChild(visitBox(o, item));
    body.appendChild(desktopNote('Sending an accepted letter to the two signers (PandaDoc) and attaching the signed PDF are not available in the web app.', 'phase1'));
  }

  function cityBox(p: NonNullable<Overview['cityProblem']>): HTMLElement {
    const input = h('input', { type: 'text', value: p.suggestion, placeholder: 'e.g. Berlin' }) as HTMLInputElement;
    const save = h('button', null, 'Save') as HTMLButtonElement;
    save.addEventListener('click', () => void act(save, () => api('saveProgramCity', { programId: state.programId, city: input.value }), () => { reloadAll(); return 'City saved'; }));
    return h('div', { class: 'card' }, h('h3', null, 'City of this program'),
      h('p', { class: `small ${p.blocking ? 'err' : 'warn'}` }, p.message), h('div', { class: 'row' }, input, save));
  }

  /** The contact's greeting: edit it, let the AI suggest one, save it on the Contact. */
  function greetingRow(item: LetterItem, contactId: () => string): { row: HTMLElement; refresh: () => void } {
    const current = (): string => item.addressees.find((v) => v.id === contactId())?.greeting ?? '';
    const why = h('div', { class: 'small muted' });
    const input = h('input', { type: 'text', value: current(), placeholder: 'e.g. Dear Ambassador Doe:', maxlength: 100 }) as HTMLInputElement;
    const suggest = h('button', null, 'Suggest') as HTMLButtonElement;
    suggest.addEventListener('click', () => void act(suggest, () => api<{ contactId: string; greeting: string; explanation: string }>('suggestGreeting', { visitId: item.visitId, contactId: contactId() }), (r) => {
      if (r.contactId !== contactId()) return;
      input.value = r.greeting; why.textContent = `${r.explanation} Not saved yet.`.trim();
    }));
    const save = h('button', null, 'Save on contact') as HTMLButtonElement;
    save.addEventListener('click', () => void act(save, () => api('saveGreeting', { visitId: item.visitId, contactId: contactId(), greeting: input.value }), () => { reloadAll(); return 'Greeting saved on the contact'; }));
    return {
      row: h('div', null, h('div', { class: 'row' }, h('strong', { class: 'small' }, 'Greeting'), input, suggest, save), why),
      refresh: () => { input.value = current(); why.textContent = ''; },
    };
  }

  function topicBox(o: Overview): HTMLElement {
    const input = h('input', { type: 'text', value: o.topic, placeholder: 'e.g. European Sovereignty' }) as HTMLInputElement;
    const details = h('textarea', { rows: 5, placeholder: 'Questions, focus, background' }, o.topicDetails) as HTMLTextAreaElement;
    const save = h('button', null, 'Save') as HTMLButtonElement;
    save.addEventListener('click', () => void act(save, () => api('saveProgramTopic', { programId: state.programId, topic: input.value, ...(o.topicDetailsAvailable ? { topicDetails: details.value } : {}) }), () => { reloadAll(); return 'Topic saved'; }));
    return h('div', { class: 'card' }, h('h3', null, 'Topic of this program'),
      h('div', { class: 'row' }, input, save),
      h('p', { class: 'small muted' }, o.topic ? 'Every letter is written around this topic.' : 'Letters can only be created once the topic is set: the AI builds every letter around it.'),
      o.topicDetailsAvailable
        ? h('div', null, field('Additional information on the topic', details), h('p', { class: 'small muted' }, 'For the AI only: it picks what fits each host; the text is not copied into the letters.'))
        : h('p', { class: 'small warn' }, 'Additional information on the topic needs a new field: deploy the Salesforce metadata package.'));
  }

  function signerBox(o: Overview, users: Signer[]): HTMLElement {
    const picks: HTMLSelectElement[] = [0, 1].map((i) => h('select', null,
      h('option', { value: '' }, 'Choose…'),
      users.map((u) => h('option', { value: u.id, selected: o.signers[i]?.id === u.id }, u.name))) as HTMLSelectElement);
    const save = h('button', null, o.signersSaved ? 'Change signers' : 'Save for this program') as HTMLButtonElement;
    save.addEventListener('click', () => void act(save, () => api('saveLetterSigners', { programId: state.programId, signer1Id: picks[0].value, signer2Id: picks[1].value }), () => { reloadAll(); return 'Signers saved'; }));
    const rows = [0, 1].map((i) => {
      const s = o.signers[i];
      const role = h('input', { type: 'text', value: s?.role ?? '', placeholder: 'Role' }) as HTMLInputElement;
      const org = h('input', { type: 'text', value: s?.organization ?? '', placeholder: 'Sponsoring organization' }) as HTMLInputElement;
      const saveUser = h('button', null, 'Save on user') as HTMLButtonElement;
      saveUser.disabled = !s;
      if (s) saveUser.addEventListener('click', () => void act(saveUser, () => api('saveSignerDetails', { userId: s.id, role: role.value, organization: org.value }), () => { reloadAll(); return `Saved on ${s.name}'s user record`; }));
      return h('div', { class: 'row' }, h('strong', null, `Signer ${i + 1}`), picks[i], role, org, saveUser);
    });
    return h('div', { class: 'card' }, h('h3', null, 'Signers of all letters of this program'),
      o.signersSaved ? null : h('p', { class: 'small warn' }, o.signers.length === 2 ? 'Proposed from the defaults, not saved on the program yet.' : 'Choose the two signers.'),
      rows, h('div', { class: 'row' }, save),
      h('p', { class: 'small muted' }, 'Role and sponsoring organization come from the user record and appear in the letter.'));
  }

  function visitBox(o: Overview, item: LetterItem): HTMLElement {
    const box = h('div', { class: 'card' });
    box.appendChild(h('div', { class: 'row' },
      h('h3', { style: 'margin:0' }, item.organization || item.name),
      item.visitStart ? h('span', { class: 'small muted' }, when(item.visitStart)) : null,
      h('span', { class: 'spacer' }),
      h('span', { class: `pill ${item.status === 'signed' ? 'ok' : ''}`.trim() }, item.statusLabel)));
    box.appendChild(h('div', { class: 'row small' }, STEPS.map((s, i) => h('span', { class: `pill ${i === item.stepIndex ? 'ok' : ''}`.trim() }, s))));

    // 1 Addressee
    box.appendChild(h('h4', null, '1 · Addressee (VIP of the visit)'));
    const a = item.addressee;
    let picked = a?.id ?? '';
    /** Another person picked: show their greeting, so it is never saved on the wrong contact. */
    let showGreeting = (): void => undefined;
    if (item.addressees.length > 1) {
      const sel = h('select', null, item.addressees.map((v) => h('option', { value: v.id, selected: v.id === picked }, v.title ? `${v.name} — ${v.title}` : v.name))) as HTMLSelectElement;
      sel.addEventListener('change', () => { picked = sel.value; showGreeting(); });
      box.appendChild(h('div', { class: 'row' }, sel));
    }
    if (a) {
      box.appendChild(h('div', null, h('strong', null, [a.salutation, a.name].filter(Boolean).join(' ')), ' · ', a.title || 'No title'));
      box.appendChild(h('div', { class: 'small muted' }, [a.accountName, a.email, a.lastModified ? `Contact last updated ${when(a.lastModified)}` : ''].filter(Boolean).join(' · ')));
      const g = greetingRow(item, () => picked);
      showGreeting = g.refresh;
      box.appendChild(g.row);
    }
    for (const c of item.concerns) box.appendChild(h('div', { class: `small ${c.blocking ? 'err' : 'warn'}` }, c.message));
    const ai = aiAnswers.get(item.visitId);
    if (ai) {
      box.appendChild(h('div', { class: `notice ${ai.isCurrent ? '' : 'warn'}`.trim() },
        h('div', null, `${ai.provider}: ${ai.status}. ${ai.explanation}${ai.currentHolder ? ` Current holder: ${ai.currentHolder}.` : ''}`),
        ai.sources.length ? h('div', { class: 'row small' }, 'Sources:', ai.sources.map((s) => h('a', { href: s.url, target: '_blank', rel: 'noopener' }, s.title))) : null,
        h('div', { class: 'small muted' }, ai.note)));
    }
    if (item.confirmed && item.checkedAt) box.appendChild(h('div', { class: 'small ok' }, `Confirmed in office on ${showDate(item.checkedAt)}`));
    const askBtn = h('button', null, `Ask ${o.aiName || 'the AI'}`) as HTMLButtonElement;
    askBtn.disabled = !a || !o.aiConfigured;
    askBtn.title = 'Searches the web for whether this person still holds the office and shows the sources.';
    askBtn.addEventListener('click', () => void act(askBtn, () => api<AiAnswer>('checkAddressee', { visitId: item.visitId, contactId: picked || undefined }), (r) => { aiAnswers.set(item.visitId, r); reloadAll(); }));
    const confirmBtn = h('button', { class: item.confirmed ? '' : 'primary' }, item.confirmed ? 'Confirm again' : 'I checked: currently in office') as HTMLButtonElement;
    confirmBtn.disabled = !a;
    confirmBtn.addEventListener('click', () => void act(confirmBtn, () => api('confirmAddressee', { visitId: item.visitId, contactId: picked || undefined }), () => { reloadAll(); return 'Addressee confirmed'; }));
    box.appendChild(h('div', { class: 'row' }, askBtn, confirmBtn));

    // 2 Letter
    box.appendChild(h('h4', null, '2 · Letter'));
    if (item.documentUrl) box.appendChild(h('a', { href: item.documentUrl, target: '_blank', rel: 'noopener' }, 'Open in Google Docs'));
    const noteInput = h('textarea', { rows: 2, placeholder: 'Notes for the AI when adapting the text (optional)' }) as HTMLTextAreaElement;
    noteInput.value = notes.get(item.visitId) ?? '';
    noteInput.addEventListener('input', () => notes.set(item.visitId, noteInput.value));
    const row = h('div', { class: 'row' });
    const status = (label: string, target: string, primary = false): HTMLButtonElement => {
      const b = h('button', { class: primary ? 'primary' : '' }, label) as HTMLButtonElement;
      b.addEventListener('click', () => void act(b, () => api('setLetterStatus', { visitId: item.visitId, status: target }), () => { reloadAll(); }));
      return b;
    };
    const create = (label: string, recreate: boolean, primary: boolean): HTMLButtonElement => {
      const b = h('button', { class: primary ? 'primary' : '' }, label) as HTMLButtonElement;
      b.disabled = !item.confirmed || !!o.cityProblem?.blocking || !!o.dateProblem?.blocking || !a?.greeting;
      b.addEventListener('click', () => {
        const g = item.concerns.find((c) => c.kind === 'greeting');
        if (g && !confirm(`${g.message} Create the letter anyway?`)) return;
        if (recreate && !confirm('Create a new letter? The existing Google Doc stays in Drive, but the visit will point to the new one.')) return;
        void act(b, () => api<{ created: boolean; warning: string; unfilled: string[]; research?: Research | null }>('createLetter', { visitId: item.visitId, recreate, notes: noteInput.value }), (r) => {
          if (r.research) researches.set(item.visitId, r.research);
          factChecks.delete(item.visitId);
          reloadAll();
          // a call of its own: creating the letter already takes most of the script's time limit
          if (r.created) {
            void api<FactCheck>('checkLetterFacts', { visitId: item.visitId })
              .then((f) => { factChecks.set(item.visitId, f); reloadAll(); toast(`Fact check: ${f.summary}`, 8000); })
              .catch((e) => toast(`The fact check failed: ${(e as Error).message} Use “Check facts” on the card.`, 8000));
          }
          const extra = [r.warning, r.unfilled.length ? `Not filled: ${r.unfilled.join(', ')}` : ''].filter(Boolean).join(' ');
          return (r.created ? 'Letter created. Review it in Google Docs; its facts are being checked now.' : 'The letter already exists.') + (extra ? ' ' + extra : '');
        });
      });
      return b;
    };
    const factsBtn = (): HTMLButtonElement => {
      const b = h('button', null, 'Check facts') as HTMLButtonElement;
      b.title = "Compares the Google Doc with the program's data and checks its statements on the web. Nothing in the Doc is changed.";
      b.addEventListener('click', () => void act(b, () => api<FactCheck>('checkLetterFacts', { visitId: item.visitId }), (r) => { factChecks.set(item.visitId, r); reloadAll(); return `Fact check: ${r.summary}`; }));
      return b;
    };
    const accept = (): HTMLButtonElement => {
      const b = h('button', { class: 'primary' }, 'Accept') as HTMLButtonElement;
      b.addEventListener('click', () => void act(b, async () => {
        const r = await api<{ comments: string[]; approval: Approval | null }>('letterComments', { visitId: item.visitId });
        approvals.set(item.visitId, r.approval);
        if (r.approval && !r.approval.approved && !confirm(`Not approved by both signers yet. ${r.approval.summary} Accept anyway?`)) return;
        await api('setLetterStatus', { visitId: item.visitId, status: 'accepted' });
      }, () => { reloadAll(); }));
      return b;
    };
    const review = (): HTMLButtonElement => {
      const b = h('button', { class: 'primary' }, 'Ask team to review') as HTMLButtonElement;
      b.title = 'Shares the Google Doc with both signers and asks them to approve it; Google emails them';
      b.disabled = o.signers.length !== 2 || o.signers.some((s) => !s.email);
      b.addEventListener('click', () => {
        const f = factChecks.get(item.visitId), wrong = f?.claims.filter((c) => c.verdict === 'wrong').length ?? 0;
        const facts = !f ? 'The facts were not checked in this session. ' : wrong ? `The last fact check found ${wrong} mistake${wrong === 1 ? '' : 's'}. ` : '';
        if (!confirm(`${facts}Share the letter for review? Google emails the Doc to ${o.signers.map((s) => `${s.name} (${s.email})`).join(' and ')}. They can comment and suggest changes, and Google asks them to approve the letter.`)) return;
        void act(b, () => api<{ sent: string[]; owners: string[]; note: string }>('requestLetterReview', { visitId: item.visitId }), (r) => {
          reloadAll();
          return `In review. ${r.note}` + (r.sent.length ? ` Google emailed the Doc to ${r.sent.join(' and ')}.` : '') + (r.owners.length ? ` ${r.owners.join(' and ')} owns the Doc, so no email was sent there.` : '');
        });
      });
      return b;
    };
    const commentsBtn = (): HTMLButtonElement => {
      const b = h('button', null, 'Check review') as HTMLButtonElement;
      b.addEventListener('click', () => void act(b, () => api<{ comments: string[]; approval: Approval | null }>('letterComments', { visitId: item.visitId }), (r) => { comments.set(item.visitId, r.comments); approvals.set(item.visitId, r.approval); reloadAll(); }));
      return b;
    };
    switch (item.status) {
      case 'none': row.appendChild(create('Create letter', false, true)); break;
      case 'draft': row.append(create('Create again', true, false), factsBtn(), review()); break;
      case 'inReview': row.append(status('Back to draft', 'draft'), factsBtn(), commentsBtn(), accept()); break;
      case 'accepted': row.append(status('Back to draft', 'draft')); break;
      case 'sentForSignature': row.appendChild(h('span', { class: 'small muted' }, 'Out for signature (desktop app / PandaDoc).')); break;
      case 'signed': {
        const sent = h('button', null, 'Mark as letter sent') as HTMLButtonElement;
        sent.title = 'Sets the visit’s stage to “letter sent” once you sent the signed letter to the host';
        sent.addEventListener('click', () => void act(sent, () => api('markLetterSent', { visitId: item.visitId }), () => { onChange(); reloadAll(); return 'Stage updated'; }));
        row.append(h('span', { class: 'ok' }, 'Signed'), sent);
        break;
      }
    }
    if (item.status === 'none' || item.status === 'draft') box.appendChild(noteInput);
    if (!item.confirmed && (item.status === 'none')) box.appendChild(h('div', { class: 'small muted' }, 'Confirm the addressee first.'));
    box.appendChild(row);
    if (item.status === 'accepted') box.appendChild(h('div', { class: 'small muted' }, 'Accepted. The next step, sending for signature, is done in the desktop app.'));
    const rs = researches.get(item.visitId);
    if (rs && (item.status === 'draft' || item.status === 'inReview')) {
      const link = (s: { title: string; url: string }): HTMLElement => h('a', { href: s.url, target: '_blank', rel: 'noopener' }, s.title);
      box.appendChild(h('div', { class: 'small' },
        h('strong', null, `Web research for this letter (open the links to check what it uses): ${rs.quotes.length ? 'quotes confirmed on their web pages' : 'no confirmed quote found'}${rs.unconfirmed ? ` (${rs.unconfirmed} left out, not found word for word)` : ''}`),
        rs.facts.map((f) => h('div', { class: 'muted' }, `• ${f.text} `, f.url ? link({ title: 'Source', url: f.url }) : null)),
        rs.quotes.map((q) => h('div', { class: 'muted' }, `“${q.text}” — ${q.speaker} `, link({ title: 'Source', url: q.url }))),
        rs.sources.length ? h('div', { class: 'row' }, 'Sources:', rs.sources.slice(0, 5).map(link)) : null));
    }
    const fc = factChecks.get(item.visitId);
    if (fc && (item.status === 'draft' || item.status === 'inReview')) {
      const link = (s: { title: string; url: string }): HTMLElement => h('a', { href: s.url, target: '_blank', rel: 'noopener' }, s.title);
      const look = { wrong: ['err', '✕ Wrong: '], unclear: ['warn', '? To check: '], confirmed: ['muted', '✓ Confirmed: '] } as const;
      box.appendChild(h('div', { class: 'small' },
        h('strong', null, `Fact check: ${fc.summary}`),
        fc.incomplete ? h('div', { class: 'warn' }, fc.incomplete) : null,
        fc.claims.map((c) => h('div', { class: look[c.verdict][0] }, `${look[c.verdict][1]}${c.text ? `“${c.text}” — ` : ''}${c.note} `, c.url ? link({ title: 'Source', url: c.url }) : null)),
        fc.sources.length ? h('div', { class: 'row' }, 'Sources:', fc.sources.slice(0, 5).map(link)) : null,
        h('div', { class: 'muted' }, 'The web check is done by AI and can miss mistakes. Correct the Doc, then check again.')));
    }
    const ap = approvals.get(item.visitId);
    if (ap && item.status === 'inReview') box.appendChild(h('div', { class: `small ${ap.approved ? 'ok' : ap.status === 'DECLINED' ? 'err' : 'muted'}` }, `Approval: ${ap.summary}`));
    const c = comments.get(item.visitId);
    if (c) {
      box.appendChild(c.length === 0
        ? h('div', { class: 'small ok' }, 'No open comments in the Doc')
        : h('div', { class: 'small warn' }, `${c.length} open comment${c.length === 1 ? '' : 's'}: resolve them before accepting`, c.slice(0, 8).map((x) => h('div', null, `• ${x}`))));
    }
    return box;
  }

  card.append(h('h2', null, 'Invitation letters'), body);
  return { card, load };
}

registerView({
  id: 'phase1', title: '1 · Host outreach', group: 'Tour',
  async render(root) {
    root.appendChild(await checklistCard(1));
    const visitsHost = h('div');
    root.appendChild(visitsHost);
    const lettersPart = letterCard(() => void loadVisits());
    root.appendChild(lettersPart.card);

    async function loadVisits(): Promise<void> {
      const rows = await api<HostVisitRow[]>('listHostVisits', { programId: state.programId });
      clear(visitsHost);
      visitsHost.appendChild(visitTable(rows, () => void Promise.all([loadVisits(), lettersPart.load()]).catch((e) => toast((e as Error).message, 8000))));
    }
    await loadVisits();
    try { await lettersPart.load(); } catch (e) { lettersPart.card.appendChild(notice((e as Error).message, 'err')); }
  },
});
