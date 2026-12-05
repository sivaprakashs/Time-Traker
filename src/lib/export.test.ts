import { describe, expect, it } from 'vitest';
import { validateWorkSummary } from '@/lib/breaks';
import {
  buildCsvContent,
  buildExcelExportSheets,
  buildExportRows,
} from '@/lib/export';
import type {
  BreakSession,
  TaskProgressSummaryRow,
  TimeEntryWithRelations,
  WorkdayRosterEntry,
} from '@/types/database';

function makeSession(overrides: Partial<BreakSession>): BreakSession {
  return {
    id: 'brk-1',
    company_id: 'comp-1',
    time_entry_id: 'entry-1',
    user_id: 'user-1',
    category: 'tea_coffee',
    notes: '',
    started_at: '2026-12-03T05:00:00.000Z',
    ended_at: '2026-12-03T05:05:00.000Z',
    duration_seconds: 300,
    deleted_at: null,
    deleted_by: null,
    deleted_with_parent: false,
    delete_batch_id: null,
    created_at: '2026-12-03T05:00:00.000Z',
    updated_at: '2026-12-03T05:05:00.000Z',
    ...overrides,
  };
}

describe('Timesheet export break columns and Excel summary sheets', () => {
  const nowMs = new Date('2026-12-03T10:10:00.000Z').getTime();

  const sampleEntries: TimeEntryWithRelations[] = [
    {
      id: 'entry-1',
      user_id: 'user-1',
      project_id: 'proj-1',
      task_id: null,
      description: 'API integration, testing',
      status: 'completed',
      entry_type: 'timer',
      work_date: '2026-12-03',
      started_at: '2026-12-03T04:00:00.000Z',
      last_resumed_at: null,
      ended_at: '2026-12-03T08:00:00.000Z',
      accumulated_seconds: 10800,
      duration_seconds: 10800,
      break_seconds: 2100,
      created_at: '2026-12-03T04:00:00.000Z',
      updated_at: '2026-12-03T08:00:00.000Z',
      project: { id: 'proj-1', name: 'Core Platform', code: 'CORE', color: '#4f46e5' },
      profile: {
        id: 'user-1',
        full_name: 'Alice Johnson',
        department: 'Engineering',
        email: 'alice@example.com',
      },
      break_sessions: [
        makeSession({ id: 'b1', category: 'tea_coffee', duration_seconds: 300 }),
        makeSession({
          id: 'b2',
          category: 'lunch',
          started_at: '2026-12-03T07:00:00.000Z',
          ended_at: '2026-12-03T07:30:00.000Z',
          duration_seconds: 1800,
        }),
      ],
    },
    {
      id: 'entry-adhoc-active',
      user_id: 'user-2',
      project_id: null,
      task_id: null,
      description: 'Ad-hoc incident support',
      status: 'paused',
      entry_type: 'timer',
      work_date: '2026-12-03',
      started_at: '2026-12-03T09:00:00.000Z',
      last_resumed_at: null,
      ended_at: null,
      accumulated_seconds: 3600,
      duration_seconds: 0,
      break_seconds: 0,
      created_at: '2026-12-03T09:00:00.000Z',
      updated_at: '2026-12-03T10:00:00.000Z',
      project: null,
      profile: {
        id: 'user-2',
        full_name: 'Bob Smith',
        department: 'Ops',
        email: 'bob@example.com',
      },
      break_sessions: [
        makeSession({
          id: 'b3',
          time_entry_id: 'entry-adhoc-active',
          user_id: 'user-2',
          category: 'personal',
          started_at: '2026-12-03T10:00:00.000Z',
          ended_at: null,
          duration_seconds: 0,
        }),
      ],
    },
    {
      id: 'entry-fallback',
      user_id: 'user-2',
      project_id: 'proj-1',
      task_id: null,
      description: 'Legacy fallback entry',
      status: 'completed',
      entry_type: 'timer',
      work_date: '2026-12-02',
      started_at: '2026-12-02T04:00:00.000Z',
      last_resumed_at: null,
      ended_at: '2026-12-02T06:00:00.000Z',
      accumulated_seconds: 7200,
      duration_seconds: 7200,
      break_seconds: 900,
      created_at: '2026-12-02T04:00:00.000Z',
      updated_at: '2026-12-02T06:00:00.000Z',
      project: { id: 'proj-1', name: 'Core Platform', code: 'CORE', color: '#4f46e5' },
      profile: {
        id: 'user-2',
        full_name: 'Bob Smith',
        department: 'Ops',
        email: 'bob@example.com',
      },
    },
  ];

  it('builds ExportRow entries with break durations, categories, and ad-hoc labels without altering net work', () => {
    const rows = buildExportRows(sampleEntries, nowMs);

    expect(rows[0]).toMatchObject({
      Project: 'Core Platform',
      Duration_HMS: '03:00:00',
      Hours_Decimal: 3,
      Break_HMS: '00:35:00',
      Break_Count: 2,
      Break_Categories: 'Lunch: 30m; Tea / Coffee: 5m',
    });

    expect(rows[1]).toMatchObject({
      Project: 'Ad-hoc / No Project',
      Duration_HMS: '01:00:00',
      Break_HMS: '00:10:00',
      Break_Count: 1,
      Break_Categories: 'Personal: 10m',
    });

    expect(rows[2]).toMatchObject({
      Break_HMS: '00:15:00',
      Break_Count: 0,
      Break_Categories: 'Recorded (no category): 15m',
    });
  });

  it('includes break columns in CSV output while preserving headers and escaping', () => {
    const csv = buildCsvContent(sampleEntries, nowMs);
    const lines = csv.replace(/^\uFEFF/, '').split('\r\n');

    expect(lines[0]).toBe(
      'Date,Employee,Email,Project,Task,Description,Type,Status,Start_IST,End_IST,Duration_HMS,Hours_Decimal,Break_HMS,Break_Hours_Decimal,Break_Count,Break_Categories',
    );
    expect(lines[1]).toContain('"API integration, testing"');
    expect(lines[1]).toContain('03:00:00,3,00:35:00,0.58,2,Lunch: 30m; Tea / Coffee: 5m');
    expect(lines[2]).toContain('Ad-hoc / No Project');
  });

  it('builds employee, project, and break-category summary sheets for Excel export', () => {
    const sheets = buildExcelExportSheets(sampleEntries, nowMs);

    expect(sheets.byEmployee).toEqual([
      {
        Employee: 'Alice Johnson',
        Email: 'alice@example.com',
        Entries: 1,
        Duration_HMS: '03:00:00',
        Hours_Decimal: 3,
        Break_Count: 2,
        Break_HMS: '00:35:00',
        Break_Hours_Decimal: 0.58,
      },
      {
        Employee: 'Bob Smith',
        Email: 'bob@example.com',
        Entries: 2,
        Duration_HMS: '03:00:00',
        Hours_Decimal: 3,
        Break_Count: 1,
        Break_HMS: '00:25:00',
        Break_Hours_Decimal: 0.42,
      },
    ]);

    expect(sheets.byProject).toEqual([
      {
        Project: 'Core Platform',
        Entries: 2,
        Duration_HMS: '05:00:00',
        Hours_Decimal: 5,
        Break_Count: 2,
        Break_HMS: '00:50:00',
        Break_Hours_Decimal: 0.83,
      },
      {
        Project: 'Ad-hoc / No Project',
        Entries: 1,
        Duration_HMS: '01:00:00',
        Hours_Decimal: 1,
        Break_Count: 1,
        Break_HMS: '00:10:00',
        Break_Hours_Decimal: 0.17,
      },
    ]);

    expect(sheets.byBreakCategory).toEqual([
      { Category: 'Lunch', Break_Count: 1, Break_HMS: '00:30:00', Break_Hours_Decimal: 0.5 },
      { Category: 'Tea / Coffee', Break_Count: 1, Break_HMS: '00:05:00', Break_Hours_Decimal: 0.08 },
      { Category: 'Personal', Break_Count: 1, Break_HMS: '00:10:00', Break_Hours_Decimal: 0.17 },
      { Category: 'Meeting', Break_Count: 0, Break_HMS: '00:00:00', Break_Hours_Decimal: 0 },
      { Category: 'Other', Break_Count: 0, Break_HMS: '00:00:00', Break_Hours_Decimal: 0 },
      {
        Category: 'Recorded (No Category Details)',
        Break_Count: 0,
        Break_HMS: '00:15:00',
        Break_Hours_Decimal: 0.25,
      },
    ]);
  });
});

describe('Migration 005 accountability exports & summary validation', () => {
  const nowMs = new Date('2026-12-03T10:10:00.000Z').getTime();

  const roster: WorkdayRosterEntry[] = [
    {
      workday_id: 'wd-1',
      company_id: 'comp-1',
      user_id: 'user-1',
      full_name: 'Alice Johnson',
      role: 'employee',
      work_date: '2026-12-03',
      status: 'submitted',
      is_persisted: true,
      started_at: '2026-12-03T04:00:00.000Z',
      submitted_at: '2026-12-03T12:05:00.000Z',
      late_submitted_at: null,
      total_work_seconds: 10800,
      total_break_seconds: 2100,
      eod_summary: 'Completed API endpoints and unit test suite.',
      missed_reason: '',
    },
  ];

  const tasks: TaskProgressSummaryRow[] = [
    {
      task_id: 'task-1',
      project_id: 'proj-1',
      project_name: 'Core Platform',
      title: 'Auth RLS',
      description: 'Harden RPC grants',
      status: 'in_progress',
      priority: 'high',
      estimated_minutes: 240,
      due_date: '2026-12-10',
      blocked_reason: null,
      primary_assignee_id: 'user-1',
      primary_assignee_name: 'Alice Johnson',
      collaborator_names: ['Bob Smith'],
      collaborator_ids: ['user-2'],
      logged_seconds: 10800,
      break_seconds: 2100,
      entries_count: 1,
      active_timers_count: 0,
      updated_at: '2026-12-03T10:00:00.000Z',
    },
  ];

  const entries: TimeEntryWithRelations[] = [
    {
      id: 'entry-task',
      user_id: 'user-1',
      project_id: 'proj-1',
      task_id: 'task-1',
      description: 'Completed Auth RLS checks and regressions',
      status: 'completed',
      entry_type: 'timer',
      work_date: '2026-12-03',
      started_at: '2026-12-03T04:30:00.000Z',
      last_resumed_at: null,
      ended_at: '2026-12-03T07:30:00.000Z',
      accumulated_seconds: 10800,
      duration_seconds: 10800,
      break_seconds: 0,
      created_at: '2026-12-03T04:30:00.000Z',
      updated_at: '2026-12-03T07:30:00.000Z',
      project: { id: 'proj-1', name: 'Core Platform', code: 'CORE', color: '#2563eb' },
      task: { id: 'task-1', title: 'Auth RLS', status: 'in_progress' },
      profile: { id: 'user-1', full_name: 'Alice Johnson', email: 'alice@example.com', department: 'Engineering' },
      break_sessions: [],
    },
    {
      id: 'entry-adhoc',
      user_id: 'user-2',
      project_id: null,
      task_id: null,
      description: 'Ad-hoc standup & architecture alignment',
      status: 'completed',
      entry_type: 'manual',
      work_date: '2026-12-03',
      started_at: '2026-12-03T08:00:00.000Z',
      last_resumed_at: null,
      ended_at: '2026-12-03T09:00:00.000Z',
      accumulated_seconds: 3600,
      duration_seconds: 3600,
      break_seconds: 0,
      created_at: '2026-12-03T08:00:00.000Z',
      updated_at: '2026-12-03T09:00:00.000Z',
      project: null,
      task: null,
      profile: { id: 'user-2', full_name: 'Bob Smith', email: 'bob@example.com', department: 'Design' },
      break_sessions: [],
    },
  ];

  it('adds accountability columns to CSV and builds Workday & Task Accountability Excel sheets when context is provided', () => {
    const csv = buildCsvContent(entries, nowMs, { roster, tasks });
    const lines = csv.replace(/^\uFEFF/, '').split('\r\n');

    expect(lines[0]).toContain(
      'Break_Categories,Session_Category,Workday_Status,Primary_Assignee,Collaborators,Task_Status,Blocked_Reason',
    );
    expect(lines[1]).toContain('Task-Bound,submitted,Alice Johnson,Bob Smith,in_progress');
    expect(lines[2]).toContain('Verbal / Ad-Hoc');

    const sheets = buildExcelExportSheets(entries, nowMs, { roster, tasks });
    expect(sheets.workdayAccountability).toHaveLength(1);
    expect(sheets.workdayAccountability[0]).toMatchObject({
      Employee: 'Alice Johnson',
      Workday_Status: 'submitted',
      Work_Hours_Decimal: 3,
    });
    expect(sheets.taskAccountability).toHaveLength(1);
    expect(sheets.taskAccountability[0]).toMatchObject({
      Task: 'Auth RLS',
      Primary_Assignee: 'Alice Johnson',
      Collaborators: 'Bob Smith',
      Logged_Hours_Decimal: 3,
    });
  });

  it('validates the mandatory 15-character trimmed summary boundary', () => {
    expect(validateWorkSummary('   short text   ').valid).toBe(false);
    expect(validateWorkSummary('              ').valid).toBe(false);
    expect(validateWorkSummary('12345678901234').length).toBe(14);
    expect(validateWorkSummary('12345678901234').valid).toBe(false);
    expect(validateWorkSummary('  123456789012345  ')).toEqual({
      valid: true,
      trimmed: '123456789012345',
      length: 15,
      error: null,
    });
  });
});
