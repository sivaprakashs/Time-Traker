import * as XLSX from 'xlsx';
import {
  formatBreakCategoriesSummary,
  getEntryProjectLabel,
  getProjectGroupingKey,
  summarizeEntriesBreaks,
} from '@/lib/breaks';
import {
  computeEffectiveSeconds,
  formatDurationHMS,
  formatHoursDecimal,
  formatISTDate,
  formatISTTime,
} from '@/lib/timezone';
import type {
  EmployeeWorkday,
  TaskProgressSummaryRow,
  TimeEntryWithRelations,
  WorkdayRosterEntry,
} from '@/types/database';

export interface ExportAccountabilityContext {
  workdayByUserDate?: ReadonlyMap<string, Pick<WorkdayRosterEntry | EmployeeWorkday, 'status'>>;
  taskById?: ReadonlyMap<string, TaskProgressSummaryRow>;
  roster?: ReadonlyArray<WorkdayRosterEntry>;
  tasks?: ReadonlyArray<TaskProgressSummaryRow>;
}

export interface WorkdayAccountabilityExportRow {
  Date: string;
  Employee: string;
  Role: string;
  Workday_Status: string;
  Started_IST: string;
  Submitted_IST: string;
  Late_Submitted_IST: string;
  Work_HMS: string;
  Work_Hours_Decimal: number;
  Break_HMS: string;
  EOD_Summary: string;
  Missed_Reason: string;
}

export interface TaskAccountabilityExportRow {
  Project: string;
  Task: string;
  Status: string;
  Priority: string;
  Primary_Assignee: string;
  Collaborators: string;
  Due_Date: string;
  Estimated_Hours: string;
  Logged_HMS: string;
  Logged_Hours_Decimal: number;
  Break_HMS: string;
  Entries: number;
  Active_Timers: number;
  Blocked_Reason: string;
}

export interface ExportRow {
  Date: string;
  Employee: string;
  Email: string;
  Project: string;
  Task: string;
  Description: string;
  Type: string;
  Status: string;
  Start_IST: string;
  End_IST: string;
  Duration_HMS: string;
  Hours_Decimal: number;
  Break_HMS: string;
  Break_Hours_Decimal: number;
  Break_Count: number;
  Break_Categories: string;
  Session_Category?: string;
  Workday_Status?: string;
  Primary_Assignee?: string;
  Collaborators?: string;
  Task_Status?: string;
  Blocked_Reason?: string;
}

export interface EmployeeExportRow {
  Employee: string;
  Email: string;
  Entries: number;
  Duration_HMS: string;
  Hours_Decimal: number;
  Break_Count: number;
  Break_HMS: string;
  Break_Hours_Decimal: number;
}

export interface ProjectExportRow {
  Project: string;
  Entries: number;
  Duration_HMS: string;
  Hours_Decimal: number;
  Break_Count: number;
  Break_HMS: string;
  Break_Hours_Decimal: number;
}

export interface BreakCategoryExportRow {
  Category: string;
  Break_Count: number;
  Break_HMS: string;
  Break_Hours_Decimal: number;
}

export function buildExportRows(
  entries: TimeEntryWithRelations[],
  serverNowMs: number = Date.now(),
  accountability?: ExportAccountabilityContext,
): ExportRow[] {
  const breakSummary = summarizeEntriesBreaks(entries, serverNowMs);
  const workdayLookup = new Map<string, string>();
  if (accountability?.workdayByUserDate) {
    accountability.workdayByUserDate.forEach((wd, key) => {
      workdayLookup.set(key, wd.status);
    });
  }
  if (accountability?.roster) {
    for (const row of accountability.roster) {
      workdayLookup.set(`${row.user_id}:${row.work_date}`, row.status);
    }
  }
  const taskLookup = new Map<string, TaskProgressSummaryRow>();
  if (accountability?.taskById) {
    accountability.taskById.forEach((t, key) => {
      taskLookup.set(key, t);
    });
  }
  if (accountability?.tasks) {
    for (const t of accountability.tasks) {
      taskLookup.set(t.task_id, t);
    }
  }

  return entries.map((entry) => {
    const secs = computeEffectiveSeconds(entry, serverNowMs);
    const entryBreak = breakSummary.byEntryId.get(entry.id);
    const breakSecs = entryBreak?.totalSeconds ?? 0;
    const categoryText = entryBreak
      ? formatBreakCategoriesSummary(entryBreak.categories, entryBreak.unattributedSeconds)
      : '';

    const baseRow: ExportRow = {
      Date: formatISTDate(entry.work_date),
      Employee: entry.profile?.full_name || entry.profile?.email || 'Self',
      Email: entry.profile?.email || '',
      Project: entry.project?.name || (entry.project_id === null ? getEntryProjectLabel(entry) : 'Unknown Project'),
      Task: entry.task?.title || '—',
      Description: entry.description || '',
      Type: entry.entry_type === 'manual' ? 'Manual' : 'Timer',
      Status: entry.status,
      Start_IST: formatISTTime(entry.started_at),
      End_IST: formatISTTime(entry.ended_at),
      Duration_HMS: formatDurationHMS(secs),
      Hours_Decimal: Number(formatHoursDecimal(secs)),
      Break_HMS: formatDurationHMS(breakSecs),
      Break_Hours_Decimal: Number(formatHoursDecimal(breakSecs)),
      Break_Count: entryBreak?.breakCount ?? 0,
      Break_Categories: categoryText || '—',
    };

    if (!accountability) {
      return baseRow;
    }

    const sessionCategory = entry.task_id
      ? 'Task-Bound'
      : entry.project_id
        ? 'Project General'
        : 'Verbal / Ad-Hoc';
    const taskMeta = entry.task_id ? taskLookup.get(entry.task_id) : undefined;
    const workdayStatus = workdayLookup.get(`${entry.user_id}:${entry.work_date}`) ?? '—';

    return {
      ...baseRow,
      Session_Category: sessionCategory,
      Workday_Status: workdayStatus,
      Primary_Assignee: taskMeta?.primary_assignee_name ?? '—',
      Collaborators:
        taskMeta && taskMeta.collaborator_names.length > 0
          ? taskMeta.collaborator_names.join('; ')
          : '—',
      Task_Status: taskMeta?.status ?? entry.task?.status ?? '—',
      Blocked_Reason: taskMeta?.blocked_reason || '—',
    };
  });
}

function escapeCsvCell(value: string | number): string {
  const str = String(value ?? '');
  if (/[",\r\n]/.test(str)) {
    return `"${str.replace(/"/g, '""')}"`;
  }
  return str;
}

export function buildCsvContent(
  entries: TimeEntryWithRelations[],
  serverNowMs: number = Date.now(),
  accountability?: ExportAccountabilityContext,
): string {
  const rows = buildExportRows(entries, serverNowMs, accountability);
  const headers: (keyof ExportRow)[] = [
    'Date',
    'Employee',
    'Email',
    'Project',
    'Task',
    'Description',
    'Type',
    'Status',
    'Start_IST',
    'End_IST',
    'Duration_HMS',
    'Hours_Decimal',
    'Break_HMS',
    'Break_Hours_Decimal',
    'Break_Count',
    'Break_Categories',
  ];

  if (accountability) {
    headers.push(
      'Session_Category',
      'Workday_Status',
      'Primary_Assignee',
      'Collaborators',
      'Task_Status',
      'Blocked_Reason',
    );
  }

  const lines = [
    headers.join(','),
    ...rows.map((row) => headers.map((h) => escapeCsvCell(row[h] ?? '')).join(',')),
  ];

  return `\uFEFF${lines.join('\r\n')}`;
}

export function exportEntriesToCSV(
  entries: TimeEntryWithRelations[],
  filenamePrefix: string,
  serverNowMs: number = Date.now(),
  accountability?: ExportAccountabilityContext,
): void {
  const csvContent = buildCsvContent(entries, serverNowMs, accountability);
  const blob = new Blob([csvContent], { type: 'text/csv;charset=utf-8;' });
  const url = URL.createObjectURL(blob);
  const link = document.createElement('a');
  link.href = url;
  link.setAttribute('download', `${filenamePrefix}.csv`);
  document.body.appendChild(link);
  link.click();
  document.body.removeChild(link);
  URL.revokeObjectURL(url);
}

export function buildWorkdayAccountabilityRows(
  roster: ReadonlyArray<WorkdayRosterEntry>,
): WorkdayAccountabilityExportRow[] {
  return roster.map((row) => ({
    Date: formatISTDate(row.work_date),
    Employee: row.full_name || 'Unknown',
    Role: row.role,
    Workday_Status: row.late_submitted_at ? 'late_submitted' : row.status,
    Started_IST: formatISTTime(row.started_at),
    Submitted_IST: formatISTTime(row.submitted_at),
    Late_Submitted_IST: formatISTTime(row.late_submitted_at),
    Work_HMS: formatDurationHMS(row.total_work_seconds),
    Work_Hours_Decimal: Number(formatHoursDecimal(row.total_work_seconds)),
    Break_HMS: formatDurationHMS(row.total_break_seconds),
    EOD_Summary: row.eod_summary || '—',
    Missed_Reason: row.missed_reason || '—',
  }));
}

export function buildTaskAccountabilityRows(
  tasks: ReadonlyArray<TaskProgressSummaryRow>,
): TaskAccountabilityExportRow[] {
  return tasks.map((t) => ({
    Project: t.project_name,
    Task: t.title,
    Status: t.status,
    Priority: t.priority,
    Primary_Assignee: t.primary_assignee_name || '—',
    Collaborators: t.collaborator_names.length > 0 ? t.collaborator_names.join('; ') : '—',
    Due_Date: t.due_date || '—',
    Estimated_Hours: t.estimated_minutes != null ? (t.estimated_minutes / 60).toFixed(2) : '—',
    Logged_HMS: formatDurationHMS(t.logged_seconds),
    Logged_Hours_Decimal: Number(formatHoursDecimal(t.logged_seconds)),
    Break_HMS: formatDurationHMS(t.break_seconds),
    Entries: t.entries_count,
    Active_Timers: t.active_timers_count,
    Blocked_Reason: t.blocked_reason || '—',
  }));
}

export function buildExcelExportSheets(
  entries: TimeEntryWithRelations[],
  serverNowMs?: number,
): {
  timeEntries: ExportRow[];
  byEmployee: EmployeeExportRow[];
  byProject: ProjectExportRow[];
  byBreakCategory: BreakCategoryExportRow[];
};
export function buildExcelExportSheets(
  entries: TimeEntryWithRelations[],
  serverNowMs: number,
  accountability: ExportAccountabilityContext,
): {
  timeEntries: ExportRow[];
  byEmployee: EmployeeExportRow[];
  byProject: ProjectExportRow[];
  byBreakCategory: BreakCategoryExportRow[];
  workdayAccountability: WorkdayAccountabilityExportRow[];
  taskAccountability: TaskAccountabilityExportRow[];
};
export function buildExcelExportSheets(
  entries: TimeEntryWithRelations[],
  serverNowMs: number = Date.now(),
  accountability?: ExportAccountabilityContext,
): {
  timeEntries: ExportRow[];
  byEmployee: EmployeeExportRow[];
  byProject: ProjectExportRow[];
  byBreakCategory: BreakCategoryExportRow[];
  workdayAccountability?: WorkdayAccountabilityExportRow[];
  taskAccountability?: TaskAccountabilityExportRow[];
} {
  const timeEntries = buildExportRows(entries, serverNowMs, accountability);
  const breakSummary = summarizeEntriesBreaks(entries, serverNowMs);

  const byEmployeeMap = new Map<
    string,
    {
      Employee: string;
      Email: string;
      Entries: number;
      Seconds: number;
      BreakSeconds: number;
      BreakCount: number;
    }
  >();
  const byProjectMap = new Map<
    string,
    {
      Project: string;
      Entries: number;
      Seconds: number;
      BreakSeconds: number;
      BreakCount: number;
    }
  >();

  for (const entry of entries) {
    const secs = computeEffectiveSeconds(entry, serverNowMs);
    const entryBreak = breakSummary.byEntryId.get(entry.id);
    const entryBreakSecs = entryBreak?.totalSeconds ?? 0;
    const entryBreakCount = entryBreak?.breakCount ?? 0;

    const empKey = entry.user_id;
    const empExisting = byEmployeeMap.get(empKey) ?? {
      Employee: entry.profile?.full_name || entry.profile?.email || 'Self',
      Email: entry.profile?.email || '',
      Entries: 0,
      Seconds: 0,
      BreakSeconds: 0,
      BreakCount: 0,
    };
    empExisting.Entries += 1;
    empExisting.Seconds += secs;
    empExisting.BreakSeconds += entryBreakSecs;
    empExisting.BreakCount += entryBreakCount;
    byEmployeeMap.set(empKey, empExisting);

    const projKey = getProjectGroupingKey(entry.project_id);
    const projExisting = byProjectMap.get(projKey) ?? {
      Project:
        entry.project?.name ||
        (entry.project_id === null ? getEntryProjectLabel(entry) : 'Unknown Project'),
      Entries: 0,
      Seconds: 0,
      BreakSeconds: 0,
      BreakCount: 0,
    };
    projExisting.Entries += 1;
    projExisting.Seconds += secs;
    projExisting.BreakSeconds += entryBreakSecs;
    projExisting.BreakCount += entryBreakCount;
    byProjectMap.set(projKey, projExisting);
  }

  const byEmployee: EmployeeExportRow[] = Array.from(byEmployeeMap.values()).map((item) => ({
    Employee: item.Employee,
    Email: item.Email,
    Entries: item.Entries,
    Duration_HMS: formatDurationHMS(item.Seconds),
    Hours_Decimal: Number(formatHoursDecimal(item.Seconds)),
    Break_Count: item.BreakCount,
    Break_HMS: formatDurationHMS(item.BreakSeconds),
    Break_Hours_Decimal: Number(formatHoursDecimal(item.BreakSeconds)),
  }));

  const byProject: ProjectExportRow[] = Array.from(byProjectMap.values()).map((item) => ({
    Project: item.Project,
    Entries: item.Entries,
    Duration_HMS: formatDurationHMS(item.Seconds),
    Hours_Decimal: Number(formatHoursDecimal(item.Seconds)),
    Break_Count: item.BreakCount,
    Break_HMS: formatDurationHMS(item.BreakSeconds),
    Break_Hours_Decimal: Number(formatHoursDecimal(item.BreakSeconds)),
  }));

  const byBreakCategory: BreakCategoryExportRow[] = breakSummary.byCategory.map((cat) => ({
    Category: cat.label,
    Break_Count: cat.count,
    Break_HMS: formatDurationHMS(cat.seconds),
    Break_Hours_Decimal: Number(formatHoursDecimal(cat.seconds)),
  }));

  if (breakSummary.unattributedSeconds > 0) {
    byBreakCategory.push({
      Category: 'Recorded (No Category Details)',
      Break_Count: 0,
      Break_HMS: formatDurationHMS(breakSummary.unattributedSeconds),
      Break_Hours_Decimal: Number(formatHoursDecimal(breakSummary.unattributedSeconds)),
    });
  }

  const baseResult = {
    timeEntries,
    byEmployee,
    byProject,
    byBreakCategory,
  };

  if (!accountability) {
    return baseResult;
  }

  return {
    ...baseResult,
    workdayAccountability: buildWorkdayAccountabilityRows(accountability.roster ?? []),
    taskAccountability: buildTaskAccountabilityRows(accountability.tasks ?? []),
  };
}

export function exportEntriesToExcel(
  entries: TimeEntryWithRelations[],
  filenamePrefix: string,
  serverNowMs: number = Date.now(),
  accountability?: ExportAccountabilityContext,
): void {
  const sheets = accountability
    ? buildExcelExportSheets(entries, serverNowMs, accountability)
    : buildExcelExportSheets(entries, serverNowMs);

  const wb = XLSX.utils.book_new();
  const wsEntries = XLSX.utils.json_to_sheet(sheets.timeEntries);
  const wsEmployees = XLSX.utils.json_to_sheet(sheets.byEmployee);
  const wsProjects = XLSX.utils.json_to_sheet(sheets.byProject);
  const wsBreakCategories = XLSX.utils.json_to_sheet(sheets.byBreakCategory);

  XLSX.utils.book_append_sheet(wb, wsEntries, 'Time Entries');
  XLSX.utils.book_append_sheet(wb, wsEmployees, 'By Employee');
  XLSX.utils.book_append_sheet(wb, wsProjects, 'By Project');
  XLSX.utils.book_append_sheet(wb, wsBreakCategories, 'By Break Category');

  if (accountability) {
    const accSheets = buildExcelExportSheets(entries, serverNowMs, accountability);
    const wsWorkdays = XLSX.utils.json_to_sheet(accSheets.workdayAccountability);
    const wsTasks = XLSX.utils.json_to_sheet(accSheets.taskAccountability);
    XLSX.utils.book_append_sheet(wb, wsWorkdays, 'Workday Accountability');
    XLSX.utils.book_append_sheet(wb, wsTasks, 'Task Accountability');
  }

  XLSX.writeFile(wb, `${filenamePrefix}.xlsx`);
}
