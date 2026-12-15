import { act, api, h, notice, registerView, state, table } from '../lib';

interface Item {
  title: string; kind: string; start: string; end: string; location: string; details: string; tentative?: boolean; opportunityId?: string;
}
interface AgendaData {
  programName: string; timeZone: string; items: Item[]; visitsWithoutTime: number; agendaUrl: string;
}
interface SyncResult {
  calendar: string; google: { updated: number; removed: number }; salesforce: { updated: number; removed: number }; errors: string[];
}

const fmt = (tz: string, o: Intl.DateTimeFormatOptions) => new Intl.DateTimeFormat('en-GB', { timeZone: tz, ...o });

/** Items grouped by calendar day in the program's time zone. */
function byDay(items: Item[], tz: string): { label: string; items: Item[] }[] {
  const key = fmt(tz, { year: 'numeric', month: '2-digit', day: '2-digit' });
  const label = fmt(tz, { weekday: 'long', day: 'numeric', month: 'long', year: 'numeric' });
  const groups = new Map<string, { label: string; items: Item[] }>();
  for (const i of items) {
    const d = new Date(i.start);
    const k = key.format(d).split('/').reverse().join('-');
    if (!groups.has(k)) groups.set(k, { label: label.format(d), items: [] });
    groups.get(k)!.items.push(i);
  }
  return [...groups.entries()].sort((a, b) => a[0].localeCompare(b[0])).map(([, g]) => g);
}

function agendaTable(data: AgendaData): HTMLElement {
  const hm = fmt(data.timeZone, { hour: '2-digit', minute: '2-digit', hour12: false });
  const box = h('div');
  if (data.items.length === 0) {
    box.appendChild(h('p', { class: 'muted' }, 'No host visits with a time yet. Enter the visit times on the Opportunities in Salesforce (or in Host Outreach).'));
    return box;
  }
  for (const g of byDay(data.items, data.timeZone)) {
    box.appendChild(h('h3', null, g.label));
    box.appendChild(table(['Time', 'Programme', 'Location', 'Status'], g.items.map((i) => [
      `${hm.format(new Date(i.start))} – ${hm.format(new Date(i.end))}`,
      h('span', null, h('strong', null, i.title), i.details ? h('div', { class: 'small muted' }, i.details.replace(/\n/g, ' · ')) : null),
      i.location,
      i.tentative
        ? h('span', { class: 'pill warn', title: 'The visit is not confirmed yet: tentative in Google Calendar' }, 'tentative')
        : h('span', { class: 'pill ok' }, 'confirmed'),
    ])));
  }
  return box;
}

const openLink = (href: string, text: string): HTMLElement => h('a', { href, target: '_blank', rel: 'noopener' }, text);

registerView({
  id: 'agenda', title: 'Agenda', group: 'Tour',
  async render(root) {
    const programId = state.programId;
    const content = h('div');
    const out = h('div');

    async function load(): Promise<void> {
      content.replaceChildren(h('p', { class: 'muted' }, 'Loading the agenda…'));
      try {
        const data = await api<AgendaData>('agendaItems', { programId });
        content.replaceChildren(
          data.visitsWithoutTime > 0 ? notice(`${data.visitsWithoutTime} host visit${data.visitsWithoutTime === 1 ? ' has' : 's have'} no time yet.`, 'warn') : '',
          agendaTable(data),
          data.agendaUrl ? h('p', null, openLink(data.agendaUrl, 'Open the agenda presentation')) : '');
      } catch (e) { content.replaceChildren(notice((e as Error).message, 'err')); }
    }

    const reload = h('button', null, 'Update from host visits') as HTMLButtonElement;
    reload.addEventListener('click', () => void act(reload, load));

    const sync = h('button', { class: 'primary' }, 'Update calendars') as HTMLButtonElement;
    sync.addEventListener('click', () => void act(sync, () => api<SyncResult>('syncCalendar', { programId }), (r) => {
      out.replaceChildren(notice(`Google Calendar (${r.calendar}): ${r.google.updated} updated, ${r.google.removed} removed · Salesforce Events: ${r.salesforce.updated} updated, ${r.salesforce.removed} removed`, r.errors.length ? 'warn' : ''));
      if (r.errors.length) out.appendChild(notice(r.errors.join(' | '), 'err'));
    }));

    const slides = h('button', null, 'Create agenda slides') as HTMLButtonElement;
    slides.addEventListener('click', () => void act(slides, () => api<{ url: string; entries: number }>('generateAgendaSlides', { programId }), (r) => {
      out.replaceChildren(notice(`Agenda created with ${r.entries} entries. The previous one is kept, renamed "previous version".`), h('p', null, openLink(r.url, 'Open the new agenda')));
      void load();
    }));

    const today = h('button', null, "Post today's plan to the team chat") as HTMLButtonElement;
    today.addEventListener('click', () => void act(today, async () => {
      const plan = await api<{ text: string; count: number }>('todaysPlan', { programId });
      if (plan.count === 0) return 'No agenda items today.';
      await api('postToTeam', { text: plan.text });
      return 'Posted to the team chat.';
    }, (msg) => msg));

    root.append(
      h('div', { class: 'card' }, h('h2', null, 'Agenda'),
        h('p', { class: 'small muted' }, 'Every host visit with a time that is not declined is an agenda entry: confirmed ones as fixed, the others as tentative. Entries follow the database (Opportunities): change times and places there. Calendar guests are set in Settings.'),
        h('div', { class: 'row' }, reload, sync, slides, today), out, content),
    );
    await load();
  },
});
