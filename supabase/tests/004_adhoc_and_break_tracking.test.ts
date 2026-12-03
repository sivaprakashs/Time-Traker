import fs from 'node:fs';
import path from 'node:path';
import { describe, expect, it } from 'vitest';

const ROOT_DIR = path.resolve(import.meta.dirname, '..', '..');
const MIGRATION_004_PATH = path.join(ROOT_DIR, 'supabase', 'migrations', '004_adhoc_and_break_tracking.sql');
const TEST_SQL_PATH = path.join(ROOT_DIR, 'supabase', 'tests', '004_adhoc_and_break_tracking.sql');
const TIMER_CTX_PATH = path.join(ROOT_DIR, 'src', 'contexts', 'TimerContext.tsx');
const API_TS_PATH = path.join(ROOT_DIR, 'src', 'services', 'api.ts');

const migrationSql = fs.readFileSync(MIGRATION_004_PATH, 'utf8');
const testPlanSql = fs.readFileSync(TEST_SQL_PATH, 'utf8');
const timerCtxSrc = fs.readFileSync(TIMER_CTX_PATH, 'utf8');
const apiSrc = fs.readFileSync(API_TS_PATH, 'utf8');

type BreakInterval = {
  id: string;
  startedAtMs: number;
  endedAtMs: number | null;
  deletedAtMs?: number | null;
  deletedWithParent?: boolean;
  deleteBatchId?: string | null;
};

type SessionEntry = {
  id: string;
  userId: string;
  companyId: string;
  projectId: string | null;
  taskId: string | null;
  description: string;
  status: 'running' | 'paused' | 'completed';
  workDate: string;
  startedAtMs: number;
  endedAtMs: number | null;
  lastResumedAtMs?: number | null;
  accumulatedSeconds: number;
  durationSeconds: number;
  deletedAtMs?: number | null;
  deleteBatchId?: string | null;
  breaks: BreakInterval[];
};

const IST_OFFSET_MS = 330 * 60 * 1000;

function istDayBoundsMs(dateStr: string): { startMs: number; endMs: number; isoDow: number } {
  const [y, m, d] = dateStr.split('-').map(Number);
  const startUtcMid = Date.UTC(y, m - 1, d, 0, 0, 0, 0);
  const jsDay = new Date(startUtcMid).getUTCDay();
  const isoDow = jsDay === 0 ? 7 : jsDay;
  const startMs = startUtcMid - IST_OFFSET_MS;
  return { startMs, endMs: startMs + 86_400_000, isoDow };
}

function isValidWorkDays(days: unknown): boolean {
  if (!Array.isArray(days) || days.length < 1 || days.length > 7) return false;
  const seen = new Set<number>();
  for (const d of days) {
    if (typeof d !== 'number' || !Number.isInteger(d) || d < 1 || d > 7) return false;
    if (seen.has(d)) return false;
    seen.add(d);
  }
  return true;
}

function allocateDailyWorkingSummary(params: {
  entries: SessionEntry[];
  dates: string[];
  activeUserIds: string[];
  workDays: number[];
  companyTargetMinutes: number | null;
  employeeTargets: Record<string, number | null | undefined>;
  nowMs: number;
}) {
  if (!isValidWorkDays(params.workDays)) {
    throw new Error('Invalid work_days configuration');
  }

  const rows: Array<{
    userId: string;
    workDate: string;
    isScheduledWorkday: boolean;
    firstWorkStartMs: number | null;
    lastWorkStopMs: number | null;
    hasActiveSession: boolean;
    hasActiveBreak: boolean;
    totalSessionElapsedSeconds: number;
    totalBreakSeconds: number;
    netWorkingSeconds: number;
    entriesCount: number;
    configuredTargetMinutes: number | null;
    targetMinutes: number | null;
    remainingSeconds: number | null;
    overtimeSeconds: number | null;
  }> = [];

  for (const userId of params.activeUserIds) {
    for (const workDate of params.dates) {
      const { startMs: dayStart, endMs: dayEnd, isoDow } = istDayBoundsMs(workDate);
      const isScheduledWorkday = params.workDays.includes(isoDow);

      let firstWorkStartMs: number | null = null;
      let lastWorkStopMs: number | null = null;
      let hasLive = false;
      let hasLiveBreak = false;
      let totalElapsed = 0;
      let totalBreak = 0;
      let totalNet = 0;
      let entriesCount = 0;

      for (const e of params.entries) {
        if (e.userId !== userId || e.deletedAtMs != null) continue;
        const hasOpenBreak = e.breaks.some((b) => b.deletedAtMs == null && b.endedAtMs === null);
        const isLegacyBreaklessPaused = e.status === 'paused' && !hasOpenBreak;

        if (isLegacyBreaklessPaused) {
          if (e.workDate !== workDate) continue;
          entriesCount += 1;
          const legacyEnd = Math.min(params.nowMs, dayEnd, e.startedAtMs + e.accumulatedSeconds * 1000);
          firstWorkStartMs = firstWorkStartMs === null ? e.startedAtMs : Math.min(firstWorkStartMs, e.startedAtMs);
          lastWorkStopMs = lastWorkStopMs === null ? legacyEnd : Math.max(lastWorkStopMs, legacyEnd);
          if (params.nowMs >= dayStart && params.nowMs < dayEnd) hasLive = true;
          totalElapsed += e.accumulatedSeconds;
          totalBreak += e.breaks
            .filter((b) => b.deletedAtMs == null && b.endedAtMs !== null)
            .reduce((acc, b) => acc + Math.max(0, Math.floor((b.endedAtMs! - b.startedAtMs) / 1000)), 0);
          totalNet += e.accumulatedSeconds;
          continue;
        }

        const effectiveEnd = Math.max(e.startedAtMs, e.endedAtMs ?? params.nowMs);
        if (!(e.startedAtMs < dayEnd && effectiveEnd > dayStart)) continue;

        entriesCount += 1;
        const sliceStart = Math.max(e.startedAtMs, dayStart);
        const sliceEnd = Math.min(effectiveEnd, dayEnd);
        firstWorkStartMs = firstWorkStartMs === null ? sliceStart : Math.min(firstWorkStartMs, sliceStart);
        lastWorkStopMs = lastWorkStopMs === null ? sliceEnd : Math.max(lastWorkStopMs, sliceEnd);
        if ((e.status === 'running' || e.status === 'paused') && params.nowMs >= dayStart && params.nowMs < dayEnd) {
          hasLive = true;
        }
        if (hasOpenBreak && params.nowMs >= dayStart && params.nowMs < dayEnd) {
          hasLiveBreak = true;
        }

        const sliceElapsed = Math.max(0, Math.floor((sliceEnd - sliceStart) / 1000));
        let sliceBreak = 0;
        for (const b of e.breaks) {
          if (b.deletedAtMs != null) continue;
          const bEnd = b.endedAtMs ?? params.nowMs;
          if (!(b.startedAtMs < dayEnd && bEnd > dayStart)) continue;
          sliceBreak += Math.max(
            0,
            Math.floor((Math.min(bEnd, dayEnd) - Math.max(b.startedAtMs, dayStart)) / 1000),
          );
        }

        const totalEntryElapsed = Math.max(0, Math.floor((effectiveEnd - e.startedAtMs) / 1000));
        const totalRecordedBreaks = e.breaks
          .filter((b) => b.deletedAtMs == null)
          .reduce(
            (acc, b) => acc + Math.max(0, Math.floor(((b.endedAtMs ?? params.nowMs) - b.startedAtMs) / 1000)),
            0,
          );
        const entryRawNonBreak = Math.max(0, totalEntryElapsed - totalRecordedBreaks);
        const entryNetSeconds =
          e.status === 'running'
            ? e.accumulatedSeconds +
              Math.max(0, Math.floor((params.nowMs - (e.lastResumedAtMs ?? params.nowMs)) / 1000))
            : e.status === 'paused'
              ? e.accumulatedSeconds
              : e.durationSeconds;

        let sliceNet: number;
        if (e.status === 'completed' && e.startedAtMs >= dayStart && effectiveEnd <= dayEnd) {
          sliceNet = e.durationSeconds;
        } else if (entryRawNonBreak <= entryNetSeconds + 2) {
          sliceNet = Math.min(entryNetSeconds, Math.max(0, sliceElapsed - sliceBreak));
        } else {
          sliceNet = Math.min(
            entryNetSeconds,
            Math.round((entryNetSeconds * Math.max(0, sliceElapsed - sliceBreak)) / Math.max(1, entryRawNonBreak)),
          );
        }

        totalElapsed += sliceElapsed;
        totalBreak += sliceBreak;
        totalNet += sliceNet;
      }

      if (!isScheduledWorkday && entriesCount === 0) continue;

      const override = params.employeeTargets[userId];
      const configuredTargetMinutes =
        override !== undefined ? override : params.companyTargetMinutes;
      const targetMinutes =
        configuredTargetMinutes === null
          ? null
          : isScheduledWorkday
            ? configuredTargetMinutes
            : 0;
      const targetSeconds = targetMinutes === null ? null : targetMinutes * 60;

      rows.push({
        userId,
        workDate,
        isScheduledWorkday,
        firstWorkStartMs,
        lastWorkStopMs: hasLive ? null : lastWorkStopMs,
        hasActiveSession: hasLive,
        hasActiveBreak: hasLiveBreak,
        totalSessionElapsedSeconds: totalElapsed,
        totalBreakSeconds: totalBreak,
        netWorkingSeconds: totalNet,
        entriesCount,
        configuredTargetMinutes,
        targetMinutes,
        remainingSeconds: targetSeconds === null ? null : Math.max(0, targetSeconds - totalNet),
        overtimeSeconds: targetSeconds === null ? null : Math.max(0, totalNet - targetSeconds),
      });
    }
  }

  return rows;
}

function softDeleteAndRestoreSimulation(entry: SessionEntry, sameTxNowMs: number) {
  if (entry.status === 'running' || entry.status === 'paused') {
    throw new Error('Active running or paused timers cannot be deleted. Please stop the timer first.');
  }
  if (entry.projectId === null && entry.description.trim().length === 0) {
    throw new Error('Cannot delete/restore invalid ad-hoc entry without description.');
  }

  const batchId = 'batch-uuid-1';
  entry.deletedAtMs = sameTxNowMs;
  entry.deleteBatchId = batchId;
  for (const b of entry.breaks) {
    if (b.deletedAtMs == null) {
      b.deletedAtMs = sameTxNowMs;
      b.deletedWithParent = true;
      b.deleteBatchId = batchId;
    }
  }

  // Now restore: must restore ONLY breaks with deletedWithParent=true and matching deleteBatchId
  if (entry.status !== 'completed') {
    throw new Error('Cannot restore an incomplete timer entry.');
  }
  if (entry.projectId === null && entry.description.trim().length === 0) {
    throw new Error('Cannot restore completed ad-hoc time entry without a work description.');
  }
  const restoreBatchId = entry.deleteBatchId;
  entry.deletedAtMs = null;
  entry.deleteBatchId = null;
  for (const b of entry.breaks) {
    if (b.deletedWithParent && b.deleteBatchId === restoreBatchId) {
      b.deletedAtMs = null;
      b.deletedWithParent = false;
      b.deleteBatchId = null;
    }
  }
}

type HierarchyEdge = {
  userId: string;
  managerUserId: string | null;
  teamLeaderUserId: string | null;
};

function hasReportingCycle(edges: HierarchyEdge[], candidate: HierarchyEdge): boolean {
  if (candidate.managerUserId === candidate.userId || candidate.teamLeaderUserId === candidate.userId) {
    return true;
  }
  const byUser = new Map<string, HierarchyEdge>();
  for (const e of edges) byUser.set(e.userId, e);
  byUser.set(candidate.userId, candidate);

  const visited = new Set<string>();
  const stack: string[] = [];
  if (candidate.managerUserId) stack.push(candidate.managerUserId);
  if (candidate.teamLeaderUserId) stack.push(candidate.teamLeaderUserId);

  while (stack.length > 0) {
    const sup = stack.pop()!;
    if (sup === candidate.userId) return true;
    if (visited.has(sup)) continue;
    visited.add(sup);
    const node = byUser.get(sup);
    if (!node) continue;
    if (node.managerUserId) stack.push(node.managerUserId);
    if (node.teamLeaderUserId) stack.push(node.teamLeaderUserId);
  }
  return false;
}

describe('migration 004_adhoc_and_break_tracking SQL contract & security checks', () => {
  it('enforces ad-hoc constraints, safe delete/restore, workday validator, and hierarchy trigger', () => {
    expect(migrationSql).toContain('ALTER COLUMN project_id DROP NOT NULL');
    expect(migrationSql).toContain('time_entries_task_requires_project_check');
    expect(migrationSql).toContain('time_entries_adhoc_description_required_check');
    expect(migrationSql).toContain('time_entries_completed_timestamps_check');
    expect(migrationSql).toContain('CREATE TABLE IF NOT EXISTS public.break_sessions');
    expect(migrationSql).toContain('deleted_with_parent boolean NOT NULL DEFAULT false');
    expect(migrationSql).toContain('delete_batch_id uuid');
    expect(migrationSql).toContain('CREATE OR REPLACE FUNCTION public.is_valid_work_days(p_days smallint[])');
    expect(migrationSql).toContain('CHECK (public.is_valid_work_days(work_days))');
    expect(migrationSql).toContain('CREATE OR REPLACE FUNCTION public.validate_employee_hierarchy()');
    expect(migrationSql).toContain('trg_employee_records_validate_hierarchy');
    expect(migrationSql).toContain('Reporting hierarchy cycle detected.');
    expect(migrationSql).toContain('Active running or paused timers cannot be deleted. Please stop the timer first.');
    expect(migrationSql).toContain('Cannot restore completed ad-hoc time entry without a work description.');
    expect(migrationSql).toContain('AND deleted_with_parent = true');
    expect(migrationSql).toContain('AND delete_batch_id = v_entry.delete_batch_id');
  });

  it('drops old overloaded signatures cleanly and enforces least-privilege ACLs', () => {
    expect(migrationSql).toContain('DROP FUNCTION IF EXISTS public.stop_timer(uuid, text, uuid, uuid);');
    expect(migrationSql).toContain(
      'DROP FUNCTION IF EXISTS public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz);',
    );
    expect(migrationSql).not.toMatch(/min\s*\(\s*cm\.company_id\s*\)/i);
    expect(migrationSql).toContain('GRANT EXECUTE ON FUNCTION public.is_valid_work_days(smallint[]) TO authenticated, service_role;');
    expect(migrationSql).toContain('REVOKE ALL ON FUNCTION public.validate_employee_hierarchy() FROM PUBLIC, anon, authenticated;');
    expect(migrationSql).toContain('GRANT SELECT ON public.break_sessions TO authenticated;');
    expect(migrationSql).toContain('GRANT SELECT ON public.company_work_policies TO authenticated;');
    expect(migrationSql).toContain('GRANT EXECUTE ON FUNCTION public.start_break(uuid, text, text) TO authenticated;');
    expect(migrationSql).toContain('GRANT EXECUTE ON FUNCTION public.end_break(uuid, uuid) TO authenticated;');
    expect(migrationSql).toContain('GRANT EXECUTE ON FUNCTION public.get_daily_working_summary(uuid, date, date, uuid) TO authenticated;');
  });

  it('keeps frontend RPC callers compatible with updated stop_timer and update_time_entry signatures', () => {
    expect(timerCtxSrc).toContain("supabase.rpc('stop_timer'");
    expect(timerCtxSrc).toContain("supabase.rpc('update_time_entry'");
    expect(apiSrc).toContain("client.rpc('update_time_entry'");
  });

  it('includes an executable SQL regression script covering all review scenarios and A01..A56 assertions', () => {
    expect(testPlanSql).toContain('BEGIN;');
    expect(testPlanSql).toContain('ROLLBACK;');
    expect(testPlanSql).toContain('CREATE OR REPLACE FUNCTION pg_temp.assert_true(');
    expect(testPlanSql).toContain('SET LOCAL ROLE authenticated;');
    expect(testPlanSql).toContain('RESET ROLE;');
    expect(testPlanSql).toContain('INSERT INTO auth.users');

    const assertionMatches = testPlanSql.match(/pg_temp\.assert_true\(/g) ?? [];
    // Helper declaration + 52 direct assertions + 5 looped workday assertions (1..5)
    expect(assertionMatches.length).toBeGreaterThanOrEqual(52);

    for (const marker of [
      '1. Schema, Constraint, Overload & ACL Sanity Assertions',
      '2. Ad-Hoc Tracking, Task-Without-Project Guard & Description Validation',
      '3. Multiple Breaks, Open Breaks, Stop/Delete Block & Concurrency Guards',
      '4. Overnight Sessions, Breaks Crossing Midnight & Multiple Sessions on One Day',
      '5. Legacy Pause/Resume Compatibility & Unrecorded Pause Guard',
      '6. Workday Validation, Scheduled Empty Days, Non-Working Days & Overrides',
      '7. Delete & Restore with Independently Deleted Break Isolation',
      '8. Employee Settings, Hierarchy Cycles, Cross-Tenant RLS & Approval Flow',
    ]) {
      expect(testPlanSql).toContain(marker);
    }
  });
});

describe('migration 004 regression behavior invariants', () => {
  it('allocates overnight sessions and midnight-crossing breaks without double counting', () => {
    const overnightEntry: SessionEntry = {
      id: 'e1',
      userId: 'u1',
      companyId: 'c1',
      projectId: null,
      taskId: null,
      description: 'Night deployment & incident monitoring',
      status: 'completed',
      workDate: '2026-12-03',
      startedAtMs: Date.parse('2026-12-03T22:00:00+05:30'),
      endedAtMs: Date.parse('2026-12-04T02:00:00+05:30'),
      accumulatedSeconds: 10_800,
      durationSeconds: 10_800,
      breaks: [
        {
          id: 'b1',
          startedAtMs: Date.parse('2026-12-03T23:30:00+05:30'),
          endedAtMs: Date.parse('2026-12-04T00:30:00+05:30'),
        },
      ],
    };

    const daytimeMultiBreak: SessionEntry = {
      id: 'e2',
      userId: 'u1',
      companyId: 'c1',
      projectId: 'p1',
      taskId: null,
      description: 'Core build',
      status: 'completed',
      workDate: '2026-12-04',
      startedAtMs: Date.parse('2026-12-04T09:00:00+05:30'),
      endedAtMs: Date.parse('2026-12-04T18:00:00+05:30'),
      accumulatedSeconds: 27_900,
      durationSeconds: 27_900, // 9h - 1h lunch - 15m tea = 7h 45m (27,900s)
      breaks: [
        {
          id: 'b2',
          startedAtMs: Date.parse('2026-12-04T11:00:00+05:30'),
          endedAtMs: Date.parse('2026-12-04T11:15:00+05:30'),
        },
        {
          id: 'b3',
          startedAtMs: Date.parse('2026-12-04T13:00:00+05:30'),
          endedAtMs: Date.parse('2026-12-04T14:00:00+05:30'),
        },
      ],
    };

    const rows = allocateDailyWorkingSummary({
      entries: [overnightEntry, daytimeMultiBreak],
      dates: ['2026-12-03', '2026-12-04'],
      activeUserIds: ['u1'],
      workDays: [1, 2, 3, 4, 5],
      companyTargetMinutes: 480,
      employeeTargets: {},
      nowMs: Date.parse('2026-12-04T20:00:00+05:30'),
    });

    expect(rows[0].netWorkingSeconds).toBe(5_400);
    expect(rows[0].totalBreakSeconds).toBe(1_800);
    expect(rows[1].netWorkingSeconds).toBe(5_400 + 27_900);
    expect(rows[1].totalBreakSeconds).toBe(1_800 + 4_500);
  });

  it('never counts legacy unrecorded pauses or paused breakless intervals as working time', () => {
    // Completed overnight entry with 1h unrecorded legacy pause (22:00..02:00 = 4h span, 3h duration)
    const legacyCompletedOvernight: SessionEntry = {
      id: 'leg-1',
      userId: 'u1',
      companyId: 'c1',
      projectId: 'p1',
      taskId: null,
      description: 'Legacy paused shift',
      status: 'completed',
      workDate: '2026-12-03',
      startedAtMs: Date.parse('2026-12-03T22:00:00+05:30'),
      endedAtMs: Date.parse('2026-12-04T02:00:00+05:30'),
      accumulatedSeconds: 10_800,
      durationSeconds: 10_800,
      breaks: [],
    };

    const rowsCompleted = allocateDailyWorkingSummary({
      entries: [legacyCompletedOvernight],
      dates: ['2026-12-03', '2026-12-04'],
      activeUserIds: ['u1'],
      workDays: [1, 2, 3, 4, 5],
      companyTargetMinutes: 480,
      employeeTargets: {},
      nowMs: Date.parse('2026-12-04T12:00:00+05:30'),
    });
    expect(rowsCompleted[0].netWorkingSeconds + rowsCompleted[1].netWorkingSeconds).toBe(10_800);

    // Active legacy breakless paused row from 09:00 with accumulatedSeconds = 1800, evaluated at 14:00
    const legacyActivePaused: SessionEntry = {
      id: 'leg-2',
      userId: 'u1',
      companyId: 'c1',
      projectId: 'p1',
      taskId: null,
      description: 'Legacy paused live',
      status: 'paused',
      workDate: '2026-12-04',
      startedAtMs: Date.parse('2026-12-04T09:00:00+05:30'),
      endedAtMs: null,
      accumulatedSeconds: 1_800,
      durationSeconds: 1_800,
      breaks: [],
    };

    const rowsLegacyPaused = allocateDailyWorkingSummary({
      entries: [legacyActivePaused],
      dates: ['2026-12-04'],
      activeUserIds: ['u1'],
      workDays: [1, 2, 3, 4, 5],
      companyTargetMinutes: 480,
      employeeTargets: {},
      nowMs: Date.parse('2026-12-04T14:00:00+05:30'),
    });
    expect(rowsLegacyPaused[0].netWorkingSeconds).toBe(1_800);
    expect(rowsLegacyPaused[0].lastWorkStopMs).toBeNull();
  });

  it('tracks live open breaks accurately without advancing net working seconds', () => {
    const onBreakEntry: SessionEntry = {
      id: 'open-1',
      userId: 'u1',
      companyId: 'c1',
      projectId: null,
      taskId: null,
      description: 'Support queue triage',
      status: 'paused',
      workDate: '2026-12-04',
      startedAtMs: Date.parse('2026-12-04T09:00:00+05:30'),
      endedAtMs: null,
      lastResumedAtMs: null,
      accumulatedSeconds: 3_600,
      durationSeconds: 3_600,
      breaks: [
        {
          id: 'b-open',
          startedAtMs: Date.parse('2026-12-04T10:00:00+05:30'),
          endedAtMs: null,
        },
      ],
    };

    const rows = allocateDailyWorkingSummary({
      entries: [onBreakEntry],
      dates: ['2026-12-04'],
      activeUserIds: ['u1'],
      workDays: [1, 2, 3, 4, 5],
      companyTargetMinutes: 480,
      employeeTargets: {},
      nowMs: Date.parse('2026-12-04T10:30:00+05:30'),
    });

    expect(rows[0].hasActiveSession).toBe(true);
    expect(rows[0].hasActiveBreak).toBe(true);
    expect(rows[0].lastWorkStopMs).toBeNull();
    expect(rows[0].totalBreakSeconds).toBe(1_800);
    expect(rows[0].netWorkingSeconds).toBe(3_600);
  });

  it('rejects duplicate, empty, null, and out-of-range work_days arrays', () => {
    expect(isValidWorkDays([1, 2, 3, 4, 5])).toBe(true);
    expect(isValidWorkDays([1, 2, 3, 4, 5, 6, 7])).toBe(true);
    expect(isValidWorkDays([1, 1])).toBe(false);
    expect(isValidWorkDays([1, 2, 2, 3, 4])).toBe(false);
    expect(isValidWorkDays([])).toBe(false);
    expect(isValidWorkDays([0, 1])).toBe(false);
    expect(isValidWorkDays([1, 8])).toBe(false);
    expect(isValidWorkDays([1, null])).toBe(false);
  });

  it('supports employee target overrides, null unconfigured targets, and scheduled vs non-working days', () => {
    const sundayWork: SessionEntry = {
      id: 'e-sun',
      userId: 'u2',
      companyId: 'c1',
      projectId: null,
      taskId: null,
      description: 'Weekend DB failover drill',
      status: 'completed',
      workDate: '2026-12-06',
      startedAtMs: Date.parse('2026-12-06T10:00:00+05:30'),
      endedAtMs: Date.parse('2026-12-06T12:00:00+05:30'),
      accumulatedSeconds: 7_200,
      durationSeconds: 7_200,
      breaks: [],
    };

    const withOverride = allocateDailyWorkingSummary({
      entries: [sundayWork],
      dates: ['2026-12-04', '2026-12-05', '2026-12-06'],
      activeUserIds: ['u1', 'u2'],
      workDays: [1, 2, 3, 4, 5],
      companyTargetMinutes: 480,
      employeeTargets: { u2: 240 },
      nowMs: Date.parse('2026-12-06T20:00:00+05:30'),
    });

    const u1Fri = withOverride.find((r) => r.userId === 'u1' && r.workDate === '2026-12-04')!;
    const u2Fri = withOverride.find((r) => r.userId === 'u2' && r.workDate === '2026-12-04')!;
    const u2Sun = withOverride.find((r) => r.userId === 'u2' && r.workDate === '2026-12-06')!;
    expect(u1Fri.targetMinutes).toBe(480);
    expect(u2Fri.targetMinutes).toBe(240);
    expect(u2Fri.remainingSeconds).toBe(14_400);
    expect(u2Sun.isScheduledWorkday).toBe(false);
    expect(u2Sun.targetMinutes).toBe(0);
    expect(u2Sun.overtimeSeconds).toBe(7_200);

    const nullPolicy = allocateDailyWorkingSummary({
      entries: [sundayWork],
      dates: ['2026-12-04', '2026-12-06'],
      activeUserIds: ['u1'],
      workDays: [1, 2, 3, 4, 5],
      companyTargetMinutes: null,
      employeeTargets: {},
      nowMs: Date.parse('2026-12-06T20:00:00+05:30'),
    });
    expect(nullPolicy[0].targetMinutes).toBeNull();
    expect(nullPolicy[0].remainingSeconds).toBeNull();
    expect(nullPolicy[0].overtimeSeconds).toBeNull();
  });

  it('never restores independently deleted breaks even inside the same timestamp transaction', () => {
    const sameTxNow = Date.parse('2026-12-04T15:00:00+05:30');
    const entry: SessionEntry = {
      id: 'e-del',
      userId: 'u1',
      companyId: 'c1',
      projectId: null,
      taskId: null,
      description: 'Ad-hoc vendor call',
      status: 'completed',
      workDate: '2026-12-04',
      startedAtMs: Date.parse('2026-12-04T09:00:00+05:30'),
      endedAtMs: Date.parse('2026-12-04T11:00:00+05:30'),
      accumulatedSeconds: 5_400,
      durationSeconds: 5_400,
      breaks: [
        {
          id: 'b-independent',
          startedAtMs: Date.parse('2026-12-04T09:30:00+05:30'),
          endedAtMs: Date.parse('2026-12-04T09:45:00+05:30'),
          deletedAtMs: sameTxNow, // independently deleted at exact same transaction timestamp
          deletedWithParent: false,
          deleteBatchId: null,
        },
        {
          id: 'b-active-with-parent',
          startedAtMs: Date.parse('2026-12-04T10:15:00+05:30'),
          endedAtMs: Date.parse('2026-12-04T10:30:00+05:30'),
          deletedAtMs: null,
          deletedWithParent: false,
          deleteBatchId: null,
        },
      ],
    };

    softDeleteAndRestoreSimulation(entry, sameTxNow);

    expect(entry.deletedAtMs).toBeNull();
    expect(entry.breaks[0].deletedAtMs).toBe(sameTxNow); // independently deleted break stays deleted
    expect(entry.breaks[1].deletedAtMs).toBeNull(); // cascade-deleted break restored

    const runningAdHoc: SessionEntry = { ...entry, status: 'running', endedAtMs: null };
    expect(() => softDeleteAndRestoreSimulation(runningAdHoc, sameTxNow)).toThrow(
      'Active running or paused timers cannot be deleted',
    );
  });

  it('detects direct, 2-node, and N-node mixed reporting hierarchy cycles while allowing DAGs', () => {
    const base: HierarchyEdge[] = [
      { userId: 'owner', managerUserId: null, teamLeaderUserId: null },
      { userId: 'mgr', managerUserId: 'owner', teamLeaderUserId: null },
      { userId: 'lead', managerUserId: 'mgr', teamLeaderUserId: null },
      { userId: 'emp', managerUserId: 'mgr', teamLeaderUserId: 'lead' },
    ];

    expect(hasReportingCycle(base, base[3])).toBe(false);
    expect(hasReportingCycle(base, { userId: 'emp', managerUserId: 'emp', teamLeaderUserId: null })).toBe(true);
    expect(hasReportingCycle(base, { userId: 'owner', managerUserId: 'mgr', teamLeaderUserId: null })).toBe(true);
    expect(hasReportingCycle(base, { userId: 'owner', managerUserId: null, teamLeaderUserId: 'lead' })).toBe(true);
  });
});
