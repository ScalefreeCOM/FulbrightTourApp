import { act, api, clear, h, notice } from './lib';

interface ChatMsg { id: string; senderName: string; text: string; created: string; isBot: boolean; mine: boolean }
interface ChatData { configured: boolean; spaceUrl: string; spaceTitle: string; messages: ChatMsg[]; hint?: string }

function when(iso: string): string {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return '';
  const today = new Date().toDateString() === d.toDateString();
  return today ? d.toLocaleTimeString([], { hour: '2-digit', minute: '2-digit' }) : d.toLocaleString([], { day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });
}

/** The latest messages of the team's Google Chat space and a box to post (as the signed-in user). */
export async function chatCard(): Promise<HTMLElement> {
  const list = h('div', { style: 'max-height:16rem;overflow:auto;display:flex;flex-direction:column;gap:.4rem;margin:.5rem 0' });
  const head = h('div', { class: 'row' }, h('h2', { style: 'margin:0' }, 'Team chat'));
  const box = h('textarea', { placeholder: 'Message the team…', style: 'min-height:3rem' }) as HTMLTextAreaElement;
  const send = h('button', { class: 'primary' }, 'Send to the team') as HTMLButtonElement;
  const refresh = h('button', null, 'Refresh') as HTMLButtonElement;
  const composer = h('div', null, box, h('div', { class: 'row' }, send, h('span', { class: 'small muted' }, 'Posted as you in the team space.')));
  const card = h('div', { class: 'card' }, head, list);

  const render = (d: ChatData): void => {
    clear(list);
    clear(head);
    head.appendChild(h('h2', { style: 'margin:0' }, 'Team chat'));
    if (d.spaceTitle) head.appendChild(h('span', { class: 'small muted' }, d.spaceTitle));
    head.appendChild(h('div', { class: 'spacer' }));
    if (d.configured) {
      head.appendChild(refresh);
      if (d.spaceUrl) head.appendChild(h('a', { class: 'btn', href: d.spaceUrl, target: '_blank', rel: 'noopener' }, 'Open in Google Chat'));
    }
    if (!d.configured) { list.appendChild(notice(d.hint ?? 'No team chat space is set up.', 'warn')); return; }
    if (d.messages.length === 0) list.appendChild(h('p', { class: 'muted small' }, 'No messages yet.'));
    for (const m of d.messages) {
      list.appendChild(h('div', { style: `align-self:${m.mine ? 'flex-end' : 'flex-start'};max-width:85%;background:${m.mine ? '#e4eefa' : 'var(--bg)'};border-radius:10px;padding:.35rem .6rem` },
        h('div', { class: 'small muted' }, `${m.mine ? 'You' : m.senderName} ${when(m.created)}`),
        h('div', { style: 'white-space:pre-wrap' }, m.text)));
    }
    list.scrollTop = list.scrollHeight;
  };

  const load = async (): Promise<void> => {
    try {
      const d = await api<ChatData>('listChatMessages', {});
      render(d);
      if (d.configured && !composer.isConnected) card.appendChild(composer);
    } catch (e) {
      clear(list);
      list.appendChild(notice((e as Error).message, 'err'));
    }
  };

  refresh.addEventListener('click', () => void act(refresh, load));
  send.addEventListener('click', () => void act(send, async () => {
    const text = box.value.trim();
    if (!text) return;
    await api('postToTeam', { text });
    box.value = '';
    await load();
  }));
  await load();
  return card;
}
