import { formatDurationHuman } from '@/lib/timezone';
import type {
  BreakCategory,
  BreakSession,
  TimeEntry,
  TimeEntryWithRelations,
} from '@/types/database';

export const ADHOC_PROJECT_KEY = '__adhoc__';
export const ADHOC_PROJECT_LABEL = 'Ad-hoc / No Project';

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

export interface BreakCategoryBreakdown {
  category: BreakCategory;
  label: string;
  seconds: number;
  count: number;
  hasActive: boolean;
}

export interface EntryBreakSummary {
  totalSeconds: number;
  breakCount: number;
  hasActiveBreak: boolean;
  hasFallbackOnly: boolean;
  unattributedSeconds: number;
  sessions: BreakSession[];
  categories: BreakCategoryBreakdown[];
}

export interface EntriesBreakSummary {
  totalSeconds: number;
  breakCount: number;
  entriesWithBreaks: number;
  hasActiveBreak: boolean;
  unattributedSeconds: number;
  byEntryId: Map<string, EntryBreakSummary>;
  byUserId: Map<string, { seconds: number; breakCount: number }>;
  byProjectId: Map<string, { seconds: number; breakCount: number }>;
  byCategory: BreakCategoryBreakdown[];
}

/**
 * Returns a consistent grouping key for project-wise aggregations, mapping null project_id to ADHOC_PROJECT_KEY.
 */
export function getProjectGroupingKey(projectId: string | null | undefined): string {
  return projectId || ADHOC_PROJECT_KEY;
}

/**
 * Returns a consistent display label for assigned projects and ad-hoc work entries.
 */
export function getEntryProjectLabel(
  entry: Pick<TimeEntryWithRelations, 'project_id' | 'project'>,
): string {
  if (entry.project?.name) return entry.project.name;
  return entry.project_id === null ? ADHOC_PROJECT_LABEL : 'Project';
}

function normalizeBreakCategory(category: string | null | undefined): BreakCategory {
  if (category && category in BREAK_CATEGORY_LABELS) {
    return category as BreakCategory;
  }
  return 'other';
}

/**
 * Summarizes all non-deleted break_sessions on a work entry without double-counting entry.break_seconds.
 * When session rows are absent, safely falls back to entry.break_seconds as unattributed break time.
 */
export function summarizeEntryBreaks(
  entry: Pick<TimeEntryWithRelations, 'id' | 'break_seconds' | 'break_sessions'>,
  serverNowMs: number = Date.now(),
): EntryBreakSummary {
  const seenSessionIds = new Set<string>();
  const sessions: BreakSession[] = [];

  for (const session of entry.break_sessions ?? []) {
    if (session.deleted_at !== null) continue;
    if (seenSessionIds.has(session.id)) continue;
    seenSessionIds.add(session.id);
    sessions.push(session);
  }

  sessions.sort((a, b) => a.started_at.localeCompare(b.started_at));

  const categoryMap = new Map<
    BreakCategory,
    { seconds: number; count: number; hasActive: boolean }
  >();
  let closedSessionsSeconds = 0;
  let activeSessionsSeconds = 0;
  let hasActiveBreak = false;

  for (const session of sessions) {
    const sec = computeBreakElapsedSeconds(session, serverNowMs);
    const isActive = session.ended_at === null;
    if (isActive) {
      activeSessionsSeconds += sec;
      hasActiveBreak = true;
    } else {
      closedSessionsSeconds += sec;
    }

    const cat = normalizeBreakCategory(session.category);
    const current = categoryMap.get(cat) ?? { seconds: 0, count: 0, hasActive: false };
    current.seconds += sec;
    current.count += 1;
    if (isActive) current.hasActive = true;
    categoryMap.set(cat, current);
  }

  const recordedBreakSeconds = Math.max(0, entry.break_seconds ?? 0);
  // time_entries.break_seconds holds the sum of closed breaks; only add excess if session rows are missing/legacy.
  const unattributedSeconds = Math.max(0, recordedBreakSeconds - closedSessionsSeconds);
  const totalSeconds = closedSessionsSeconds + activeSessionsSeconds + unattributedSeconds;

  const categories: BreakCategoryBreakdown[] = [];
  for (const option of BREAK_CATEGORY_OPTIONS) {
    const stat = categoryMap.get(option.value);
    if (!stat) continue;
    categories.push({
      category: option.value,
      label: option.label,
      seconds: stat.seconds,
      count: stat.count,
      hasActive: stat.hasActive,
    });
  }

  return {
    totalSeconds,
    breakCount: sessions.length,
    hasActiveBreak,
    hasFallbackOnly: sessions.length === 0 && recordedBreakSeconds > 0,
    unattributedSeconds,
    sessions,
    categories,
  };
}

/**
 * Aggregates break totals across a list of time entries by entry, user, project, and BreakCategory.
 */
export function summarizeEntriesBreaks(
  entries: ReadonlyArray<
    Pick<TimeEntryWithRelations, 'id' | 'user_id' | 'project_id' | 'break_seconds' | 'break_sessions'>
  >,
  serverNowMs: number = Date.now(),
): EntriesBreakSummary {
  const byEntryId = new Map<string, EntryBreakSummary>();
  const byUserId = new Map<string, { seconds: number; breakCount: number }>();
  const byProjectId = new Map<string, { seconds: number; breakCount: number }>();
  const categoryTotals = new Map<
    BreakCategory,
    { seconds: number; count: number; hasActive: boolean }
  >();

  for (const option of BREAK_CATEGORY_OPTIONS) {
    categoryTotals.set(option.value, { seconds: 0, count: 0, hasActive: false });
  }

  let totalSeconds = 0;
  let breakCount = 0;
  let entriesWithBreaks = 0;
  let hasActiveBreak = false;
  let unattributedSeconds = 0;

  for (const entry of entries) {
    const summary = summarizeEntryBreaks(entry, serverNowMs);
    byEntryId.set(entry.id, summary);

    if (summary.totalSeconds > 0 || summary.breakCount > 0) {
      entriesWithBreaks += 1;
    }

    totalSeconds += summary.totalSeconds;
    breakCount += summary.breakCount;
    unattributedSeconds += summary.unattributedSeconds;
    if (summary.hasActiveBreak) hasActiveBreak = true;

    const userStat = byUserId.get(entry.user_id) ?? { seconds: 0, breakCount: 0 };
    userStat.seconds += summary.totalSeconds;
    userStat.breakCount += summary.breakCount;
    byUserId.set(entry.user_id, userStat);

    const projectKey = getProjectGroupingKey(entry.project_id);
    const projectStat = byProjectId.get(projectKey) ?? { seconds: 0, breakCount: 0 };
    projectStat.seconds += summary.totalSeconds;
    projectStat.breakCount += summary.breakCount;
    byProjectId.set(projectKey, projectStat);

    for (const cat of summary.categories) {
      const target = categoryTotals.get(cat.category);
      if (!target) continue;
      target.seconds += cat.seconds;
      target.count += cat.count;
      if (cat.hasActive) target.hasActive = true;
    }
  }

  const byCategory: BreakCategoryBreakdown[] = BREAK_CATEGORY_OPTIONS.map((option) => {
    const stat = categoryTotals.get(option.value)!;
    return {
      category: option.value,
      label: option.label,
      seconds: stat.seconds,
      count: stat.count,
      hasActive: stat.hasActive,
    };
  });

  return {
    totalSeconds,
    breakCount,
    entriesWithBreaks,
    hasActiveBreak,
    unattributedSeconds,
    byEntryId,
    byUserId,
    byProjectId,
    byCategory,
  };
}

/**
 * Formats an entry's break categories cleanly for compact table cells and exports.
 */
export function formatBreakCategoriesSummary(
  categories: ReadonlyArray<BreakCategoryBreakdown>,
  unattributedSeconds: number = 0,
): string {
  const parts = categories.map((cat) => {
    const countSuffix = cat.count > 1 ? ` (${cat.count})` : '';
    return `${cat.label}${countSuffix}: ${formatDurationHuman(cat.seconds)}`;
  });

  if (unattributedSeconds > 0) {
    parts.push(
      categories.length > 0
        ? `Unassigned: ${formatDurationHuman(unattributedSeconds)}`
        : `Recorded (no category): ${formatDurationHuman(unattributedSeconds)}`,
    );
  }

  return parts.join('; ');
}

export const MIN_WORK_SUMMARY_LENGTH = 15;

export interface WorkSummaryValidation {
  valid: boolean;
  trimmed: string;
  length: number;
  error: string | null;
}

/**
 * Validates Migration 005's mandatory >=15-character trimmed work/EOD summary rule.
 */
export function validateWorkSummary(
  value: string | null | undefined,
  fieldLabel: string = 'Summary',
  minLength: number = MIN_WORK_SUMMARY_LENGTH,
): WorkSummaryValidation {
  const trimmed = (value ?? '').trim();
  const length = trimmed.length;
  if (length < minLength) {
    return {
      valid: false,
      trimmed,
      length,
      error: `${fieldLabel} must be at least ${minLength} characters (currently ${length}).`,
    };
  }
  return {
    valid: true,
    trimmed,
    length,
    error: null,
  };
}
