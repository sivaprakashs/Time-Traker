import { beforeEach, describe, expect, it, vi } from 'vitest';

const mockSelect = vi.fn();
const mockRpc = vi.fn();

vi.mock('@/lib/supabase', () => ({
  requireSupabase: () => ({
    from: () => ({
      select: mockSelect,
    }),
    rpc: mockRpc,
  }),
}));

import { TIME_ENTRY_SELECT, fetchTimeEntries, updateTimeEntry } from '@/services/api';

describe('time_entries PostgREST profile relationship embedding', () => {
  beforeEach(() => {
    mockSelect.mockReset();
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
});
