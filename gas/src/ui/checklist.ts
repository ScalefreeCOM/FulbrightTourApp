import { act, api, clear, h, notice, state } from './lib';
import type { TaskItem } from '../core/types';

/** The phase's checklist (Salesforce Tasks of the program): tick off, rename, assign, re-date, add, delete. */

interface UserRef { id: string; name: string }

let usersPromise: Promise<UserRef[]> | null = null;
function users(): Promise<UserRef[]> {
  usersPromise ??= api<UserRef[]>('listUsers').catch(() => { usersPromise = null; return []; });
  return usersPromise;
}

const todayString = (): string => new Date().toISOString().slice(0, 10);

export async function checklistCard(phase: number): Promise<HTMLElement> {
  const card = h('div', { class: 'card' });
  const programId = state.programId;

  async function load(): Promise<void> {
    clear(card);
    card.appendChild(h('h2', null, 'Checklist'));
    let tasks: TaskItem[];
    let people: UserRef[];
    try {
      [tasks, people] = await Promise.all([api<TaskItem[]>('listTasks', { programId, phase }), users()]);
    } catch (e) {
      card.appendChild(notice((e as Error).message, 'err'));
      return;
    }
    if (programId !== state.programId) return;
    const today = todayString();

    if (tasks.length === 0) {
      const create = h('button', null, 'Create default checklist') as HTMLButtonElement;
      create.addEventListener('click', () => void act(create, () => api<{ created: number }>('createChecklist', { programId }), (r) => { void load(); return `${r.created} tasks created.`; }));
      card.appendChild(h('div', { class: 'row' }, h('span', { class: 'muted' }, 'No tasks in this phase yet. If the program has no checklist at all, create the default one (tasks that exist are kept).'), create));
    }

    for (const t of tasks) card.appendChild(row(t, people, today));

    const title = h('input', { type: 'text', placeholder: 'Add task…', style: 'flex:1;min-width:12rem' }) as HTMLInputElement;
    const add = h('button', null, 'Add') as HTMLButtonElement;
    const submit = (): void => {
      const text = title.value.trim();
      if (!text) return;
      void act(add, () => api('addTask', { programId, phase, title: text }), () => { void load(); });
    };
    add.addEventListener('click', submit);
    title.addEventListener('keydown', (e) => { if ((e as KeyboardEvent).key === 'Enter') submit(); });
    card.appendChild(h('div', { class: 'row' }, title, add));
  }

  function row(t: TaskItem, people: UserRef[], today: string): HTMLElement {
    const overdue = !t.done && !!t.dueDate && t.dueDate < today;
    const box = h('input', { type: 'checkbox', checked: t.done, 'aria-label': 'Done' }) as HTMLInputElement;
    box.addEventListener('change', () => void act(box as unknown as HTMLButtonElement, () => api('setTaskDone', { taskId: t.id, done: box.checked }), () => { void load(); }));

    const name = h('input', { type: 'text', value: t.title, style: `flex:1;min-width:12rem;${t.done ? 'text-decoration:line-through;' : ''}` }) as HTMLInputElement;
    const rename = (): void => {
      const v = name.value.trim();
      if (!v || v === t.title) { name.value = t.title; return; }
      void act(null, () => api('updateTask', { taskId: t.id, title: v }), () => { t.title = v; });
    };
    name.addEventListener('change', rename);

    const owner = h('select', { style: 'width:10rem', 'aria-label': 'Owner' },
      t.ownerId && !people.some((p) => p.id === t.ownerId) ? h('option', { value: t.ownerId, selected: true }, t.ownerName ?? '(other user)') : null,
      !t.ownerId ? h('option', { value: '', selected: true }, '—') : null,
      people.map((p) => h('option', { value: p.id, selected: p.id === t.ownerId }, p.name))) as HTMLSelectElement;
    owner.addEventListener('change', () => { if (owner.value) void act(null, () => api('updateTask', { taskId: t.id, ownerId: owner.value })); });

    const due = h('input', { type: 'date', value: t.dueDate ?? '', class: overdue ? 'err' : '', 'aria-label': 'Due' }) as HTMLInputElement;
    due.addEventListener('change', () => { if (due.value) void act(null, () => api('updateTask', { taskId: t.id, dueDate: due.value }), () => { void load(); }); });

    const del = h('button', { title: 'Delete task', 'aria-label': 'Delete task' }, '✕') as HTMLButtonElement;
    del.addEventListener('click', () => { if (confirm(`Delete the task "${t.title}"?`)) void act(del, () => api('deleteTask', { taskId: t.id }), () => { void load(); }); });

    return h('div', { class: 'row' }, box, name, owner, due, del);
  }

  await load();
  return card;
}
