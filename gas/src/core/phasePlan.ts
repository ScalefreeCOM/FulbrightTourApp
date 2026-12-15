import type { PhaseId, TaskItem } from './types';

/**
 * Default checklist of a study tour and the date arithmetic around it. Port of Model/PhasePlan.swift (default tasks)
 * and the Tour.dueDate / window / progress helpers in Models.swift. Days are "YYYY-MM-DD" strings; the arithmetic is
 * pure calendar arithmetic (no time zones), like Salesforce Date fields.
 */

export interface PlanTask { phase: PhaseId; title: string; role: string; offsetDays: number }

const t = (phase: PhaseId, title: string, role: string, offsetDays: number): PlanTask => ({ phase, title, role, offsetDays });

export const DEFAULT_TASKS: PlanTask[] = [
  // 0 Setup
  t(0, 'Create program, set dates and city', 'Coordination', -110),
  t(0, 'Create tour folder and agenda (shared Drive)', 'Coordination', -110),
  t(0, 'Link the program for registrations', 'Coordination', -105),
  t(0, 'Book kick-off team meeting (calendar)', 'Coordination', -105),

  // 1 Host outreach
  t(1, 'Select host institutions and contacts (organizations in the database)', 'Contacts', -100),
  t(1, 'Send invitation letters', 'Letter', -92),
  t(1, 'Follow up on unanswered letters', 'Contacts', -80),
  t(1, "Record each host's data requirements and submission deadline", 'Contacts', -75),
  t(1, 'All visits confirmed and in the calendar', 'Lead', -62),

  // 2 Program & promotion
  t(2, 'Tentative agenda and flyer', 'Marketing', -77),
  t(2, 'First marketing wave', 'Marketing', -76),
  t(2, 'Final agenda (agenda doc published)', 'Lead', -60),
  t(2, 'Second marketing wave', 'Marketing', -59),
  t(2, 'Fill FAQ / knowledge base for the email assistant', 'Coordination', -60),

  // 3 Registration
  t(3, 'Open registration', 'Registrations', -76),
  t(3, 'Weekly cleansing run (duplicates, formats)', 'Registrations', -55),
  t(3, 'Passport check and follow-up of missing/expiring documents', 'Registrations', -40),
  t(3, 'Close registration', 'Registrations', -32),

  // 4 Submissions & logistics
  t(4, 'Final cleansing and duplicate check', 'Registrations', -31),
  t(4, 'Export and submit participant lists to each host', 'Registrations', -28),
  t(4, 'Book restaurants', 'Restaurants', -30),
  t(4, 'Book city tour', 'City Tour', -30),
  t(4, 'Create the feedback form (copy of the template, linked in the database)', 'Coordination', -10),
  t(4, 'Final briefing email to participants', 'Coordination', -7),

  // 5 Tour days
  t(5, 'Print attendance and emergency contact lists', 'Coordination', -1),
  t(5, 'Collect photos', 'Media', 0),

  // 6 Wrap-up (relative to tour end)
  t(6, 'Send the feedback form link to attendees', 'Coordination', 1),
  t(6, 'Thank-you letter campaign to hosts and organizers', 'Letter', 5),
  t(6, 'Reminder: feedback form', 'Coordination', 7),
  t(6, 'Report for the association with feedback quotes (e.g. FRANKLY)', 'Media', 12),
  t(6, 'Publish report and photos', 'Media', 14),
  t(6, 'Scrub passport data (database + exports)', 'Data Protection', 14),
  t(6, 'Lessons learned / update this plan', 'Lead', 21),
];

/** Default window of a phase in days relative to the tour start (end of the tour for wrap-up). */
export const PHASE_WINDOWS: Record<PhaseId, [number, number]> = {
  0: [-110, -100], 1: [-100, -62], 2: [-80, -30], 3: [-76, -32], 4: [-31, -1], 5: [0, 0], 6: [1, 30],
};

const DAY = /^(\d{4})-(\d{2})-(\d{2})/;

export function isDay(s: unknown): s is string {
  if (typeof s !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(s)) return false;
  const [y, m, d] = s.split('-').map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d));
  return dt.getUTCFullYear() === y && dt.getUTCMonth() === m - 1 && dt.getUTCDate() === d;
}

function utc(day: string): number {
  const m = day.match(DAY);
  if (!m) throw new Error('Not a day');
  return Date.UTC(Number(m[1]), Number(m[2]) - 1, Number(m[3]));
}

export function dayString(ms: number): string {
  const d = new Date(ms);
  return `${String(d.getUTCFullYear()).padStart(4, '0')}-${String(d.getUTCMonth() + 1).padStart(2, '0')}-${String(d.getUTCDate()).padStart(2, '0')}`;
}

export function addDays(day: string, n: number): string { return dayString(utc(day) + n * 86400000); }

/** Whole days from `from` to `to`. */
export function daysBetween(from: string, to: string): number { return Math.round((utc(to) - utc(from)) / 86400000); }

/** Due date of a task: its own date, otherwise start (end of the tour for the wrap-up phase) plus the offset. */
export function dueDate(task: Pick<TaskItem, 'phase' | 'offsetDays' | 'dueDate'>, start: string, end: string): string {
  if (task.dueDate) return task.dueDate;
  return addDays(task.phase === 6 ? end : start, task.offsetDays);
}

export function phaseWindow(phase: PhaseId, start: string, end: string): [string, string] {
  if (phase === 5) return [start, end];
  const base = phase === 6 ? end : start;
  const [a, b] = PHASE_WINDOWS[phase];
  return [addDays(base, a), addDays(base, b)];
}

export function phaseProgress(tasks: Pick<TaskItem, 'phase' | 'done'>[], phase: PhaseId): { done: number; total: number; progress: number } {
  const mine = tasks.filter((x) => x.phase === phase);
  const done = mine.filter((x) => x.done).length;
  return { done, total: mine.length, progress: mine.length ? done / mine.length : 0 };
}

/** Value of the Task phase picklist for a phase (mapping list `task.phaseValues`, in phase order). */
export function phaseValue(values: string[], phase: PhaseId): string { return phase < values.length ? values[phase] : String(phase); }

export function phaseFromValue(values: string[], value: string): PhaseId | undefined {
  const i = values.indexOf(value);
  return i >= 0 && i <= 6 ? (i as PhaseId) : undefined;
}

/** Key to recognise a default task that already exists on a program. */
export function taskKey(phase: number, title: string): string { return `${phase}|${title.trim().toLowerCase()}`; }
