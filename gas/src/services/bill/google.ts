import { AppError, HttpError, readableError } from '../../platform';
import type { Platform } from '../../platform';
import { googleId } from '../../core/config';
import type { Json, RecordTarget, ToolLink } from '../../core/bill/types';
import { GOOGLE_NOTES, specsFor } from '../../core/bill/toolSpecs';
import { Drive, MIME } from '../drive';
import type { DriveFile } from '../drive';
import type { AssistantTool, Integration } from './tools';

/**
 * Bill's Google tools (Drive and Docs, read only), through the signed-in user's Drive access. Creating documents is not
 * ported (the desktop app has it). Mirrors the read tools of Logic/GoogleIntegration.swift.
 */

const MAX_DOCUMENT_CHARACTERS = 200_000;

const KIND_MIME: Record<string, string> = {
  document: MIME.doc, spreadsheet: MIME.sheet, presentation: MIME.slides, form: MIME.form, folder: MIME.folder, pdf: 'application/pdf',
};

export const driveKind = (mime?: string): string => Object.entries(KIND_MIME).find(([, m]) => m === mime)?.[0] ?? mime ?? 'file';

/** A Drive file or folder id from an id or a Drive/Docs URL; null if none is recognisable. */
export function fileIdFrom(s?: string | null): string | null {
  const t = (s ?? '').trim();
  if (!t) return null;
  const id = googleId(t);
  return /^[A-Za-z0-9_-]{10,100}$/.test(id) ? id : null;
}

export function createGoogleIntegration(p: Platform): Integration {
  const drive = new Drive(p);
  const spec = (name: string) => specsFor('google').find((s) => s.name === name)!;
  const authHeaders = () => ({ Authorization: `Bearer ${p.googleToken()}` });

  const row = (f: DriveFile): Json => ({ name: f.name, kind: driveKind(f.mimeType), id: f.id, modified: f.modifiedTime ?? null, url: f.webViewLink ?? null });
  const link = (f: { name: string; webViewLink?: string }): ToolLink[] => (f.webViewLink ? [{ title: f.name, url: f.webViewLink }] : []);

  const searchTool: AssistantTool = {
    spec: spec('google_search_files'),
    run(args) {
      const name = (typeof args.name === 'string' ? args.name : '').trim();
      if (!name || name.length > 100) throw new AppError('Give part of the file name (at most 100 characters).');
      const kind = typeof args.kind === 'string' ? args.kind : undefined;
      if (kind && !KIND_MIME[kind]) throw new AppError(`Unknown kind ${kind}.`);
      const max = Math.min(Math.max(Math.trunc(Number(args.max) || 20), 1), 50);
      let q = `name contains '${Drive.q(name)}' and trashed = false`;
      if (kind) q += ` and mimeType = '${KIND_MIME[kind]}'`;
      const url = `https://www.googleapis.com/drive/v3/files?q=${encodeURIComponent(q)}&orderBy=${encodeURIComponent('modifiedTime desc')}&pageSize=${max}`
        + `&fields=${encodeURIComponent('files(id,name,mimeType,modifiedTime,webViewLink)')}&supportsAllDrives=true&includeItemsFromAllDrives=true`;
      const r = p.http({ url, headers: authHeaders() });
      if (r.status >= 400) throw new HttpError('Google Drive', r.status, readableError(r.body));
      const files = ((JSON.parse(r.body).files as DriveFile[]) ?? []);
      return {
        content: { files: files.map(row) },
        summary: `Searched Drive for “${name}” — ${files.length} file${files.length === 1 ? '' : 's'}`,
        links: files.slice(0, 5).flatMap(link),
      };
    },
  };

  const listTool: AssistantTool = {
    spec: spec('google_list_folder'),
    run(args, _plan, tc) {
      const given = typeof args.folder === 'string' ? args.folder.trim() : '';
      let folder: string | null;
      if (given) {
        folder = fileIdFrom(given);
        if (!folder) throw new AppError('Not a Drive folder id or URL.');
      } else {
        folder = fileIdFrom(tc.scope?.driveFolderId);
        if (!folder) throw new AppError(tc.scope ? 'The selected program has no Drive folder yet.' : 'No program is selected; give a folder.');
      }
      const meta = drive.get(folder);
      if (meta.mimeType !== MIME.folder) throw new AppError(`${meta.name} is not a folder.`);
      const files = drive.children(folder).slice(0, 500);
      return {
        content: { folder: meta.name, folderId: folder, files: files.map(row) },
        summary: `Listed “${meta.name}” — ${files.length} item${files.length === 1 ? '' : 's'}`,
        links: link(meta),
      };
    },
  };

  const readTool: AssistantTool = {
    spec: spec('google_read_doc'),
    run(args) {
      const id = fileIdFrom(typeof args.file === 'string' ? args.file : '');
      if (!id) throw new AppError('Not a Google Docs id or URL.');
      const meta = drive.get(id);
      if (meta.mimeType !== MIME.doc) throw new AppError(`${meta.name} is a ${driveKind(meta.mimeType)}, not a Google Doc; only Google Docs can be read.`);
      const r = p.http({ url: `https://www.googleapis.com/drive/v3/files/${encodeURIComponent(id)}/export?mimeType=${encodeURIComponent('text/plain')}`, headers: authHeaders() });
      if (r.status >= 400) throw new HttpError('Google Drive', r.status, readableError(r.body));
      return { content: { title: meta.name, text: r.body.slice(0, MAX_DOCUMENT_CHARACTERS) }, summary: `Read “${meta.name}”`, links: link(meta) };
    },
  };

  return {
    id: 'google', displayName: 'Google Drive', isConnected: true,
    systemNotes: GOOGLE_NOTES,
    tools: [searchTool, listTool, readTool],
    // No write tools: nothing may be changed in Drive.
    scopeViolations: (targets: RecordTarget[]) => targets.map((t) => `${t.kind === 'existing' ? t.object : 'new ' + t.object}: Google Drive is read-only for Bill on this page`),
  };
}
