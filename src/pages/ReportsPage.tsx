import { useCallback, useEffect, useMemo, useState } from 'react';
import {
  ChevronLeft,
  ChevronRight,
  Coffee,
  Download,
  Edit2,
  FileSpreadsheet,
  Loader2,
  Trash2,
} from 'lucide-react';
import {
  Bar,
  BarChart,
  CartesianGrid,
  Legend,
  ResponsiveContainer,
  Tooltip,
  XAxis,
  YAxis,
} from 'recharts';
import { useAuth } from '@/contexts/AuthContext';
import { useToast } from '@/components/ui/toast';
import { TimeEntryFormDialog } from '@/components/time/TimeEntryFormDialog';
import {
  ADHOC_PROJECT_KEY,
  ADHOC_PROJECT_LABEL,
  formatBreakCategoriesSummary,
  formatBreakCategoryLabel,
  getEntryProjectLabel,
  getProjectGroupingKey,
  summarizeEntriesBreaks,
} from '@/lib/breaks';
import {
  attachBreakSessionsToEntries,
  buildTaskProgressSummaries,
  deleteTimeEntry,
  fetchBreakSessionsForEntries,
  fetchProjectsBundle,
  fetchTaskAssignees,
  fetchTeamProfiles,
  fetchTimeEntries,
  getCompanyWorkdays,
  markWorkdayMissedEod,
} from '@/services/api';
import {
  exportEntriesToCSV,
  exportEntriesToExcel,
  type ExportAccountabilityContext,
} from '@/lib/export';
import {
  DEFAULT_TIMEZONE,
  addDaysToDateString,
  aggregateEntriesByCalendarDay,
  computeEffectiveSeconds,
  formatDurationHMS,
  formatDurationHuman,
  formatHoursDecimal,
  formatISTDate,
  formatISTTime,
  getCompanyDateString,
  getISTDateString,
  getISTDaysInRange,
  getISTMonthBounds,
  getISTWeekBounds,
} from '@/lib/timezone';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import {
  Select,
  SelectContent,
  SelectItem,
  SelectTrigger,
  SelectValue,
} from '@/components/ui/select';
import {
  Table,
  TableBody,
  TableCell,
  TableHead,
  TableHeader,
  TableRow,
} from '@/components/ui/table';
import { Tabs, TabsList, TabsTrigger } from '@/components/ui/tabs';
import type {
  BreakSession,
  CompanyWorkdaysResponse,
  Profile,
  Project,
  Task,
  TaskAssignee,
  TimeEntryWithRelations,
  WorkdayRosterEntry,
} from '@/types/database';

type ViewMode = 'daily' | 'weekly' | 'monthly' | 'custom';
const ALL_VALUE = '__all__';

export function ReportsPage() {
  const { user, profile, activeCompanyId, activeRole, activeWorkspace, isCompanyAdmin, getServerNowMs } = useAuth();
  const companyTz = activeWorkspace?.company_timezone || DEFAULT_TIMEZONE;
  const { toast } = useToast();
  const isAdmin = isCompanyAdmin;
  const isSupervisor =
    activeRole === 'owner' ||
    activeRole === 'admin' ||
    activeRole === 'manager' ||
    activeRole === 'team_leader';

  const [viewMode, setViewMode] = useState<ViewMode>('weekly');
  const [anchorDate, setAnchorDate] = useState<string>(getISTDateString());
  const [customStart, setCustomStart] = useState<string>(getISTWeekBounds().start);
  const [customEnd, setCustomEnd] = useState<string>(getISTWeekBounds().end);
  const [projectFilter, setProjectFilter] = useState<string>(ALL_VALUE);
  const [employeeFilter, setEmployeeFilter] = useState<string>(ALL_VALUE);

  const [projects, setProjects] = useState<Project[]>([]);
  const [tasks, setTasks] = useState<Task[]>([]);
  const [teamProfiles, setTeamProfiles] = useState<Profile[]>([]);
  const [entries, setEntries] = useState<TimeEntryWithRelations[]>([]);
  const [chartEntries, setChartEntries] = useState<TimeEntryWithRelations[]>([]);
  const [monthEntries, setMonthEntries] = useState<TimeEntryWithRelations[]>([]);
  const [workdaysReport, setWorkdaysReport] = useState<CompanyWorkdaysResponse | null>(null);
  const [taskAssignees, setTaskAssignees] = useState<TaskAssignee[]>([]);
  const [markingMissedKey, setMarkingMissedKey] = useState<string | null>(null);
  const [loading, setLoading] = useState(true);
  const [editingEntry, setEditingEntry] = useState<TimeEntryWithRelations | null>(null);

  const dateRange = useMemo(() => {
    if (viewMode === 'daily') {
      return { start: anchorDate, end: anchorDate };
    }
    if (viewMode === 'weekly') {
      return getISTWeekBounds(anchorDate);
    }
    if (viewMode === 'monthly') {
      return getISTMonthBounds(anchorDate);
    }
    return {
      start: customStart <= customEnd ? customStart : customEnd,
      end: customEnd >= customStart ? customEnd : customStart,
    };
  }, [anchorDate, customEnd, customStart, viewMode]);

  const monthBounds = useMemo(() => getISTMonthBounds(anchorDate), [anchorDate]);

  useEffect(() => {
    if (!user || !profile) return;
    void (async () => {
      try {
        const [bundle, profilesList] = await Promise.all([
          fetchProjectsBundle(activeCompanyId),
          isSupervisor ? fetchTeamProfiles(activeCompanyId).catch(() => [] as Profile[]) : Promise.resolve([] as Profile[]),
        ]);
        setProjects(bundle.projects);
        setTasks(bundle.tasks);
        setTeamProfiles(profilesList);
      } catch {
        // Handled cleanly in main fetch
      }
    })();
  }, [activeCompanyId, isSupervisor, profile, user]);

  const loadReports = useCallback(async () => {
    if (!user || !profile) return;
    setLoading(true);
    try {
      const targetUserId = isSupervisor
        ? employeeFilter !== ALL_VALUE
          ? employeeFilter
          : undefined
        : user.id;

      const rangeFetchStart = addDaysToDateString(dateRange.start, -1);
      const monthFetchStart = addDaysToDateString(monthBounds.start, -1);

      const [rangeEntriesWithPrev, monthRangeEntriesWithPrev, wdRes, assigneesRes] = await Promise.all([
        fetchTimeEntries({
          companyId: activeCompanyId,
          startDate: rangeFetchStart,
          endDate: dateRange.end,
          projectId: projectFilter !== ALL_VALUE ? projectFilter : undefined,
          userId: targetUserId,
          includeActive: true,
        }),
        fetchTimeEntries({
          companyId: activeCompanyId,
          startDate: monthFetchStart,
          endDate: monthBounds.end,
          projectId: projectFilter !== ALL_VALUE ? projectFilter : undefined,
          userId: targetUserId,
          includeActive: true,
        }),
        activeCompanyId
          ? getCompanyWorkdays({
              company_id: activeCompanyId,
              start_date: dateRange.start,
              end_date: dateRange.end,
            }).catch(() => null)
          : Promise.resolve(null),
        activeCompanyId
          ? fetchTaskAssignees(activeCompanyId).catch(() => [])
          : Promise.resolve([]),
      ]);
      setWorkdaysReport(wdRes);
      setTaskAssignees(assigneesRes);

      const allEntryIds = Array.from(
        new Set([
          ...rangeEntriesWithPrev.map((item) => item.id),
          ...monthRangeEntriesWithPrev.map((item) => item.id),
        ]),
      );

      let hydratedRangeAll = rangeEntriesWithPrev;
      let hydratedMonthAll = monthRangeEntriesWithPrev;

      if (allEntryIds.length > 0) {
        try {
          const sessions = await fetchBreakSessionsForEntries(allEntryIds, activeCompanyId);
          const sessionsByEntry = new Map<string, BreakSession[]>();
          for (const session of sessions) {
            const existing = sessionsByEntry.get(session.time_entry_id) ?? [];
            existing.push(session);
            sessionsByEntry.set(session.time_entry_id, existing);
          }

          hydratedRangeAll = rangeEntriesWithPrev.map((item) => ({
            ...item,
            break_sessions: sessionsByEntry.get(item.id) ?? [],
          }));
          hydratedMonthAll = monthRangeEntriesWithPrev.map((item) => ({
            ...item,
            break_sessions: sessionsByEntry.get(item.id) ?? [],
          }));
        } catch {
          try {
            hydratedRangeAll = await attachBreakSessionsToEntries(rangeEntriesWithPrev, activeCompanyId);
          } catch {
            // Retain time_entries.break_seconds fallback when break_sessions cannot be queried
          }
        }
      }

      setChartEntries(hydratedRangeAll);
      setEntries(hydratedRangeAll.filter((item) => item.work_date >= dateRange.start));
      setMonthEntries(hydratedMonthAll);
    } catch (err) {
      toast({
        title: 'Failed to load reports',
        description: err instanceof Error ? err.message : 'Unexpected error',
        variant: 'error',
      });
    } finally {
      setLoading(false);
    }
  }, [
    activeCompanyId,
    dateRange.end,
    dateRange.start,
    employeeFilter,
    isSupervisor,
    monthBounds.end,
    monthBounds.start,
    profile,
    projectFilter,
    toast,
    user,
  ]);

  useEffect(() => {
    void loadReports();
  }, [loadReports]);

  const nowMs = getServerNowMs();

  const taskSummaries = useMemo(
    () =>
      buildTaskProgressSummaries({
        projects,
        tasks,
        assignees: taskAssignees,
        entries: monthEntries,
        profiles: teamProfiles,
        serverNowMs: nowMs,
      }),
    [monthEntries, nowMs, projects, taskAssignees, tasks, teamProfiles],
  );

  // Net working seconds (completed breaks already excluded by backend; never subtract break time again)
  const totalRangeSeconds = useMemo(
    () => entries.reduce((acc, e) => acc + computeEffectiveSeconds(e, nowMs), 0),
    [entries, nowMs],
  );

  const rangeBreakSummary = useMemo(
    () => summarizeEntriesBreaks(entries, nowMs),
    [entries, nowMs],
  );

  const monthlyTotalSeconds = useMemo(
    () => monthEntries.reduce((acc, item) => acc + computeEffectiveSeconds(item, nowMs), 0),
    [monthEntries, nowMs],
  );

  const monthlyBreakSummary = useMemo(
    () => summarizeEntriesBreaks(monthEntries, nowMs),
    [monthEntries, nowMs],
  );

  // Employee-wise summary (Admin only)
  const employeeSummary = useMemo(() => {
    if (!isAdmin) return [];
    const map = new Map<
      string,
      {
        id: string;
        name: string;
        email: string;
        entriesCount: number;
        seconds: number;
        breakSeconds: number;
        breakCount: number;
      }
    >();
    for (const e of entries) {
      const id = e.user_id;
      const entryBreak = rangeBreakSummary.byEntryId.get(e.id);
      const existing = map.get(id) ?? {
        id,
        name: e.profile?.full_name || e.profile?.email || 'Member',
        email: e.profile?.email || '',
        entriesCount: 0,
        seconds: 0,
        breakSeconds: 0,
        breakCount: 0,
      };
      existing.entriesCount += 1;
      existing.seconds += computeEffectiveSeconds(e, nowMs);
      existing.breakSeconds += entryBreak?.totalSeconds ?? 0;
      existing.breakCount += entryBreak?.breakCount ?? 0;
      map.set(id, existing);
    }
    return Array.from(map.values()).sort((a, b) => b.seconds - a.seconds);
  }, [entries, isAdmin, nowMs, rangeBreakSummary]);

  const handleDeleteEntry = async (entryId: string) => {
    if (!window.confirm('Delete this time entry permanently?')) return;
    try {
      await deleteTimeEntry(entryId);
      toast({ title: 'Time entry deleted' });
      await loadReports();
    } catch (err) {
      toast({
        title: 'Delete failed',
        description: err instanceof Error ? err.message : 'Unexpected error',
        variant: 'error',
      });
    }
  };

  // Project-wise summary (includes ad-hoc null project_id group cleanly)
  const projectSummary = useMemo(() => {
    const map = new Map<
      string,
      {
        id: string;
        name: string;
        color: string;
        isAdhoc: boolean;
        entriesCount: number;
        seconds: number;
        breakSeconds: number;
        breakCount: number;
      }
    >();
    for (const e of entries) {
      const isAdhoc = e.project_id === null;
      const id = getProjectGroupingKey(e.project_id);
      const entryBreak = rangeBreakSummary.byEntryId.get(e.id);
      const existing = map.get(id) ?? {
        id,
        name: isAdhoc ? ADHOC_PROJECT_LABEL : getEntryProjectLabel(e),
        color: isAdhoc ? '#64748b' : e.project?.color || '#4f46e5',
        isAdhoc,
        entriesCount: 0,
        seconds: 0,
        breakSeconds: 0,
        breakCount: 0,
      };
      existing.entriesCount += 1;
      existing.seconds += computeEffectiveSeconds(e, nowMs);
      existing.breakSeconds += entryBreak?.totalSeconds ?? 0;
      existing.breakCount += entryBreak?.breakCount ?? 0;
      map.set(id, existing);
    }
    return Array.from(map.values()).sort((a, b) => b.seconds - a.seconds);
  }, [entries, nowMs, rangeBreakSummary]);

  const assignedProjectsActiveCount = useMemo(
    () => projectSummary.filter((p) => !p.isAdhoc && p.id !== ADHOC_PROJECT_KEY).length,
    [projectSummary],
  );
  const hasAdhocEntries = useMemo(
    () => projectSummary.some((p) => p.isAdhoc || p.id === ADHOC_PROJECT_KEY),
    [projectSummary],
  );

  // Chart data across selected range (split across company-timezone calendar days matching PG17)
  const rangeDailyTotals = useMemo(() => {
    const days = getISTDaysInRange(dateRange.start, dateRange.end);
    return aggregateEntriesByCalendarDay(chartEntries, days, nowMs, companyTz);
  }, [chartEntries, companyTz, dateRange.end, dateRange.start, nowMs]);

  const chartData = useMemo(() => {
    const days = getISTDaysInRange(dateRange.start, dateRange.end);
    return days.map((day) => {
      const stat = rangeDailyTotals.get(day) ?? { workSeconds: 0, breakSeconds: 0 };
      return {
        date: day,
        label:
          days.length <= 7
            ? formatISTDate(day, { weekday: 'short', day: '2-digit' })
            : day.slice(8, 10),
        hours: Number(formatHoursDecimal(stat.workSeconds)),
        breakHours: Number(formatHoursDecimal(stat.breakSeconds)),
      };
    });
  }, [dateRange.end, dateRange.start, rangeDailyTotals]);

  const shiftPeriod = (direction: -1 | 1) => {
    if (viewMode === 'daily') {
      setAnchorDate((prev) => addDaysToDateString(prev, direction));
    } else if (viewMode === 'weekly') {
      setAnchorDate((prev) => addDaysToDateString(prev, direction * 7));
    } else if (viewMode === 'monthly') {
      const [y, m] = anchorDate.split('-').map(Number);
      const nextDate = new Date(Date.UTC(y, m - 1 + direction, 1));
      const ny = nextDate.getUTCFullYear();
      const nm = String(nextDate.getUTCMonth() + 1).padStart(2, '0');
      setAnchorDate(`${ny}-${nm}-01`);
    }
  };

  const visibleRoster = useMemo(() => {
    const raw = workdaysReport?.daily_roster ?? [];
    if (!isSupervisor) {
      return raw.filter((row) => row.user_id === user?.id);
    }
    if (employeeFilter !== ALL_VALUE) {
      return raw.filter((row) => row.user_id === employeeFilter);
    }
    return raw;
  }, [employeeFilter, isSupervisor, user?.id, workdaysReport?.daily_roster]);

  const visibleTaskSummaries = useMemo(() => {
    if (projectFilter === ALL_VALUE || projectFilter === ADHOC_PROJECT_KEY) {
      return projectFilter === ADHOC_PROJECT_KEY ? [] : taskSummaries;
    }
    return taskSummaries.filter((t) => t.project_id === projectFilter);
  }, [projectFilter, taskSummaries]);

  const exportAccountability: ExportAccountabilityContext = useMemo(
    () => ({
      roster: visibleRoster,
      tasks: visibleTaskSummaries,
    }),
    [visibleRoster, visibleTaskSummaries],
  );

  const todayIST = getCompanyDateString(nowMs, companyTz);

  const handleMarkMissedEod = async (row: WorkdayRosterEntry) => {
    const reason = window.prompt(
      `Reason for marking ${row.full_name}'s ${row.work_date} workday as Missed EOD:`,
      'Did not submit EOD summary before cutoff',
    );
    if (reason === null) return;
    const key = `${row.user_id}:${row.work_date}`;
    setMarkingMissedKey(key);
    try {
      await markWorkdayMissedEod({
        company_id: activeCompanyId,
        target_user_id: row.user_id,
        work_date: row.work_date,
        reason: reason.trim(),
      });
      toast({ title: 'Marked as Missed EOD', variant: 'success' });
      await loadReports();
    } catch (err) {
      toast({
        title: 'Could not mark Missed EOD',
        description: err instanceof Error ? err.message : 'Unexpected error',
        variant: 'error',
      });
    } finally {
      setMarkingMissedKey(null);
    }
  };

  const filePrefix = `tymvex-timesheet-${dateRange.start}-to-${dateRange.end}`;

  return (
    <div className="space-y-6">
      <div className="flex flex-col gap-3 sm:flex-row sm:items-center sm:justify-between">
        <div>
          <h1 className="text-xl font-semibold tracking-tight">Timesheet &amp; Reports</h1>
          <p className="text-sm text-muted-foreground">
            Daily, weekly, and monthly working-hour breakdowns, workday accountability, and CSV/Excel exports.
          </p>
        </div>

        <div className="flex flex-wrap items-center gap-2">
          <Button
            variant="outline"
            size="sm"
            disabled={entries.length === 0 && visibleRoster.length === 0}
            onClick={() => exportEntriesToCSV(entries, filePrefix, nowMs, exportAccountability)}
          >
            <Download className="h-4 w-4" />
            Export CSV
          </Button>
          <Button
            size="sm"
            disabled={entries.length === 0 && visibleRoster.length === 0}
            onClick={() => exportEntriesToExcel(entries, filePrefix, nowMs, exportAccountability)}
          >
            <FileSpreadsheet className="h-4 w-4" />
            Export Excel
          </Button>
        </div>
      </div>

      {/* Filters Bar */}
      <Card>
        <CardContent className="pt-5 space-y-4">
          <div className="flex flex-col gap-3 lg:flex-row lg:items-center lg:justify-between">
            <Tabs value={viewMode} onValueChange={(v) => setViewMode(v as ViewMode)}>
              <TabsList>
                <TabsTrigger value="daily">Daily</TabsTrigger>
                <TabsTrigger value="weekly">Weekly</TabsTrigger>
                <TabsTrigger value="monthly">Monthly</TabsTrigger>
                <TabsTrigger value="custom">Custom Range</TabsTrigger>
              </TabsList>
            </Tabs>

            {viewMode !== 'custom' ? (
              <div className="flex items-center gap-2">
                <Button variant="outline" size="icon-sm" onClick={() => shiftPeriod(-1)}>
                  <ChevronLeft className="h-4 w-4" />
                </Button>
                <span className="min-w-[180px] text-center text-xs font-medium">
                  {viewMode === 'daily'
                    ? formatISTDate(dateRange.start)
                    : `${formatISTDate(dateRange.start, { day: '2-digit', month: 'short' })} – ${formatISTDate(dateRange.end)}`}
                </span>
                <Button variant="outline" size="icon-sm" onClick={() => shiftPeriod(1)}>
                  <ChevronRight className="h-4 w-4" />
                </Button>
                <Button
                  variant="ghost"
                  size="sm"
                  onClick={() => setAnchorDate(getISTDateString())}
                >
                  Today
                </Button>
              </div>
            ) : (
              <div className="flex flex-wrap items-center gap-2">
                <div className="flex items-center gap-1.5">
                  <Label htmlFor="repStart" className="text-xs">
                    From
                  </Label>
                  <Input
                    id="repStart"
                    type="date"
                    className="h-8 w-36 text-xs"
                    value={customStart}
                    onChange={(e) => setCustomStart(e.target.value)}
                  />
                </div>
                <div className="flex items-center gap-1.5">
                  <Label htmlFor="repEnd" className="text-xs">
                    To
                  </Label>
                  <Input
                    id="repEnd"
                    type="date"
                    className="h-8 w-36 text-xs"
                    value={customEnd}
                    onChange={(e) => setCustomEnd(e.target.value)}
                  />
                </div>
              </div>
            )}
          </div>

          <div className="grid gap-3 sm:grid-cols-2 lg:grid-cols-4">
            <div className="space-y-1">
              <Label className="text-xs">Filter by Project</Label>
              <Select value={projectFilter} onValueChange={setProjectFilter}>
                <SelectTrigger className="h-8 text-xs">
                  <SelectValue placeholder="All projects" />
                </SelectTrigger>
                <SelectContent>
                  <SelectItem value={ALL_VALUE}>All Projects</SelectItem>
                  {projects.map((p) => (
                    <SelectItem key={p.id} value={p.id}>
                      {p.name}
                    </SelectItem>
                  ))}
                </SelectContent>
              </Select>
            </div>

            {isAdmin && (
              <div className="space-y-1">
                <Label className="text-xs">Filter by Employee</Label>
                <Select value={employeeFilter} onValueChange={setEmployeeFilter}>
                  <SelectTrigger className="h-8 text-xs">
                    <SelectValue placeholder="All team members" />
                  </SelectTrigger>
                  <SelectContent>
                    <SelectItem value={ALL_VALUE}>All Team Members</SelectItem>
                    {teamProfiles.map((m) => (
                      <SelectItem key={m.id} value={m.id}>
                        {m.full_name || m.email}
                      </SelectItem>
                    ))}
                  </SelectContent>
                </Select>
              </div>
            )}
          </div>
        </CardContent>
      </Card>

      {/* Summary Cards */}
      <div className="grid gap-4 sm:grid-cols-2 lg:grid-cols-5">
        <Card>
          <CardHeader className="pb-2">
            <CardDescription className="text-xs">Net Working Hours</CardDescription>
          </CardHeader>
          <CardContent>
            <p className="text-2xl font-semibold tabular-nums">
              {formatDurationHuman(totalRangeSeconds)}
            </p>
            <p className="mt-1 font-mono text-xs text-muted-foreground">
              {formatHoursDecimal(totalRangeSeconds)} hrs (breaks excluded)
            </p>
          </CardContent>
        </Card>

        <Card>
          <CardHeader className="pb-2">
            <CardDescription className="text-xs flex items-center gap-1.5">
              <Coffee className="h-3.5 w-3.5 text-amber-600" />
              Total Break Hours
            </CardDescription>
          </CardHeader>
          <CardContent>
            <p className="text-2xl font-semibold tabular-nums">
              {formatDurationHuman(rangeBreakSummary.totalSeconds)}
            </p>
            <p className="mt-1 font-mono text-xs text-muted-foreground">
              {formatHoursDecimal(rangeBreakSummary.totalSeconds)} hrs ·{' '}
              {rangeBreakSummary.breakCount} break{rangeBreakSummary.breakCount === 1 ? '' : 's'}
              {rangeBreakSummary.hasActiveBreak ? ' (active)' : ''}
            </p>
          </CardContent>
        </Card>

        <Card>
          <CardHeader className="pb-2">
            <CardDescription className="text-xs">
              Monthly Net Work ({formatISTDate(anchorDate, { month: 'short', year: 'numeric' })})
            </CardDescription>
          </CardHeader>
          <CardContent>
            <p className="text-2xl font-semibold tabular-nums">
              {formatDurationHuman(monthlyTotalSeconds)}
            </p>
            <p className="mt-1 font-mono text-xs text-muted-foreground">
              {formatHoursDecimal(monthlyTotalSeconds)} hrs · Break:{' '}
              {formatDurationHuman(monthlyBreakSummary.totalSeconds)}
            </p>
          </CardContent>
        </Card>

        <Card>
          <CardHeader className="pb-2">
            <CardDescription className="text-xs">Time Entries</CardDescription>
          </CardHeader>
          <CardContent>
            <p className="text-2xl font-semibold tabular-nums">{entries.length}</p>
            <p className="mt-1 text-xs text-muted-foreground">Recorded sessions in range</p>
          </CardContent>
        </Card>

        <Card>
          <CardHeader className="pb-2">
            <CardDescription className="text-xs">Projects Active</CardDescription>
          </CardHeader>
          <CardContent>
            <p className="text-2xl font-semibold tabular-nums">{assignedProjectsActiveCount}</p>
            <p className="mt-1 text-xs text-muted-foreground">
              {hasAdhocEntries ? 'Includes ad-hoc entries' : 'With logged hours in range'}
            </p>
          </CardContent>
        </Card>
      </div>

      {/* Net Working & Break Hours Chart */}
      <Card>
        <CardHeader>
          <CardTitle className="text-sm font-semibold">
            Net Working &amp; Break Hours Chart
          </CardTitle>
          <CardDescription className="text-xs">
            Daily net working hours (breaks excluded) and break hours from{' '}
            {formatISTDate(dateRange.start)} to {formatISTDate(dateRange.end)} ({companyTz},
            allocated by calendar day)
          </CardDescription>
        </CardHeader>
        <CardContent>
          <div className="h-64 w-full">
            {loading ? (
              <div className="flex h-full items-center justify-center text-xs text-muted-foreground">
                <Loader2 className="mr-2 h-4 w-4 animate-spin" /> Loading chart...
              </div>
            ) : (
              <ResponsiveContainer width="100%" height="100%">
                <BarChart data={chartData} margin={{ top: 8, right: 12, left: -18, bottom: 0 }}>
                  <CartesianGrid strokeDasharray="3 3" vertical={false} stroke="var(--border)" />
                  <XAxis
                    dataKey="label"
                    tick={{ fontSize: 11, fill: 'var(--muted-foreground)' }}
                    axisLine={false}
                    tickLine={false}
                  />
                  <YAxis
                    tick={{ fontSize: 12, fill: 'var(--muted-foreground)' }}
                    axisLine={false}
                    tickLine={false}
                    unit="h"
                  />
                  <Tooltip
                    contentStyle={{
                      backgroundColor: 'var(--card)',
                      borderColor: 'var(--border)',
                      borderRadius: '8px',
                      fontSize: '12px',
                    }}
                    formatter={(val: unknown, name: unknown) => [
                      `${val} hrs`,
                      name === 'breakHours' ? 'Break Hours' : 'Net Work',
                    ]}
                  />
                  <Legend wrapperStyle={{ fontSize: '12px' }} />
                  <Bar
                    dataKey="hours"
                    name="Net Work"
                    fill="var(--primary)"
                    radius={[4, 4, 0, 0]}
                    maxBarSize={32}
                  />
                  <Bar
                    dataKey="breakHours"
                    name="Break Hours"
                    fill="#f59e0b"
                    radius={[4, 4, 0, 0]}
                    maxBarSize={32}
                  />
                </BarChart>
              </ResponsiveContainer>
            )}
          </div>
        </CardContent>
      </Card>

      {/* Break Category Breakdown */}
      <Card>
        <CardHeader>
          <CardTitle className="text-sm font-semibold">Break Breakdown by Category</CardTitle>
          <CardDescription className="text-xs">
            Category-wise break duration and count for the selected period
          </CardDescription>
        </CardHeader>
        <CardContent className="p-0">
          {rangeBreakSummary.totalSeconds === 0 && rangeBreakSummary.breakCount === 0 ? (
            <p className="py-6 text-center text-xs text-muted-foreground">
              No breaks recorded for the selected filters.
            </p>
          ) : (
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Category</TableHead>
                  <TableHead className="text-right">Breaks</TableHead>
                  <TableHead className="text-right">Duration</TableHead>
                  <TableHead className="text-right">Share</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {rangeBreakSummary.byCategory.map((cat) => {
                  const pct =
                    rangeBreakSummary.totalSeconds > 0
                      ? Math.round((cat.seconds / rangeBreakSummary.totalSeconds) * 100)
                      : 0;
                  return (
                    <TableRow key={cat.category} className={cat.count === 0 ? 'opacity-60' : ''}>
                      <TableCell className="text-xs font-medium">
                        {cat.label}
                        {cat.hasActive && (
                          <Badge variant="secondary" className="ml-2 text-[10px]">
                            Active
                          </Badge>
                        )}
                      </TableCell>
                      <TableCell className="text-right text-xs">{cat.count}</TableCell>
                      <TableCell className="text-right font-mono text-xs font-semibold tabular-nums">
                        {cat.seconds > 0 || cat.count > 0
                          ? `${formatDurationHuman(cat.seconds)} (${formatHoursDecimal(cat.seconds)}h)`
                          : '—'}
                      </TableCell>
                      <TableCell className="text-right text-xs text-muted-foreground">
                        {cat.seconds > 0 ? `${pct}%` : '—'}
                      </TableCell>
                    </TableRow>
                  );
                })}
                {rangeBreakSummary.unattributedSeconds > 0 && (
                  <TableRow>
                    <TableCell className="text-xs font-medium text-muted-foreground">
                      Recorded (No Category Details)
                    </TableCell>
                    <TableCell className="text-right text-xs text-muted-foreground">—</TableCell>
                    <TableCell className="text-right font-mono text-xs font-semibold tabular-nums">
                      {formatDurationHuman(rangeBreakSummary.unattributedSeconds)} (
                      {formatHoursDecimal(rangeBreakSummary.unattributedSeconds)}h)
                    </TableCell>
                    <TableCell className="text-right text-xs text-muted-foreground">
                      {rangeBreakSummary.totalSeconds > 0
                        ? `${Math.round((rangeBreakSummary.unattributedSeconds / rangeBreakSummary.totalSeconds) * 100)}%`
                        : '—'}
                    </TableCell>
                  </TableRow>
                )}
                <TableRow className="bg-muted/30 font-semibold">
                  <TableCell className="text-xs">Total Breaks</TableCell>
                  <TableCell className="text-right text-xs">{rangeBreakSummary.breakCount}</TableCell>
                  <TableCell className="text-right font-mono text-xs tabular-nums">
                    {formatDurationHuman(rangeBreakSummary.totalSeconds)} (
                    {formatHoursDecimal(rangeBreakSummary.totalSeconds)}h)
                  </TableCell>
                  <TableCell className="text-right text-xs">
                    {rangeBreakSummary.totalSeconds > 0 ? '100%' : '—'}
                  </TableCell>
                </TableRow>
              </TableBody>
            </Table>
          )}
        </CardContent>
      </Card>

      {/* Employee-wise (Admin only) & Project-wise Breakdown */}
      <div className={isAdmin ? 'grid gap-4 lg:grid-cols-2' : 'grid gap-4'}>
        {isAdmin && (
          <Card>
            <CardHeader>
              <CardTitle className="text-sm font-semibold">
                Employee-wise Net Work &amp; Breaks
              </CardTitle>
            </CardHeader>
            <CardContent className="p-0">
              {employeeSummary.length === 0 ? (
                <p className="py-8 text-center text-xs text-muted-foreground">
                  No hours recorded for this filter.
                </p>
              ) : (
                <Table>
                  <TableHeader>
                    <TableRow>
                      <TableHead>Employee</TableHead>
                      <TableHead className="text-right">Entries</TableHead>
                      <TableHead className="text-right">Net Work</TableHead>
                      <TableHead className="text-right">Breaks</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {employeeSummary.map((emp) => (
                      <TableRow key={emp.id}>
                        <TableCell>
                          <p className="font-medium leading-none">{emp.name}</p>
                          {emp.email && (
                            <p className="mt-1 text-xs text-muted-foreground">{emp.email}</p>
                          )}
                        </TableCell>
                        <TableCell className="text-right text-xs">{emp.entriesCount}</TableCell>
                        <TableCell className="text-right font-mono text-xs font-semibold tabular-nums">
                          {formatDurationHuman(emp.seconds)} ({formatHoursDecimal(emp.seconds)}h)
                        </TableCell>
                        <TableCell className="text-right font-mono text-xs text-muted-foreground tabular-nums">
                          {emp.breakSeconds > 0 || emp.breakCount > 0
                            ? `${formatDurationHuman(emp.breakSeconds)}${emp.breakCount > 0 ? ` (${emp.breakCount})` : ''}`
                            : '—'}
                        </TableCell>
                      </TableRow>
                    ))}
                  </TableBody>
                </Table>
              )}
            </CardContent>
          </Card>
        )}

        <Card>
          <CardHeader>
            <CardTitle className="text-sm font-semibold">
              Project-wise Net Work &amp; Breaks
            </CardTitle>
          </CardHeader>
          <CardContent className="p-0">
            {projectSummary.length === 0 ? (
              <p className="py-8 text-center text-xs text-muted-foreground">
                No project hours recorded for this filter.
              </p>
            ) : (
              <Table>
                <TableHeader>
                  <TableRow>
                    <TableHead>Project</TableHead>
                    <TableHead className="text-right">Entries</TableHead>
                    <TableHead className="text-right">Net Work</TableHead>
                    <TableHead className="text-right">Breaks</TableHead>
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {projectSummary.map((proj) => (
                    <TableRow key={proj.id}>
                      <TableCell>
                        <div className="flex items-center gap-2 font-medium">
                          <span
                            className="h-2.5 w-2.5 rounded-full"
                            style={{ backgroundColor: proj.color }}
                          />
                          {proj.name}
                        </div>
                      </TableCell>
                      <TableCell className="text-right text-xs">{proj.entriesCount}</TableCell>
                      <TableCell className="text-right font-mono text-xs font-semibold tabular-nums">
                        {formatDurationHuman(proj.seconds)} ({formatHoursDecimal(proj.seconds)}h)
                      </TableCell>
                      <TableCell className="text-right font-mono text-xs text-muted-foreground tabular-nums">
                        {proj.breakSeconds > 0 || proj.breakCount > 0
                          ? `${formatDurationHuman(proj.breakSeconds)}${proj.breakCount > 0 ? ` (${proj.breakCount})` : ''}`
                          : '—'}
                      </TableCell>
                    </TableRow>
                  ))}
                </TableBody>
              </Table>
            )}
          </CardContent>
        </Card>
      </div>

      {/* Workday Accountability Roster */}
      {workdaysReport && (workdaysReport.workday_workflow_enabled || visibleRoster.length > 0) && (
        <Card>
          <CardHeader>
            <div className="flex items-center justify-between gap-2">
              <div>
                <CardTitle className="text-sm font-semibold">Workday Accountability Roster</CardTitle>
                <CardDescription className="text-xs">
                  Daily start/end compliance, calendar-day net work, breaks, and EOD summary audit ({formatISTDate(dateRange.start)} – {formatISTDate(dateRange.end)})
                </CardDescription>
              </div>
              <Badge variant={workdaysReport.workday_workflow_enabled ? 'success' : 'secondary'}>
                {workdaysReport.workday_workflow_enabled ? 'Workflow Enforced' : 'Workflow Optional'}
              </Badge>
            </div>
          </CardHeader>
          <CardContent className="p-0">
            {visibleRoster.length === 0 ? (
              <p className="py-6 text-center text-xs text-muted-foreground">
                No workday records for the selected range.
              </p>
            ) : (
              <Table>
                <TableHeader>
                  <TableRow>
                    <TableHead>Date</TableHead>
                    <TableHead>Employee</TableHead>
                    <TableHead>Status</TableHead>
                    <TableHead className="text-right">Net Work</TableHead>
                    <TableHead className="text-right">Break</TableHead>
                    <TableHead>Daily Summary / Recovery Notes</TableHead>
                    {isSupervisor && workdaysReport.workday_workflow_enabled && (
                      <TableHead className="text-right">Action</TableHead>
                    )}
                  </TableRow>
                </TableHeader>
                <TableBody>
                  {visibleRoster.slice(0, 50).map((row) => {
                    const canMarkMissed =
                      (activeRole === 'owner' || activeRole === 'admin' || activeRole === 'manager') &&
                      workdaysReport.workday_workflow_enabled &&
                      row.work_date < todayIST &&
                      (row.status === 'not_started' || row.status === 'active');
                    const rowKey = `${row.user_id}:${row.work_date}`;
                    return (
                      <TableRow key={rowKey}>
                        <TableCell className="whitespace-nowrap text-xs">
                          {formatISTDate(row.work_date)}
                        </TableCell>
                        <TableCell className="text-xs font-medium">
                          <div>{row.full_name}</div>
                          <div className="text-[11px] capitalize text-muted-foreground">
                            {row.role.replace('_', ' ')}
                          </div>
                        </TableCell>
                        <TableCell>
                          <Badge
                            variant={
                              row.status === 'submitted'
                                ? 'success'
                                : row.status === 'active'
                                  ? 'default'
                                  : row.status === 'missed_eod'
                                    ? 'destructive'
                                    : 'secondary'
                            }
                            className="capitalize"
                          >
                            {row.late_submitted_at ? 'late submitted' : row.status.replace('_', ' ')}
                          </Badge>
                        </TableCell>
                        <TableCell className="text-right font-mono text-xs tabular-nums">
                          {formatDurationHuman(row.total_work_seconds)}
                        </TableCell>
                        <TableCell className="text-right font-mono text-xs text-muted-foreground tabular-nums">
                          {row.total_break_seconds > 0
                            ? formatDurationHuman(row.total_break_seconds)
                            : '—'}
                        </TableCell>
                        <TableCell className="max-w-[300px] text-xs text-muted-foreground">
                          <div className="truncate">{row.eod_summary || '—'}</div>
                          {row.missed_reason && (
                            <div className="truncate text-[11px] text-destructive">
                              Missed: {row.missed_reason}
                            </div>
                          )}
                          {row.late_submitted_at && (
                            <div className="truncate text-[11px] text-amber-700 dark:text-amber-400">
                              Recovered late at {formatISTTime(row.late_submitted_at)}
                            </div>
                          )}
                        </TableCell>
                        {isSupervisor && workdaysReport.workday_workflow_enabled && (
                          <TableCell className="text-right">
                            {canMarkMissed ? (
                              <Button
                                size="sm"
                                variant="outline"
                                disabled={markingMissedKey === rowKey}
                                onClick={() => void handleMarkMissedEod(row)}
                              >
                                {markingMissedKey === rowKey && (
                                  <Loader2 className="mr-1 h-3 w-3 animate-spin" />
                                )}
                                Mark Missed EOD
                              </Button>
                            ) : (
                              <span className="text-xs text-muted-foreground">—</span>
                            )}
                          </TableCell>
                        )}
                      </TableRow>
                    );
                  })}
                </TableBody>
              </Table>
            )}
          </CardContent>
        </Card>
      )}

      {/* Task Progress & Accountability */}
      {visibleTaskSummaries.length > 0 && (
        <Card>
          <CardHeader>
            <CardTitle className="text-sm font-semibold">Task Progress &amp; Ownership</CardTitle>
            <CardDescription className="text-xs">
              Task status, primary accountability owner, collaborators, and server-aggregated hours
            </CardDescription>
          </CardHeader>
          <CardContent className="p-0">
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Project / Task</TableHead>
                  <TableHead>Primary Owner</TableHead>
                  <TableHead>Collaborators</TableHead>
                  <TableHead>Status</TableHead>
                  <TableHead>Priority</TableHead>
                  <TableHead className="text-right">Logged</TableHead>
                </TableRow>
              </TableHeader>
              <TableBody>
                {visibleTaskSummaries.slice(0, 30).map((t) => (
                  <TableRow key={t.task_id}>
                    <TableCell className="text-xs">
                      <div className="font-medium">{t.title}</div>
                      <div className="text-[11px] text-muted-foreground">{t.project_name}</div>
                    </TableCell>
                    <TableCell className="text-xs">{t.primary_assignee_name || '—'}</TableCell>
                    <TableCell className="text-xs text-muted-foreground">
                      {t.collaborator_names.length > 0 ? t.collaborator_names.join(', ') : '—'}
                    </TableCell>
                    <TableCell>
                      <Badge variant="outline" className="capitalize">
                        {t.status.replace('_', ' ')}
                      </Badge>
                    </TableCell>
                    <TableCell>
                      <Badge
                        variant={
                          t.priority === 'urgent'
                            ? 'destructive'
                            : t.priority === 'high'
                              ? 'warning'
                              : 'secondary'
                        }
                        className="capitalize"
                      >
                        {t.priority}
                      </Badge>
                    </TableCell>
                    <TableCell className="text-right font-mono text-xs tabular-nums">
                      {formatDurationHuman(t.logged_seconds)}
                    </TableCell>
                  </TableRow>
                ))}
              </TableBody>
            </Table>
          </CardContent>
        </Card>
      )}

      {/* Daily Time Records Table */}
      <Card>
        <CardHeader>
          <CardTitle className="text-sm font-semibold">Daily Time Records</CardTitle>
          <CardDescription className="text-xs">
            Complete audit table of net working hours (breaks excluded) and recorded breaks matching
            the selected filters
          </CardDescription>
        </CardHeader>
        <CardContent className="p-0">
          {loading ? (
            <div className="flex items-center justify-center py-10 text-xs text-muted-foreground">
              <Loader2 className="mr-2 h-4 w-4 animate-spin" /> Loading records...
            </div>
          ) : entries.length === 0 ? (
            <div className="py-10 text-center text-sm text-muted-foreground">
              No daily time records match your current filter.
            </div>
          ) : (
            <Table>
              <TableHeader>
                <TableRow>
                  <TableHead>Date (IST)</TableHead>
                  {isAdmin && <TableHead>Employee</TableHead>}
                  <TableHead>Project / Task</TableHead>
                  <TableHead>Description</TableHead>
                  <TableHead>Time (IST)</TableHead>
                  <TableHead>Type</TableHead>
                  <TableHead className="text-right">Break</TableHead>
                  <TableHead className="text-right">Net Work</TableHead>
                  {isAdmin && <TableHead className="text-right">Actions</TableHead>}
                </TableRow>
              </TableHeader>
              <TableBody>
                {entries.map((entry) => {
                  const entryBreak = rangeBreakSummary.byEntryId.get(entry.id);
                  const hasEntryBreaks =
                    Boolean(entryBreak) &&
                    (entryBreak!.totalSeconds > 0 || entryBreak!.breakCount > 0);
                  const categorySummaryText = entryBreak
                    ? formatBreakCategoriesSummary(
                        entryBreak.categories,
                        entryBreak.unattributedSeconds,
                      )
                    : '';
                  const breakIntervalsTitle =
                    entryBreak && entryBreak.sessions.length > 0
                      ? entryBreak.sessions
                          .map((b) => {
                            const label = formatBreakCategoryLabel(b.category);
                            const span = `${formatISTTime(b.started_at)} – ${formatISTTime(b.ended_at)}`;
                            return `${label}: ${span}`;
                          })
                          .join('\n')
                      : undefined;

                  return (
                    <TableRow key={entry.id}>
                      <TableCell className="whitespace-nowrap text-xs">
                        {formatISTDate(entry.work_date)}
                      </TableCell>
                      {isAdmin && (
                        <TableCell className="whitespace-nowrap text-xs font-medium">
                          {entry.profile?.full_name || entry.profile?.email || 'Member'}
                        </TableCell>
                      )}
                      <TableCell>
                        <div className="flex items-center gap-2">
                          <span
                            className="h-2.5 w-2.5 shrink-0 rounded-full"
                            style={{
                              backgroundColor:
                                entry.project_id === null
                                  ? '#64748b'
                                  : entry.project?.color || '#4f46e5',
                            }}
                          />
                          <div className="min-w-0">
                            <p className="text-xs font-medium truncate">
                              {getEntryProjectLabel(entry)}
                            </p>
                            {entry.task && (
                              <p className="text-[11px] text-muted-foreground truncate">
                                {entry.task.title}
                              </p>
                            )}
                          </div>
                        </div>
                      </TableCell>
                      <TableCell className="max-w-[240px] truncate text-xs text-muted-foreground">
                        {entry.description || '—'}
                      </TableCell>
                      <TableCell className="whitespace-nowrap text-xs text-muted-foreground">
                        {formatISTTime(entry.started_at)} – {formatISTTime(entry.ended_at)}
                      </TableCell>
                      <TableCell>
                        <Badge variant="outline" className="capitalize text-[11px]">
                          {entry.entry_type}
                        </Badge>
                      </TableCell>
                      <TableCell className="text-right text-xs tabular-nums" title={breakIntervalsTitle}>
                        {hasEntryBreaks && entryBreak ? (
                          <div className="space-y-0.5">
                            <p className="font-mono font-medium">
                              {formatDurationHuman(entryBreak.totalSeconds)}
                              {entryBreak.hasActiveBreak ? ' (active)' : ''}
                            </p>
                            {categorySummaryText && (
                              <p className="max-w-[180px] truncate text-[11px] text-muted-foreground ml-auto">
                                {categorySummaryText}
                              </p>
                            )}
                          </div>
                        ) : (
                          <span className="text-muted-foreground">—</span>
                        )}
                      </TableCell>
                      <TableCell className="text-right font-mono text-xs font-semibold tabular-nums">
                        {formatDurationHMS(computeEffectiveSeconds(entry, nowMs))}
                      </TableCell>
                    {isAdmin && (
                      <TableCell className="text-right whitespace-nowrap">
                        {entry.status === 'completed' ? (
                          <div className="inline-flex items-center gap-1">
                            <Button
                              variant="ghost"
                              size="icon-sm"
                              onClick={() => setEditingEntry(entry)}
                              title="Edit time entry"
                            >
                              <Edit2 className="h-3.5 w-3.5" />
                            </Button>
                            <Button
                              variant="ghost"
                              size="icon-sm"
                              onClick={() => void handleDeleteEntry(entry.id)}
                              title="Delete time entry"
                              className="text-destructive hover:text-destructive"
                            >
                              <Trash2 className="h-3.5 w-3.5" />
                            </Button>
                          </div>
                        ) : (
                          <Badge variant="secondary" className="text-[10px] capitalize">
                            {entry.status}
                          </Badge>
                        )}
                      </TableCell>
                    )}
                  </TableRow>
                  );
                })}
              </TableBody>
            </Table>
          )}
        </CardContent>
      </Card>

      {isAdmin && (
        <TimeEntryFormDialog
          open={Boolean(editingEntry)}
          onOpenChange={(open) => !open && setEditingEntry(null)}
          projects={projects}
          tasks={tasks}
          targetUserId={editingEntry?.user_id || user?.id || ''}
          targetUserLabel={
            editingEntry?.profile?.full_name || editingEntry?.profile?.email || undefined
          }
          editingEntry={editingEntry}
          canEditCompletedTimestamps={isAdmin}
          onSaved={loadReports}
        />
      )}
    </div>
  );
}
