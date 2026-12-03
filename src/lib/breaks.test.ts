import { describe, expect, it, vi } from 'vitest';
import {
  BREAK_CATEGORY_OPTIONS,
  STOP_BLOCKED_BY_BREAK_MESSAGE,
  computeBreakElapsedSeconds,
  findActiveBreakSession,
  formatBreakCategoryLabel,
  getTimerRealtimeBindings,
  invokeEndBreakRpc,
  invokeStartBreakRpc,
  isBreakBlockingStop,
  subscribeToTimerRealtime,
  type RealtimeChannelLike,
  type RealtimeClientLike,
} from '@/lib/breaks';
import { computeEffectiveSeconds } from '@/lib/timezone';
import type { BreakSession } from '@/types/database';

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
});
