import { act, api, desktopNote, h, notice, registerView, state, table } from '../lib';
import { checklistCard } from '../checklist';
import { feedbackFormCard } from '../feedbackCards';

interface Info {
  hasForm: boolean; formUrl: string; responsesUrl: string; reportExternal: string; reportInternal: string; hasFolder: boolean;
  reportTemplateConfigured: boolean; aiConfigured: boolean; aiName: string;
}
interface Feedback {
  formUrl: string; responderUrl: string; responseCount: number; consented: number; named: number; consentQuestion: string;
  ratings: { question: string; average: number; low: number; high: number; count: number }[];
  choices: { question: string; counts: { option: string; count: number }[]; total: number }[];
  quotes: { id: string; text: string; attribution: string; question: string }[]; answerCount: number;
}
interface PhotoStatus { available: boolean; previews: number; newestArrival: string | null; message: string }
interface ReportResult { url: string; sourcesUrl: string; linked: boolean; note: string; internal: boolean }

const openLink = (href: string, text: string): HTMLElement => h('a', { href, target: '_blank', rel: 'noopener' }, text);

function feedbackSummary(f: Feedback): HTMLElement {
  const box = h('div');
  box.appendChild(h('p', null, `${f.responseCount} responses · ${f.consented} agreed to be quoted (${f.named} with their name).`));
  if (f.ratings.length) {
    box.appendChild(table(['Question', 'Average', 'Answers'], f.ratings.map((r) => [r.question, `${r.average.toFixed(1)} of ${r.high}`, String(r.count)])));
  }
  for (const c of f.choices) {
    box.appendChild(h('p', { class: 'small' }, h('strong', null, c.question), ': ' + c.counts.map((x) => `${x.option} ${x.count}`).join(', ') + ` (of ${c.total})`));
  }
  if (f.quotes.length) {
    box.appendChild(h('h3', null, 'Quotes attendees agreed to publish'));
    for (const q of f.quotes) box.appendChild(h('p', null, `“${q.text}” — ${q.attribution || 'a participant'}`));
  } else {
    box.appendChild(h('p', { class: 'small muted' }, f.consentQuestion ? 'No quotes yet: nobody agreed to be quoted.' : 'The form has no consent question, so no quotes are used.'));
  }
  return box;
}

async function feedbackCard(info: Info): Promise<HTMLElement> {
  const card = h('div', { class: 'card' }, h('h2', null, 'Feedback'));
  if (!info.hasForm) { card.appendChild(h('p', { class: 'muted' }, 'This tour has no feedback form yet. Create it above.')); return card; }
  const out = h('div');
  const load = h('button', null, 'Load responses') as HTMLButtonElement;
  load.addEventListener('click', () => void act(load, () => api<Feedback>('loadFeedback', { programId: state.programId }), (f) => {
    out.replaceChildren(feedbackSummary(f));
    if (f.responderUrl) out.appendChild(h('p', { class: 'small' }, openLink(f.responderUrl, 'Open as attendee')));
    load.textContent = 'Reload responses';
  }));
  card.appendChild(h('div', { class: 'row' }, load, openLink(info.formUrl, 'Edit form')));
  card.appendChild(out);
  return card;
}

function photoLine(box: HTMLElement): void {
  box.replaceChildren(h('span', { class: 'small muted' }, 'Checking the photos…'));
  api<PhotoStatus>('photoStatus', { programId: state.programId })
    .then((p) => box.replaceChildren(h('span', { class: `small ${p.available ? '' : 'warn'}` }, p.message)))
    .catch((e: Error) => box.replaceChildren(h('span', { class: 'small err' }, e.message)));
}

function reportCard(info: Info): HTMLElement {
  const card = h('div', { class: 'card' }, h('h2', null, 'Report for the association'),
    h('p', { class: 'small muted' }, 'Two Google Docs from the report template, saved in the tour folder and linked on the program. For publication: an article about the tour with only the quotes attendees agreed to publish, with their names; no figures. Internal: the same account of the tour plus the evaluation (figures, every answer quoted anonymously, criticism and recommendations); not for publication, and a copy with the sources as endnotes is saved next to it for checking.'));
  const blocked = !info.aiConfigured || !info.hasFolder;
  const status = h('div');
  const out = h('div');
  photoLine(status);
  const refresh = h('button', null, 'Check photos again') as HTMLButtonElement;
  refresh.addEventListener('click', () => photoLine(status));
  card.appendChild(h('div', { class: 'row' }, status, refresh));
  card.appendChild(h('p', { class: 'small muted' }, 'Photos come from the previews the desktop app prepares from the WhatsApp group; without previews the reports are made without photos.'));

  const show = (r: ReportResult) => {
    out.replaceChildren(notice((r.internal ? 'Internal report created. Not for publication.' : 'Report draft created.') + (r.note ? ' ' + r.note : '')),
      h('p', null, openLink(r.url, 'Open the report'), r.sourcesUrl ? ' · ' : '', r.sourcesUrl ? openLink(r.sourcesUrl, 'Copy with sources (for checking)') : ''));
  };
  const ext = h('button', { class: 'primary', disabled: blocked }, 'Draft report for publication') as HTMLButtonElement;
  ext.addEventListener('click', () => void act(ext, () => api<ReportResult>('draftReport', { programId: state.programId }), (r) => { show(r); return 'Report draft created'; }));
  const int = h('button', { disabled: blocked || !info.hasForm }, 'Draft internal report') as HTMLButtonElement;
  int.addEventListener('click', () => void act(int, () => api<ReportResult>('draftInternalReport', { programId: state.programId }), (r) => { show(r); return 'Internal report created'; }));
  card.appendChild(h('div', { class: 'row' }, ext, int));
  if (!info.aiConfigured) card.appendChild(notice(`No ${info.aiName} API key of yours is set up (Settings → My API keys).`, 'warn'));
  else if (!info.hasFolder) card.appendChild(notice('Create the tour folder first (Setup phase).', 'warn'));
  if (!info.hasForm) card.appendChild(h('p', { class: 'small muted' }, 'No feedback form for this tour: the report for publication is written without feedback and quotes; the internal report needs the form.'));
  const links = h('p', { class: 'small' });
  if (info.reportExternal) links.append(openLink(info.reportExternal, 'Report for publication'), ' ');
  if (info.reportInternal) links.append(openLink(info.reportInternal, 'Internal report'));
  card.append(links, out);
  card.appendChild(h('p', { class: 'small muted' }, `Drafted with ${info.aiName}. Only visits that are Closed Won in the database are used. The internal report sends every free-text answer (without names or emails) and the previews of the photos go to the AI.`));
  return card;
}

/** Description of whatever the deletion handlers return, without knowing their exact shape. */
function describe(v: unknown): HTMLElement {
  const box = h('div');
  if (v === null || typeof v !== 'object') { box.appendChild(h('p', null, String(v ?? ''))); return box; }
  for (const [k, val] of Object.entries(v as Record<string, unknown>)) {
    const text = Array.isArray(val) ? `${val.length} item${val.length === 1 ? '' : 's'}` : typeof val === 'object' && val !== null ? JSON.stringify(val) : String(val);
    box.appendChild(h('div', { class: 'small' }, h('strong', null, k.replace(/([A-Z])/g, ' $1').toLowerCase() + ': '), text));
  }
  return box;
}

function deletionCard(): HTMLElement {
  const card = h('div', { class: 'card' }, h('h2', null, 'Delete passport data'),
    h('p', { class: 'small muted' }, "Clears the identity-document and emergency-contact data on every member of this tour's program in the database, whatever their attendance status, and writes an audit Task. Check the preview first."));
  const out = h('div');
  const preview = h('button', null, 'Preview') as HTMLButtonElement;
  const run = h('button', { class: 'danger', disabled: true }, 'Clear the fields in the database…') as HTMLButtonElement;
  let armed = false;
  preview.addEventListener('click', () => void act(preview, () => api('previewDeletion', { programId: state.programId }), (r) => {
    out.replaceChildren(describe(r)); run.disabled = false; armed = false; run.textContent = 'Clear the fields in the database…';
  }));
  run.addEventListener('click', () => {
    if (!armed) { armed = true; run.textContent = 'Click again to confirm: this cannot be undone'; return; }
    armed = false; run.textContent = 'Clear the fields in the database…';
    void act(run, () => api('runDeletion', { programId: state.programId }), (r) => { out.replaceChildren(notice('Done.'), describe(r)); run.disabled = true; });
  });
  card.append(h('div', { class: 'row' }, preview, run), out);
  return card;
}

registerView({
  id: 'phase6', title: '6 · Wrap-up', group: 'Tour',
  async render(root) {
    root.appendChild(await checklistCard(6));
    root.appendChild(await feedbackFormCard());
    let info: Info;
    try { info = await api<Info>('feedbackFormInfo', { programId: state.programId }); }
    catch (e) { root.appendChild(notice((e as Error).message, 'err')); return; }
    root.appendChild(await feedbackCard(info));
    root.appendChild(reportCard(info));
    root.appendChild(desktopNote('The follow-up campaigns (thank-you letter, feedback survey) and the mail contacts are not available in the web app.', 'phase6'));
    root.appendChild(deletionCard());
  },
});
