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
  assignTaskMembers,
  attachBreakSessionsToEntries,
  configureCompanyWorkdayWorkflow,
  createManualTimeEntry,
  createTask,
  deleteTask,
  endBreakSession,
  endWorkday,
  fetchActiveBreakSession,
  fetchBreakSessionsForEntries,
  fetchBreakSessionsForEntry,
  fetchTimeEntries,
  getCompanyWorkdays,
  getMyWorkdayStatus,
  getTaskProgressSummary,
  markWorkdayMissedEod,
  setProjectMembers,
  startBreakSession,
  startWorkday,
  submitLateWorkdaySummary,
  updateTask,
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

describe('Migration 005 RPC client wrappers', () => {
  beforeEach(() => {
    mockSelect.mockReset();
    mockFrom.mockReset();
    mockRpc.mockReset();
  });

  it('routes setProjectMembers through set_project_members RPC with deduplicated IDs and changed metadata', async () => {
    mockRpc.mockResolvedValueOnce({
      data: {
        changed: false,
        added_count: 0,
        removed_count: 0,
        scoped_member_ids: ['u-mgr', 'u-emp1'],
      },
      error: null,
    });

    const result = await setProjectMembers('proj-1', ['u-mgr', 'u-emp1', 'u-mgr'], 'u-mgr');
    expect(mockRpc).toHaveBeenCalledWith('set_project_members', {
      p_project_id: 'proj-1',
      p_user_ids: ['u-mgr', 'u-emp1'],
    });
    expect(result.changed).toBe(false);
    expect(mockFrom).not.toHaveBeenCalled();
  });

  it('routes task creation, assignment, status update, archiving, and deletion through Migration 005 RPCs', async () => {
    mockRpc
      .mockResolvedValueOnce({ data: { id: 'task-1', status: 'todo' }, error: null })
      .mockResolvedValueOnce({
        data: { task_id: 'task-1', primary_assignee_id: 'u-1', collaborator_ids: ['u-2'] },
        error: null,
      })
      .mockResolvedValueOnce({ data: { id: 'task-1', status: 'blocked' }, error: null })
      .mockResolvedValueOnce({ data: { id: 'task-1', status: 'archived' }, error: null })
      .mockResolvedValueOnce({ data: null, error: null });

    await createTask({
      project_id: 'proj-1',
      title: 'Build API',
      description: 'Auth endpoints',
      primary_assignee_id: 'u-1',
      collaborator_ids: ['u-2'],
      priority: 'high',
      created_by: 'u-mgr',
    });
    expect(mockRpc).toHaveBeenNthCalledWith(1, 'create_project_task', {
      p_project_id: 'proj-1',
      p_title: 'Build API',
      p_description: 'Auth endpoints',
      p_primary_assignee_id: 'u-1',
      p_secondary_assignee_ids: ['u-2'],
      p_priority: 'high',
      p_estimated_minutes: null,
      p_due_date: null,
      p_status: 'todo',
    });

    await assignTaskMembers({
      task_id: 'task-1',
      primary_assignee_id: 'u-1',
      collaborator_ids: ['u-2'],
      note: 'Sprint 4 owner',
    });
    expect(mockRpc).toHaveBeenNthCalledWith(2, 'assign_task_members', {
      p_task_id: 'task-1',
      p_primary_assignee_id: 'u-1',
      p_secondary_assignee_ids: ['u-2'],
      p_note: 'Sprint 4 owner',
    });

    await updateTask('task-1', { status: 'blocked', blocked_reason: 'Waiting for schema review' });
    expect(mockRpc).toHaveBeenNthCalledWith(3, 'update_task_status', {
      p_task_id: 'task-1',
      p_status: 'blocked',
      p_blocked_reason: 'Waiting for schema review',
    });

    await updateTask('task-1', { status: 'archived' });
    expect(mockRpc).toHaveBeenNthCalledWith(4, 'archive_task', {
      p_task_id: 'task-1',
    });

    await deleteTask('task-1');
    expect(mockRpc).toHaveBeenNthCalledWith(5, 'delete_task', {
      p_task_id: 'task-1',
    });

    await expect(updateTask('task-1', {})).rejects.toThrow(
      /Direct table updates to task metadata are disabled/i,
    );
  });

  it('supports nullable project_id on createManualTimeEntry and sets p_set_project_null on updateTimeEntry', async () => {
    const entryChain = {
      eq: () => entryChain,
      is: () => entryChain,
      single: () =>
        Promise.resolve({
          data: {
            id: 'entry-adhoc',
            project_id: null,
            task_id: null,
            description: 'Verbal coordination with design team',
          },
          error: null,
        }),
    };
    mockSelect.mockReturnValue(entryChain);
    mockRpc.mockResolvedValue({ data: { id: 'entry-adhoc' }, error: null });

    await createManualTimeEntry({
      company_id: 'comp-1',
      user_id: 'u-1',
      project_id: null,
      description: 'Verbal coordination with design team',
      work_date: '2026-12-05',
      start_time: '09:30',
      end_time: '10:30',
    });

    expect(mockRpc).toHaveBeenNthCalledWith(
      1,
      'create_manual_time_entry',
      expect.objectContaining({
        p_project_id: null,
        p_task_id: null,
        p_company_id: 'comp-1',
      }),
    );

    await updateTimeEntry('entry-adhoc', {
      project_id: null,
      task_id: null,
      description: 'Updated ad-hoc verbal discussion summary',
    });

    expect(mockRpc).toHaveBeenNthCalledWith(2, 'update_time_entry', {
      p_entry_id: 'entry-adhoc',
      p_project_id: null,
      p_task_id: null,
      p_set_task_null: true,
      p_description: 'Updated ad-hoc verbal discussion summary',
      p_started_at: null,
      p_ended_at: null,
      p_set_project_null: true,
    });
  });

  it('calls workday workflow configuration, start/end, missed EOD, late submission, and reporting RPCs', async () => {
    mockRpc.mockResolvedValue({ data: { ok: true }, error: null });

    await configureCompanyWorkdayWorkflow('comp-1', true);
    expect(mockRpc).toHaveBeenCalledWith('configure_company_workday_workflow', {
      p_company_id: 'comp-1',
      p_enabled: true,
    });

    await getMyWorkdayStatus('comp-1', '2026-12-05');
    expect(mockRpc).toHaveBeenCalledWith('get_my_workday_status', {
      p_company_id: 'comp-1',
      p_work_date: '2026-12-05',
    });

    await startWorkday('comp-1');
    expect(mockRpc).toHaveBeenCalledWith('start_workday', { p_company_id: 'comp-1' });

    await endWorkday({
      company_id: 'comp-1',
      daily_summary: 'Completed all sprint deliverables today',
    });
    expect(mockRpc).toHaveBeenCalledWith('end_workday', {
      p_company_id: 'comp-1',
      p_eod_summary: 'Completed all sprint deliverables today',
      p_work_date: null,
    });

    await markWorkdayMissedEod({
      company_id: 'comp-1',
      target_user_id: 'u-2',
      work_date: '2026-12-04',
      reason: 'Forgot EOD',
    });
    expect(mockRpc).toHaveBeenCalledWith('mark_workday_missed_eod', {
      p_company_id: 'comp-1',
      p_target_user_id: 'u-2',
      p_work_date: '2026-12-04',
      p_reason: 'Forgot EOD',
    });

    await submitLateWorkdaySummary({
      workday_id: 'wd-1',
      daily_summary: 'Finished verification scripts for 005',
      late_reason: 'Power outage at EOD',
    });
    expect(mockRpc).toHaveBeenCalledWith('submit_late_workday_summary', {
      p_workday_id: 'wd-1',
      p_eod_summary: 'Finished verification scripts for 005',
      p_late_note: 'Power outage at EOD',
    });

    await getCompanyWorkdays({ company_id: 'comp-1', start_date: '2026-12-01', end_date: '2026-12-05' });
    expect(mockRpc).toHaveBeenCalledWith('get_company_workdays', {
      p_company_id: 'comp-1',
      p_start_date: '2026-12-01',
      p_end_date: '2026-12-05',
    });

    await getTaskProgressSummary('task-1');
    expect(mockRpc).toHaveBeenCalledWith('get_task_progress_summary', { p_task_id: 'task-1' });
  });
});
