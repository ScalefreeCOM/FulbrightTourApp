import { api, h, notice, progressBar, registerView, showDate, state } from '../lib';
import { chatCard } from '../chatPanel';

interface Overview {
  program: { id: string; name: string; start: string; end: string; city: string };
  checklistAvailable: boolean;
  phases: { id: number; title: string; from: string; to: string; done: number; total: number; progress: number }[];
  metrics: {
    attendees: number | null; incompletePassports: number | null; hostVisits: { status: string; count: number }[];
    hostVisitsTotal: number | null; openTasks: number; overdueTasks: number;
  };
  upcoming: { id: string; phase: number; title: string; dueDate: string }[];
  recordUrl: string;
}

const count = (n: number | null): string => (n === null ? 'not available' : String(n));

function open(screen: string): void { (document.getElementById(`nav-${screen}`) as HTMLButtonElement | null)?.click(); }

function statusRows(rows: [string, string][]): HTMLElement {
  return h('div', null, rows.map(([k, v]) => h('div', { class: 'row', style: 'justify-content:space-between;margin:.2rem 0' }, h('span', { class: 'muted' }, k), h('strong', null, v))));
}

registerView({
  id: 'overview', title: 'Overview', group: 'Tour',
  async render(root) {
    const o = await api<Overview>('getOverview', { programId: state.programId });
    const p = o.program;
    root.appendChild(h('div', { class: 'card' },
      h('h2', null, p.name),
      h('p', { class: 'muted' }, `${p.city || 'City not set'} · ${showDate(p.start)} – ${showDate(p.end)}`),
      o.recordUrl ? h('a', { href: o.recordUrl, target: '_blank', rel: 'noopener' }, 'Open in Salesforce') : null));

    if (!o.checklistAvailable) root.appendChild(notice('The checklist field is not deployed in Salesforce yet, so progress cannot be shown. An administrator can check the fields in Setup.', 'warn'));

    root.appendChild(h('div', { class: 'card' }, h('h2', null, 'Timeline'),
      h('table', null, h('tbody', null, o.phases.map((ph) => {
        const tr = h('tr', { style: 'cursor:pointer', onClick: () => open(`phase${ph.id}`) },
          h('td', null, `${ph.id} · ${ph.title}`),
          h('td', { class: 'small muted' }, ph.from ? `${showDate(ph.from)} – ${showDate(ph.to)}` : ''),
          h('td', { style: 'width:30%' }, progressBar(ph.progress)),
          h('td', { class: 'small muted' }, ph.total ? `${ph.done}/${ph.total}` : '—'));
        return tr;
      })))));

    const m = o.metrics;
    const upcoming = h('div', { class: 'card' }, h('h2', null, 'Next 14 days'),
      o.upcoming.length === 0 ? h('p', { class: 'muted' }, 'Nothing due.')
        : h('table', null, h('tbody', null, o.upcoming.map((t) => h('tr', null, h('td', { class: 'small' }, showDate(t.dueDate)), h('td', null, t.title))))));
    const status = h('div', { class: 'card' }, h('h2', null, 'Tour status'),
      statusRows([
        ['Attendees', count(m.attendees)],
        ['Attendees with incomplete ID data', count(m.incompletePassports)],
        ['Host visits', count(m.hostVisitsTotal)],
        ...m.hostVisits.map((v): [string, string] => [`  ${v.status}`, String(v.count)]),
        ['Open tasks', String(m.openTasks)],
        ['Overdue tasks', String(m.overdueTasks)],
      ]));
    root.appendChild(h('div', { class: 'grid2' }, upcoming, status));
    try { root.appendChild(await chatCard()); } catch { /* team chat is optional */ }
  },
});
