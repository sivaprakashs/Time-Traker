import { describe, expect, it } from 'vitest';
import {
  aggregateEntriesByCalendarDay,
  computeEffectiveSeconds,
  formatDurationHMS,
  formatDurationHuman,
  getCompanyDayBoundsMs,
  getISTDateString,
  getISTMonthBounds,
  getISTWeekBounds,
  istDateTimeToUtcIso,
  utcIsoToISTTimeInput,
} from '@/lib/timezone';
import type { BreakSession, TimeEntryWithRelations } from '@/types/database';

describe('Asia/Kolkata timezone and timer calculations', () => {
  it('computes IST calendar date correctly across UTC midnight boundary', () => {
    // 2026-11-26T19:00:00Z is 2026-11-27 00:30 IST
    expect(getISTDateString('2026-11-26T19:00:00Z')).toBe('2026-11-27');
    // 2026-11-26T18:00:00Z is 2026-11-26 23:30 IST
    expect(getISTDateString('2026-11-26T18:00:00Z')).toBe('2026-11-26');
  });

  it('converts IST date + time to UTC ISO and back accurately', () => {
    const utcIso = istDateTimeToUtcIso('2026-11-26', '09:30');
    expect(utcIso).toBe('2026-11-26T04:00:00.000Z');
    expect(utcIsoToISTTimeInput(utcIso)).toBe('09:30');
  });

  it('computes Monday-Sunday week bounds and month bounds in IST', () => {
    // 2026-11-26 is a Thursday
    expect(getISTWeekBounds('2026-11-26')).toEqual({
      start: '2026-11-23',
      end: '2026-11-29',
    });
    expect(getISTMonthBounds('2026-11-26')).toEqual({
      start: '2026-11-01',
      end: '2026-11-30',
    });
  });

  it('calculates elapsed seconds from saved timestamps across refreshes and pauses', () => {
    const runningEntry = {
      status: 'running' as const,
      accumulated_seconds: 120,
      duration_seconds: 0,
      last_resumed_at: '2026-11-26T04:00:00.000Z',
    };
    const nowMs = new Date('2026-11-26T04:01:15.000Z').getTime();
    expect(computeEffectiveSeconds(runningEntry, nowMs)).toBe(195);

    const pausedEntry = {
      status: 'paused' as const,
      accumulated_seconds: 195,
      duration_seconds: 195,
      last_resumed_at: null,
    };
    expect(computeEffectiveSeconds(pausedEntry, nowMs + 60000)).toBe(195);

    const completedEntry = {
      status: 'completed' as const,
      accumulated_seconds: 3600,
      duration_seconds: 3600,
      last_resumed_at: null,
    };
    expect(computeEffectiveSeconds(completedEntry, nowMs)).toBe(3600);
  });

  it('formats durations cleanly', () => {
    expect(formatDurationHMS(3665)).toBe('01:01:05');
    expect(formatDurationHuman(5400)).toBe('1h 30m');
    expect(formatDurationHuman(45)).toBe('45s');
  });

  it('splits overnight work and breaks across calendar days matching PG17 day windows without double counting', () => {
    // 2026-10-08 22:00+05:30 (16:30Z) -> 2026-10-09 02:00+05:30 (20:30Z), 4h gross
    // Break 1: 22:30..23:00 IST (1800s on Oct 8)
    // Break 2 (crosses midnight 23:45..00:15 IST): 900s on Oct 8 + 900s on Oct 9 = 1800s
    // Break 3: 00:30..01:30 IST (3600s on Oct 9)
    // Expected Oct 8 work = 7200 - (1800 + 900) = 4500s; breaks = 2700s
    // Expected Oct 9 work = 7200 - (900 + 3600) = 2700s; breaks = 4500s
    const overnightEntry: TimeEntryWithRelations = {
      id: 'overnight-1',
      user_id: 'u1',
      project_id: 'p1',
      task_id: null,
      description: 'Overnight release deploy and validation',
      status: 'completed',
      entry_type: 'manual',
      work_date: '2026-10-08',
      started_at: '2026-10-08T16:30:00.000Z',
      ended_at: '2026-10-08T20:30:00.000Z',
      last_resumed_at: null,
      accumulated_seconds: 7200,
      duration_seconds: 7200,
      break_seconds: 7200,
      created_at: '2026-10-08T16:30:00.000Z',
      updated_at: '2026-10-08T20:30:00.000Z',
      break_sessions: [
        {
          id: 'b1',
          company_id: 'c1',
          time_entry_id: 'overnight-1',
          user_id: 'u1',
          category: 'tea_coffee',
          notes: '',
          started_at: '2026-10-08T17:00:00.000Z',
          ended_at: '2026-10-08T17:30:00.000Z',
          duration_seconds: 1800,
          deleted_at: null,
          deleted_by: null,
          deleted_with_parent: false,
          delete_batch_id: null,
          created_at: '2026-10-08T17:00:00.000Z',
          updated_at: '2026-10-08T17:30:00.000Z',
        },
        {
          id: 'b2',
          company_id: 'c1',
          time_entry_id: 'overnight-1',
          user_id: 'u1',
          category: 'personal',
          notes: '',
          started_at: '2026-10-08T18:15:00.000Z',
          ended_at: '2026-10-08T18:45:00.000Z',
          duration_seconds: 1800,
          deleted_at: null,
          deleted_by: null,
          deleted_with_parent: false,
          delete_batch_id: null,
          created_at: '2026-10-08T18:15:00.000Z',
          updated_at: '2026-10-08T18:45:00.000Z',
        },
        {
          id: 'b3',
          company_id: 'c1',
          time_entry_id: 'overnight-1',
          user_id: 'u1',
          category: 'lunch',
          notes: '',
          started_at: '2026-10-08T19:00:00.000Z',
          ended_at: '2026-10-08T20:00:00.000Z',
          duration_seconds: 3600,
          deleted_at: null,
          deleted_by: null,
          deleted_with_parent: false,
          delete_batch_id: null,
          created_at: '2026-10-08T19:00:00.000Z',
          updated_at: '2026-10-08T20:00:00.000Z',
        },
      ] as BreakSession[],
    };

    const totals = aggregateEntriesByCalendarDay(
      [overnightEntry],
      ['2026-10-08', '2026-10-09'],
      new Date('2026-10-09T06:00:00.000Z').getTime(),
      'Asia/Kolkata',
    );
    expect(totals.get('2026-10-08')).toEqual({ workSeconds: 4500, breakSeconds: 2700 });
    expect(totals.get('2026-10-09')).toEqual({ workSeconds: 2700, breakSeconds: 4500 });
    // Sum of both calendar days equals exact net duration_seconds (7200) and total break_seconds (7200)
    expect(totals.get('2026-10-08')!.workSeconds + totals.get('2026-10-09')!.workSeconds).toBe(7200);

    // Company timezone awareness: America/New_York EDT (UTC-4 on 2026-10-08)
    const nyBounds = getCompanyDayBoundsMs('2026-10-08', 'America/New_York');
    expect(new Date(nyBounds.dayStartMs).toISOString()).toBe('2026-10-08T04:00:00.000Z');
    expect(new Date(nyBounds.dayEndMs).toISOString()).toBe('2026-10-09T04:00:00.000Z');
  });
});
