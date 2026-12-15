import { describe, expect, it } from 'vitest';
import { PROP } from '../src/core/config';
import { SF_PROP } from '../src/services/salesforce';
import { createCtx } from '../src/server/registry';
import { attendingSubquery, dataProtectionTask, prepareValue } from '../src/services/salesforceMembers';
import { parseDate } from '../src/core/dates';
import { toCsv } from '../src/core/text';
import { fakePlatform } from './helpers/fakePlatform';

function ctx() {
  const p = fakePlatform({ now: new Date('2026-10-05T10:00:00Z') });
  p.userProps.set(SF_PROP.refresh, 'R'); p.userProps.set(SF_PROP.access, 'A'); p.userProps.set(SF_PROP.instance, 'https://inst.example.my.salesforce.com');
  p.scriptProps.set(PROP.config, JSON.stringify({ salesforceURL: 'https://org.example.my.salesforce.com', salesforceConsumerKey: 'KEY' }));
  return createCtx(p);
}

describe('salesforceMembers', () => {
  it('builds the attending sub-query from the mapping and escapes ids', () => {
    const { sf } = ctx();
    expect(attendingSubquery(sf, "701'x")).toBe("SELECT LeadId FROM CampaignMember WHERE CampaignId = '701\\'x' AND LeadId != null AND Attendance_Status__c = 'Attending'");
  });

  it('builds the audit Task exactly like the desktop app', () => {
    const { sf } = ctx();
    expect(dataProtectionTask(sf, '00Q000000000001AAA', ['birthDate', 'passportNumber'], 'Program Example Tour', new Date('2026-10-05T23:59:00Z'))).toEqual({
      WhoId: '00Q000000000001AAA', Subject: 'Data protection: passport data deleted',
      Description: 'Cleared fields: Date of birth, Passport / ID number.\nScope: Program Example Tour.\nDeleted by the Fulbright Study Tours app.',
      Status: 'Completed', Priority: 'Normal', ActivityDate: '2026-10-05',
    });
  });

  it('prepares values: empty clears, dates become ISO within the years Salesforce accepts', () => {
    const parse = (s: string) => parseDate(s);
    expect(prepareValue('firstName', '  ', parse)).toEqual({ value: null });
    expect(prepareValue('firstName', 'Jane', parse)).toEqual({ value: 'Jane' });
    expect(prepareValue('birthDate', '03.04.1990', parse)).toEqual({ value: '1990-04-03' });
    expect(prepareValue('birthDate', 'x', parse)).toHaveProperty('error');
    expect(prepareValue('birthDate', '1600-01-01', parse)).toHaveProperty('error');
  });
});

describe('toCsv', () => {
  it('quotes, doubles quotes and defuses spreadsheet formulas', () => {
    expect(toCsv([['a', 'b;c', 'say "hi"'], ['=1+1', '+49 30 1', '-5']], ';')).toBe('a;"b;c";"say ""hi"""\r\n\'=1+1;+49 30 1;-5\r\n');
  });
});
