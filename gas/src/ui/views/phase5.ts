import { act, api, clear, h, notice, registerView, state, table, toast } from '../lib';
import { checklistCard } from '../checklist';
import { toCsv } from '../../core/text';

/**
 * Phase 5: tour days. The attendance list (attendees by last name, one column per tour day) as a table and a CSV
 * download made in the browser, and the daily plan posted to the team chat.
 */

interface AttendanceList { title: string; headers: string[]; rows: string[][] }

function download(name: string, text: string): void {
  // BOM so that Excel reads the umlauts correctly
  const blob = new Blob(['﻿', text], { type: 'text/csv;charset=utf-8' });
  const url = URL.createObjectURL(blob);
  const a = h('a', { href: url, download: name });
  document.body.appendChild(a);
  a.click();
  a.remove();
  setTimeout(() => URL.revokeObjectURL(url), 1000);
}

const fileName = (title: string): string => `${title.replace(/[^\p{L}\p{N}]+/gu, '-').replace(/^-|-$/g, '') || 'attendance'}.csv`;

registerView({
  id: 'phase5', title: '5 · Tour days', group: 'Tour',
  async render(root) {
    root.appendChild(await checklistCard(5));
    const programId = state.programId;

    // Attendance list
    const listCard = h('div', { class: 'card' }, h('h2', null, 'Attendance list'));
    const listBody = h('div');
    listCard.appendChild(listBody);
    root.appendChild(listCard);

    let withEmergency = false;
    async function loadList(): Promise<void> {
      const data = await api<AttendanceList>('attendanceList', { programId, includeEmergency: withEmergency });
      clear(listBody);
      const emergency = h('input', { type: 'checkbox', checked: withEmergency }) as HTMLInputElement;
      emergency.addEventListener('change', () => { withEmergency = emergency.checked; void loadList().catch((e) => toast((e as Error).message, 8000)); });
      const csv = h('button', { class: 'primary' }, 'Download CSV') as HTMLButtonElement;
      csv.disabled = data.rows.length === 0;
      csv.addEventListener('click', () => download(fileName(data.title), toCsv([data.headers, ...data.rows], ';')));
      const print = h('button', null, 'Print') as HTMLButtonElement;
      print.addEventListener('click', () => window.print());
      listBody.appendChild(h('p', { class: 'small muted' }, `${data.rows.length} attending. The CSV opens in Excel or Google Sheets; the day columns are empty for ticking off.`));
      listBody.appendChild(h('div', { class: 'row' }, csv, print, h('label', null, emergency, ' Include emergency contacts (keep this list safe)')));
      listBody.appendChild(data.rows.length === 0 ? h('p', { class: 'muted' }, 'No attending members yet.') : table(data.headers, data.rows));
    }
    try { await loadList(); } catch (e) { listBody.appendChild(notice((e as Error).message, 'err')); }

    // Daily plan to the team chat
    const chat = h('div', { class: 'card' }, h('h2', null, 'Team chat'));
    const post = h('button', null, 'Post today’s plan to the team chat') as HTMLButtonElement;
    const preview = h('div');
    post.addEventListener('click', () => {
      void act(post, async () => {
        clear(preview);
        let plan: { text: string };
        try { plan = await api<{ text: string }>('todaysPlan', { programId }); } catch (e) { throw new Error(`The plan could not be prepared: ${(e as Error).message}`); }
        if (!plan?.text) throw new Error('There is nothing planned for today.');
        preview.appendChild(h('pre', { class: 'small' }, plan.text));
        if (!confirm('Post this plan to the team chat now?')) return null;
        try { await api('postToTeam', { text: plan.text }); } catch (e) { throw new Error(`The plan could not be posted: ${(e as Error).message}`); }
        return plan.text;
      }, (r) => (r ? 'Posted to the team chat' : undefined));
    });
    chat.append(h('p', { class: 'small muted' }, 'Posts the programme of today to the team chat space set up under Settings.'), h('div', { class: 'row' }, post), preview);
    root.appendChild(chat);
  },
});
