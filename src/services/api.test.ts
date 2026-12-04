import { beforeEach, describe, expect, it, vi } from 'vitest';

const mockSelect = vi.fn();
const mockFrom = vi.fn();
const mockRpc = vi.fn();

vi.mock('@/lib/supabase', () => ({
  requireSupabase: () => ({
    from: (table: string) => {
      mockFrom(table);
      return {
        select: mockSelect,
      };
    },
    rpc: mockRpc,
  }),
}));

import {
  TIME_ENTRY_SELECT,
  attachBreakSessionsToEntries,
  endBreakSession,
  fetchActiveBreakSession,
  fetchBreakSessionsForEntries,
  fetchBreakSessionsForEntry,
  fetchTimeEntries,
  startBreakSession,
  updateTimeEntry,
} from '@/services/api';

describe('time_entries PostgREST profile relationship embedding', () => {
  beforeEach(() => {
    mockSelect.mockReset();
    mockFrom.mockReset();
    mockRpc.mockReset();
  });

  it('qualifies the profiles embedding with time_entries_user_id_fkey', () => {
    expect(TIME_ENTRY_SELECT).toContain(
      'profile:profiles!time_entries_user_id_fkey(id, full_name, email, department)',
    );
    expect(TIME_ENTRY_SELECT).not.toMatch(/profile:profiles\(/);
    expect(TIME_ENTRY_SELECT).toContain('project:projects(id, name, code, color)');
    expect(TIME_ENTRY_SELECT).toContain('task:tasks(id, title, status)');
  });

  it('uses TIME_ENTRY_SELECT when querying time_entries in fetchTimeEntries', async () => {
    const chain = {
      is: () => chain,
      order: () => chain,
      eq: () => chain,
      gte: () => chain,
      lte: () => chain,
      limit: () => chain,
      then: (onFulfilled: (value: { data: unknown[]; error: null }) => unknown) =>
        Promise.resolve({ data: [], error: null }).then(onFulfilled),
    };
    mockSelect.mockReturnValueOnce(chain);

    const rows = await fetchTimeEntries({ companyId: '11111111-1111-4111-8111-111111111111' });

    expect(rows).toEqual([]);
    expect(mockSelect).toHaveBeenCalledWith(TIME_ENTRY_SELECT);
  });

  it('uses TIME_ENTRY_SELECT when hydrating an updated time entry', async () => {
    const hydratedEntry = {
      id: '33333333-3333-4333-8333-333333333333',
      project_id: '22222222-2222-4222-8222-222222222222',
      task_id: null,
      description: 'Updated work',
    };
    mockRpc.mockResolvedValueOnce({ data: { id: hydratedEntry.id }, error: null });
    mockSelect.mockReturnValueOnce({
      eq: () => ({
        single: () => Promise.resolve({ data: hydratedEntry, error: null }),
      }),
    });

    const result = await updateTimeEntry(hydratedEntry.id, {
      project_id: hydratedEntry.project_id,
      task_id: null,
      description: 'Updated work',
    });

    expect(result).toEqual(hydratedEntry);
    expect(mockSelect).toHaveBeenCalledWith(TIME_ENTRY_SELECT);
  });

  it('fetches break_sessions and hydrates time entries on start_break and end_break', async () => {
    const activeBreak = {
      id: '44444444-4444-4444-8444-444444444444',
      time_entry_id: '33333333-3333-4333-8333-333333333333',
      category: 'tea_coffee',
      ended_at: null,
    };
    const activeBreakChain = {
      eq: () => activeBreakChain,
      is: () => activeBreakChain,
      order: () => activeBreakChain,
      limit: () => activeBreakChain,
      maybeSingle: () => Promise.resolve({ data: activeBreak, error: null }),
    };
    mockSelect.mockReturnValueOnce(activeBreakChain);
    const open = await fetchActiveBreakSession(activeBreak.time_entry_id);
    expect(mockFrom).toHaveBeenCalledWith('break_sessions');
    expect(open).toEqual(activeBreak);

    const listChain = {
      eq: () => listChain,
      is: () => listChain,
      order: () => Promise.resolve({ data: [activeBreak], error: null }),
    };
    mockSelect.mockReturnValueOnce(listChain);
    const list = await fetchBreakSessionsForEntry(activeBreak.time_entry_id);
    expect(list).toEqual([activeBreak]);

    const pausedEntry = { id: activeBreak.time_entry_id, status: 'paused', break_seconds: 0 };
    mockRpc.mockResolvedValueOnce({ data: { id: pausedEntry.id }, error: null });
    mockSelect.mockReturnValueOnce({
      eq: () => ({
        single: () => Promise.resolve({ data: pausedEntry, error: null }),
      }),
    });
    const started = await startBreakSession({
      entryId: pausedEntry.id,
      category: 'lunch',
      notes: 'Lunch',
    });
    expect(mockRpc).toHaveBeenCalledWith('start_break', {
      p_entry_id: pausedEntry.id,
      p_category: 'lunch',
      p_notes: 'Lunch',
    });
    expect(started).toEqual(pausedEntry);

    const resumedEntry = { id: activeBreak.time_entry_id, status: 'running', break_seconds: 600 };
    mockRpc.mockResolvedValueOnce({ data: { id: resumedEntry.id }, error: null });
    mockSelect.mockReturnValueOnce({
      eq: () => ({
        single: () => Promise.resolve({ data: resumedEntry, error: null }),
      }),
    });
    const ended = await endBreakSession({ entryId: resumedEntry.id, breakId: activeBreak.id });
    expect(mockRpc).toHaveBeenCalledWith('end_break', {
      p_entry_id: resumedEntry.id,
      p_break_id: activeBreak.id,
    });
    expect(ended).toEqual(resumedEntry);
  });

  it('fetches break_sessions in batches and hydrates entries preserving non-break rows', async () => {
    const entryIds = Array.from({ length: 205 }, (_, idx) => `entry-${idx}`);
    const sessionA = {
      id: 'brk-1',
      time_entry_id: 'entry-0',
      category: 'lunch',
      started_at: '2026-12-03T07:00:00.000Z',
      ended_at: '2026-12-03T07:30:00.000Z',
      duration_seconds: 1800,
      deleted_at: null,
    };
    const sessionB = {
      id: 'brk-2',
      time_entry_id: 'entry-0',
      category: 'tea_coffee',
      started_at: '2026-12-03T10:00:00.000Z',
      ended_at: '2026-12-03T10:05:00.000Z',
      duration_seconds: 300,
      deleted_at: null,
    };

    const inCalls: string[][] = [];
    const buildBatchChain = (result: unknown[]) => {
      const chain = {
        in: (_col: string, chunk: string[]) => {
          inCalls.push(chunk);
          return chain;
        },
        is: () => chain,
        eq: () => chain,
        order: () => chain,
        then: (onFulfilled: (value: { data: unknown[]; error: null }) => unknown) =>
          Promise.resolve({ data: result, error: null }).then(onFulfilled),
      };
      return chain;
    };

    mockSelect
      .mockReturnValueOnce(buildBatchChain([sessionA, sessionB]))
      .mockReturnValueOnce(buildBatchChain([]));

    const sessions = await fetchBreakSessionsForEntries(entryIds);
    expect(inCalls).toHaveLength(2);
    expect(inCalls[0]).toHaveLength(200);
    expect(inCalls[1]).toHaveLength(5);
    expect(sessions).toEqual([sessionA, sessionB]);

    mockSelect.mockReturnValueOnce(buildBatchChain([sessionA, sessionB]));
    const hydrated = await attachBreakSessionsToEntries([
      {
        id: 'entry-0',
        user_id: 'u1',
        project_id: 'p1',
        task_id: null,
        description: 'Work',
        status: 'completed',
        entry_type: 'timer',
        work_date: '2026-12-03',
        started_at: '2026-12-03T06:00:00.000Z',
        last_resumed_at: null,
        ended_at: '2026-12-03T11:00:00.000Z',
        accumulated_seconds: 15900,
        duration_seconds: 15900,
        break_seconds: 2100,
        created_at: '2026-12-03T06:00:00.000Z',
        updated_at: '2026-12-03T11:00:00.000Z',
      },
      {
        id: 'entry-empty',
        user_id: 'u1',
        project_id: null,
        task_id: null,
        description: 'Ad-hoc task',
        status: 'completed',
        entry_type: 'manual',
        work_date: '2026-12-03',
        started_at: '2026-12-03T12:00:00.000Z',
        last_resumed_at: null,
        ended_at: '2026-12-03T13:00:00.000Z',
        accumulated_seconds: 3600,
        duration_seconds: 3600,
        break_seconds: 0,
        created_at: '2026-12-03T12:00:00.000Z',
        updated_at: '2026-12-03T13:00:00.000Z',
      },
    ]);

    expect(hydrated[0].break_sessions).toEqual([sessionA, sessionB]);
    expect(hydrated[1].break_sessions).toEqual([]);
  });

  it('applies startDate, endDate, and includeActive filters cleanly in fetchTimeEntries', async () => {
    const gteCalls: Array<[string, string]> = [];
    const lteCalls: Array<[string, string]> = [];
    const eqCalls: Array<[string, unknown]> = [];

    const chain = {
      is: () => chain,
      order: () => chain,
      eq: (col: string, val: unknown) => {
        eqCalls.push([col, val]);
        return chain;
      },
      gte: (col: string, val: string) => {
        gteCalls.push([col, val]);
        return chain;
      },
      lte: (col: string, val: string) => {
        lteCalls.push([col, val]);
        return chain;
      },
      limit: () => chain,
      then: (onFulfilled: (value: { data: unknown[]; error: null }) => unknown) =>
        Promise.resolve({ data: [], error: null }).then(onFulfilled),
    };
    mockSelect.mockReturnValueOnce(chain);

    await fetchTimeEntries({
      companyId: '11111111-1111-4111-8111-111111111111',
      startDate: '2026-12-01',
      endDate: '2026-12-07',
      includeActive: true,
    });

    expect(gteCalls).toEqual([['work_date', '2026-12-01']]);
    expect(lteCalls).toEqual([['work_date', '2026-12-07']]);
    expect(eqCalls).toEqual([['company_id', '11111111-1111-4111-8111-111111111111']]);
  });
});
