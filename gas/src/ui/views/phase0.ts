import { act, api, clear, field, h, notice, registerView, state, toast } from '../lib';
import { checklistCard } from '../checklist';
import { suggestedName } from '../../core/programCopy';

interface Info {
  program: { id: string; name: string; start: string; end: string; city: string };
  links: { driveFolder?: string; agendaDocument?: string };
  recordUrl: string;
}

interface NewProgramResult { programId: string; name: string; tasksCreated: number; folder: boolean; problems: string[] }
interface CopyPreview { visits: number; declined: number; contactRoles: number; files: number; memberStatuses: string[] }
interface SchemaReport { missing: { object: string; field: string; problem: 'notCreated' | 'noAccess'; custom: boolean }[]; ok: number; total: number }

/** Makes the new program the selected one (the program picker in the top bar). */
function selectNewProgram(id: string, name: string): void {
  state.programs.unshift({ id, name });
  const sel = document.querySelector('.topbar select') as HTMLSelectElement | null;
  if (!sel) return;
  sel.insertBefore(h('option', { value: id }, name), sel.options[1] ?? null);
  sel.value = id;
  sel.dispatchEvent(new Event('change'));
}

function dateInput(value = ''): HTMLInputElement { return h('input', { type: 'date', value }) as HTMLInputElement; }
function textInput(value = '', placeholder = ''): HTMLInputElement { return h('input', { type: 'text', value, placeholder }) as HTMLInputElement; }

function summary(r: NewProgramResult, what: string): void {
  if (r.problems.length) toast(`${what} Problems: ${r.problems.slice(0, 3).join(' | ')}`, 12000);
  else toast(`${what} ${r.tasksCreated} checklist tasks${r.folder ? ' and the tour folder' : ''} created.`, 8000);
}

function tourCard(info: Info): HTMLElement {
  const p = info.program;
  const name = textInput(p.name), city = textInput(p.city), start = dateInput(p.start), end = dateInput(p.end);
  const save = h('button', { class: 'primary' }, 'Save') as HTMLButtonElement;
  save.addEventListener('click', () => void act(save, () => api('saveProgramBasics', { programId: p.id, name: name.value, city: city.value, start: start.value, end: end.value }),
    () => { state.programName = name.value.trim(); const known = state.programs.find((x) => x.id === p.id); if (known) known.name = state.programName; return 'Saved to the program.'; }));
  return h('div', { class: 'card' }, h('h2', null, 'Tour'),
    h('div', { class: 'grid2' },
      field('Program name (renames the program for the whole team)', name), field('City / region', city), field('Start', start), field('End', end)),
    h('div', { class: 'row' }, save, info.recordUrl ? h('a', { href: info.recordUrl, target: '_blank', rel: 'noopener' }, 'Open in Salesforce') : null),
    h('p', { class: 'small muted' }, 'Name, dates, city, Drive folder and agenda are fields of the program; the checklist is stored as Tasks and the host visits as Opportunities. The whole team works on the same data.'));
}

function driveCard(info: Info, reload: () => void): HTMLElement {
  const { driveFolder, agendaDocument } = info.links;
  const create = h('button', { class: 'primary' }, 'Create folder & agenda') as HTMLButtonElement;
  create.disabled = !!driveFolder && !!agendaDocument;
  create.addEventListener('click', () => void act(create, () => api('createTourFolder', { programId: info.program.id }), () => { reload(); return 'Tour folder and agenda are set up.'; }));
  return h('div', { class: 'card' }, h('h2', null, 'Google Drive'),
    h('p', { class: 'small muted' }, 'Each study tour has its own folder in the shared study tours folder, named like the program, with a copy of the agenda template. Both links are stored on the program.'),
    h('div', { class: 'row' },
      driveFolder ? h('a', { href: driveFolder, target: '_blank', rel: 'noopener' }, 'Open tour folder') : h('span', { class: 'muted' }, 'No folder yet'),
      agendaDocument ? h('a', { href: agendaDocument, target: '_blank', rel: 'noopener' }, 'Open agenda') : null,
      h('div', { class: 'spacer' }), create));
}

function newProgramCard(): HTMLElement {
  const name = textInput('', '2027.09 City Study Tour'), city = textInput(), start = dateInput(), end = dateInput();
  const create = h('button', { class: 'primary' }, 'Create program') as HTMLButtonElement;
  create.addEventListener('click', () => void act(create, () => api<NewProgramResult>('createProgram', { name: name.value, city: city.value, start: start.value, end: end.value }), (r) => {
    summary(r, `Program "${r.name}" created.`);
    selectNewProgram(r.programId, r.name);
  }));
  return h('div', { class: 'card' }, h('h2', null, 'New program'),
    h('p', { class: 'small muted' }, 'Creates the program in Salesforce with its default checklist and the tour folder in Google Drive.'),
    h('div', { class: 'grid2' }, field('Program name', name), field('City / region', city), field('Start', start), field('End', end)),
    h('div', { class: 'row' }, create));
}

function copyCard(): HTMLElement {
  const source = h('select', null, h('option', { value: '' }, 'Choose an earlier tour…'), state.programs.map((p) => h('option', { value: p.id }, p.name))) as HTMLSelectElement;
  const name = textInput(), start = dateInput(), end = dateInput();
  const out = h('div');
  let nameTouched = false;
  name.addEventListener('input', () => { nameTouched = true; });
  const suggest = (): void => {
    const old = state.programs.find((p) => p.id === source.value)?.name;
    if (old && start.value && !nameTouched) name.value = suggestedName(old, start.value);
  };
  source.addEventListener('change', suggest);
  start.addEventListener('change', suggest);
  const preview = h('button', null, 'Show what will be copied') as HTMLButtonElement;
  preview.addEventListener('click', () => {
    if (!source.value) { toast('Choose the tour to copy from.'); return; }
    void act(preview, () => api<CopyPreview>('previewProgramCopy', { programId: source.value }), (r) => {
      clear(out);
      out.appendChild(h('p', null, `${r.visits} host visits (${r.declined} declined) with ${r.contactRoles} contact roles, and the member statuses${r.memberStatuses.length ? ` (${r.memberStatuses.join(', ')})` : ''}. ${r.files} files on the visits are not copied.`));
    });
  });
  const copy = h('button', { class: 'primary' }, 'Copy program') as HTMLButtonElement;
  copy.addEventListener('click', () => {
    if (!source.value) { toast('Choose the tour to copy from.'); return; }
    void act(copy, () => api<NewProgramResult & { visits: number; contactRoles: number }>('copyProgram', { programId: source.value, name: name.value, start: start.value, end: end.value }), (r) => {
      summary(r, `Program "${r.name}" created: ${r.visits} host visits with ${r.contactRoles} contacts copied.`);
      selectNewProgram(r.programId, r.name);
    });
  });
  return h('div', { class: 'card' }, h('h2', null, 'Copy from an earlier tour'),
    h('p', { class: 'small muted' }, "Next year's tour: copies the program and its host visits with their contacts, then sets up the checklist and the tour folder. Attendees, documents and results are not copied."),
    h('div', { class: 'grid2' }, field('Copy from', source), field('New program name', name), field('Start', start), field('End', end)),
    h('div', { class: 'row' }, preview, copy), out);
}

function schemaCard(): HTMLElement {
  const out = h('div');
  const check = h('button', null, 'Check Salesforce fields') as HTMLButtonElement;
  check.addEventListener('click', () => void act(check, () => api<SchemaReport>('schemaReport'), (r) => {
    clear(out);
    if (r.missing.length === 0) { out.appendChild(h('p', { class: 'ok' }, `All ${r.total} fields are there.`)); return; }
    out.appendChild(h('p', { class: 'warn' }, `${r.ok} of ${r.total} fields found; ${r.missing.length} missing:`));
    out.appendChild(h('ul', null, r.missing.map((m) => h('li', null, `${m.object}.${m.field}`, h('span', { class: 'small muted' }, m.problem === 'noAccess' ? ' (exists, but your user cannot see it: check the permission set)' : m.custom ? ' (not created)' : ' (standard field: map another field in Settings)')))));
    out.appendChild(h('p', { class: 'small muted' }, 'Deploy the Salesforce metadata package (salesforce/deploy.sh in the repository) or use "Create missing fields" in the desktop app.'));
  }));
  return h('div', { class: 'card' }, h('h2', null, 'Salesforce fields (administrators)'),
    h('p', { class: 'small muted' }, 'Checks that every field the app uses exists in the connected Salesforce and is visible to you.'),
    h('div', { class: 'row' }, check), out);
}

registerView({
  id: 'phase0', title: '0 · Setup', group: 'Tour', needsProgram: false,
  async render(root) {
    if (state.configProblems.length) { root.appendChild(notice('The organisation settings are incomplete. An administrator needs to finish them under Settings.', 'warn')); return; }
    if (!state.salesforceConnected) { root.appendChild(notice('Connect Salesforce first (Settings).', 'warn')); return; }
    root.appendChild(h('p', { class: 'muted' }, 'Create the tour, assign team roles, create the Drive folder and link the program.'));
    if (state.programId) {
      const holder = h('div');
      const load = async (): Promise<void> => {
        const [info, checklist] = await Promise.all([api<Info>('getProgram', { programId: state.programId }), checklistCard(0)]);
        clear(holder);
        holder.append(checklist, tourCard(info), driveCard(info, () => void load().catch((e) => toast((e as Error).message, 8000))));
      };
      root.appendChild(holder);
      await load();
    } else {
      root.appendChild(notice('No program selected. Choose a study tour above, or create or copy one below.'));
    }
    root.appendChild(newProgramCard());
    if (state.programs.length) root.appendChild(copyCard());
    if (state.isAdmin) root.appendChild(schemaCard());
  },
});
