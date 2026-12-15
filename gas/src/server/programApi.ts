import { AppError, HttpError } from '../platform';
import { PHASES } from '../core/types';
import type { PhaseId, TaskItem } from '../core/types';
import { PHASE_WINDOWS, dayString, dueDate, isDay, phaseProgress, phaseWindow } from '../core/phasePlan';
import { Drive } from '../services/drive';
import { loadProgram } from '../services/salesforceProgram';
import type { ProgramLinkKey } from '../services/salesforceProgram';
import * as setup from '../services/salesforceSetup';
import { need } from './registry';
import type { Ctx, HandlerMap } from './registry';

/** Program list, overview, setup (program, tour folder, checklist), checklist tasks, program links and the schema check. */

const text = (args: any, key: string): string => (typeof args?.[key] === 'string' ? args[key] : '');
const programId = (args: any): string => setup.requireSfId(need(args, 'programId'), 'program');

function phaseArg(v: unknown): PhaseId {
  if (typeof v !== 'number' || !Number.isInteger(v) || v < 0 || v > 6) throw new AppError('Unknown phase.');
  return v as PhaseId;
}

/** What went wrong, in words that are safe to show (no data). */
const reason = (e: unknown): string => (e instanceof AppError || e instanceof HttpError ? e.message : 'unexpected error');

/** Checklist and tour folder for a program that was just created or copied. A problem here does not undo the program. */
function setUpNewProgram(ctx: Ctx, id: string): { tasksCreated: number; folder: boolean; problems: string[] } {
  const problems: string[] = [];
  let tasksCreated = 0, folder = false;
  try {
    const r = setup.createDefaultChecklist(ctx.sf, id);
    tasksCreated = r.created; problems.push(...r.failed.map((f) => `Checklist: ${f}`));
  } catch (e) { problems.push(`Checklist: ${reason(e)}`); }
  try { setup.setUpTourFolder(ctx.sf, new Drive(ctx.platform), ctx.config, id); folder = true; } catch (e) { problems.push(`Tour folder: ${reason(e)}`); }
  return { tasksCreated, folder, problems };
}

function programInfo(ctx: Ctx, id: string) {
  const program = loadProgram(ctx.sf, id);
  const { driveFolder, agendaDocument, knowledgeBase, feedbackForm, feedbackResponses, reportExternal, reportInternal } = program;
  return {
    program, checklistAvailable: setup.checklistAvailable(ctx.sf),
    links: { driveFolder, agendaDocument, knowledgeBase, feedbackForm, feedbackResponses, reportExternal, reportInternal },
    defaultKnowledgeBase: ctx.config.knowledgeBaseURL,
    recordUrl: ctx.sf.recordURL(id),
  };
}

export const programApi: HandlerMap = {
  /** Study Tour programs with a start date, newest first. */
  listPrograms: (ctx) => setup.listPrograms(ctx.sf),

  /** The program record with its links, for the Setup and Program screens. */
  getProgram: (ctx, args) => programInfo(ctx, programId(args)),

  /** Everything the Overview screen shows. */
  getOverview: (ctx, args) => {
    const id = programId(args);
    const info = programInfo(ctx, id);
    const { program } = info;
    const available = info.checklistAvailable;
    const tasks = available ? setup.listTasks(ctx.sf, id) : [];
    const today = dayString(ctx.platform.now().getTime());
    const start = isDay(program.start) ? program.start : '', end = isDay(program.end) ? program.end : start;
    const phases = PHASES.map((p) => {
      const w = start ? phaseWindow(p.id as PhaseId, start, end) : ['', ''];
      return { id: p.id, title: p.title, short: p.short, from: w[0], to: w[1], ...phaseProgress(tasks, p.id as PhaseId) };
    });
    const open = tasks.filter((t) => !t.done);
    const limit = start ? dayString(ctx.platform.now().getTime() + 14 * 86400000) : '';
    const upcoming = open.filter((t) => t.dueDate && t.dueDate >= today && t.dueDate <= limit)
      .sort((a, b) => (a.dueDate ?? '').localeCompare(b.dueDate ?? ''))
      .map((t) => ({ id: t.id, phase: t.phase, title: t.title, dueDate: t.dueDate }));
    const metrics = {
      ...setup.overviewMetrics(ctx.sf, id),
      openTasks: open.length,
      overdueTasks: open.filter((t) => t.dueDate && t.dueDate < today).length,
    };
    return { ...info, phases, metrics, upcoming, today };
  },

  saveProgramBasics: (ctx, args) =>
    setup.saveProgramBasics(ctx.sf, programId(args), { name: text(args, 'name'), start: text(args, 'start'), end: text(args, 'end'), city: text(args, 'city') }),

  /** New program, then its default checklist and tour folder. */
  createProgram: (ctx, args) => {
    const id = setup.createProgram(ctx.sf, { name: text(args, 'name'), start: text(args, 'start'), end: text(args, 'end'), city: text(args, 'city') });
    ctx.platform.log('createProgram done');
    return { programId: id, name: text(args, 'name').trim(), ...setUpNewProgram(ctx, id) };
  },

  previewProgramCopy: (ctx, args) => setup.previewProgramCopy(ctx.sf, programId(args)),

  /** Copies program and host visits; then checklist and tour folder like a new program. */
  copyProgram: (ctx, args) => {
    const r = setup.copyProgram(ctx.sf, programId(args), { name: text(args, 'name'), start: text(args, 'start'), end: text(args, 'end') });
    ctx.platform.log(`copyProgram done: ${r.visits} visits`);
    const s = setUpNewProgram(ctx, r.programId);
    return { ...r, name: text(args, 'name').trim(), tasksCreated: s.tasksCreated, folder: s.folder, problems: [...r.failed, ...s.problems] };
  },

  /** Idempotent: reuses the folder and agenda that exist. */
  createTourFolder: (ctx, args) => setup.setUpTourFolder(ctx.sf, new Drive(ctx.platform), ctx.config, programId(args)),

  /** Idempotent: only the default tasks that are not there yet. */
  createChecklist: (ctx, args) => setup.createDefaultChecklist(ctx.sf, programId(args)),

  listTasks: (ctx, args) => setup.listTasks(ctx.sf, programId(args), args?.phase === undefined || args.phase === null ? undefined : phaseArg(args.phase)),

  setTaskDone: (ctx, args) => {
    const done = need<boolean>(args, 'done', 'boolean');
    setup.updateTask(ctx.sf, need(args, 'taskId'), { done });
    return { id: args.taskId, done };
  },

  /** New task in a phase; due date and owner default like the desktop app (end of the phase window, the signed-in user). */
  addTask: (ctx, args): TaskItem => {
    const id = programId(args);
    const phase = phaseArg(args?.phase);
    const title = text(args, 'title').trim();
    const program = loadProgram(ctx.sf, id);
    if (!isDay(program.start)) throw new AppError('Set the start date of the program first.');
    const due = isDay(args?.dueDate) ? args.dueDate : dueDate({ phase, offsetDays: PHASE_WINDOWS[phase][1] }, program.start, isDay(program.end) ? program.end : program.start);
    let ownerId = typeof args?.ownerId === 'string' && args.ownerId ? args.ownerId : undefined;
    if (!ownerId) { try { ownerId = setup.currentUserId(ctx.sf); } catch { ownerId = undefined; } }
    const taskId = setup.createTask(ctx.sf, id, { phase, title, due, ownerId });
    return { id: taskId, phase, title, role: '', offsetDays: 0, done: false, notes: '', ownerId, dueDate: due };
  },

  updateTask: (ctx, args) => {
    const patch: setup.TaskPatch = {};
    if (typeof args?.title === 'string') patch.title = args.title;
    if (typeof args?.done === 'boolean') patch.done = args.done;
    if (typeof args?.notes === 'string') patch.notes = args.notes;
    if (typeof args?.ownerId === 'string' && args.ownerId) patch.ownerId = args.ownerId;
    if (typeof args?.dueDate === 'string') patch.dueDate = args.dueDate;
    setup.updateTask(ctx.sf, need(args, 'taskId'), patch);
    return { id: args.taskId };
  },

  deleteTask: (ctx, args) => { setup.deleteTask(ctx.sf, need(args, 'taskId')); return { id: args.taskId }; },

  /** Active Salesforce users, for assigning tasks. */
  listUsers: (ctx) => setup.activeUsers(ctx.sf),

  /** One of the program's link fields (knowledge base, …). Empty url clears it. */
  setProgramLinkValue: (ctx, args) => {
    const key = need(args, 'key') as ProgramLinkKey;
    setup.setLink(ctx.sf, programId(args), key, text(args, 'url'));
    return { key, url: text(args, 'url').trim() };
  },

  /** Which fields of the mapping are missing in the connected org. */
  schemaReport: (ctx) => setup.schemaReport(ctx.sf),
};
