import { describe, expect, it } from 'vitest';
import { Mapping } from '../src/core/mapping';

describe('Mapping', () => {
  it('uses the shared defaults', () => {
    const m = new Mapping();
    expect(m.get('member.birthDate')).toBe('Birth_Date__c');
    expect(m.list('task.phaseValues')).toHaveLength(7);
    expect(m.list('hostVisit.stagesInDiscussion')).toEqual(['Proposal', 'Negotiation']);
  });

  it('overrides only what differs and ignores unknown keys', () => {
    const m = new Mapping({ member: { birthDate: 'DOB__c', nonsense: 'x' }, _comment: 'ignored' });
    expect(m.get('member.birthDate')).toBe('DOB__c');
    expect(m.get('member.email')).toBe('Email');
    expect(() => m.get('member.nonsense')).toThrow();
  });

  it('lists the custom fields per object', () => {
    const f = new Mapping().customFields();
    expect(f).toContainEqual({ object: 'Lead', field: 'Birth_Date__c' });
    expect(f).toContainEqual({ object: 'Campaign', field: 'Study_Tour_Topic__c' });
    expect(f.every((x) => x.field.endsWith('__c'))).toBe(true);
  });
});
