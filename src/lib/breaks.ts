import type { BreakCategory, BreakSession, TimeEntry } from '@/types/database';

export const STOP_BLOCKED_BY_BREAK_MESSAGE =
  'Please end your active break before stopping this work session.';

export const BREAK_CATEGORY_OPTIONS: ReadonlyArray<{
  value: BreakCategory;
  label: string;
}> = [
  { value: 'lunch', label: 'Lunch' },
  { value: 'tea_coffee', label: 'Tea / Coffee' },
  { value: 'personal', label: 'Personal' },
  { value: 'meeting', label: 'Meeting' },
  { value: 'other', label: 'Other' },
];

const BREAK_CATEGORY_LABELS: Record<BreakCategory, string> = {
  lunch: 'Lunch',
  tea_coffee: 'Tea / Coffee',
  personal: 'Personal',
  meeting: 'Meeting',
  other: 'Other',
};

/**
 * Formats a Migration 004 break category slug for display.
 */
export function formatBreakCategoryLabel(category: BreakCategory | string | null | undefined): string {
  if (!category) return 'Break';
  return BREAK_CATEGORY_LABELS[category as BreakCategory] ?? 'Other';
}

/**
 * Picks the currently open non-deleted break session (if any), preferring the most recent start.
 */
export function findActiveBreakSession(breaks: ReadonlyArray<BreakSession>): BreakSession | null {
  let latestOpen: BreakSession | null = null;
  for (const item of breaks) {
    if (item.deleted_at !== null || item.ended_at !== null) continue;
    if (!latestOpen || item.started_at > latestOpen.started_at) {
      latestOpen = item;
    }
  }
  return latestOpen;
}

/**
 * Computes elapsed seconds for an open or completed break session from server-synced timestamps.
 */
export function computeBreakElapsedSeconds(
  breakSession: Pick<BreakSession, 'started_at' | 'ended_at' | 'duration_seconds'> | null | undefined,
  serverNowMs: number = Date.now(),
): number {
  if (!breakSession) return 0;
  if (breakSession.ended_at !== null) {
    return Math.max(0, breakSession.duration_seconds || 0);
  }
  const startedMs = new Date(breakSession.started_at).getTime();
  if (!Number.isFinite(startedMs)) return 0;
  return Math.max(0, Math.floor((serverNowMs - startedMs) / 1000));
}

/**
 * Mirrors Migration 004 stop_timer guard: stopping is blocked while paused or an open break exists.
 */
export function isBreakBlockingStop(
  entry: Pick<TimeEntry, 'status'> | null | undefined,
  activeBreak: Pick<BreakSession, 'ended_at' | 'deleted_at'> | null | undefined,
): boolean {
  if (!entry) return false;
  if (entry.status === 'paused') return true;
  return Boolean(activeBreak && activeBreak.ended_at === null && activeBreak.deleted_at === null);
}

export interface TimerRealtimeBinding {
  table: 'time_entries' | 'break_sessions';
  filter: string;
}

export interface RealtimeChannelLike {
  on: (
    type: 'postgres_changes',
    filter: {
      event: '*';
      schema: 'public';
      table: 'time_entries' | 'break_sessions';
      filter: string;
    },
    callback: () => void,
  ) => this;
  subscribe: () => unknown;
}

export interface RealtimeClientLike<TChannel extends RealtimeChannelLike = RealtimeChannelLike> {
  channel: (name: string) => TChannel;
  removeChannel: (channel: TChannel) => unknown;
}

/**
 * Returns the Realtime postgres_changes table bindings required to keep active timer and breaks in sync.
 */
export function getTimerRealtimeBindings(userId: string): TimerRealtimeBinding[] {
  return [
    { table: 'time_entries', filter: `user_id=eq.${userId}` },
    { table: 'break_sessions', filter: `user_id=eq.${userId}` },
  ];
}

/**
 * Subscribes to both time_entries and break_sessions Realtime changes for the given user and returns an unsubscribe cleanup.
 */
export function subscribeToTimerRealtime<TChannel extends RealtimeChannelLike>(
  client: RealtimeClientLike<TChannel>,
  userId: string,
  onSync: () => void,
): () => void {
  let channel = client.channel(`timer-${userId}`);
  for (const binding of getTimerRealtimeBindings(userId)) {
    channel = channel.on(
      'postgres_changes',
      {
        event: '*',
        schema: 'public',
        table: binding.table,
        filter: binding.filter,
      },
      onSync,
    );
  }
  channel.subscribe();

  return () => {
    void client.removeChannel(channel);
  };
}

export interface BreakRpcExecutor {
  rpc: (
    fn: string,
    args: Record<string, unknown>,
  ) => PromiseLike<{ data: unknown; error: { message: string } | null }>;
}

/**
 * Executes start_break with client-side preconditions to prevent duplicate break RPCs.
 */
export async function invokeStartBreakRpc(
  client: BreakRpcExecutor,
  params: {
    entry: Pick<TimeEntry, 'id' | 'status'> | null;
    activeBreak: Pick<BreakSession, 'id' | 'ended_at' | 'deleted_at'> | null;
    category?: BreakCategory;
    notes?: string;
  },
): Promise<{ id: string }> {
  if (!params.entry) {
    throw new Error('No active timer.');
  }
  if (isBreakBlockingStop(params.entry, params.activeBreak)) {
    throw new Error('An active break is already in progress.');
  }
  if (params.entry.status !== 'running') {
    throw new Error('A break can only be started while the work session is running.');
  }

  const { data, error } = await client.rpc('start_break', {
    p_entry_id: params.entry.id,
    p_category: params.category ?? 'other',
    p_notes: (params.notes ?? '').trim(),
  });
  if (error) throw new Error(error.message);
  return data as { id: string };
}

/**
 * Executes end_break for an open break_sessions row, or falls back to resume_timer for legacy paused rows.
 */
export async function invokeEndBreakRpc(
  client: BreakRpcExecutor,
  params: {
    entry: Pick<TimeEntry, 'id' | 'status'> | null;
    activeBreak: Pick<BreakSession, 'id' | 'ended_at' | 'deleted_at'> | null;
    breakId?: string | null;
  },
): Promise<{ id: string }> {
  if (!params.entry) {
    throw new Error('No active timer.');
  }

  const targetBreakId = params.breakId ?? params.activeBreak?.id ?? null;
  if (targetBreakId) {
    const { data, error } = await client.rpc('end_break', {
      p_entry_id: params.entry.id,
      p_break_id: targetBreakId,
    });
    if (error) throw new Error(error.message);
    return data as { id: string };
  }

  if (params.entry.status === 'paused') {
    const { data, error } = await client.rpc('resume_timer', {
      p_entry_id: params.entry.id,
    });
    if (error) throw new Error(error.message);
    return data as { id: string };
  }

  throw new Error('No active break session found for this work session.');
}
