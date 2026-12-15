import { act, api, h, notice, state } from './lib';

interface FormInfo {
  hasForm: boolean; formUrl: string; responsesUrl: string; reportExternal: string; reportInternal: string; hasFolder: boolean;
  templateConfigured: boolean; reportTemplateConfigured: boolean; aiConfigured: boolean; aiName: string;
}

interface FillResult { filled: string[]; waiting: string[]; nothingToFill?: boolean }

const link = (href: string, text: string): HTMLElement => h('a', { href, target: '_blank', rel: 'noopener' }, text);

function fillReport(box: HTMLElement, r: FillResult): void {
  box.replaceChildren();
  if (r.filled.length) box.appendChild(notice('Filled in: ' + r.filled.join('; ')));
  if (r.waiting.length) box.appendChild(notice('Still open: ' + r.waiting.join('; '), 'warn'));
  if (!r.filled.length && !r.waiting.length) box.appendChild(notice('Nothing to fill: the form has no placeholders (see the README for {{city}}, {{visits}} …).'));
}

/** "Create feedback form from template": each tour gets its own copy of the feedback form template in the tour folder; the
 * link is saved on the program. Also fills the tour into an existing form (only while it has no responses). */
export async function feedbackFormCard(): Promise<HTMLElement> {
  const card = h('div', { class: 'card' }, h('h2', null, 'Feedback form'),
    h('p', { class: 'small muted' }, 'Each tour gets its own copy of the feedback form template in the tour folder; the link is saved on the program in the database. Quotes are only used from attendees who agreed in the form to be quoted.'));
  const result = h('div');
  let info: FormInfo;
  try { info = await api<FormInfo>('feedbackFormInfo', { programId: state.programId }); }
  catch (e) { card.appendChild(notice((e as Error).message, 'err')); return card; }

  if (!info.hasForm) {
    const create = h('button', { class: 'primary', disabled: !info.templateConfigured || !info.hasFolder }, 'Create feedback form') as HTMLButtonElement;
    create.addEventListener('click', () => void act(create, () => api<FillResult & { created: boolean; url: string }>('createFeedbackForm', { programId: state.programId }), (r) => {
      fillReport(result, r);
      result.appendChild(h('p', null, link(r.url, 'Open the form to check it')));
      return r.created ? 'Feedback form created and linked to the program' : 'This program already has a feedback form';
    }));
    card.appendChild(h('div', { class: 'row' }, create));
    if (!info.templateConfigured) card.appendChild(notice('No feedback form template is set up yet (an administrator chooses it in Settings → Organisation).', 'warn'));
    else if (!info.hasFolder) card.appendChild(notice('Create the tour folder first (Setup phase).', 'warn'));
  } else {
    card.appendChild(notice('Before sending: check the form. The app fills in the tour\'s details ({{city}}, {{tour}}, {{dates}} …) and one row or question per confirmed visit ({{visits}}, {{visit}}); everything else is the template\'s text. Fill in again after more visits are confirmed.', 'warn'));
    const fill = h('button', null, 'Fill tour into form') as HTMLButtonElement;
    fill.addEventListener('click', () => void act(fill, () => api<FillResult>('fillFeedbackForm', { programId: state.programId }), (r) => { fillReport(result, r); return 'Form updated'; }));
    card.appendChild(h('div', { class: 'row' }, fill, link(info.formUrl, 'Edit form')));
  }
  if (info.responsesUrl) card.appendChild(h('p', { class: 'small' }, link(info.responsesUrl, 'Responses sheet')));
  card.appendChild(result);
  return card;
}
