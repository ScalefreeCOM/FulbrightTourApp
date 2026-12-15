import type { HandlerMap } from './registry';
import { coreApi } from './coreApi';
import { programApi } from './programApi';
import { hostApi } from './hostApi';
import { membersApi } from './membersApi';
import { agendaApi } from './agendaApi';
import { feedbackApi } from './feedbackApi';
import { inboxApi } from './inboxApi';
import { assistantApi } from './assistantApi';
import { chatApi } from './chatApi';

/** Every function the page can call. A name may exist only once. */
const parts: [string, HandlerMap][] = [
  ['core', coreApi], ['program', programApi], ['host', hostApi], ['members', membersApi], ['agenda', agendaApi],
  ['feedback', feedbackApi], ['inbox', inboxApi], ['assistant', assistantApi], ['chat', chatApi],
];

export const handlers: HandlerMap = {};
for (const [part, map] of parts) {
  for (const [name, fn] of Object.entries(map)) {
    if (Object.prototype.hasOwnProperty.call(handlers, name)) throw new Error(`Duplicate handler "${name}" (in ${part})`);
    handlers[name] = fn;
  }
}
