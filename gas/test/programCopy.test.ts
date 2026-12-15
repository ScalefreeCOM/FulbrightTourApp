import { describe, expect, it } from 'vitest';
import { Mapping } from '../src/core/mapping';
import { campaignFields, opportunityFields, renamed, shiftDays, suggestedName } from '../src/core/programCopy';

// Port of Tests/StudyToursCoreTests/ProgramCopyTests.swift
const m = new Mapping();

describe('ProgramCopy', () => {
  it('suggested name follows the new start', () => {
    expect(suggestedName('2026.09 Brussels Study Tour', '2027-09-14')).toBe('2027.09 Brussels Study Tour');
    expect(suggestedName('2026.04 Luxembourg Study Tour', '2027-05-02')).toBe('2027.05 Luxembourg Study Tour');
    expect(suggestedName('Study Tour Brussels 2026', '2027-09-14')).toBe('Study Tour Brussels 2027');
    expect(suggestedName('Study Tour Brussels', '2027-09-14')).toBe('Study Tour Brussels 2027');
  });

  it('visit names are renamed', () => {
    expect(renamed('2026.09 Brussels Study Tour – Example Ministry', '2026.09 Brussels Study Tour', '2027.09 Brussels Study Tour')).toBe('2027.09 Brussels Study Tour – Example Ministry');
    expect(renamed('Example Agency 2026.09', '2026.09 Brussels Study Tour', '2027.09 Brussels Study Tour')).toBe('Example Agency 2027.09');
    expect(renamed('Example Agency', '2026.09 Brussels Study Tour', '2027.09 Brussels Study Tour')).toBe('Example Agency');
  });

  it('campaign drops documents and results', () => {
    const source: Record<string, any> = {
      Id: '701A', Name: '2026.09 Brussels Study Tour', ParentId: '701P', Type: 'Study Tour', Status: 'Completed',
      StartDate: '2026-09-14', EndDate: '2026-09-18', ActualCost: 1200, NumberSent: 40, BudgetedCost: 5000,
      Study_Tour_City__c: 'Brussels', Drive_Folder__c: 'https://drive.example.com/f', Agenda_Document__c: 'https://docs.example.com/a',
      Feedback_Form__c: 'https://docs.example.com/form', Feedback_Responses__c: 'https://docs.example.com/s',
      Report_External__c: 'https://docs.example.com/r', Report_Internal__c: 'https://docs.example.com/ri', Knowledge_Base__c: 'https://docs.example.com/own-kb',
      OwnerId: '005A', Description: null, attributes: { type: 'Campaign' },
    };
    const creatable = new Set(Object.keys(source).filter((k) => k !== 'Id'));
    const f = campaignFields(m, { source, creatable, name: ' 2027.09 Brussels Study Tour ', start: '2027-09-13', end: '2027-09-17', knowledgeBaseURL: 'https://docs.example.com/global-kb' });
    expect(f.Name).toBe('2027.09 Brussels Study Tour');
    expect(f.StartDate).toBe('2027-09-13');
    expect(f.EndDate).toBe('2027-09-17');
    expect(f.ParentId).toBe('701P');
    expect(f.Type).toBe('Study Tour');
    expect(f.Study_Tour_City__c).toBe('Brussels');
    expect(f.BudgetedCost).toBe(5000);
    expect(f.Knowledge_Base__c).toBe('https://docs.example.com/global-kb');
    expect(f.IsActive).toBe(true);
    for (const gone of ['Id', 'Status', 'ActualCost', 'NumberSent', 'Drive_Folder__c', 'Agenda_Document__c', 'Feedback_Form__c', 'Feedback_Responses__c', 'Report_External__c', 'Report_Internal__c', 'Description', 'attributes']) {
      expect(f[gone], gone).toBeUndefined();
    }
  });

  it('visit starts over but keeps organization and people', () => {
    const source: Record<string, any> = {
      Id: '006A', Name: '2026.09 Brussels Study Tour – Example Ministry', AccountId: '001A', StageName: 'Closed Lost',
      CloseDate: '2026-08-01', Probability: 0, ForecastCategoryName: 'Omitted', Loss_Reason__c: 'No time',
      Visit_Start__c: '2026-09-15T09:00:00.000+0000', Visit_End__c: '2026-09-15T11:00:00.000+0000', List_Deadline__c: '2026-09-01',
      Visit_Location__c: 'Example Street 1, 1000 Brussels', Attendee_List_Recipient__c: '003R', ContactId: '003C',
      Description: 'Ask for the large room.', CampaignId: '701A', Account: { Name: 'Example Ministry' },
      Budget_Confirmed__c: true, Discovery_Completed__c: true, ROI_Analysis_Completed__c: false,
    };
    const creatable = new Set(Object.keys(source).filter((k) => k !== 'Id' && k !== 'Account'));
    const f = opportunityFields(m, {
      source, creatable, checkboxes: new Set(['Budget_Confirmed__c', 'Discovery_Completed__c', 'ROI_Analysis_Completed__c']), programId: '701B',
      oldProgramName: '2026.09 Brussels Study Tour', newProgramName: '2027.09 Brussels Study Tour', shiftDays: 364, fallbackClose: '2027-09-17',
    });
    expect(f.Name).toBe('2027.09 Brussels Study Tour – Example Ministry');
    expect(f.CampaignId).toBe('701B');
    expect(f.AccountId).toBe('001A');
    expect(f.StageName).toBe('Qualification');
    expect(f.CloseDate).toBe('2027-07-31');
    expect(f.Visit_Location__c).toBe('Example Street 1, 1000 Brussels');
    expect(f.Attendee_List_Recipient__c).toBe('003R');
    expect(f.Description.startsWith('Copied from “2026.09 Brussels Study Tour – Example Ministry” (2026.09 Brussels Study Tour), stage there: Closed Lost.')).toBe(true);
    expect(f.Description.endsWith('Ask for the large room.')).toBe(true);
    for (const gone of ['Id', 'Probability', 'ForecastCategoryName', 'Loss_Reason__c', 'Visit_Start__c', 'Visit_End__c', 'List_Deadline__c', 'ContactId', 'Account', 'Budget_Confirmed__c', 'Discovery_Completed__c', 'ROI_Analysis_Completed__c']) {
      expect(f[gone], gone).toBeUndefined();
    }
    expect(shiftDays('2026-09-14', '2027-09-13')).toBe(364);
  });

  it('uses the fallback close date for a visit without one', () => {
    const f = opportunityFields(m, { source: { Name: 'X' }, creatable: new Set(['Name']), programId: '701B', oldProgramName: 'a', newProgramName: 'b', shiftDays: 1, fallbackClose: '2027-09-17' });
    expect(f.CloseDate).toBe('2027-09-17');
    expect(f.Description).toBeUndefined();
  });
});
