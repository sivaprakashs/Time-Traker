-- ============================================================================
-- Executable PostgreSQL 17 Regression Test Script for Migration 004
-- File: supabase/tests/004_adhoc_and_break_tracking.sql
--
-- SAFETY & ENVIRONMENT NOTICE:
--   * DO NOT run against live staging or production databases.
--   * Execute ONLY inside an isolated disposable PostgreSQL 17 database that
--     has Supabase schemas/roles (auth.users, auth.uid(), authenticated,
--     service_role, pgcrypto) and migrations 001..004 applied.
--   * Wrapped in BEGIN; ... ROLLBACK; so all synthetic fixtures, entries,
--     policies, breaks, and audit logs are completely rolled back at the end.
--
-- AUTHENTICATED-SESSION NOTE:
--   * This script simulates Supabase JWT sessions via:
--       SET LOCAL ROLE authenticated;
--       set_config('request.jwt.claim.sub', <uuid>, true);
--       set_config('request.jwt.claims', '{"sub":"<uuid>","role":"authenticated"}', true);
--     Note: pg_temp helper calls always run after RESET ROLE so strict pg_temp
--     permissions never interfere with authenticated-role calls.
--   * Scenarios still requiring a real Supabase HTTP/GoTrue session test:
--       1. PostgREST HTTP RPC overload & parameter coercion verification.
--       2. Real GoTrue login/logout separation with active timer/break.
--       3. Realtime subscription delivery on time_entries / break_sessions.
--       4. Multi-connection concurrent race testing (FOR UPDATE contention).
-- ============================================================================

BEGIN;

SELECT set_config('tymvex_test.assertions_passed', '0', true);

CREATE OR REPLACE FUNCTION pg_temp.assert_true(p_cond boolean, p_label text)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
  v_count integer;
BEGIN
  IF p_cond IS DISTINCT FROM true THEN
    RAISE EXCEPTION 'ASSERTION FAILED [%]: condition was %', p_label, p_cond;
  END IF;
  v_count := COALESCE(NULLIF(current_setting('tymvex_test.assertions_passed', true), ''), '0')::integer + 1;
  PERFORM set_config('tymvex_test.assertions_passed', v_count::text, true);
END;
$$;

CREATE OR REPLACE FUNCTION pg_temp.act_as(p_user_id uuid)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
  PERFORM set_config('request.jwt.claim.sub', p_user_id::text, true);
  PERFORM set_config(
    'request.jwt.claims',
    jsonb_build_object('sub', p_user_id::text, 'role', 'authenticated')::text,
    true
  );
END;
$$;

-- ----------------------------------------------------------------------------
-- 0. Synthetic Fixtures
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_run_tag text := substr(replace(gen_random_uuid()::text, '-', ''), 1, 10);
  v_owner_id uuid := gen_random_uuid();
  v_manager_id uuid := gen_random_uuid();
  v_leader_id uuid := gen_random_uuid();
  v_emp_id uuid := gen_random_uuid();
  v_inactive_id uuid := gen_random_uuid();
  v_other_owner_id uuid := gen_random_uuid();
  v_company public.companies;
  v_other_company public.companies;
  v_inv public.invitations;
  v_project_id uuid;
  v_task_id uuid;
BEGIN
  UPDATE public.system_maintenance SET is_enabled = false, reason = '' WHERE id = true;

  INSERT INTO auth.users (
    id, instance_id, aud, role, email, encrypted_password,
    email_confirmed_at, raw_app_meta_data, raw_user_meta_data, created_at, updated_at
  )
  VALUES
    (v_owner_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'owner-' || v_run_tag || '@example.test', 'test-hash', now(), '{}'::jsonb,
     '{"full_name":"Test Owner"}'::jsonb, now(), now()),
    (v_manager_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'manager-' || v_run_tag || '@example.test', 'test-hash', now(), '{}'::jsonb,
     '{"full_name":"Test Manager"}'::jsonb, now(), now()),
    (v_leader_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'leader-' || v_run_tag || '@example.test', 'test-hash', now(), '{}'::jsonb,
     '{"full_name":"Test Team Leader"}'::jsonb, now(), now()),
    (v_emp_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'emp-' || v_run_tag || '@example.test', 'test-hash', now(), '{}'::jsonb,
     '{"full_name":"Test Employee"}'::jsonb, now(), now()),
    (v_inactive_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'inactive-' || v_run_tag || '@example.test', 'test-hash', now(), '{}'::jsonb,
     '{"full_name":"Inactive Employee"}'::jsonb, now(), now()),
    (v_other_owner_id, '00000000-0000-0000-0000-000000000000', 'authenticated', 'authenticated',
     'other-owner-' || v_run_tag || '@example.test', 'test-hash', now(), '{}'::jsonb,
     '{"full_name":"Other Owner"}'::jsonb, now(), now());

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_company
  FROM public.create_company_workspace('Test Workspace ' || v_run_tag, 'test-ws-' || v_run_tag, 'Asia/Kolkata');

  SELECT * INTO v_inv FROM public.create_company_invitation(v_company.id, 'manager-' || v_run_tag || '@example.test', 'Test Manager', 'manager');
  RESET ROLE;
  PERFORM pg_temp.act_as(v_manager_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.accept_company_invitation(v_inv.token);
  RESET ROLE;

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_inv FROM public.create_company_invitation(v_company.id, 'leader-' || v_run_tag || '@example.test', 'Test Team Leader', 'team_leader');
  RESET ROLE;
  PERFORM pg_temp.act_as(v_leader_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.accept_company_invitation(v_inv.token);
  RESET ROLE;

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_inv FROM public.create_company_invitation(v_company.id, 'emp-' || v_run_tag || '@example.test', 'Test Employee', 'employee');
  RESET ROLE;
  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.accept_company_invitation(v_inv.token);
  RESET ROLE;

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_inv FROM public.create_company_invitation(v_company.id, 'inactive-' || v_run_tag || '@example.test', 'Inactive Employee', 'employee');
  RESET ROLE;
  PERFORM pg_temp.act_as(v_inactive_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.accept_company_invitation(v_inv.token);
  RESET ROLE;

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.update_company_membership(v_company.id, v_inactive_id, NULL, 'inactive', NULL, NULL);

  INSERT INTO public.projects (company_id, name, code, created_by, status)
  VALUES (v_company.id, 'Assigned Project', 'PRJ-01', v_owner_id, 'active')
  RETURNING id INTO v_project_id;

  IF to_regprocedure('public.create_project_task(uuid,text,text,uuid,uuid[],text,integer,date,text)') IS NOT NULL THEN
    PERFORM public.set_project_members(v_project_id, ARRAY[v_owner_id]);
    v_task_id := (
      public.create_project_task(
        v_project_id,
        'Task Alpha',
        'Baseline Migration 004 task fixture',
        v_owner_id,
        ARRAY[]::uuid[],
        'medium',
        NULL,
        NULL,
        'todo'
      )
    ).id;
  ELSE
    INSERT INTO public.tasks (company_id, project_id, title, created_by)
    VALUES (v_company.id, v_project_id, 'Task Alpha', v_owner_id)
    RETURNING id INTO v_task_id;
  END IF;
  RESET ROLE;

  PERFORM pg_temp.act_as(v_other_owner_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_other_company
  FROM public.create_company_workspace('Other Workspace ' || v_run_tag, 'other-ws-' || v_run_tag, 'Asia/Kolkata');
  RESET ROLE;

  PERFORM set_config('tymvex_test.company_id', v_company.id::text, true);
  PERFORM set_config('tymvex_test.other_company_id', v_other_company.id::text, true);
  PERFORM set_config('tymvex_test.owner_id', v_owner_id::text, true);
  PERFORM set_config('tymvex_test.manager_id', v_manager_id::text, true);
  PERFORM set_config('tymvex_test.leader_id', v_leader_id::text, true);
  PERFORM set_config('tymvex_test.emp_id', v_emp_id::text, true);
  PERFORM set_config('tymvex_test.inactive_id', v_inactive_id::text, true);
  PERFORM set_config('tymvex_test.other_owner_id', v_other_owner_id::text, true);
  PERFORM set_config('tymvex_test.project_id', v_project_id::text, true);
  PERFORM set_config('tymvex_test.task_id', v_task_id::text, true);
END;
$$;

-- ----------------------------------------------------------------------------
-- 1. Schema, Constraint, Overload & ACL Sanity Assertions
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_notnull boolean;
  v_stop_overloads integer;
  v_update_overloads integer;
  v_workspaces jsonb;
  v_ws_item jsonb;
  v_bad_dml boolean := false;
BEGIN
  SELECT a.attnotnull INTO v_notnull
  FROM pg_attribute a
  WHERE a.attrelid = 'public.time_entries'::regclass AND a.attname = 'project_id';
  PERFORM pg_temp.assert_true(v_notnull = false, 'A01_project_id_nullable');

  SELECT count(*) INTO v_stop_overloads
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'stop_timer';
  PERFORM pg_temp.assert_true(v_stop_overloads = 1, 'A02_single_stop_timer_no_overload');

  SELECT count(*) INTO v_update_overloads
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = 'update_time_entry';
  PERFORM pg_temp.assert_true(v_update_overloads = 1, 'A03_single_update_time_entry_no_overload');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  BEGIN
    INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category)
    VALUES (v_company_id, gen_random_uuid(), v_emp_id, 'lunch');
  EXCEPTION WHEN insufficient_privilege THEN
    v_bad_dml := true;
  END;
  SELECT public.get_my_workspaces() INTO v_workspaces;
  RESET ROLE;

  PERFORM pg_temp.assert_true(v_bad_dml, 'A04_authenticated_cannot_insert_break_sessions_directly');
  v_ws_item := v_workspaces->0;
  PERFORM pg_temp.assert_true((v_ws_item->>'company_daily_target_minutes') IS NULL, 'A05_no_hardcoded_8h_company_target');
  PERFORM pg_temp.assert_true((v_ws_item->>'effective_daily_target_minutes') IS NULL, 'A06_effective_target_null_when_unconfigured');
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Ad-Hoc Tracking, Task-Without-Project Guard & Description Validation
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_project_id uuid := current_setting('tymvex_test.project_id')::uuid;
  v_task_id uuid := current_setting('tymvex_test.task_id')::uuid;
  v_entry public.time_entries;
  v_manual public.time_entries;
  v_rejected boolean := false;
BEGIN
  v_rejected := false;
  BEGIN
    INSERT INTO public.time_entries (company_id, user_id, project_id, task_id, description, status, work_date, started_at, ended_at, duration_seconds)
    VALUES (v_company_id, v_emp_id, NULL, v_task_id, 'Orphan task', 'completed', current_date, now() - interval '1 hour', now(), 3600);
  EXCEPTION WHEN check_violation OR raise_exception THEN
    v_rejected := true;
  END;
  PERFORM pg_temp.assert_true(v_rejected, 'A07_check_constraint_blocks_task_without_project');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;

  v_rejected := false;
  BEGIN
    PERFORM public.start_timer(v_project_id, NULL, 'Unauthorized project attempt', v_company_id);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A08_unassigned_employee_blocked_from_project_timer');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.start_timer(NULL, v_task_id, 'Bad task', v_company_id);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A09_start_timer_blocks_task_without_project');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.start_timer(
    NULL,
    NULL,
    CASE WHEN to_regprocedure('public.start_work_session(uuid,uuid,text,uuid)') IS NOT NULL
      THEN 'Emergency hotfix started'
      ELSE ''
    END,
    v_company_id
  );
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_entry.project_id IS NULL AND v_entry.status = 'running', 'A10_adhoc_timer_starts_cleanly');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.stop_timer(v_entry.id, '   ');
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A11_stop_timer_requires_adhoc_description');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.stop_timer(v_entry.id, '  Emergency hotfix investigation  ');
  RESET ROLE;
  PERFORM pg_temp.assert_true(
    v_entry.status = 'completed' AND v_entry.description = 'Emergency hotfix investigation' AND v_entry.duration_seconds >= 1,
    'A12_stop_timer_completes_adhoc_with_description'
  );

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.create_manual_time_entry(NULL, now() - interval '2 hours', now() - interval '1 hour', NULL, '   ', NULL, v_company_id);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A13_manual_adhoc_requires_description');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_manual FROM public.create_manual_time_entry(
    NULL, now() - interval '2 hours', now() - interval '1 hour', NULL, 'Client escalation call', NULL, v_company_id
  );
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_manual.project_id IS NULL AND v_manual.duration_seconds = 3600, 'A14_manual_adhoc_succeeds');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_time_entry(v_manual.id, NULL, NULL, false, '   ', NULL, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A15_update_time_entry_blocks_blank_adhoc_description');
END;
$$;

-- ----------------------------------------------------------------------------
-- 3. Multiple Breaks, Open Breaks, Stop/Delete Block & Concurrency Guards
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_owner_id uuid := current_setting('tymvex_test.owner_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_entry public.time_entries;
  v_summary jsonb;
  v_dash jsonb;
  v_rejected boolean := false;
  v_break_count integer := 0;
BEGIN
  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.start_timer(NULL, NULL, 'Break tracking work', v_company_id);
  RESET ROLE;

  UPDATE public.time_entries
  SET started_at = now() - interval '3 hours',
      last_resumed_at = now() - interval '3 hours'
  WHERE id = v_entry.id;

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.start_break(v_entry.id, 'tea_coffee', 'Chai break');
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_entry.status = 'paused' AND v_entry.accumulated_seconds = 10800, 'A16_start_break_pauses_and_freezes_work_seconds');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.start_break(v_entry.id, 'lunch', '');
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A17_concurrent_start_break_rejected');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.stop_timer(v_entry.id, 'Trying to bypass active break');
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A18_stop_timer_blocked_during_active_break');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.soft_delete_time_entry(v_entry.id, 'Trying delete while paused');
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A19_soft_delete_blocked_during_paused_break');

  UPDATE public.break_sessions
  SET started_at = now() - interval '20 minutes'
  WHERE time_entry_id = v_entry.id AND ended_at IS NULL;

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT public.get_daily_working_summary(v_company_id, (now() AT TIME ZONE 'Asia/Kolkata')::date, (now() AT TIME ZONE 'Asia/Kolkata')::date, v_emp_id)
  INTO v_summary;
  RESET ROLE;
  PERFORM pg_temp.assert_true(
    (v_summary->0->>'has_active_break')::boolean = true
    AND jsonb_typeof(v_summary->0->'last_work_stop') = 'null'
    AND (v_summary->0->>'total_break_seconds')::bigint >= 1200,
    'A20_daily_summary_tracks_open_break_live'
  );

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  SELECT public.get_team_dashboard_summary(v_company_id) INTO v_dash;
  RESET ROLE;
  PERFORM pg_temp.assert_true(
    (v_dash->>'on_break_count')::integer >= 1
    AND (v_dash->>'team_today_break_seconds')::bigint >= 1200,
    'A21_dashboard_summary_counts_open_break'
  );

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.end_break(v_entry.id, NULL);
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_entry.status = 'running' AND v_entry.break_seconds >= 1200, 'A22_end_break_resumes_and_records_break_seconds');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.start_break(v_entry.id, 'lunch', 'Lunch');
  RESET ROLE;

  UPDATE public.break_sessions
  SET started_at = now() - interval '30 minutes'
  WHERE time_entry_id = v_entry.id AND ended_at IS NULL;

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.end_break(v_entry.id, NULL);
  v_rejected := false;
  BEGIN
    PERFORM public.soft_delete_time_entry(v_entry.id, 'Delete while running');
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A23_soft_delete_blocked_while_running');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_entry FROM public.stop_timer(v_entry.id, 'Completed multi-break shift');
  RESET ROLE;

  SELECT count(*) INTO v_break_count FROM public.break_sessions WHERE time_entry_id = v_entry.id AND deleted_at IS NULL;
  PERFORM pg_temp.assert_true(
    v_entry.status = 'completed' AND v_break_count = 2 AND v_entry.break_seconds >= 3000 AND v_entry.duration_seconds = 10800,
    'A24_multiple_breaks_excluded_once_from_duration'
  );
END;
$$;

-- ----------------------------------------------------------------------------
-- 4. Overnight Sessions, Breaks Crossing Midnight & Multiple Sessions on One Day
--    Uses fixed historical week 2026-10-08 (Thu) .. 2026-10-09 (Fri) so today's
--    live test entries never collide with deterministic allocation assertions.
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_project_id uuid := current_setting('tymvex_test.project_id')::uuid;
  v_e_overnight uuid;
  v_e_daytime uuid;
  v_orig_start timestamptz := '2026-10-08 22:00:00+05:30'::timestamptz;
  v_orig_end timestamptz := '2026-10-09 02:00:00+05:30'::timestamptz;
  v_summary jsonb;
  v_oct8 jsonb;
  v_oct9 jsonb;
BEGIN
  INSERT INTO public.time_entries (
    company_id, user_id, project_id, task_id, description, status, entry_type,
    lock_status, work_date, started_at, ended_at, accumulated_seconds, duration_seconds, break_seconds
  )
  VALUES (
    v_company_id, v_emp_id, NULL, NULL, 'Overnight deployment & hotfix', 'completed', 'timer',
    'unlocked', '2026-10-08', v_orig_start, v_orig_end, 10800, 10800, 3600
  )
  RETURNING id INTO v_e_overnight;

  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, notes, started_at, ended_at, duration_seconds)
  VALUES (
    v_company_id, v_e_overnight, v_emp_id, 'personal', 'Midnight break',
    '2026-10-08 23:30:00+05:30'::timestamptz, '2026-10-09 00:30:00+05:30'::timestamptz, 3600
  );

  INSERT INTO public.time_entries (
    company_id, user_id, project_id, task_id, description, status, entry_type,
    lock_status, work_date, started_at, ended_at, accumulated_seconds, duration_seconds, break_seconds
  )
  VALUES (
    v_company_id, v_emp_id, v_project_id, NULL, 'Daytime feature sprint', 'completed', 'timer',
    'unlocked', '2026-10-09', '2026-10-09 09:00:00+05:30'::timestamptz, '2026-10-09 18:00:00+05:30'::timestamptz,
    27900, 27900, 4500
  )
  RETURNING id INTO v_e_daytime;

  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, started_at, ended_at, duration_seconds)
  VALUES
    (v_company_id, v_e_daytime, v_emp_id, 'tea_coffee', '2026-10-09 11:00:00+05:30'::timestamptz, '2026-10-09 11:15:00+05:30'::timestamptz, 900),
    (v_company_id, v_e_daytime, v_emp_id, 'lunch', '2026-10-09 13:00:00+05:30'::timestamptz, '2026-10-09 14:00:00+05:30'::timestamptz, 3600);

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT public.get_daily_working_summary(v_company_id, '2026-10-08', '2026-10-09', v_emp_id) INTO v_summary;
  RESET ROLE;

  v_oct9 := v_summary->0;
  v_oct8 := v_summary->1;

  PERFORM pg_temp.assert_true(
    (SELECT started_at = v_orig_start AND ended_at = v_orig_end FROM public.time_entries WHERE id = v_e_overnight),
    'A25_original_overnight_timestamps_preserved'
  );
  PERFORM pg_temp.assert_true(
    (v_oct8->>'work_date') = '2026-10-08'
    AND (v_oct8->>'total_session_elapsed_seconds')::bigint = 7200
    AND (v_oct8->>'total_break_seconds')::bigint = 1800
    AND (v_oct8->>'net_working_seconds')::bigint = 5400
    AND (v_oct8->>'first_work_start')::timestamptz = v_orig_start
    AND (v_oct8->>'last_work_stop')::timestamptz = '2026-10-09 00:00:00+05:30'::timestamptz,
    'A26_overnight_day1_slice_accurate'
  );
  PERFORM pg_temp.assert_true(
    (v_oct9->>'work_date') = '2026-10-09'
    AND (v_oct9->>'entries_count')::integer = 2
    AND (v_oct9->>'break_count')::integer = 3
    AND (v_oct9->>'total_session_elapsed_seconds')::bigint = 39600
    AND (v_oct9->>'total_wall_span_seconds')::bigint = 64800
    AND (v_oct9->>'total_break_seconds')::bigint = 6300
    AND (v_oct9->>'net_working_seconds')::bigint = 33300,
    'A27_overnight_day2_combines_tail_and_multiple_sessions'
  );
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. Legacy Pause/Resume Compatibility & Unrecorded Pause Guard
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_legacy_completed uuid;
  v_legacy_paused uuid;
  v_summary jsonb;
  v_oct6_net bigint;
  v_oct5_net bigint;
  v_resumed public.time_entries;
  v_paused public.time_entries;
  v_compat_break_cat text;
BEGIN
  INSERT INTO public.time_entries (
    company_id, user_id, project_id, description, status, entry_type,
    work_date, started_at, ended_at, accumulated_seconds, duration_seconds, break_seconds
  )
  VALUES (
    v_company_id, v_emp_id, NULL, 'Legacy pre-004 paused overnight shift', 'completed', 'timer',
    '2026-10-05', '2026-10-05 22:00:00+05:30'::timestamptz, '2026-10-06 02:00:00+05:30'::timestamptz,
    10800, 10800, 0
  )
  RETURNING id INTO v_legacy_completed;

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT public.get_daily_working_summary(v_company_id, '2026-10-05', '2026-10-06', v_emp_id) INTO v_summary;
  RESET ROLE;

  v_oct6_net := (v_summary->0->>'net_working_seconds')::bigint;
  v_oct5_net := (v_summary->1->>'net_working_seconds')::bigint;
  PERFORM pg_temp.assert_true(
    (v_oct5_net + v_oct6_net) <= 10800 AND v_oct5_net = 5400 AND v_oct6_net = 5400,
    'A28_legacy_unrecorded_pause_not_counted_as_work'
  );

  INSERT INTO public.time_entries (
    company_id, user_id, project_id, description, status, entry_type,
    work_date, started_at, last_resumed_at, accumulated_seconds, duration_seconds, break_seconds
  )
  VALUES (
    v_company_id, v_emp_id, NULL, 'Legacy active paused timer', 'paused', 'timer',
    '2026-10-07', '2026-10-07 09:00:00+05:30'::timestamptz, NULL, 1800, 1800, 0
  )
  RETURNING id INTO v_legacy_paused;

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT public.get_daily_working_summary(v_company_id, '2026-10-07', '2026-10-07', v_emp_id) INTO v_summary;
  RESET ROLE;
  PERFORM pg_temp.assert_true(
    (v_summary->0->>'net_working_seconds')::bigint = 1800,
    'A29_legacy_breakless_paused_reports_only_accumulated_seconds'
  );

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_resumed FROM public.resume_timer(v_legacy_paused);
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_resumed.status = 'running' AND v_resumed.last_resumed_at IS NOT NULL, 'A30_legacy_resume_timer_recovers');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_paused FROM public.pause_timer(v_legacy_paused);
  RESET ROLE;
  SELECT category INTO v_compat_break_cat
  FROM public.break_sessions WHERE time_entry_id = v_legacy_paused AND ended_at IS NULL;
  PERFORM pg_temp.assert_true(v_paused.status = 'paused' AND v_compat_break_cat = 'other', 'A31_pause_timer_compat_creates_other_break');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  SELECT * INTO v_resumed FROM public.resume_timer(v_legacy_paused);
  SELECT * INTO v_resumed FROM public.stop_timer(v_legacy_paused, 'Legacy paused finished');
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_resumed.status = 'completed', 'A32_legacy_timer_stops_cleanly_after_resume');

  -- Keep completed historical fixture inside 2026-10-07 so now()-based stop_timer
  -- does not turn it into a multi-month span overlapping 2026-10-09..2026-10-11 in Block 6.
  UPDATE public.break_sessions
  SET started_at = '2026-10-07 09:30:00+05:30'::timestamptz,
      ended_at = '2026-10-07 09:30:01+05:30'::timestamptz
  WHERE time_entry_id = v_legacy_paused;

  UPDATE public.time_entries
  SET ended_at = '2026-10-07 10:00:00+05:30'::timestamptz
  WHERE id = v_legacy_paused;
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. Workday Validation, Scheduled Empty Days, Non-Working Days & Overrides
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_owner_id uuid := current_setting('tymvex_test.owner_id')::uuid;
  v_leader_id uuid := current_setting('tymvex_test.leader_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_rejected boolean := false;
  v_summary_leader jsonb;
  v_summary_emp jsonb;
  v_fri_emp jsonb;
  v_sun_emp jsonb;
BEGIN
  FOR i IN 1..5 LOOP
    PERFORM pg_temp.act_as(v_owner_id);
    SET LOCAL ROLE authenticated;
    v_rejected := false;
    BEGIN
      IF i = 1 THEN PERFORM public.upsert_company_work_policy(v_company_id, 480, ARRAY[1, 1]::smallint[]);
      ELSIF i = 2 THEN PERFORM public.upsert_company_work_policy(v_company_id, 480, ARRAY[0, 1]::smallint[]);
      ELSIF i = 3 THEN PERFORM public.upsert_company_work_policy(v_company_id, 480, ARRAY[1, 8]::smallint[]);
      ELSIF i = 4 THEN PERFORM public.upsert_company_work_policy(v_company_id, 480, ARRAY[]::smallint[]);
      ELSE PERFORM public.upsert_company_work_policy(v_company_id, 480, ARRAY[1, NULL]::smallint[]);
      END IF;
    EXCEPTION WHEN raise_exception OR check_violation THEN
      v_rejected := true;
    END;
    RESET ROLE;
    PERFORM pg_temp.assert_true(v_rejected, 'A33_invalid_work_days_rejected_case_' || i);
  END LOOP;

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.upsert_company_work_policy(v_company_id, 450, ARRAY[1, 2, 3, 4, 5]::smallint[]);
  PERFORM public.update_employee_work_settings(v_company_id, v_leader_id, NULL, false, NULL, false, 240, false);

  PERFORM public.create_manual_time_entry(
    NULL, '2026-10-11 10:00:00+05:30'::timestamptz, '2026-10-11 12:00:00+05:30'::timestamptz,
    NULL, 'Sunday production support', v_emp_id, v_company_id
  );

  SELECT public.get_daily_working_summary(v_company_id, '2026-10-09', '2026-10-11', v_leader_id) INTO v_summary_leader;
  SELECT public.get_daily_working_summary(v_company_id, '2026-10-09', '2026-10-11', v_emp_id) INTO v_summary_emp;
  RESET ROLE;

  PERFORM pg_temp.assert_true(
    jsonb_array_length(v_summary_leader) = 1
    AND (v_summary_leader->0->>'work_date') = '2026-10-09'
    AND (v_summary_leader->0->>'is_scheduled_workday')::boolean = true
    AND (v_summary_leader->0->>'entries_count')::integer = 0
    AND (v_summary_leader->0->>'target_minutes')::integer = 240
    AND (v_summary_leader->0->>'remaining_seconds')::bigint = 14400
    AND (v_summary_leader->0->>'overtime_seconds')::bigint = 0,
    'A34_scheduled_empty_day_and_employee_override'
  );

  v_sun_emp := v_summary_emp->0;
  v_fri_emp := v_summary_emp->1;
  PERFORM pg_temp.assert_true(
    jsonb_array_length(v_summary_emp) = 2
    AND (v_sun_emp->>'work_date') = '2026-10-11'
    AND (v_sun_emp->>'is_scheduled_workday')::boolean = false
    AND (v_sun_emp->>'target_minutes')::integer = 0
    AND (v_sun_emp->>'remaining_seconds')::bigint = 0
    AND (v_sun_emp->>'overtime_seconds')::bigint = 7200,
    'A35_non_working_day_overtime_and_empty_weekend_omitted'
  );
  PERFORM pg_temp.assert_true(
    (v_fri_emp->>'work_date') = '2026-10-09'
    AND (v_fri_emp->>'target_minutes')::integer = 450
    AND (v_fri_emp->>'overtime_seconds')::bigint = (33300 - 27000),
    'A36_company_target_overtime_calculation'
  );
END;
$$;

-- ----------------------------------------------------------------------------
-- 7. Delete & Restore with Independently Deleted Break Isolation
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_owner_id uuid := current_setting('tymvex_test.owner_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_entry_id uuid;
  v_b_indep uuid;
  v_b_parent uuid;
  v_bad_adhoc uuid;
  v_rejected boolean := false;
BEGIN
  INSERT INTO public.time_entries (
    company_id, user_id, project_id, description, status, entry_type,
    work_date, started_at, ended_at, accumulated_seconds, duration_seconds, break_seconds
  )
  VALUES (
    v_company_id, v_emp_id, NULL, 'Vendor coordination call', 'completed', 'timer',
    '2026-10-02', '2026-10-02 09:00:00+05:30'::timestamptz, '2026-10-02 11:00:00+05:30'::timestamptz,
    5400, 5400, 1800
  )
  RETURNING id INTO v_entry_id;

  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, started_at, ended_at, duration_seconds)
  VALUES
    (v_company_id, v_entry_id, v_emp_id, 'tea_coffee', '2026-10-02 09:30:00+05:30'::timestamptz, '2026-10-02 09:45:00+05:30'::timestamptz, 900)
  RETURNING id INTO v_b_indep;

  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, started_at, ended_at, duration_seconds)
  VALUES
    (v_company_id, v_entry_id, v_emp_id, 'personal', '2026-10-02 10:15:00+05:30'::timestamptz, '2026-10-02 10:30:00+05:30'::timestamptz, 900)
  RETURNING id INTO v_b_parent;

  UPDATE public.break_sessions
  SET deleted_at = now(), deleted_by = v_owner_id, deleted_with_parent = false, delete_batch_id = NULL
  WHERE id = v_b_indep;

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.soft_delete_time_entry(v_entry_id, 'Re-logging separately');

  v_rejected := false;
  BEGIN
    PERFORM public.restore_time_entry(v_entry_id);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A37_employee_cannot_restore_deleted_entry');

  PERFORM pg_temp.assert_true(
    (SELECT deleted_at IS NOT NULL AND deleted_with_parent = true AND delete_batch_id IS NOT NULL FROM public.break_sessions WHERE id = v_b_parent),
    'A38_parent_delete_tags_only_live_child_breaks'
  );
  PERFORM pg_temp.assert_true(
    (SELECT deleted_at IS NOT NULL AND deleted_with_parent = false AND delete_batch_id IS NULL FROM public.break_sessions WHERE id = v_b_indep),
    'A39_independent_deleted_break_batch_untouched'
  );

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.restore_time_entry(v_entry_id);
  RESET ROLE;

  PERFORM pg_temp.assert_true(
    (SELECT deleted_at IS NULL AND delete_batch_id IS NULL FROM public.time_entries WHERE id = v_entry_id),
    'A40_parent_entry_restored'
  );
  PERFORM pg_temp.assert_true(
    (SELECT deleted_at IS NULL AND deleted_with_parent = false FROM public.break_sessions WHERE id = v_b_parent),
    'A41_parent_cascaded_break_restored'
  );
  PERFORM pg_temp.assert_true(
    (SELECT deleted_at IS NOT NULL FROM public.break_sessions WHERE id = v_b_indep),
    'A42_independently_deleted_break_never_restored'
  );
  PERFORM pg_temp.assert_true(
    (SELECT count(*) FROM public.audit_logs WHERE entity_id = v_entry_id::text AND action IN ('time_entry.soft_deleted', 'time_entry.restored')) = 2,
    'A43_delete_and_restore_audit_logs_preserved'
  );

  INSERT INTO public.time_entries (
    company_id, user_id, project_id, description, status, entry_type,
    work_date, started_at, ended_at, accumulated_seconds, duration_seconds, deleted_at, deleted_by
  )
  VALUES (
    v_company_id, v_emp_id, NULL, '', 'completed', 'timer',
    '2026-10-01', '2026-10-01 09:00:00+05:30'::timestamptz, '2026-10-01 10:00:00+05:30'::timestamptz,
    3600, 3600, now(), v_owner_id
  )
  RETURNING id INTO v_bad_adhoc;

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.restore_time_entry(v_bad_adhoc);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A44_invalid_deleted_adhoc_entry_rejected_on_restore');
END;
$$;

-- ----------------------------------------------------------------------------
-- 8. Employee Settings, Hierarchy Cycles, Cross-Tenant RLS & Approval Flow
-- ----------------------------------------------------------------------------
DO $$
DECLARE
  v_company_id uuid := current_setting('tymvex_test.company_id')::uuid;
  v_other_company_id uuid := current_setting('tymvex_test.other_company_id')::uuid;
  v_owner_id uuid := current_setting('tymvex_test.owner_id')::uuid;
  v_manager_id uuid := current_setting('tymvex_test.manager_id')::uuid;
  v_leader_id uuid := current_setting('tymvex_test.leader_id')::uuid;
  v_emp_id uuid := current_setting('tymvex_test.emp_id')::uuid;
  v_inactive_id uuid := current_setting('tymvex_test.inactive_id')::uuid;
  v_other_owner_id uuid := current_setting('tymvex_test.other_owner_id')::uuid;
  v_rejected boolean := false;
  v_adhoc_id uuid;
  v_visible_cnt integer;
  v_policy_cnt integer;
  v_locked public.time_entries;
BEGIN
  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.upsert_company_work_policy(v_company_id, 480, NULL);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A45_non_admin_blocked_from_policy_update');

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_employee_work_settings(v_company_id, v_inactive_id, v_manager_id, false, NULL, false, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A46_inactive_employee_rejected_in_work_settings');

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_employee_work_settings(v_company_id, v_leader_id, v_emp_id, false, NULL, false, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A47_employee_role_rejected_as_manager');

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_employee_work_settings(v_company_id, v_emp_id, v_leader_id, false, NULL, false, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A48_team_leader_role_rejected_as_manager');

  -- Self-cycle A -> A rejected
  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_employee_work_settings(v_company_id, v_emp_id, v_emp_id, false, NULL, false, NULL, false);
  EXCEPTION WHEN raise_exception OR check_violation THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A49_self_cycle_rejected');

  -- Valid reporting chain + 2-node and 3-node mixed cycle guards
  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  PERFORM public.update_employee_work_settings(v_company_id, v_emp_id, v_manager_id, false, v_leader_id, false, NULL, false);
  PERFORM public.update_employee_work_settings(v_company_id, v_leader_id, v_manager_id, false, NULL, false, NULL, false);
  PERFORM public.update_employee_work_settings(v_company_id, v_manager_id, v_owner_id, false, NULL, false, NULL, false);

  v_rejected := false;
  BEGIN
    PERFORM public.update_employee_work_settings(v_company_id, v_owner_id, v_manager_id, false, NULL, false, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A50_two_node_cycle_rejected');

  PERFORM pg_temp.act_as(v_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_employee_work_settings(v_company_id, v_owner_id, NULL, false, v_leader_id, false, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A51_three_node_mixed_cycle_rejected');

  SELECT id INTO v_adhoc_id
  FROM public.time_entries
  WHERE company_id = v_company_id AND user_id = v_emp_id AND project_id IS NULL AND status = 'completed' AND deleted_at IS NULL
  LIMIT 1;

  PERFORM pg_temp.act_as(v_manager_id);
  SET LOCAL ROLE authenticated;
  SELECT count(*) INTO v_visible_cnt FROM public.time_entries WHERE id = v_adhoc_id;
  SELECT count(*) INTO v_policy_cnt FROM public.company_work_policies WHERE company_id = v_other_company_id;
  SELECT * INTO v_locked FROM public.set_time_entry_lock_status(v_adhoc_id, 'approved', 'Reviewed');
  RESET ROLE;

  PERFORM pg_temp.assert_true(v_visible_cnt = 1, 'A52_manager_can_view_direct_report_adhoc_entry');
  PERFORM pg_temp.assert_true(v_policy_cnt = 0, 'A53_cross_tenant_policy_hidden');
  PERFORM pg_temp.assert_true(v_locked.lock_status = 'approved', 'A54_manager_approves_adhoc_entry');

  PERFORM pg_temp.act_as(v_emp_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.update_time_entry(v_adhoc_id, NULL, NULL, false, 'Post-approval edit', NULL, NULL, false);
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A55_approved_adhoc_entry_immutable');

  PERFORM pg_temp.act_as(v_other_owner_id);
  SET LOCAL ROLE authenticated;
  v_rejected := false;
  BEGIN
    PERFORM public.soft_delete_time_entry(v_adhoc_id, 'Cross-tenant attempt');
  EXCEPTION WHEN raise_exception THEN
    v_rejected := true;
  END;
  RESET ROLE;
  PERFORM pg_temp.assert_true(v_rejected, 'A56_cross_tenant_delete_rejected');

  RAISE NOTICE 'ALL % EXECUTABLE SQL ASSERTIONS PASSED FOR MIGRATION 004.',
    current_setting('tymvex_test.assertions_passed');
END;
$$;

ROLLBACK;
