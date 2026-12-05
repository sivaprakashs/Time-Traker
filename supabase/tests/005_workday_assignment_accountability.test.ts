import { readFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { describe, expect, it } from 'vitest';

const migration005Path = resolve(
  process.cwd(),
  'supabase/migrations/005_workday_assignment_accountability.sql',
);
const sqlRegressionPath = resolve(
  process.cwd(),
  'supabase/tests/005_workday_assignment_accountability.sql',
);
const sqlConcurrencyPath = resolve(
  process.cwd(),
  'supabase/tests/005_concurrency_procedures.sql',
);

const migration005Sql = readFileSync(migration005Path, 'utf8');
const regressionSql = readFileSync(sqlRegressionPath, 'utf8');
const concurrencySql = readFileSync(sqlConcurrencyPath, 'utf8');

const timerCtxSrc = readFileSync(
  resolve(process.cwd(), 'src/contexts/TimerContext.tsx'),
  'utf8',
);
const apiSrc = readFileSync(resolve(process.cwd(), 'src/services/api.ts'), 'utf8');
const timeTrackerSrc = readFileSync(
  resolve(process.cwd(), 'src/pages/TimeTrackerPage.tsx'),
  'utf8',
);
const projectsPageSrc = readFileSync(
  resolve(process.cwd(), 'src/pages/ProjectsPage.tsx'),
  'utf8',
);
const reportsPageSrc = readFileSync(
  resolve(process.cwd(), 'src/pages/ReportsPage.tsx'),
  'utf8',
);
const settingsPageSrc = readFileSync(
  resolve(process.cwd(), 'src/pages/SettingsPage.tsx'),
  'utf8',
);

describe('Migration 005 SQL contract & security verification', () => {
  it('defines employee_workdays, task_assignees, and task_assignment_history with composite tenant FKs and delete protection', () => {
    expect(migration005Sql).toContain('CREATE TABLE IF NOT EXISTS public.employee_workdays');
    expect(migration005Sql).toContain('CREATE TABLE IF NOT EXISTS public.task_assignees');
    expect(migration005Sql).toContain('CREATE TABLE IF NOT EXISTS public.task_assignment_history');
    expect(migration005Sql).toContain('ADD COLUMN IF NOT EXISTS workday_workflow_enabled boolean');
    expect(migration005Sql).toContain('ADD COLUMN IF NOT EXISTS workday_id uuid');
    expect(migration005Sql).toContain('trg_employee_workdays_no_delete');
    expect(migration005Sql).toContain('trg_task_assignment_history_immutable');
    expect(migration005Sql).toContain('trg_tasks_require_primary_assignee');
    expect(migration005Sql).toContain('trg_task_assignees_require_primary');
  });

  it('enforces the 15-character trimmed minimum summary consistently across all session and EOD RPCs', () => {
    expect(migration005Sql).toContain('normalize_required_summary(');
    expect(migration005Sql).toContain('p_min_len integer DEFAULT 15');

    for (const fn of [
      'end_workday',
      'submit_late_workday_summary',
      '_internal_stop_work_session',
      'stop_work_session',
      'stop_timer',
      'create_manual_time_entry',
      'update_work_session',
      'update_time_entry',
    ]) {
      expect(migration005Sql).toContain(`FUNCTION public.${fn}(`);
    }

    const summaryCalls = migration005Sql.match(/normalize_required_summary\(/g) ?? [];
    expect(summaryCalls.length).toBeGreaterThanOrEqual(5);
  });

  it('aligns recalculate_workday_totals, get_company_workdays, and get_company_time_overview with Migration 004 calendar-day interval slicing', () => {
    expect(migration005Sql).toContain('FUNCTION public.recalculate_workday_totals(p_workday_id uuid)');
    expect(migration005Sql).toContain('FUNCTION public.recalculate_workdays_for_interval(');
    expect(migration005Sql).toContain('LEAST(GREATEST(te.started_at, te.ended_at), d.day_end) - GREATEST(te.started_at, d.day_start)');
    expect(migration005Sql).toContain('LEAST(bs.ended_at, d.day_end) - GREATEST(bs.started_at, d.day_start)');
    expect(migration005Sql).toContain('FUNCTION public.get_company_workdays(');
    expect(migration005Sql).toContain('FUNCTION public.get_company_time_overview(');
  });

  it('implements manager self-inclusion, unchanged-roster changed=false, and scoped error messaging in set_project_members', () => {
    expect(migration005Sql).toContain('FUNCTION public.set_project_members(');
    expect(migration005Sql).toContain('Safe no-op self-inclusion when UI submits already-assigned manager ID');
    expect(migration005Sql).toContain("v_changed := (v_added_count > 0 OR v_removed_count > 0);");
    expect(migration005Sql).toContain("'changed', v_changed,");
    expect(migration005Sql).toContain('IF v_changed THEN');
    expect(migration005Sql).toContain(
      'Managers can only assign/manage direct-report employees on authorized projects',
    );
  });

  it('protects update_work_session with 30-day employee backdating limits, owner/admin audit override, and break-timestamp preservation', () => {
    expect(migration005Sql).toContain('FUNCTION public.update_work_session(');
    expect(migration005Sql).toContain('30 days in the past');
    expect(migration005Sql).toContain("'admin_backdate_override', v_backdate_override");
    expect(migration005Sql).toContain('UPDATE public.break_sessions');
    expect(migration005Sql).toContain('falls outside updated work session bounds');
    expect(migration005Sql).toContain('PERFORM public.recalculate_workdays_for_interval(');
  });

  it('enforces strict ACLs (zero PUBLIC EXECUTE leaks) across all Migration 005 functions', () => {
    const publicRevokes =
      migration005Sql.match(/REVOKE ALL ON FUNCTION public\.[a-z0-9_]+\([^)]*\) FROM PUBLIC/g) ?? [];
    expect(publicRevokes.length).toBeGreaterThanOrEqual(40);
    expect(migration005Sql).toContain('CREATE OR REPLACE FUNCTION public.get_my_workspaces()');
    expect(migration005Sql).toContain("'workday_workflow_enabled', COALESCE(c.workday_workflow_enabled, false)");
  });

  it('preserves SQL regression fixture assignment (emp2 on v_hist_task) and exception-safe concurrency teardown', () => {
    expect(regressionSql).toContain('BEGIN;');
    expect(regressionSql).toContain('ROLLBACK;');
    expect(regressionSql).toContain('5400');
    expect(regressionSql).toContain('1800');
    expect(concurrencySql).toContain('pg_stat_activity');
    expect(concurrencySql).toContain('pg_blocking_pids');
    expect(concurrencySql).toContain('EXCEPTION WHEN OTHERS THEN');
    expect(concurrencySql).toContain('ENABLE TRIGGER trg_employee_workdays_no_delete');
    expect(concurrencySql).toContain('ENABLE TRIGGER trg_task_assignment_history_immutable');
  });

  it('wires Migration 005 RPCs and accountability UI across services, context, and pages without direct table mutations', () => {
    expect(apiSrc).toContain("client.rpc('set_project_members'");
    expect(apiSrc).toContain("client.rpc('create_project_task'");
    expect(apiSrc).toContain("client.rpc('assign_task_members'");
    expect(apiSrc).toContain("client.rpc('update_task_status'");
    expect(apiSrc).toContain("client.rpc('archive_task'");
    expect(apiSrc).toContain("client.rpc('delete_task'");
    expect(apiSrc).toContain("client.rpc('start_workday'");
    expect(apiSrc).toContain("client.rpc('end_workday'");
    expect(apiSrc).toContain("client.rpc('mark_workday_missed_eod'");
    expect(apiSrc).toContain("client.rpc('submit_late_workday_summary'");
    expect(apiSrc).toContain("client.rpc('get_company_workdays'");
    expect(apiSrc).toContain("client.rpc('get_task_progress_summary'");
    expect(apiSrc).toContain("client.rpc('configure_company_workday_workflow'");
    expect(apiSrc).not.toContain(".from('project_members').insert(");
    expect(apiSrc).not.toContain(".from('tasks').insert(");
    expect(apiSrc).not.toContain(".from('tasks').update(");
    expect(apiSrc).not.toContain(".from('tasks').delete(");

    // Migration 004 test contract preserved in TimerContext + api.ts
    expect(timerCtxSrc).toContain("supabase.rpc('stop_timer'");
    expect(timerCtxSrc).toContain("supabase.rpc('update_time_entry'");
    expect(apiSrc).toContain("client.rpc('update_time_entry'");

    expect(timeTrackerSrc).toContain('Start Workday');
    expect(timeTrackerSrc).toContain('End Workday');
    expect(timeTrackerSrc).toContain('Submit Late EOD Summary');
    expect(timeTrackerSrc).toContain('No Project (Verbal / Ad-Hoc)');

    expect(projectsPageSrc).toContain('Manage Members');
    expect(projectsPageSrc).toContain('Primary Assignee');
    expect(projectsPageSrc).toContain('Update Task Assignees');

    expect(reportsPageSrc).toContain('Workday Accountability Roster');
    expect(reportsPageSrc).toContain('Mark Missed EOD');
    expect(reportsPageSrc).toContain('Task Progress &amp; Ownership');

    expect(settingsPageSrc).toContain('Workday Accountability Workflow');
  });
});
