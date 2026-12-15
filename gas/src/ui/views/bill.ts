import { api, clear, h, notice, registerView, state, toast } from '../lib';
import { trimHistory } from '../../core/bill/conversation';
import type { ChangeRow, ChatMessage, DisplayItem, PendingApproval } from '../../core/bill/types';

/**
 * Bill, the assistant: a chat with tools. The conversation is kept here on the page (and sent back with every call, because the
 * server stores nothing); it is gone when the page is closed or "New chat" is pressed. Changes need a click on an approval
 * card, and the read-only switch (on by default) blocks them altogether. Text goes in through textContent only.
 */

interface BillStatus {
  provider: string; aiConfigured: boolean; stripeMode: 'test' | 'live' | null; greeting: string; suggestions: string[];
  integrations: { id: string; name: string; connected: boolean; detail: string }[];
}
interface SendResult {
  messages: ChatMessage[]; items: DisplayItem[]; pendingApprovals: PendingApproval[]; done: boolean;
  end: 'completed' | 'approval' | 'roundLimit' | 'timeLimit' | 'refused' | 'truncated' | 'failed'; error?: string;
}

const uuid = (): string => (typeof crypto !== 'undefined' && 'randomUUID' in crypto ? crypto.randomUUID() : String(Date.now()) + Math.random().toString(16).slice(2));

/** Kept while the page is open, so switching screens does not lose the chat. */
const chat = {
  id: uuid(),
  history: [] as ChatMessage[],
  items: [] as DisplayItem[],
  pending: [] as PendingApproval[],
  decisions: {} as Record<string, 'approved' | 'rejected'>,
  readOnly: true,
  more: false,
  error: '',
  busy: false,
};

function reset(): void {
  chat.id = uuid(); chat.history = []; chat.items = []; chat.pending = []; chat.decisions = {}; chat.more = false; chat.error = '';
}

const bubble = (item: DisplayItem): HTMLElement => {
  if (item.kind === 'user') {
    return h('div', { style: 'align-self:flex-end;max-width:85%;background:var(--accent);color:var(--accent-ink);border-radius:12px;padding:.5rem .8rem;white-space:pre-wrap' }, item.text);
  }
  if (item.kind === 'bill') {
    return h('div', { style: 'align-self:flex-start;max-width:90%;background:var(--bg);border:1px solid var(--line);border-radius:12px;padding:.5rem .8rem;white-space:pre-wrap' }, item.text);
  }
  return h('div', { class: `small ${item.isError ? 'err' : 'muted'}`, style: 'align-self:flex-start;padding-left:.4rem' },
    `${item.isError ? '✕' : '✓'} ${item.summary}`,
    item.links.filter((l) => /^https:\/\//.test(l.url)).slice(0, 6).map((l) => [' · ', h('a', { href: l.url, target: '_blank', rel: 'noopener' }, l.title)]));
};

const changeCell = (r: ChangeRow): string => (r.old !== undefined || r.new !== undefined ? `${r.old ?? '—'} → ${r.new ?? '—'}` : '');

registerView({
  id: 'bill', title: 'Bill (assistant)', group: 'Tools',
  async render(root) {
    const status = await api<BillStatus>('billStatus');

    const transcript = h('div', { style: 'display:flex;flex-direction:column;gap:.5rem;max-height:60vh;min-height:12rem;overflow:auto;padding:.25rem' });
    const approvals = h('div');
    const note = h('div');
    const input = h('textarea', { rows: 3, placeholder: 'Ask Bill about the tour, its host visits, payments or documents…', style: 'min-height:4rem' }) as HTMLTextAreaElement;
    const sendBtn = h('button', { class: 'primary' }, 'Send') as HTMLButtonElement;
    const continueBtn = h('button', null, 'Continue') as HTMLButtonElement;

    function paint(): void {
      clear(transcript);
      if (!chat.items.length && !chat.pending.length) {
        transcript.appendChild(bubble({ kind: 'bill', text: status.greeting }));
        transcript.appendChild(h('div', { class: 'row' }, status.suggestions.map((s) => h('button', { class: 'small', onClick: () => { input.value = s; input.focus(); } }, s))));
      }
      for (const it of chat.items) transcript.appendChild(bubble(it));
      if (chat.busy) transcript.appendChild(h('div', { class: 'small muted' }, 'Bill is working… (this can take up to a few minutes)'));
      transcript.scrollTop = transcript.scrollHeight;

      clear(approvals);
      for (const p of chat.pending) approvals.appendChild(card(p));

      clear(note);
      if (chat.error) note.appendChild(notice(chat.error, 'err'));
      if (chat.more && !chat.pending.length && !chat.busy) {
        note.appendChild(h('div', { class: 'notice' }, 'Bill has not finished yet (a request can run only a few minutes). ', continueBtn));
      }
      sendBtn.disabled = chat.busy;
      continueBtn.disabled = chat.busy;
    }

    function card(p: PendingApproval): HTMLElement {
      const decided = chat.decisions[p.id];
      const approve = h('button', { class: 'primary', disabled: !!decided || chat.busy, onClick: () => decide(p, 'approved') }, 'Approve');
      const reject = h('button', { disabled: !!decided || chat.busy, onClick: () => decide(p, 'rejected') }, 'Reject');
      return h('div', { class: 'card', style: 'border-left:4px solid var(--warn)' },
        h('h3', null, p.title),
        p.rows.length ? h('table', null,
          h('thead', null, h('tr', null, ['Record', 'Field', 'Change'].map((x) => h('th', null, x)))),
          h('tbody', null, p.rows.slice(0, 60).map((r) => h('tr', null, h('td', null, `${r.object}: ${r.record}`), h('td', null, r.field ?? ''), h('td', null, changeCell(r)))))) : null,
        p.rows.length > 60 ? h('p', { class: 'small muted' }, `… and ${p.rows.length - 60} more rows`) : null,
        p.warnings.map((w) => h('p', { class: 'small warn' }, w)),
        h('div', { class: 'row' }, approve, reject, decided ? h('span', { class: `pill ${decided === 'approved' ? 'ok' : ''}` }, decided === 'approved' ? 'Approved' : 'Rejected') : null));
    }

    function decide(p: PendingApproval, d: 'approved' | 'rejected'): void {
      chat.decisions[p.id] = d;
      if (chat.pending.every((x) => chat.decisions[x.id])) {
        const approvalsList = chat.pending.map((x) => ({ id: x.id, decision: chat.decisions[x.id], planHash: x.planHash }));
        void run('', approvalsList);
      } else paint();
    }

    async function run(text: string, approvalsList: { id: string; decision: string; planHash: string }[] = []): Promise<void> {
      if (chat.busy) return;
      chat.busy = true; chat.error = ''; chat.more = false;
      if (text) { chat.items.push({ kind: 'user', text }); chat.pending = []; chat.decisions = {}; }
      chat.history = trimHistory(chat.history, 150_000);
      paint();
      try {
        const r = await api<SendResult>('billSend', {
          programId: state.programId, conversationId: chat.id, text, history: chat.history, approvals: approvalsList, readOnly: chat.readOnly,
        });
        chat.history.push(...r.messages);
        chat.items.push(...r.items);
        chat.pending = r.pendingApprovals; chat.decisions = {};
        chat.more = !r.done && r.pendingApprovals.length === 0;
        if (r.error) chat.error = r.error;
        if (r.end === 'refused') chat.error = 'The AI declined to answer this request.';
        if (r.end === 'truncated') chat.error = "Bill's answer was cut off because it was too long. Ask for a shorter or narrower answer.";
        if (r.end === 'failed' && !r.error) chat.error = 'Bill could not finish. Please try again.';
      } catch (e) {
        chat.error = (e as Error).message;
        if (approvalsList.length) toast('The decisions could not be sent. The cards are still open.', 6000);
      } finally {
        chat.busy = false;
        paint();
      }
    }

    sendBtn.addEventListener('click', () => {
      const text = input.value.trim();
      if (!text) return;
      input.value = '';
      void run(text);
    });
    continueBtn.addEventListener('click', () => void run(''));
    input.addEventListener('keydown', (e) => { if (e.key === 'Enter' && (e.ctrlKey || e.metaKey)) { e.preventDefault(); sendBtn.click(); } });

    // Header: connected tools, read-only switch, new chat.
    const toggle = h('input', { type: 'checkbox', checked: chat.readOnly, onChange: (e: Event) => {
      chat.readOnly = (e.target as HTMLInputElement).checked;
      toast(chat.readOnly ? 'Read-only: Bill cannot change anything.' : 'Changes allowed: each change still needs your approval.');
    } }) as HTMLInputElement;
    const newChat = h('button', { onClick: () => { if (chat.busy) return; reset(); paint(); } }, 'New chat');
    const header = h('div', { class: 'card' },
      h('div', { class: 'row' },
        h('label', { style: 'display:flex;gap:.4rem;align-items:center;margin:0;color:var(--ink)' }, toggle, 'Read-only (Bill can look things up, not change them)'),
        h('div', { class: 'spacer' }), newChat),
      h('div', { class: 'row' }, h('span', { class: 'small muted' }, `AI: ${status.provider}`),
        status.integrations.map((i) => h('span', { class: `pill ${i.connected ? 'ok' : 'warn'}`, title: i.detail }, `${i.name}: ${i.connected ? 'connected' : 'not connected'}`)),
        status.stripeMode ? h('span', { class: `pill ${status.stripeMode === 'live' ? 'warn' : ''}` }, `Stripe ${status.stripeMode} mode`) : null),
      h('div', { class: 'small muted' }, 'The conversation stays on this page only; closing it erases it. Prompts and answers are recorded as activities on the selected program, as in the desktop app.'));

    root.appendChild(header);
    if (!status.aiConfigured) root.appendChild(notice(`No ${status.provider} API key is set up yet. An administrator can add it under Settings → Shared API keys.`, 'warn'));
    root.appendChild(h('div', { class: 'card' }, transcript, approvals, note));
    root.appendChild(h('div', { class: 'card' }, input, h('div', { class: 'row' }, sendBtn, h('span', { class: 'small muted' }, 'Ctrl+Enter sends'))));
    paint();
  },
});
