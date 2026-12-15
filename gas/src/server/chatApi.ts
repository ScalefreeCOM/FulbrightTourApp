import { AppError } from '../platform';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';
import { GoogleChat } from '../services/googleChat';
import { MAX_CHAT_TEXT, spaceName, webUrl } from '../core/teamChat';

/** Team chat (Google Chat space of the team). Reads and posts as the signed-in user. */

const SETUP_HINT = 'No team chat space is set up. An administrator enters it under Settings → Organisation (Team chat space).';

function configuredSpace(ctx: Ctx): string {
  return spaceName(ctx.config.googleChatSpace);
}

export const chatApi: HandlerMap = {
  /** The latest messages of the team space, oldest first; `configured: false` when no space is set. */
  listChatMessages: (ctx, args) => {
    const space = configuredSpace(ctx);
    if (!space) return { configured: false, space: '', spaceUrl: '', spaceTitle: '', messages: [], hint: SETUP_HINT };
    const chat = new GoogleChat(ctx.platform);
    const max = Math.min(Math.max(Number(args?.max) || 30, 1), 100);
    const raw = chat.messages(space, max);
    const me = chat.myUserId(space);
    const ids = [...new Set(raw.filter((m) => !m.isBot && !m.senderName && m.senderId).map((m) => m.senderId))].slice(0, 20);
    const names = new Map(ids.map((id) => [id, chat.personName(id)]));
    let title = '';
    try { title = chat.space(space).name; } catch { /* the title is optional */ }
    return {
      configured: true, space, spaceUrl: webUrl(space), spaceTitle: title === space ? '' : title,
      messages: raw.map((m) => ({ ...m, senderName: m.senderName || names.get(m.senderId) || (m.isBot ? 'Bot' : 'Team member'), mine: me !== '' && m.senderId === me })),
    };
  },

  /** Posts a message to the team space as the signed-in user. */
  postToTeam: (ctx, args) => {
    const text = need(args, 'text').trim();
    if (text === '') throw new AppError('Write a message first.');
    if (text.length > MAX_CHAT_TEXT) throw new AppError(`The message is too long (${text.length} of ${MAX_CHAT_TEXT} characters).`);
    const space = configuredSpace(ctx);
    if (!space) throw new AppError(SETUP_HINT);
    const m = new GoogleChat(ctx.platform).post(space, text);
    ctx.platform.log('postToTeam: message posted');
    return { posted: true, id: m?.id ?? '' };
  },

  /** Spaces the user belongs to (to find the id for the configuration). */
  listChatSpaces: (ctx) => ({ spaces: new GoogleChat(ctx.platform).spaces(), current: configuredSpace(ctx) }),
};
