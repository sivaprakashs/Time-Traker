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
import type { TimeEntryWithRelations } from '@/types/database';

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
): ExportRow[] {
  const breakSummary = summarizeEntriesBreaks(entries, serverNowMs);

  return entries.map((entry) => {
    const secs = computeEffectiveSeconds(entry, serverNowMs);
    const entryBreak = breakSummary.byEntryId.get(entry.id);
    const breakSecs = entryBreak?.totalSeconds ?? 0;
    const categoryText = entryBreak
      ? formatBreakCategoriesSummary(entryBreak.categories, entryBreak.unattributedSeconds)
      : '';

    return {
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
): string {
  const rows = buildExportRows(entries, serverNowMs);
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

  const lines = [
    headers.join(','),
    ...rows.map((row) => headers.map((h) => escapeCsvCell(row[h])).join(',')),
  ];

  return `\uFEFF${lines.join('\r\n')}`;
}

export function exportEntriesToCSV(
  entries: TimeEntryWithRelations[],
  filenamePrefix: string,
  serverNowMs: number = Date.now(),
): void {
  const csvContent = buildCsvContent(entries, serverNowMs);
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

export function buildExcelExportSheets(
  entries: TimeEntryWithRelations[],
  serverNowMs: number = Date.now(),
): {
  timeEntries: ExportRow[];
  byEmployee: EmployeeExportRow[];
  byProject: ProjectExportRow[];
  byBreakCategory: BreakCategoryExportRow[];
} {
  const timeEntries = buildExportRows(entries, serverNowMs);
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

  return {
    timeEntries,
    byEmployee,
    byProject,
    byBreakCategory,
  };
}

export function exportEntriesToExcel(
  entries: TimeEntryWithRelations[],
  filenamePrefix: string,
  serverNowMs: number = Date.now(),
): void {
  const { timeEntries, byEmployee, byProject, byBreakCategory } = buildExcelExportSheets(
    entries,
    serverNowMs,
  );

  const wb = XLSX.utils.book_new();
  const wsEntries = XLSX.utils.json_to_sheet(timeEntries);
  const wsEmployees = XLSX.utils.json_to_sheet(byEmployee);
  const wsProjects = XLSX.utils.json_to_sheet(byProject);
  const wsBreakCategories = XLSX.utils.json_to_sheet(byBreakCategory);

  XLSX.utils.book_append_sheet(wb, wsEntries, 'Time Entries');
  XLSX.utils.book_append_sheet(wb, wsEmployees, 'By Employee');
  XLSX.utils.book_append_sheet(wb, wsProjects, 'By Project');
  XLSX.utils.book_append_sheet(wb, wsBreakCategories, 'By Break Category');

  XLSX.writeFile(wb, `${filenamePrefix}.xlsx`);
}
