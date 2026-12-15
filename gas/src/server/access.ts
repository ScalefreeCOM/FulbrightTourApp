import type { Platform } from '../platform';
import { AppError } from '../platform';
import type { SalesforceClient } from '../services/salesforce';
import type { Ctx } from './registry';

/**
 * Who may use the web app. The deployment is open to any Google account, so access is decided here:
 * a person gets in only if they have connected Salesforce AND the Salesforce user they signed in as is active and has
 * the same email address as their Google account (User.Email in Salesforce). Nobody else gets any data.
 */

/** User Property holding the (lower-case) Google email that passed the Salesforce check. */
export const ACCESS_PROP = 'access.verifiedEmail';

/** Answer without verification: the page needs these to show the sign-in screen. */
export const OPEN_HANDLERS: readonly string[] = ['getState', 'salesforceConnectUrl', 'salesforceDisconnect'];
/** Administrators (Script Property "admins") may also set the app up before they can sign in to Salesforce. */
export const ADMIN_HANDLERS: readonly string[] = ['getSettings', 'saveSettings', 'saveMappingOverride', 'saveSecret'];

const NOT_ALLOWED = 'You do not have access. Connect Salesforce with the user whose email address is the same as your Google account.';

export function isVerified(p: Platform, sf: SalesforceClient, email: string): boolean {
  return email !== '' && sf.isConnected && p.userProps.get(ACCESS_PROP) === email.toLowerCase();
}

/** Throws when this person may not call handler `name`. */
export function checkAccess(ctx: Ctx, name: string): void {
  if (!ctx.userEmail) throw new AppError('Your Google account email address could not be read. Sign in with a Google account and try again.');
  if (OPEN_HANDLERS.includes(name)) return;
  if (ctx.isAdmin && ADMIN_HANDLERS.includes(name)) return;
  if (!isVerified(ctx.platform, ctx.sf, ctx.userEmail)) throw new AppError(NOT_ALLOWED);
}

/**
 * Called right after the Salesforce sign-in: the signed-in Salesforce user must be active and listed in the user
 * table with the person's Google email. Otherwise the Salesforce connection is dropped again.
 */
export function verifySalesforceUser(p: Platform, sf: SalesforceClient): void {
  const email = p.userEmail().trim().toLowerCase();
  const deny = (msg: string): never => { sf.disconnect(); p.userProps.remove(ACCESS_PROP); throw new AppError(msg); };
  if (!email) return deny('Your Google account email address could not be read, so access cannot be checked.');
  let userId = '';
  try { userId = String(sf.call('GET', '/services/oauth2/userinfo')?.user_id ?? ''); } catch { return deny('Salesforce could not confirm who signed in.'); }
  if (!/^[A-Za-z0-9]{15,18}$/.test(userId)) return deny('Salesforce could not confirm who signed in.');
  let rows: unknown[] = [];
  try { rows = sf.query(`SELECT Id FROM User WHERE Id = '${sf.esc(userId)}' AND Email = '${sf.esc(email)}' AND IsActive = true LIMIT 1`); } catch { return deny('Salesforce could not check your user.'); }
  if (rows.length === 0) return deny(`No active Salesforce user has the email address ${email}. Only people in the Salesforce user table can use this app.`);
  p.userProps.set(ACCESS_PROP, email);
}
