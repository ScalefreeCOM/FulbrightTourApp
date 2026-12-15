import { describe, expect, it } from 'vitest';
import { DEFAULT_TASKS, addDays, daysBetween, dueDate, isDay, phaseFromValue, phaseProgress, phaseValue, phaseWindow, taskKey } from '../src/core/phasePlan';
import { Mapping } from '../src/core/mapping';
import { agendaName, folderUrl, tourFolderName } from '../src/core/driveStructure';

describe('default checklist', () => {
  it('has the 33 tasks of the desktop plan, every phase used, unique titles', () => {
    expect(DEFAULT_TASKS).toHaveLength(33);
    expect(new Set(DEFAULT_TASKS.map((t) => t.phase))).toEqual(new Set([0, 1, 2, 3, 4, 5, 6]));
    expect(new Set(DEFAULT_TASKS.map((t) => taskKey(t.phase, t.title))).size).toBe(DEFAULT_TASKS.length);
    expect(DEFAULT_TASKS[0]).toEqual({ phase: 0, title: 'Create program, set dates and city', role: 'Coordination', offsetDays: -110 });
    expect(DEFAULT_TASKS.at(-1)).toEqual({ phase: 6, title: 'Lessons learned / update this plan', role: 'Lead', offsetDays: 21 });
  });

  it('every offset lies where the desktop plan puts it (wrap-up relative to the tour end)', () => {
    for (const t of DEFAULT_TASKS) {
      if (t.phase === 6) expect(t.offsetDays).toBeGreaterThan(0);
      if (t.phase <= 4) expect(t.offsetDays).toBeLessThanOrEqual(0);
    }
  });
});

describe('days', () => {
  it('adds and counts days across month and year ends', () => {
    expect(addDays('2026-09-14', -110)).toBe('2026-05-27');
    expect(addDays('2026-12-30', 3)).toBe('2027-01-02');
    expect(addDays('2028-02-28', 1)).toBe('2028-02-29');
    expect(daysBetween('2026-09-14', '2027-09-13')).toBe(364);
  });
  it('validates days', () => {
    expect(isDay('2026-09-14')).toBe(true);
    expect(isDay('2026-02-30')).toBe(false);
    expect(isDay('14.09.2026')).toBe(false);
    expect(isDay(undefined)).toBe(false);
  });
  it('due dates: own date wins, wrap-up counts from the end', () => {
    const start = '2026-09-14', end = '2026-09-18';
    expect(dueDate({ phase: 0, offsetDays: -110, dueDate: undefined }, start, end)).toBe('2026-05-27');
    expect(dueDate({ phase: 6, offsetDays: 5, dueDate: undefined }, start, end)).toBe('2026-09-23');
    expect(dueDate({ phase: 6, offsetDays: 5, dueDate: '2026-10-01' }, start, end)).toBe('2026-10-01');
  });
  it('phase windows', () => {
    expect(phaseWindow(0, '2026-09-14', '2026-09-18')).toEqual(['2026-05-27', '2026-06-06']);
    expect(phaseWindow(5, '2026-09-14', '2026-09-18')).toEqual(['2026-09-14', '2026-09-18']);
    expect(phaseWindow(6, '2026-09-14', '2026-09-18')).toEqual(['2026-09-19', '2026-10-18']);
  });
});

describe('phase helpers', () => {
  it('progress counts done tasks of the phase', () => {
    const tasks = [{ phase: 1 as const, done: true }, { phase: 1 as const, done: false }, { phase: 2 as const, done: true }];
    expect(phaseProgress(tasks, 1)).toEqual({ done: 1, total: 2, progress: 0.5 });
    expect(phaseProgress(tasks, 3)).toEqual({ done: 0, total: 0, progress: 0 });
  });
  it('phase picklist values come from the mapping, in phase order', () => {
    const values = new Mapping().list('task.phaseValues');
    expect(phaseValue(values, 0)).toBe('0 Setup');
    expect(phaseValue(values, 6)).toBe('6 Wrap-up');
    expect(phaseFromValue(values, '2 Program and Promotion')).toBe(2);
    expect(phaseFromValue(values, 'Other')).toBeUndefined();
  });
});

describe('drive names', () => {
  it('match the desktop app', () => {
    expect(agendaName('2026.09 Brussels Study Tour')).toBe('2026.09 Brussels Study Tour – Agenda');
    expect(folderUrl('F1')).toBe('https://drive.google.com/drive/folders/F1');
    expect(tourFolderName('  2026.09   Brussels  ')).toBe('2026.09 Brussels');
  });
});
