import { act, api, clear, desktopNote, h, notice, registerView, showDate, state, table, toast } from '../lib';
import { checklistCard } from '../checklist';
import { FIELD_INFO, isDateField } from '../../core/types';
import type { CleansingReport, FieldChange, Participant, ParticipantField } from '../../core/types';

/**
 * Phase 3: registration & data quality. Loads the attending members, shows the corrections the cleansing proposes
 * and the remaining issues, and writes the selected corrections back to Salesforce. Member data is only held in
 * memory on this page; passport values are shown here and nowhere else.
 */

interface MembersLoad {
  participants: Participant[];
  report: CleansingReport;
  counts: { attending: number; incompletePassports: number };
}
interface ApplyResult { updated: number; failed: { participantId: string; message: string }[] }

const label = (f?: string): string => (f && f in FIELD_INFO ? FIELD_INFO[f as ParticipantField].label : f ?? '');

/** Passport / ID numbers are masked until the user asks to see them (as in the desktop app). */
function mask(value: string): string {
  if (value.length <= 3) return '•'.repeat(value.length);
  return '•'.repeat(value.length - 3) + value.slice(-3);
}

function shown(field: string, value: string, reveal: boolean): string {
  if (value === '') return '(empty)';
  if (field === 'passportNumber' && !reveal) return mask(value);
  return isDateField(field as ParticipantField) ? showDate(value) : value;
}

registerView({
  id: 'phase3', title: '3 · Registration & data quality', group: 'Tour',
  async render(root) {
    root.appendChild(await checklistCard(3));
    const programId = state.programId;

    let data: MembersLoad | null = null;
    let reveal = false;
    const selected = new Set<number>();

    const summary = h('div', { class: 'card' });
    const result = h('div');
    root.append(summary, result);

    const names = (): Map<string, string> => new Map((data?.participants ?? []).map((p) => [p.id, [p.values.firstName, p.values.lastName].filter(Boolean).join(' ') || '(no name)']));

    function renderSummary(counts?: { attending: number; incompletePassports: number }): void {
      clear(summary);
      summary.appendChild(h('h2', null, 'Registration'));
      if (counts) {
        summary.appendChild(h('div', { class: 'row' },
          h('span', { class: 'pill' }, `${counts.attending} attending`),
          h('span', { class: `pill ${counts.incompletePassports ? 'warn' : 'ok'}` }, counts.incompletePassports ? `${counts.incompletePassports} with incomplete ID data` : 'ID data complete')));
      }
      summary.appendChild(h('p', { class: 'small muted' }, 'Attending members of this program are loaded from Salesforce and checked. Nothing is changed until you apply selected corrections.'));
      const load = h('button', { class: 'primary' }, data ? 'Reload and check again' : 'Load & check') as HTMLButtonElement;
      load.addEventListener('click', () => void act(load, () => api<MembersLoad>('loadMembers', { programId }), (r) => { data = r; selected.clear(); r.report.changes.forEach((_, i) => selected.add(i)); renderSummary(r.counts); renderResult(); }));
      summary.appendChild(h('div', { class: 'row' }, load));
    }

    function renderResult(): void {
      clear(result);
      if (!data) return;
      const { report } = data;
      const people = names();

      // Corrections
      const card = h('div', { class: 'card' }, h('h2', null, `Proposed corrections (${report.changes.length})`));
      if (report.changes.length === 0) card.appendChild(h('p', { class: 'ok' }, 'Nothing to correct.'));
      else {
        const showIds = h('input', { type: 'checkbox', checked: reveal }) as HTMLInputElement;
        showIds.addEventListener('change', () => { reveal = showIds.checked; renderResult(); });
        const all = h('input', { type: 'checkbox', checked: selected.size === report.changes.length }) as HTMLInputElement;
        all.addEventListener('change', () => { if (all.checked) report.changes.forEach((_, i) => selected.add(i)); else selected.clear(); renderResult(); });
        card.appendChild(h('div', { class: 'row' },
          h('label', null, all, ' Select all'), h('label', null, showIds, ' Show ID numbers'), h('span', { class: 'spacer' }), h('span', { class: 'small muted' }, `${selected.size} selected`)));
        card.appendChild(table(['', 'Member', 'Field', 'Now', 'Proposed', 'Why'], report.changes.map((c: FieldChange, i) => {
          const box = h('input', { type: 'checkbox', checked: selected.has(i) }) as HTMLInputElement;
          box.addEventListener('change', () => { if (box.checked) selected.add(i); else selected.delete(i); renderResult(); });
          return [box, people.get(c.participantId) ?? '', label(c.field), shown(c.field, c.oldValue, reveal), h('strong', null, shown(c.field, c.newValue, reveal)), h('span', { class: 'small muted' }, c.reason)];
        })));
        const apply = h('button', { class: 'primary' }, `Apply ${selected.size} selected`) as HTMLButtonElement;
        apply.disabled = selected.size === 0;
        apply.addEventListener('click', () => {
          const chosen = [...selected].sort((a, b) => a - b).map((i) => report.changes[i]);
          if (!confirm(`Write ${chosen.length} correction${chosen.length === 1 ? '' : 's'} to Salesforce?`)) return;
          // oldValue lets the server refuse a member that was edited elsewhere since the check
          const changes = chosen.map((c) => ({ participantId: c.participantId, field: c.field, newValue: c.newValue, oldValue: c.oldValue }));
          void act(apply, () => api<ApplyResult>('applyMemberChanges', { programId, changes }), (r) => {
            const failed = r.failed.map((f) => `${people.get(f.participantId) ?? 'A member'}: ${f.message}`);
            // reload so the list shows the state in Salesforce
            void api<MembersLoad>('loadMembers', { programId }).then((fresh) => { data = fresh; selected.clear(); fresh.report.changes.forEach((_, i) => selected.add(i)); renderSummary(fresh.counts); renderResult(); if (failed.length) result.prepend(notice(`Not written: ${failed.join(' · ')}`, 'warn')); }).catch((e) => toast((e as Error).message, 8000));
            return `${r.updated} member${r.updated === 1 ? '' : 's'} updated${failed.length ? `, ${failed.length} not written` : ''}`;
          });
        });
        card.appendChild(h('div', { class: 'row' }, apply));
      }
      result.appendChild(card);

      // Issues
      const issueCard = h('div', { class: 'card' }, h('h2', null, `Open issues (${report.issues.length})`));
      if (report.issues.length === 0) issueCard.appendChild(h('p', { class: 'ok' }, 'No open issues.'));
      for (const sev of ['error', 'warning', 'info'] as const) {
        const list = report.issues.filter((i) => i.severity === sev);
        if (list.length === 0) continue;
        issueCard.appendChild(h('h3', { class: sev === 'error' ? 'err' : sev === 'warning' ? 'warn' : 'muted' }, `${sev === 'error' ? 'Errors' : sev === 'warning' ? 'Warnings' : 'Information'} (${list.length})`));
        issueCard.appendChild(table(['Member', 'Field', 'Issue'], list.map((i) => [i.participantName, label(i.field), i.message])));
      }
      result.appendChild(issueCard);

      // Asking the member by e-mail stays in the desktop app (Gmail template, logged on the member)
      result.appendChild(desktopNote('Asking members by e-mail to update their passport data (with the template and the entry on the member) is not available in the web app.', 'phase3'));
    }

    renderSummary();
    try {
      const counts = await api<{ attending: number; incompletePassports: number }>('memberCounts', { programId });
      renderSummary(counts);
    } catch (e) {
      summary.appendChild(notice((e as Error).message, 'err'));
    }
  },
});
