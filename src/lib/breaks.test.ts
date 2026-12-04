import { describe, expect, it, vi } from 'vitest';
import {
  ADHOC_PROJECT_KEY,
  ADHOC_PROJECT_LABEL,
  BREAK_CATEGORY_OPTIONS,
  STOP_BLOCKED_BY_BREAK_MESSAGE,
  computeBreakElapsedSeconds,
  findActiveBreakSession,
  formatBreakCategoriesSummary,
  formatBreakCategoryLabel,
  getEntryProjectLabel,
  getProjectGroupingKey,
  getTimerRealtimeBindings,
  invokeEndBreakRpc,
  invokeStartBreakRpc,
  isBreakBlockingStop,
  subscribeToTimerRealtime,
  summarizeEntriesBreaks,
  summarizeEntryBreaks,
  type RealtimeChannelLike,
  type RealtimeClientLike,
} from '@/lib/breaks';
import { computeEffectiveSeconds } from '@/lib/timezone';
import type { BreakSession, TimeEntryWithRelations } from '@/types/database';

function makeBreak(overrides: Partial<BreakSession> = {}): BreakSession {
  return {
    id: '44444444-4444-4444-8444-444444444444',
    company_id: '11111111-1111-4111-8111-111111111111',
    time_entry_id: '33333333-3333-4333-8333-333333333333',
    user_id: '22222222-2222-4222-8222-222222222222',
    category: 'tea_coffee',
    notes: '',
    started_at: '2026-12-03T10:00:00.000Z',
    ended_at: null,
    duration_seconds: 0,
    deleted_at: null,
    deleted_by: null,
    deleted_with_parent: false,
    delete_batch_id: null,
    created_at: '2026-12-03T10:00:00.000Z',
    updated_at: '2026-12-03T10:00:00.000Z',
    ...overrides,
  };
}

describe('Migration 004 break-tracking helpers, RPC guards, and Realtime sync', () => {
  it('invokes start_break RPC with trimmed notes and rejects duplicate/paused break starts', async () => {
    const rpc = vi.fn().mockResolvedValue({ data: { id: 'entry-1' }, error: null });
    const res = await invokeStartBreakRpc(
      { rpc },
      {
        entry: { id: 'entry-1', status: 'running' },
        activeBreak: null,
        category: 'lunch',
        notes: '  Lunch break  ',
      },
    );

    expect(res).toEqual({ id: 'entry-1' });
    expect(rpc).toHaveBeenCalledWith('start_break', {
      p_entry_id: 'entry-1',
      p_category: 'lunch',
      p_notes: 'Lunch break',
    });

    await expect(
      invokeStartBreakRpc(
        { rpc },
        {
          entry: { id: 'entry-1', status: 'running' },
          activeBreak: makeBreak(),
          category: 'personal',
        },
      ),
    ).rejects.toThrow('An active break is already in progress.');

    await expect(
      invokeStartBreakRpc(
        { rpc },
        {
          entry: { id: 'entry-1', status: 'paused' },
          activeBreak: null,
          category: 'other',
        },
      ),
    ).rejects.toThrow('An active break is already in progress.');
  });

  it('invokes end_break when an open break exists and falls back to resume_timer for legacy paused rows', async () => {
    const rpc = vi.fn().mockResolvedValue({ data: { id: 'entry-1' }, error: null });

    await invokeEndBreakRpc(
      { rpc },
      {
        entry: { id: 'entry-1', status: 'paused' },
        activeBreak: makeBreak({ id: 'brk-9' }),
      },
    );
    expect(rpc).toHaveBeenCalledWith('end_break', {
      p_entry_id: 'entry-1',
      p_break_id: 'brk-9',
    });

    rpc.mockClear();
    await invokeEndBreakRpc(
      { rpc },
      {
        entry: { id: 'entry-legacy', status: 'paused' },
        activeBreak: null,
      },
    );
    expect(rpc).toHaveBeenCalledWith('resume_timer', {
      p_entry_id: 'entry-legacy',
    });

    await expect(
      invokeEndBreakRpc(
        { rpc },
        {
          entry: { id: 'entry-run', status: 'running' },
          activeBreak: null,
        },
      ),
    ).rejects.toThrow('No active break session found for this work session.');
  });

  it('enforces stop restrictions while paused or while an open non-deleted break exists', () => {
    expect(isBreakBlockingStop({ status: 'paused' }, null)).toBe(true);
    expect(isBreakBlockingStop({ status: 'running' }, makeBreak())).toBe(true);
    expect(
      isBreakBlockingStop(
        { status: 'running' },
        makeBreak({ ended_at: '2026-12-03T10:15:00.000Z', duration_seconds: 900 }),
      ),
    ).toBe(false);
    expect(
      isBreakBlockingStop(
        { status: 'running' },
        makeBreak({ deleted_at: '2026-12-03T10:05:00.000Z' }),
      ),
    ).toBe(false);
    expect(STOP_BLOCKED_BY_BREAK_MESSAGE).toBe(
      'Please end your active break before stopping this work session.',
    );
  });

  it('tracks active break elapsed duration separately from paused work duration', () => {
    const startedMs = new Date('2026-12-03T10:00:00.000Z').getTime();
    const openBreak = makeBreak({ started_at: '2026-12-03T10:00:00.000Z', ended_at: null });
    const endedBreak = makeBreak({
      started_at: '2026-12-03T10:00:00.000Z',
      ended_at: '2026-12-03T10:10:00.000Z',
      duration_seconds: 600,
    });
    const deletedBreak = makeBreak({ deleted_at: '2026-12-03T10:02:00.000Z' });

    expect(findActiveBreakSession([endedBreak, deletedBreak, openBreak])?.id).toBe(openBreak.id);
    expect(findActiveBreakSession([endedBreak, deletedBreak])).toBeNull();
    expect(computeBreakElapsedSeconds(openBreak, startedMs + 425_000)).toBe(425);
    expect(computeBreakElapsedSeconds(endedBreak, startedMs + 900_000)).toBe(600);

    // Work elapsed time remains frozen while entry.status === 'paused'
    expect(
      computeEffectiveSeconds(
        {
          status: 'paused',
          accumulated_seconds: 1_800,
          duration_seconds: 1_800,
          last_resumed_at: null,
        },
        startedMs + 425_000,
      ),
    ).toBe(1_800);
  });

  it('formats all Migration 004 break categories and subscribes to both time_entries and break_sessions Realtime changes', () => {
    expect(BREAK_CATEGORY_OPTIONS.map((o) => o.value)).toEqual([
      'lunch',
      'tea_coffee',
      'personal',
      'meeting',
      'other',
    ]);
    expect(formatBreakCategoryLabel('lunch')).toBe('Lunch');
    expect(formatBreakCategoryLabel('tea_coffee')).toBe('Tea / Coffee');
    expect(formatBreakCategoryLabel('personal')).toBe('Personal');
    expect(formatBreakCategoryLabel('meeting')).toBe('Meeting');
    expect(formatBreakCategoryLabel('other')).toBe('Other');

    expect(getTimerRealtimeBindings('user-123')).toEqual([
      { table: 'time_entries', filter: 'user_id=eq.user-123' },
      { table: 'break_sessions', filter: 'user_id=eq.user-123' },
    ]);

    const handlers = new Map<string, () => void>();
    const subscribe = vi.fn();
    const channel: RealtimeChannelLike = {
      on: vi.fn((_type, cfg, cb) => {
        handlers.set(cfg.table, cb);
        return channel;
      }),
      subscribe,
    };
    const removeChannel = vi.fn();
    const client: RealtimeClientLike = {
      channel: vi.fn(() => channel),
      removeChannel,
    };
    const onSync = vi.fn();

    const cleanup = subscribeToTimerRealtime(client, 'user-123', onSync);

    expect(client.channel).toHaveBeenCalledWith('timer-user-123');
    expect(subscribe).toHaveBeenCalledTimes(1);
    expect(Array.from(handlers.keys())).toEqual(['time_entries', 'break_sessions']);

    handlers.get('time_entries')?.();
    handlers.get('break_sessions')?.();
    expect(onSync).toHaveBeenCalledTimes(2);

    cleanup();
    expect(removeChannel).toHaveBeenCalledWith(channel);
  });

  it('aggregates multiple and same-category breaks on an entry without double-counting entry.break_seconds', () => {
    const entry: TimeEntryWithRelations = {
      id: 'entry-multi',
      user_id: 'user-1',
      project_id: 'proj-1',
      task_id: null,
      description: 'Feature implementation',
      status: 'completed',
      entry_type: 'timer',
      work_date: '2026-12-03',
      started_at: '2026-12-03T04:00:00.000Z',
      last_resumed_at: null,
      ended_at: '2026-12-03T08:00:00.000Z',
      accumulated_seconds: 12000,
      duration_seconds: 12000,
      break_seconds: 95,
      created_at: '2026-12-03T04:00:00.000Z',
      updated_at: '2026-12-03T08:00:00.000Z',
      break_sessions: [
        makeBreak({
          id: 'b-1',
          time_entry_id: 'entry-multi',
          category: 'tea_coffee',
          ended_at: '2026-12-03T05:00:25.000Z',
          duration_seconds: 25,
        }),
        makeBreak({
          id: 'b-2',
          time_entry_id: 'entry-multi',
          category: 'tea_coffee',
          started_at: '2026-12-03T06:00:00.000Z',
          ended_at: '2026-12-03T06:00:20.000Z',
          duration_seconds: 20,
        }),
        makeBreak({
          id: 'b-3',
          time_entry_id: 'entry-multi',
          category: 'lunch',
          started_at: '2026-12-03T07:00:00.000Z',
          ended_at: '2026-12-03T07:00:50.000Z',
          duration_seconds: 50,
        }),
        makeBreak({
          id: 'b-deleted',
          time_entry_id: 'entry-multi',
          category: 'personal',
          ended_at: '2026-12-03T07:30:00.000Z',
          duration_seconds: 300,
          deleted_at: '2026-12-03T07:31:00.000Z',
        }),
      ],
    };

    const summary = summarizeEntryBreaks(entry);

    expect(summary.totalSeconds).toBe(95);
    expect(summary.breakCount).toBe(3);
    expect(summary.hasActiveBreak).toBe(false);
    expect(summary.hasFallbackOnly).toBe(false);
    expect(summary.unattributedSeconds).toBe(0);
    expect(summary.categories).toEqual([
      { category: 'lunch', label: 'Lunch', seconds: 50, count: 1, hasActive: false },
      { category: 'tea_coffee', label: 'Tea / Coffee', seconds: 45, count: 2, hasActive: false },
    ]);
    expect(formatBreakCategoriesSummary(summary.categories, summary.unattributedSeconds)).toBe(
      'Lunch: 50s; Tea / Coffee (2): 45s',
    );
  });

  it('includes live active breaks alongside closed breaks and supports legacy break_seconds fallback', () => {
    const nowMs = new Date('2026-12-03T10:02:00.000Z').getTime();

    const activeWorkEntry: TimeEntryWithRelations = {
      id: 'entry-active',
      user_id: 'user-1',
      project_id: null,
      task_id: null,
      description: 'Ad-hoc triage',
      status: 'paused',
      entry_type: 'timer',
      work_date: '2026-12-03',
      started_at: '2026-12-03T09:00:00.000Z',
      last_resumed_at: null,
      ended_at: null,
      accumulated_seconds: 3000,
      duration_seconds: 0,
      break_seconds: 40, // Closed break only; active 120s break must add cleanly once
      created_at: '2026-12-03T09:00:00.000Z',
      updated_at: '2026-12-03T10:00:00.000Z',
      break_sessions: [
        makeBreak({
          id: 'b-closed',
          time_entry_id: 'entry-active',
          category: 'personal',
          started_at: '2026-12-03T09:20:00.000Z',
          ended_at: '2026-12-03T09:20:40.000Z',
          duration_seconds: 40,
        }),
        makeBreak({
          id: 'b-open',
          time_entry_id: 'entry-active',
          category: 'meeting',
          started_at: '2026-12-03T10:00:00.000Z',
          ended_at: null,
          duration_seconds: 0,
        }),
      ],
    };

    const fallbackEntry: TimeEntryWithRelations = {
      id: 'entry-fallback',
      user_id: 'user-2',
      project_id: 'proj-2',
      task_id: null,
      description: 'Legacy or unhydrated entry',
      status: 'completed',
      entry_type: 'timer',
      work_date: '2026-12-02',
      started_at: '2026-12-02T09:00:00.000Z',
      last_resumed_at: null,
      ended_at: '2026-12-02T11:00:00.000Z',
      accumulated_seconds: 7000,
      duration_seconds: 7000,
      break_seconds: 48,
      created_at: '2026-12-02T09:00:00.000Z',
      updated_at: '2026-12-02T11:00:00.000Z',
    };

    const zeroBreakLegacyEntry: TimeEntryWithRelations = {
      ...fallbackEntry,
      id: 'entry-zero',
      break_seconds: 0,
      break_sessions: [],
    };

    const activeSummary = summarizeEntryBreaks(activeWorkEntry, nowMs);
    expect(activeSummary.totalSeconds).toBe(160);
    expect(activeSummary.breakCount).toBe(2);
    expect(activeSummary.hasActiveBreak).toBe(true);
    expect(activeSummary.unattributedSeconds).toBe(0);

    const fallbackSummary = summarizeEntryBreaks(fallbackEntry, nowMs);
    expect(fallbackSummary.totalSeconds).toBe(48);
    expect(fallbackSummary.hasFallbackOnly).toBe(true);
    expect(fallbackSummary.unattributedSeconds).toBe(48);
    expect(formatBreakCategoriesSummary(fallbackSummary.categories, fallbackSummary.unattributedSeconds)).toBe(
      'Recorded (no category): 48s',
    );

    const aggregate = summarizeEntriesBreaks(
      [activeWorkEntry, fallbackEntry, zeroBreakLegacyEntry],
      nowMs,
    );
    expect(aggregate.totalSeconds).toBe(208);
    expect(aggregate.breakCount).toBe(2);
    expect(aggregate.entriesWithBreaks).toBe(2);
    expect(aggregate.hasActiveBreak).toBe(true);
    expect(aggregate.unattributedSeconds).toBe(48);
    expect(aggregate.byUserId.get('user-1')).toEqual({ seconds: 160, breakCount: 2 });
    expect(aggregate.byUserId.get('user-2')).toEqual({ seconds: 48, breakCount: 0 });
    expect(getProjectGroupingKey(activeWorkEntry.project_id)).toBe(ADHOC_PROJECT_KEY);
    expect(getEntryProjectLabel(activeWorkEntry)).toBe(ADHOC_PROJECT_LABEL);
    expect(aggregate.byProjectId.get(ADHOC_PROJECT_KEY)).toEqual({ seconds: 160, breakCount: 2 });
    expect(aggregate.byCategory.find((c) => c.category === 'meeting')).toEqual({
      category: 'meeting',
      label: 'Meeting',
      seconds: 120,
      count: 1,
      hasActive: true,
    });
  });
});
