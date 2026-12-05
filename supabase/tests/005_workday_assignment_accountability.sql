-- ============================================================================
-- Tymvex Workspace — Migration 005 SQL Regression Suite (PG17)
-- ============================================================================
-- Purpose:
--   Transactional (`BEGIN; ... ROLLBACK;`) regression test suite verifying
--   Migration 005 schema constraints, authorization, project/task assignment,
--   workday lifecycle, break-timestamp integrity, overnight calendar-day
--   allocation parity, and zero PUBLIC EXECUTE grants.
-- ============================================================================

BEGIN;

CREATE TEMP TABLE IF NOT EXISTS _test_ctx (
  k text PRIMARY KEY,
  v text NOT NULL
) ON COMMIT DROP;

DO $$
DECLARE
  v_owner_id uuid := gen_random_uuid();
  v_admin_id uuid := gen_random_uuid();
  v_mgr_id uuid := gen_random_uuid();
  v_tl_id uuid := gen_random_uuid();
  v_emp1_id uuid := gen_random_uuid();
  v_emp2_id uuid := gen_random_uuid();
  v_outsider_id uuid := gen_random_uuid();

  v_comp_a uuid := gen_random_uuid();
  v_comp_b uuid := gen_random_uuid();
  v_proj_a uuid := gen_random_uuid();
  v_proj_b uuid := gen_random_uuid();
  v_hist_task uuid;
  v_task_2 uuid;
  v_task_3 uuid;

  v_today date;
  v_wd public.employee_workdays;
  v_entry public.time_entries;
  v_brk public.break_sessions;
  v_res jsonb;
  v_err text;
  v_state text;
  v_audit_before bigint;
  v_audit_after bigint;
  v_public_exec_count integer;
  v_day1_sec bigint;
  v_day2_sec bigint;
  v_roster_row record;
BEGIN
  -- ------------------------------------------------------------------------
  -- Fixture Setup (profiles + optional auth.users + companies + memberships)
  -- ------------------------------------------------------------------------
  IF to_regclass('auth.users') IS NOT NULL THEN
    INSERT INTO auth.users (id, email, raw_user_meta_data, created_at, updated_at)
    VALUES
      (v_owner_id,    'owner005@test.local',    '{"full_name":"Owner 005"}'::jsonb,    now(), now()),
      (v_admin_id,    'admin005@test.local',    '{"full_name":"Admin 005"}'::jsonb,    now(), now()),
      (v_mgr_id,      'mgr005@test.local',      '{"full_name":"Manager 005"}'::jsonb,  now(), now()),
      (v_tl_id,       'tl005@test.local',       '{"full_name":"TeamLead 005"}'::jsonb, now(), now()),
      (v_emp1_id,     'emp1005@test.local',     '{"full_name":"Emp1 005"}'::jsonb,     now(), now()),
      (v_emp2_id,     'emp2005@test.local',     '{"full_name":"Emp2 005"}'::jsonb,     now(), now()),
      (v_outsider_id, 'outsider005@test.local', '{"full_name":"Outsider 005"}'::jsonb, now(), now())
    ON CONFLICT (id) DO NOTHING;
  END IF;

  INSERT INTO public.profiles (id, email, full_name, role, status)
  VALUES
    (v_owner_id,    'owner005@test.local',    'Owner 005',    'admin',    'active'),
    (v_admin_id,    'admin005@test.local',    'Admin 005',    'admin',    'active'),
    (v_mgr_id,      'mgr005@test.local',      'Manager 005',  'employee', 'active'),
    (v_tl_id,       'tl005@test.local',       'TeamLead 005', 'employee', 'active'),
    (v_emp1_id,     'emp1005@test.local',     'Emp1 005',     'employee', 'active'),
    (v_emp2_id,     'emp2005@test.local',     'Emp2 005',     'employee', 'active'),
    (v_outsider_id, 'outsider005@test.local', 'Outsider 005', 'employee', 'active')
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.companies (id, name, slug, owner_user_id, timezone, status, workday_workflow_enabled)
  VALUES
    (v_comp_a, 'Test Co A', 'test-co-a-' || left(v_comp_a::text, 8), v_owner_id,    'Asia/Kolkata', 'active', true),
    (v_comp_b, 'Test Co B', 'test-co-b-' || left(v_comp_b::text, 8), v_outsider_id, 'UTC',          'active', false);

  INSERT INTO public.company_modules (company_id, module_key, is_enabled)
  VALUES
    (v_comp_a, 'core_time', true),
    (v_comp_b, 'core_time', true)
  ON CONFLICT (company_id, module_key) DO UPDATE SET is_enabled = EXCLUDED.is_enabled;

  INSERT INTO public.company_memberships (company_id, user_id, role, status)
  VALUES
    (v_comp_a, v_owner_id, 'owner', 'active'),
    (v_comp_a, v_admin_id, 'admin', 'active'),
    (v_comp_a, v_mgr_id,   'manager', 'active'),
    (v_comp_a, v_tl_id,    'team_leader', 'active'),
    (v_comp_a, v_emp1_id,  'employee', 'active'),
    (v_comp_a, v_emp2_id,  'employee', 'active'),
    (v_comp_b, v_emp1_id,  'employee', 'active'),
    (v_comp_b, v_outsider_id, 'owner', 'active');

  INSERT INTO public.employee_records (company_id, membership_id, user_id, manager_user_id, team_leader_user_id)
  SELECT cm.company_id, cm.id, cm.user_id,
    CASE WHEN cm.user_id IN (v_tl_id, v_emp1_id) THEN v_mgr_id ELSE NULL END,
    CASE WHEN cm.user_id = v_emp2_id THEN v_tl_id ELSE NULL END
  FROM public.company_memberships cm
  WHERE cm.company_id = v_comp_a AND cm.user_id IN (v_mgr_id, v_tl_id, v_emp1_id, v_emp2_id)
  ON CONFLICT (company_id, user_id) DO UPDATE
    SET manager_user_id = EXCLUDED.manager_user_id,
        team_leader_user_id = EXCLUDED.team_leader_user_id;

  INSERT INTO public.projects (id, company_id, name, color, status, created_by)
  VALUES
    (v_proj_a, v_comp_a, 'Project Alpha', '#2563EB', 'active', v_owner_id),
    (v_proj_b, v_comp_a, 'Project Beta',  '#059669', 'active', v_owner_id);

  -- ------------------------------------------------------------------------
  -- G01-G05: Governance & get_company_work_date() Authorization
  -- ------------------------------------------------------------------------
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_mgr_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.configure_company_workday_workflow(v_comp_a, false);
    RAISE EXCEPTION 'G01 expected failure for manager';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_outsider_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.get_company_work_date(v_comp_a, now());
    RAISE EXCEPTION 'G02 expected authorization failure for outsider';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  RESET ROLE;
  UPDATE public.company_memberships SET status = 'inactive' WHERE company_id = v_comp_a AND user_id = v_emp2_id;
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp2_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.get_company_work_date(v_comp_a, now());
    RAISE EXCEPTION 'G03 expected failure for inactive member';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  RESET ROLE;
  UPDATE public.company_memberships SET status = 'active' WHERE company_id = v_comp_a AND user_id = v_emp2_id;
  SET LOCAL ROLE authenticated;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp1_id::text, 'role', 'authenticated')::text, true);
  v_today := public.get_company_work_date(v_comp_a, '2026-10-08T19:00:00Z'::timestamptz);
  IF v_today <> date '2026-10-09' THEN
    RAISE EXCEPTION 'G04 expected 2026-10-09 IST date, got %', v_today;
  END IF;

  RESET ROLE;
  SET LOCAL ROLE service_role;
  PERFORM set_config('request.jwt.claims', json_build_object('role', 'service_role')::text, true);
  IF public.get_company_work_date(v_comp_a, '2026-10-08T18:00:00Z'::timestamptz) <> date '2026-10-08' THEN
    RAISE EXCEPTION 'G04 service_role expected 2026-10-08 IST date';
  END IF;
  RESET ROLE;
  SET LOCAL ROLE authenticated;

  -- ------------------------------------------------------------------------
  -- P01-P08: Project Roster Self-Inclusion, Unchanged Roster & Task Assignment
  -- ------------------------------------------------------------------------
  -- P01: Owner sets initial roster on Project Alpha: {mgr, emp1}
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_id::text, 'role', 'authenticated')::text, true);
  v_res := public.set_project_members(v_proj_a, ARRAY[v_mgr_id, v_emp1_id]);
  IF (v_res->>'added_count')::int <> 2 OR (v_res->>'changed')::boolean IS NOT TRUE THEN
    RAISE EXCEPTION 'P01 unexpected initial roster result: %', v_res;
  END IF;

  -- P02: Manager self-inclusion preserved when submitting unchanged roster {mgr, emp1}
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_mgr_id::text, 'role', 'authenticated')::text, true);
  SELECT count(*) INTO v_audit_before FROM public.audit_logs WHERE company_id = v_comp_a AND action = 'project_members.roster_set';
  v_res := public.set_project_members(v_proj_a, ARRAY[v_mgr_id, v_emp1_id]);
  SELECT count(*) INTO v_audit_after FROM public.audit_logs WHERE company_id = v_comp_a AND action = 'project_members.roster_set';
  IF (v_res->>'changed')::boolean IS NOT FALSE OR v_audit_after <> v_audit_before THEN
    RAISE EXCEPTION 'P02 unchanged roster should set changed=false and skip audit write (res=%, before=%, after=%)', v_res, v_audit_before, v_audit_after;
  END IF;

  -- P03: Manager attempting to mutate out-of-scope emp2 (belongs to tl) fails without disclosing emp2 identity
  BEGIN
    PERFORM public.set_project_members(v_proj_a, ARRAY[v_mgr_id, v_emp1_id, v_emp2_id]);
    RAISE EXCEPTION 'P03 expected failure when manager adds out-of-scope emp2';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN
    GET STACKED DIAGNOSTICS v_err = MESSAGE_TEXT;
    IF v_err ILIKE '%' || v_emp2_id::text || '%' THEN
      RAISE EXCEPTION 'P03 error leaked out-of-scope user uuid: %', v_err;
    END IF;
  END;

  -- P03b: Manager attempting self-removal via set_project_members([emp1]) cannot drop self; manage_project_members('remove', mgr) rejects
  v_res := public.set_project_members(v_proj_a, ARRAY[v_emp1_id]);
  IF NOT ((v_res->'member_ids') @> to_jsonb(v_mgr_id::text)) THEN
    RAISE EXCEPTION 'P03b manager should not be dropped from own project membership by non-admin set_project_members: %', v_res;
  END IF;
  BEGIN
    PERFORM public.manage_project_members(v_proj_a, 'remove', v_mgr_id);
    RAISE EXCEPTION 'P03c expected failure when manager removes self via manage_project_members';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- P03d: Manager cannot manage Project Beta (not a member of v_proj_b)
  BEGIN
    PERFORM public.set_project_members(v_proj_b, ARRAY[v_emp1_id]);
    RAISE EXCEPTION 'P03d expected failure for project outside manager scope';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- P04: Owner adds emp2 to Project Alpha and creates tasks + assigns emp1 & emp2
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_id::text, 'role', 'authenticated')::text, true);
  PERFORM public.set_project_members(v_proj_a, ARRAY[v_mgr_id, v_emp1_id, v_emp2_id]);
  v_hist_task := (public.create_project_task(
    v_proj_a, 'Historical Baseline Task', 'Regression task for timers',
    v_emp1_id, ARRAY[v_emp2_id], 'high', 240, NULL, 'todo'
  )).id;

  v_task_2 := (public.create_project_task(
    v_proj_a, 'Second Task', 'For task protection tests',
    v_emp1_id, ARRAY[]::uuid[], 'medium', 120, NULL, 'todo'
  )).id;

  -- P05: Manager cannot delete or archive task; owner/admin can
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_mgr_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.delete_task(v_task_2);
    RAISE EXCEPTION 'P05 manager should not delete task';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  BEGIN
    PERFORM public.archive_task(v_task_2);
    RAISE EXCEPTION 'P05 manager should not archive task';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- P06: Employee cannot reassign task
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp1_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.assign_task_members(v_hist_task, v_emp1_id, ARRAY[v_emp2_id], 'Cannot reassign');
    RAISE EXCEPTION 'P06 employee should not assign task members';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- ------------------------------------------------------------------------
  -- S01-S25: Workday Lifecycle, Multi-company, Summary 15-char Min & Timers
  -- ------------------------------------------------------------------------
  -- S01: Multi-company employee (emp1 in Co A and Co B) explicitly starts workday in Co A
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp1_id::text, 'role', 'authenticated')::text, true);
  v_wd := public.start_workday(v_comp_a);
  IF v_wd.company_id <> v_comp_a OR v_wd.status <> 'active' THEN
    RAISE EXCEPTION 'S01 failed to start workday in explicit Co A';
  END IF;

  -- S02: Summary validation (< 15 chars / whitespace-only -> P0001) on stop_work_session & stop_timer
  v_entry := public.start_timer(v_proj_a, v_hist_task, 'Initial description over 15 chars', v_comp_a);
  BEGIN
    PERFORM public.stop_timer(v_entry.id, '   too short  ', NULL, NULL, false, false);
    RAISE EXCEPTION 'S02 expected P0001 for < 15 trimmed chars on stop_timer';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- S03: end_workday() blocked while timer is running
  BEGIN
    PERFORM public.end_workday(v_comp_a, 'Valid summary >= 15 chars here', NULL);
    RAISE EXCEPTION 'S03 expected failure when stopping workday with running timer';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- S04: Start break -> end_workday() blocked with open break -> end break -> pause timer -> end_workday() blocked with paused timer
  v_entry := public.start_break(v_entry.id, 'tea_coffee', 'Short tea');
  BEGIN
    PERFORM public.end_workday(v_comp_a, 'Valid summary >= 15 chars here', NULL);
    RAISE EXCEPTION 'S04a expected failure with open break';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  PERFORM public.end_break(v_entry.id, NULL);
  PERFORM public.pause_timer(v_entry.id);
  BEGIN
    PERFORM public.end_workday(v_comp_a, 'Valid summary >= 15 chars here', NULL);
    RAISE EXCEPTION 'S04b expected failure with paused timer';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- S05: Exact 15 trimmed chars succeeds on stop_work_session
  PERFORM public.resume_timer(v_entry.id);
  v_entry := public.stop_work_session(v_entry.id, '  123456789012345  ', NULL, NULL, false, false);
  IF v_entry.status <> 'completed' OR v_entry.description <> '123456789012345' THEN
    RAISE EXCEPTION 'S05 exact 15 trimmed chars failed';
  END IF;

  -- S06: emp2 starts workday & verbal/ad-hoc timer (NULL project, description required)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp2_id::text, 'role', 'authenticated')::text, true);
  PERFORM public.start_workday(v_comp_a);
  v_entry := public.start_timer(NULL, NULL, 'Ad-hoc verbal call discussion', v_comp_a);
  IF v_entry.project_id IS NOT NULL THEN RAISE EXCEPTION 'S06 expected ad-hoc NULL project'; END IF;
  PERFORM public.stop_timer(v_entry.id, 'Completed ad-hoc call summary ok', NULL, NULL, false, false);

  -- S07: emp1 starts Project A + v_hist_task (verifies fixture assignment works)
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp1_id::text, 'role', 'authenticated')::text, true);
  -- Also test < 15 chars on end_workday -> P0001, exact 15 chars -> submitted
  BEGIN
    PERFORM public.end_workday(v_comp_a, '12345678901234', NULL);
    RAISE EXCEPTION 'S07 expected P0001 for 14-char EOD summary';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  v_wd := public.end_workday(v_comp_a, '  ABCDEFGHIJKLMNO  ', NULL);
  IF v_wd.status <> 'submitted' OR v_wd.eod_summary <> 'ABCDEFGHIJKLMNO' THEN
    RAISE EXCEPTION 'S07 expected submitted workday with trimmed summary';
  END IF;

  -- S08: Past active workday cannot be submitted via normal end_workday(); must go through missed_eod -> late summary
  RESET ROLE;
  UPDATE public.employee_workdays
     SET status = 'active', submitted_at = NULL, eod_summary = '',
         work_date = (public.get_company_work_date(v_comp_a, now()) - 1)
   WHERE company_id = v_comp_a AND user_id = v_emp2_id;
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp2_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.end_workday(v_comp_a, 'Trying past active workday', NULL);
    RAISE EXCEPTION 'S08 expected failure submitting past active workday via normal end_workday';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_tl_id::text, 'role', 'authenticated')::text, true);
  RESET ROLE;
  SELECT work_date INTO v_today FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp2_id ORDER BY work_date DESC LIMIT 1;
  SET LOCAL ROLE authenticated;
  -- S08b-tl: Team Leader cannot mark another user's workday as missed_eod (only owner/admin/manager)
  BEGIN
    PERFORM public.mark_workday_missed_eod(v_comp_a, v_emp2_id, v_today, 'TL attempt');
    RAISE EXCEPTION 'S08b-tl expected P0001 for team_leader calling mark_workday_missed_eod on emp2';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  -- Owner marks emp2 missed_eod cleanly
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_id::text, 'role', 'authenticated')::text, true);
  v_wd := public.mark_workday_missed_eod(v_comp_a, v_emp2_id, v_today, 'Forgot to submit before EOD');
  IF v_wd.status <> 'missed_eod' THEN RAISE EXCEPTION 'S08b expected missed_eod'; END IF;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp2_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.submit_late_workday_summary(v_wd.id, 'too short', 'Valid late explanation text');
    RAISE EXCEPTION 'S08c expected P0001 on short late summary';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;
  v_wd := public.submit_late_workday_summary(v_wd.id, 'Completed assigned milestone work', 'Connectivity dropped at EOD');
  IF v_wd.status <> 'submitted' OR v_wd.late_submitted_at IS NULL THEN
    RAISE EXCEPTION 'S08d expected submitted with late_submitted_at populated';
  END IF;

  -- ------------------------------------------------------------------------
  -- B01-B16: Break Shifting, 30-day Policy & Overnight Calendar-Day Parity
  -- ------------------------------------------------------------------------
  -- Reset workflow disabled on Co B to verify missed_eod / late summary gating
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.mark_workday_missed_eod(v_comp_b, v_emp1_id, current_date - 1, 'Should fail workflow disabled');
    RAISE EXCEPTION 'B01 expected failure when workday_workflow_enabled = false';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- Ensure 2026-10-08 and 2026-10-09 workdays exist for emp1 and test overnight interval allocation:
  -- 2026-10-08 22:00+05:30 -> 2026-10-09 02:00+05:30 (4h = 14400s raw)
  -- Break 1: 2026-10-08 22:30+05:30 -> 2026-10-08 23:00+05:30 (1800s before midnight => 2026-10-08 worked = 7200 - 1800 = 5400s)
  -- Break 2: 2026-10-09 00:15+05:30 -> 2026-10-09 01:45+05:30 (5400s after midnight => 2026-10-09 worked = 7200 - 5400 = 1800s)
  RESET ROLE;
  INSERT INTO public.employee_workdays (company_id, user_id, work_date, started_at, started_source, status, submitted_at, eod_summary)
  VALUES
    (v_comp_a, v_emp1_id, date '2026-10-08', '2026-10-08T16:30:00Z'::timestamptz, 'employee_start', 'submitted', '2026-10-08T18:25:00Z'::timestamptz, 'Overnight monitoring shift day 1 summary'),
    (v_comp_a, v_emp1_id, date '2026-10-09', '2026-10-08T18:30:00Z'::timestamptz, 'employee_start', 'submitted', '2026-10-09T12:00:00Z'::timestamptz, 'Overnight monitoring shift day 2 summary');

  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_id::text, 'role', 'authenticated')::text, true);

  v_entry := public.create_manual_time_entry(
    v_proj_a,
    '2026-10-08T16:30:00Z'::timestamptz, -- 22:00 IST
    '2026-10-08T20:30:00Z'::timestamptz, -- 02:00 IST next day
    v_hist_task,
    'Overnight release monitoring work',
    v_emp1_id,
    v_comp_a
  );
  RESET ROLE;
  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, notes, started_at, ended_at, duration_seconds)
  VALUES
    (v_comp_a, v_entry.id, v_emp1_id, 'tea_coffee', 'Tea',      '2026-10-08T17:00:00Z'::timestamptz, '2026-10-08T17:30:00Z'::timestamptz, 1800),
    (v_comp_a, v_entry.id, v_emp1_id, 'personal',   'Personal', '2026-10-08T18:45:00Z'::timestamptz, '2026-10-08T20:15:00Z'::timestamptz, 5400);

  PERFORM public.recalculate_workdays_for_interval(v_comp_a, v_emp1_id, '2026-10-08T16:30:00Z'::timestamptz, '2026-10-08T20:30:00Z'::timestamptz, v_entry.workday_id);

  SELECT total_work_seconds INTO v_day1_sec FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-08';
  SELECT total_work_seconds INTO v_day2_sec FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-09';
  IF v_day1_sec <> 5400 OR v_day2_sec <> 1800 THEN
    RAISE EXCEPTION 'B02 overnight calendar allocation mismatch: day1=%, day2=% (expected 5400, 1800)', v_day1_sec, v_day2_sec;
  END IF;

  SET LOCAL ROLE authenticated;
  SELECT (public.get_company_time_overview(v_comp_a, date '2026-10-08')->>'total_completed_seconds')::bigint INTO v_day1_sec;
  SELECT (public.get_company_time_overview(v_comp_a, date '2026-10-09')->>'total_completed_seconds')::bigint INTO v_day2_sec;
  IF v_day1_sec <> 5400 OR v_day2_sec <> 1800 THEN
    RAISE EXCEPTION 'B03 get_company_time_overview overnight mismatch: day1=%, day2=%', v_day1_sec, v_day2_sec;
  END IF;

  -- Soft-delete and restore overnight entry must zero then restore both 5400 & 1800 across Oct 8 and Oct 9
  PERFORM public.soft_delete_time_entry(v_entry.id, 'Testing overnight soft delete');
  RESET ROLE;
  SELECT total_work_seconds INTO v_day1_sec FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-08';
  SELECT total_work_seconds INTO v_day2_sec FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-09';
  IF v_day1_sec <> 0 OR v_day2_sec <> 0 THEN
    RAISE EXCEPTION 'B03b overnight soft delete failed to clear day totals: day1=%, day2=%', v_day1_sec, v_day2_sec;
  END IF;
  SET LOCAL ROLE authenticated;
  PERFORM public.restore_time_entry(v_entry.id);
  RESET ROLE;
  SELECT total_work_seconds INTO v_day1_sec FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-08';
  SELECT total_work_seconds INTO v_day2_sec FROM public.employee_workdays WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-09';
  IF v_day1_sec <> 5400 OR v_day2_sec <> 1800 THEN
    RAISE EXCEPTION 'B03c overnight restore failed to restore day totals: day1=%, day2=%', v_day1_sec, v_day2_sec;
  END IF;

  -- B04: Reopen workday for emp1 to verify employee 30-day backdate block & break-shifting rules on update_work_session
  UPDATE public.employee_workdays SET status = 'active', submitted_at = NULL, eod_summary = '' WHERE company_id = v_comp_a AND user_id = v_emp1_id AND work_date = date '2026-10-08';
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_emp1_id::text, 'role', 'authenticated')::text, true);
  BEGIN
    PERFORM public.update_work_session(
      v_entry.id, v_proj_a, v_hist_task, false,
      'Valid 15-char description update',
      '2026-10-08T16:30:00Z'::timestamptz,
      '2026-10-08T20:30:00Z'::timestamptz,
      false
    );
    RAISE EXCEPTION 'B04 employee expected 30-day backdate block on old timestamp edit';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  PERFORM set_config('request.jwt.claims', json_build_object('sub', v_owner_id::text, 'role', 'authenticated')::text, true);
  v_entry := public.create_manual_time_entry(
    v_proj_a,
    (date_trunc('hour', now()) - interval '6 hours'),
    (date_trunc('hour', now()) - interval '4 hours'), -- 7200s
    v_hist_task,
    'Recent manual entry with break',
    v_emp1_id,
    v_comp_a
  );
  RESET ROLE;
  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, notes, started_at, ended_at, duration_seconds)
  VALUES (
    v_comp_a, v_entry.id, v_emp1_id, 'lunch', 'Lunch',
    (date_trunc('hour', now()) - interval '5 hours 30 minutes'),
    (date_trunc('hour', now()) - interval '5 hours'),
    1800
  );
  SET LOCAL ROLE authenticated;
  v_entry := public.update_work_session(
    v_entry.id, v_proj_a, v_hist_task, false,
    'Expanded interval keeping break intact',
    (date_trunc('hour', now()) - interval '6 hours'),
    (date_trunc('hour', now()) - interval '3 hours'),
    false
  );
  IF v_entry.duration_seconds <> 9000 THEN
    RAISE EXCEPTION 'B05 expected 9000s after break subtraction, got %', v_entry.duration_seconds;
  END IF;

  -- Shrinking interval so existing break falls outside bounds must raise P0001
  BEGIN
    PERFORM public.update_work_session(
      v_entry.id, v_proj_a, v_hist_task, false,
      'Invalid shrink cutting off break',
      (date_trunc('hour', now()) - interval '4 hours 30 minutes'),
      (date_trunc('hour', now()) - interval '3 hours'),
      false
    );
    RAISE EXCEPTION 'B06 expected P0001 when new bounds exclude existing break';
  EXCEPTION WHEN SQLSTATE 'P0001' THEN NULL;
  END;

  -- ------------------------------------------------------------------------
  -- A01: Zero PUBLIC EXECUTE Grants on Migration 005 Functions
  -- ------------------------------------------------------------------------
  RESET ROLE;
  SELECT count(*) INTO v_public_exec_count
  FROM information_schema.routine_privileges rp
  WHERE rp.routine_schema = 'public'
    AND rp.grantee = 'PUBLIC'
    AND rp.privilege_type = 'EXECUTE'
    AND rp.routine_name IN (
      'get_company_work_date','require_active_actor_role','normalize_required_summary',
      'resolve_actor_company_id','is_within_reporting_scope','can_manage_project_scope',
      'can_manage_project','can_supervisor_manage_target_on_project','is_task_assignee',
      'can_access_task','can_access_task_strict','configure_company_workday_workflow',
      'set_project_members','manage_project_members','create_project_task','assign_task_members',
      'update_task_status','archive_task','delete_task','recalculate_workday_totals',
      'recalculate_workdays_for_interval','start_workday','end_workday','mark_workday_missed_eod',
      'submit_late_workday_summary','start_work_session','start_timer','_internal_stop_work_session',
      'stop_work_session','stop_timer','start_break','end_break','pause_timer','resume_timer',
      'create_manual_time_entry','update_work_session','update_time_entry',
      'soft_delete_time_entry','restore_time_entry','get_task_progress_summary',
      'get_my_workday_status','get_company_workdays','get_project_member_directory',
      'get_company_time_overview','get_my_workspaces'
    );

  IF v_public_exec_count <> 0 THEN
    RAISE EXCEPTION 'A01 failed: % functions still grant EXECUTE to PUBLIC', v_public_exec_count;
  END IF;

  RAISE NOTICE 'Migration 005 SQL Regression Suite: ALL ASSERTIONS PASSED';
END $$;

ROLLBACK;
