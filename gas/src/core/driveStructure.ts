/**
 * Names and URLs of the study tours' Drive files. Port of Logic/DriveStructure.swift (the naming part).
 * The tour folder is named like the program. Setup creates the folder and the agenda copy only; the other
 * sub-folders are created by the feature that needs them (letters, photos), under the names below.
 */

export const agendaName = (program: string): string => `${program} – Agenda`;
export const feedbackFormName = (program: string): string => `${program} – Feedback`;
export const reportName = (program: string): string => `${program} – Report (for publication)`;
export const internalReportName = (program: string): string => `${program} – Report (INTERNAL)`;
export const internalReportSourcesName = (program: string): string => `${program} – Report (INTERNAL, with sources)`;
export const whatsappPhotosFolderName = (program: string): string => `${program} – WhatsApp photos`;
/** Default sub-folder name for invitation letters and signed PDFs. */
export const LETTERS_FOLDER = 'Invitation letters';

/** Folder name for a tour: the program name, without line breaks and slashes' surrounding blanks. */
export const tourFolderName = (program: string): string => program.replace(/\s+/g, ' ').trim();

export const folderUrl = (id: string): string => `https://drive.google.com/drive/folders/${id}`;
export const slidesUrl = (id: string): string => `https://docs.google.com/presentation/d/${id}/edit`;
export const formEditUrl = (id: string): string => `https://docs.google.com/forms/d/${id}/edit`;
export const docUrl = (id: string): string => `https://docs.google.com/document/d/${id}/edit`;
export const sheetUrl = (id: string): string => `https://docs.google.com/spreadsheets/d/${id}/edit`;
