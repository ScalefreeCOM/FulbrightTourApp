import { describe, expect, it } from 'vitest';
import { createLetterDocument, documentText, getDocument, openComments, updateDocument } from '../src/services/docsLetters';
import { newAddressee, newSigner, signatureTag, values } from '../src/core/invitationLetter';
import { fakePlatform, json } from './helpers/fakePlatform';

const TEMPLATE = 'TEMPLATE1234567';
const COPY = 'COPY123456789';

function doc(text: string) {
  return { body: { content: [{ paragraph: { elements: [{ startIndex: 1, textRun: { content: text } }] } }] } };
}

function ctxValues() {
  return values({
    tourName: 'Study Tour Berlin 2027', city: 'Berlin', tourStart: '2027-05-10', tourEnd: '2027-05-14',
    visit: { id: '006000000000001AAA', name: 'Visit', stage: 'Closed Won', organization: 'Example Embassy', recipientName: '', recipientEmail: '', recipientGreeting: '', location: 'Example Street 1', speakers: [], documents: [] },
    addressee: newAddressee('003000000000001AAA', 'Jane Doe', { greeting: 'Dear Ambassador Doe:' }), address: 'Example Street 1', body: 'Body text.', date: new Date('2027-02-01T10:00:00Z'), topic: 'Digital Democracy',
    signers: [newSigner('005A', 'Jane Doe', 'jane.doe@example.com'), newSigner('005B', 'John Doe', 'john.doe@example.com')],
  });
}

describe('Docs REST', () => {
  it('reads a document and its text with the user token', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url === `https://docs.googleapis.com/v1/documents/${TEMPLATE}` ? json(doc('Hello {{greeting}}')) : undefined));
    expect(documentText(p, TEMPLATE)).toBe('Hello {{greeting}}');
    expect(p.requests[0].headers?.Authorization).toBe('Bearer google-test-token');
    expect(getDocument(p, TEMPLATE).body).toBeDefined();
  });

  it('turns a missing template into a readable error', () => {
    const p = fakePlatform();
    p.respond(() => json({ error: { message: 'Requested entity was not found.' } }, 404));
    expect(() => documentText(p, TEMPLATE)).toThrow(/Check that you can open the template/);
  });

  it('sends nothing for an empty batch', () => {
    const p = fakePlatform();
    expect(updateDocument(p, COPY, [])).toEqual([]);
    expect(p.requests).toHaveLength(0);
  });

  it('lists only open comments', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.includes(`/files/${COPY}/comments`) ? json({ comments: [
      { content: 'Please shorten', resolved: false, author: { displayName: 'Jane Doe' } },
      { content: 'Done', resolved: true },
      { content: 'Removed', deleted: true },
      { content: 'No author' },
    ] }) : undefined));
    expect(openComments(p, COPY)).toEqual(['Jane Doe: Please shorten', 'No author']);
  });
});

describe('createLetterDocument', () => {
  it('copies the template into the letters folder, fills it and hides the signature tags', () => {
    const p = fakePlatform();
    let filled = doc('x');
    p.respond((r) => (r.url.includes('/drive/v3/files?') && r.method === 'get' ? json({ files: [] }) : undefined));
    p.respond((r) => (r.url.includes('/drive/v3/files?') && r.method === 'post' ? json({ id: 'FOLDER1234567', name: 'Invitation letters', mimeType: 'application/vnd.google-apps.folder' }) : undefined));
    p.respond((r) => (r.url.includes(`/files/${TEMPLATE}/copy`) ? json({ id: COPY, name: 'copy' }) : undefined));
    p.respond((r) => {
      if (!r.url.endsWith(`/documents/${COPY}:batchUpdate`)) return undefined;
      const reqs = JSON.parse(r.body!).requests as any[];
      if (reqs.some((x) => x.replaceAllText)) filled = doc(`Dear Ambassador Doe: ${signatureTag(0)} ${signatureTag(1)} {{typo}}`);
      return json({ replies: [] });
    });
    p.respond((r) => (r.url === `https://docs.googleapis.com/v1/documents/${COPY}` ? json(filled) : undefined));

    const name = 'Study Tour Berlin 2027 – Invitation letter – Example Embassy';
    const res = createLetterDocument(p, {
      templateId: TEMPLATE, templateText: 'Hello {{recipient_name}}\n{{body}}\n', tourFolderId: 'TOURFOLDER12345', folderName: 'Invitation letters',
      name, values: ctxValues(),
    });

    expect(res).toMatchObject({ id: COPY, url: `https://docs.google.com/document/d/${COPY}/edit`, folderId: 'FOLDER1234567', unfilled: ['{{typo}}'] });
    const copy = p.requests.find((r) => r.url.includes('/copy'))!;
    expect(JSON.parse(copy.body!)).toEqual({ name, parents: ['FOLDER1234567'] });
    const batches = p.requests.filter((r) => r.url.endsWith(':batchUpdate')).map((r) => JSON.parse(r.body!).requests as any[]);
    expect(batches).toHaveLength(2);
    expect(batches[0][0].insertText).toBeDefined();
    expect(batches[0][1].replaceAllText.containsText.text).toBe('{{body}}');
    expect(batches[1].every((x) => x.updateTextStyle)).toBe(true);
    expect(batches[1]).toHaveLength(2);
    // the template itself is never changed
    expect(p.requests.some((r) => r.url.includes(`documents/${TEMPLATE}:batchUpdate`))).toBe(false);
  });

  it('reuses an existing letters folder', () => {
    const p = fakePlatform();
    p.respond((r) => (r.url.includes('/drive/v3/files?') && r.method === 'get' ? json({ files: [{ id: 'FOLDEREXISTING1', name: 'Invitation letters' }] }) : undefined));
    p.respond((r) => (r.url.includes('/copy') ? json({ id: COPY }) : undefined));
    p.respond((r) => (r.url.endsWith(':batchUpdate') ? json({ replies: [] }) : undefined));
    p.respond((r) => (r.url === `https://docs.googleapis.com/v1/documents/${COPY}` ? json(doc('Done')) : undefined));
    const res = createLetterDocument(p, { templateId: TEMPLATE, templateText: '{{signature1}} {{body}}', tourFolderId: 'TOURFOLDER12345', folderName: 'Invitation letters', name: 'n', values: ctxValues() });
    expect(res.folderId).toBe('FOLDEREXISTING1');
    expect(p.requests.some((r) => r.method === 'post' && r.url.includes('/drive/v3/files?'))).toBe(false);
  });
});
