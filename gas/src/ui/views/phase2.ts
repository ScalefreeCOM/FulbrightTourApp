import { act, api, h, notice, registerView, state } from '../lib';
import { checklistCard } from '../checklist';

interface Info {
  program: { agendaDocument?: string; knowledgeBase?: string };
  defaultKnowledgeBase: string;
}

function open(screen: string): void { (document.getElementById(`nav-${screen}`) as HTMLButtonElement | null)?.click(); }

function agendaCard(info: Info): HTMLElement {
  const link = info.program.agendaDocument;
  return h('div', { class: 'card' }, h('h2', null, 'Agenda'),
    h('div', { class: 'row' },
      link ? h('a', { href: link, target: '_blank', rel: 'noopener' }, 'Open agenda document') : h('span', { class: 'muted' }, 'No agenda document yet (create the tour folder in Phase 0).'),
      h('div', { class: 'spacer' }),
      h('button', { onClick: () => open('agenda') }, 'Edit agenda')));
}

function knowledgeBaseCard(info: Info): HTMLElement {
  const card = h('div', { class: 'card' }, h('h2', null, 'Knowledge base for the email assistant'),
    h('p', { class: 'small muted' }, 'Confirmed facts (meeting points, dress code, documents, costs …) the assistant may use when answering attendees. By default all programs share one document; a program can point to its own.'));
  const render = (url: string): void => {
    card.querySelectorAll('.kb').forEach((e) => e.remove());
    const input = h('input', { type: 'text', placeholder: 'https://docs.google.com/document/d/…', style: 'flex:1;min-width:16rem', value: url }) as HTMLInputElement;
    const save = h('button', { class: 'primary' }, 'Save to program') as HTMLButtonElement;
    const shared = h('button', null, 'Use shared default') as HTMLButtonElement;
    shared.addEventListener('click', () => { input.value = info.defaultKnowledgeBase; });
    save.addEventListener('click', () => void act(save, () => api<{ url: string }>('setProgramLinkValue', { programId: state.programId, key: 'knowledgeBase', url: input.value }),
      (r) => { info.program.knowledgeBase = r.url; render(r.url); return 'Knowledge base saved to the program.'; }));
    card.appendChild(h('div', { class: 'kb' },
      h('div', { class: 'row' },
        url ? h('a', { href: url, target: '_blank', rel: 'noopener' }, 'Open knowledge base document') : h('span', { class: 'muted' }, 'No knowledge base linked.'),
        url && url !== info.defaultKnowledgeBase ? h('span', { class: 'pill' }, 'program-specific') : null),
      h('div', { class: 'row' }, input, shared, save)));
  };
  render(info.program.knowledgeBase ?? '');
  return card;
}

registerView({
  id: 'phase2', title: '2 · Program & promotion', group: 'Tour',
  async render(root) {
    const [info, checklist] = await Promise.all([api<Info>('getProgram', { programId: state.programId }), checklistCard(2)]);
    root.appendChild(h('p', { class: 'muted' }, 'Tentative and final agenda, flyer, two marketing waves, FAQ for the email assistant.'));
    root.appendChild(checklist);
    root.appendChild(agendaCard(info));
    root.appendChild(knowledgeBaseCard(info));
    root.appendChild(notice('Flyers, marketing material and the registration form are kept as links in the desktop app; they are not shown here.'));
  },
});
