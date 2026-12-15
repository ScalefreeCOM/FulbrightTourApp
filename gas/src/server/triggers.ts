import { createGasPlatform } from '../gasPlatform';
import { HttpError } from '../platform';
import { createCtx } from './registry';
import type { Ctx } from './registry';
import { PROP_INBOX, buildScanCtx, scanChunk } from './inboxApi';

/**
 * The inbox scan as a time-driven trigger. It runs as the user who installed it (their Gmail, their Salesforce sign-in),
 * with the same cursor logic as the page: chunks of a few messages, resumed on the next run when the time is used up.
 * Stored in User Properties: the program id, the cursor (a Gmail page token and counters) and the ids of messages that
 * were handled already (ids only, capped; never mail contents). Replies are only ever created as Gmail drafts.
 *
 * Expose in main.ts: scanInboxTrigger, installInboxTrigger, removeInboxTrigger (Object.assign(globalThis, …)).
 */

const HANDLER = 'scanInboxTrigger';
/** Leaves a wide margin below the 6-minute execution limit. */
const BUDGET_MS = 240_000;
const LOCK_MS = 10 * 60 * 1000;

export interface TriggerRun { skipped: boolean; chunks: number; messages: number; done: boolean }

/** One trigger run: scans chunks until the time budget is used or the inbox is done. Testable with the fake platform. */
export function runTriggerScan(ctx: Ctx, budgetMs = BUDGET_MS): TriggerRun {
  const p = ctx.platform;
  const props = p.userProps;
  const started = p.now().getTime();
  const lock = Number(props.get(PROP_INBOX.running) ?? 0);
  if (lock && started - lock < LOCK_MS) return { skipped: true, chunks: 0, messages: 0, done: false };
  props.set(PROP_INBOX.running, String(started));
  const run: TriggerRun = { skipped: false, chunks: 0, messages: 0, done: false };
  try {
    const sc = buildScanCtx(ctx, props.get(PROP_INBOX.program) ?? '');
    let cursor = props.get(PROP_INBOX.cursor) ?? '';
    const deadline = started + budgetMs;
    while (p.now().getTime() < deadline) {
      let out;
      try { out = scanChunk(sc, cursor, { deadline }); }
      catch (e) {
        // an old Gmail page token is rejected: start again from the newest mail on the next run
        if (e instanceof HttpError && e.status === 400 && cursor !== '') { props.remove(PROP_INBOX.cursor); break; }
        throw e;
      }
      run.chunks++;
      run.messages += out.scanned;
      cursor = out.cursor;
      if (out.remaining === 0) { props.remove(PROP_INBOX.cursor); run.done = true; break; }
      props.set(PROP_INBOX.cursor, cursor);
      if (out.scanned === 0) break;
    }
    p.log(`scanInboxTrigger: ${run.messages} messages in ${run.chunks} chunks${run.done ? ', inbox done' : ', to be continued'}`);
    return run;
  } finally {
    props.remove(PROP_INBOX.running);
  }
}

/** The function the time-driven trigger calls. */
export function scanInboxTrigger(): void {
  runTriggerScan(createCtx(createGasPlatform()));
}

/**
 * Run once from the Apps Script editor by the person whose mailbox is scanned: scans every 15 minutes. `programId`
 * (the Campaign id) tells the assistant which tour the replies are about; without it the program last used in the
 * page's Inbox screen is taken.
 */
export function installInboxTrigger(programId?: string): void {
  const platform = createGasPlatform();
  removeInboxTrigger();
  if (programId) platform.userProps.set(PROP_INBOX.program, programId);
  ScriptApp.newTrigger(HANDLER).timeBased().everyMinutes(15).create();
  console.log('Inbox trigger installed (every 15 minutes).');
}

export function removeInboxTrigger(): void {
  for (const t of ScriptApp.getProjectTriggers()) if (t.getHandlerFunction() === HANDLER) ScriptApp.deleteTrigger(t);
}
