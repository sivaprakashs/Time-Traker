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
  endBreakSession,
  fetchActiveBreakSession,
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
});
