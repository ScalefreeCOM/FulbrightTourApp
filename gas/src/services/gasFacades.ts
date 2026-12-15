/**
 * The Apps Script classes the REST APIs cannot replace. Each is a small interface that tests fake; the real
 * implementation only runs inside Apps Script (it is built, not unit-tested).
 */

export interface PhotoSlot {
  /** The placeholder paragraph text in the document (see `photoToken` in core/reportPhotos.ts). */
  token: string;
  /** Drive id of the ORIGINAL photo. */
  fileId: string;
  /** Width of the picture in the document, in points. */
  widthPt: number;
}

/** The Docs REST API cannot take image bytes (only a public URL). The Apps Script `DocumentApp` can: each token
 * paragraph is replaced by the photo, centered. A photo that cannot be inserted leaves its paragraph empty. */
export interface DocsImageInserter {
  insertImages(documentId: string, slots: PhotoSlot[]): { inserted: number; failed: number };
}

const escapeForFindText = (s: string): string => s.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');

export const gasDocsImageInserter: DocsImageInserter = {
  insertImages(documentId, slots) {
    const doc = DocumentApp.openById(documentId);
    const body = doc.getBody();
    let inserted = 0, failed = 0;
    for (const slot of slots) {
      const found = body.findText(escapeForFindText(slot.token));
      if (!found) { failed += 1; continue; }
      const paragraph = found.getElement().getParent().asParagraph();
      try {
        const blob = DriveApp.getFileById(slot.fileId).getBlob();
        paragraph.clear();
        const image = paragraph.appendInlineImage(blob);
        const w = image.getWidth(), h = image.getHeight();
        if (w > slot.widthPt && w > 0) { image.setWidth(slot.widthPt); image.setHeight(Math.round((h * slot.widthPt) / w)); }
        paragraph.setAlignment(DocumentApp.HorizontalAlignment.CENTER);
        inserted += 1;
      } catch {
        paragraph.clear();
        failed += 1;
      }
    }
    doc.saveAndClose();
    return { inserted, failed };
  },
};

let docsImages: DocsImageInserter | undefined;

/** The inserter handlers use: the Apps Script one, unless a test installed a fake. */
export function docsImageInserter(): DocsImageInserter { return docsImages ?? gasDocsImageInserter; }

/** Tests only: install a fake (or `undefined` to go back to the real one). */
export function setDocsImageInserter(x: DocsImageInserter | undefined): void { docsImages = x; }
