-- ============================================================================
-- Tymvex Workspace — Migration 005 Concurrency & Lock-Wait Verification Suite
-- ============================================================================
-- Status: Specified for two-session staging psql execution (NOT auto-run).
--
-- Purpose:
--   Provides self-contained fixture setup, deterministic two-session races
--   with pg_stat_activity / pg_blocking_pids() lock-wait inspection, and
--   exception-safe teardown restoring triggers and deleting temporary records.
-- ============================================================================

-- ============================================================================
-- PART 0: Self-Contained Concurrency Fixture Setup (Run once before races)
-- ============================================================================
DO $$
DECLARE
  v_owner uuid := '11111111-1111-4111-8111-111111110001';
  v_mgr   uuid := '11111111-1111-4111-8111-111111110002';
  v_tl    uuid := '11111111-1111-4111-8111-111111110003';
  v_emp1  uuid := '11111111-1111-4111-8111-111111110004';
  v_emp2  uuid := '11111111-1111-4111-8111-111111110005';
  v_comp  uuid := '22222222-2222-4222-8222-222222220001';
  v_proj  uuid := '33333333-3333-4333-8333-333333330001';
  v_task  uuid := '44444444-4444-4444-8444-444444440001';
BEGIN
  IF to_regclass('auth.users') IS NOT NULL THEN
    INSERT INTO auth.users (id, email, raw_user_meta_data, created_at, updated_at)
    VALUES
      (v_owner, 'conc-owner@test.local', '{"full_name":"Conc Owner"}'::jsonb, now(), now()),
      (v_mgr,   'conc-mgr@test.local',   '{"full_name":"Conc Mgr"}'::jsonb,   now(), now()),
      (v_tl,    'conc-tl@test.local',    '{"full_name":"Conc TL"}'::jsonb,    now(), now()),
      (v_emp1,  'conc-emp1@test.local',  '{"full_name":"Conc Emp1"}'::jsonb,  now(), now()),
      (v_emp2,  'conc-emp2@test.local',  '{"full_name":"Conc Emp2"}'::jsonb,  now(), now())
    ON CONFLICT (id) DO NOTHING;
  END IF;

  INSERT INTO public.profiles (id, email, full_name, role, status)
  VALUES
    (v_owner, 'conc-owner@test.local', 'Conc Owner', 'admin', 'active'),
    (v_mgr,   'conc-mgr@test.local',   'Conc Mgr',   'employee', 'active'),
    (v_tl,    'conc-tl@test.local',    'Conc TL',    'employee', 'active'),
    (v_emp1,  'conc-emp1@test.local',  'Conc Emp1',  'employee', 'active'),
    (v_emp2,  'conc-emp2@test.local',  'Conc Emp2',  'employee', 'active')
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.companies (id, name, slug, owner_user_id, timezone, status, workday_workflow_enabled)
  VALUES (v_comp, 'Concurrency Co', 'conc-co-005', v_owner, 'Asia/Kolkata', 'active', true)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.company_modules (company_id, module_key, is_enabled)
  VALUES (v_comp, 'core_time', true)
  ON CONFLICT (company_id, module_key) DO UPDATE SET is_enabled = true;

  INSERT INTO public.company_memberships (company_id, user_id, role, status)
  VALUES
    (v_comp, v_owner, 'owner', 'active'),
    (v_comp, v_mgr,   'manager', 'active'),
    (v_comp, v_tl,    'team_leader', 'active'),
    (v_comp, v_emp1,  'employee', 'active'),
    (v_comp, v_emp2,  'employee', 'active')
  ON CONFLICT (company_id, user_id) DO NOTHING;

  INSERT INTO public.employee_records (company_id, membership_id, user_id, manager_user_id, team_leader_user_id)
  SELECT cm.company_id, cm.id, cm.user_id,
    CASE WHEN cm.user_id IN (v_emp1, v_tl) THEN v_mgr ELSE NULL END,
    CASE WHEN cm.user_id = v_emp2 THEN v_tl ELSE NULL END
  FROM public.company_memberships cm
  WHERE cm.company_id = v_comp AND cm.user_id IN (v_emp1, v_emp2, v_tl)
  ON CONFLICT (company_id, user_id) DO UPDATE
    SET manager_user_id = EXCLUDED.manager_user_id, team_leader_user_id = EXCLUDED.team_leader_user_id;

  INSERT INTO public.projects (id, company_id, name, color, status, created_by)
  VALUES (v_proj, v_comp, 'Conc Project', '#2563EB', 'active', v_owner)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.project_members (company_id, project_id, user_id)
  VALUES (v_comp, v_proj, v_mgr), (v_comp, v_proj, v_tl), (v_comp, v_proj, v_emp1), (v_comp, v_proj, v_emp2)
  ON CONFLICT DO NOTHING;

  INSERT INTO public.tasks (id, company_id, project_id, title, description, status, priority, created_by)
  VALUES (v_task, v_comp, v_proj, 'Conc Task', 'Concurrency target', 'todo', 'medium', v_owner)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.task_assignees (company_id, task_id, project_id, user_id, assignee_role, assigned_by)
  VALUES (v_comp, v_task, v_proj, v_emp1, 'primary', v_owner)
  ON CONFLICT (task_id, user_id) DO NOTHING;
END $$;

-- ============================================================================
-- PART 1: Two-Session Lock-Wait Inspection Query (Run from Session C observer)
-- ============================================================================
-- SELECT
--   a.pid,
--   a.state,
--   a.wait_event_type,
--   a.wait_event,
--   pg_blocking_pids(a.pid) AS blocking_pids,
--   left(a.query, 120) AS query_preview
-- FROM pg_stat_activity a
-- WHERE a.datname = current_database()
--   AND a.pid <> pg_backend_pid()
--   AND array_length(pg_blocking_pids(a.pid), 1) > 0;

-- ============================================================================
-- PART 2: Seven Deterministic Two-Session Races
-- ============================================================================

-- RACE 1: Concurrent start_workday(v_comp) by emp1 -> idempotent single row
-- Session A:
--   BEGIN;
--   SELECT set_config('request.jwt.claims', '{"sub":"11111111-1111-4111-8111-111111110004","role":"authenticated"}', true);
--   SELECT id FROM public.start_workday('22222222-2222-4222-8222-222222220001');
-- Session B (while A holds txn):
--   BEGIN;
--   SELECT set_config('request.jwt.claims', '{"sub":"11111111-1111-4111-8111-111111110004","role":"authenticated"}', true);
--   SELECT id FROM public.start_workday('22222222-2222-4222-8222-222222220001'); -- blocks on advisory_xact_lock('workday_user')
-- Observer Session C confirms pg_blocking_pids(B) = {A.pid}.
-- Session A COMMIT; -> Session B returns identical workday.id; count(*) for (company_id, user_id, work_date) = 1.

-- RACE 2: Concurrent set_project_members(v_proj) by mgr ({mgr, emp1}) and tl ({tl, emp2})
-- Session A (mgr):
--   BEGIN;
--   SELECT set_config('request.jwt.claims', '{"sub":"11111111-1111-4111-8111-111111110002","role":"authenticated"}', true);
--   SELECT public.set_project_members('33333333-3333-4333-8333-333333330001', ARRAY['11111111-1111-4111-8111-111111110002','11111111-1111-4111-8111-111111110004']::uuid[]);
-- Session B (tl):
--   BEGIN;
--   SELECT set_config('request.jwt.claims', '{"sub":"11111111-1111-4111-8111-111111110003","role":"authenticated"}', true);
--   SELECT public.set_project_members('33333333-3333-4333-8333-333333330001', ARRAY['11111111-1111-4111-8111-111111110003','11111111-1111-4111-8111-111111110005']::uuid[]);
-- Verify pg_blocking_pids shows advisory_xact_lock('project_members') serialization.
-- Commit A, commit B. Assert final project_members contains {mgr, emp1, tl, emp2} (neither scope overwrote the other)
-- and audit_logs records scoped member_ids only.

-- RACE 3: Concurrent assign_task_members(v_task) vs delete_task(v_task)
-- Session A: BEGIN; owner updates task assignees -> holds advisory_xact_lock('task_assign')
-- Session B: BEGIN; owner calls delete_task(v_task) -> blocks on task row / lock; after A commits, B deletes task cleanly or raises Task not found.

-- RACE 4: Concurrent start_work_session(emp1) twice -> advisory_xact_lock('workday_user') prevents two running entries; B raises P0001.

-- RACE 5: Concurrent end_workday(emp1) vs start_work_session(emp1)
-- Session A: start_work_session(emp1) -> Commit A -> Session B end_workday fails with running session P0001;
-- Reverse order: Session A end_workday -> Commit A -> Session B start_work_session fails with Already submitted P0001.

-- RACE 6: Concurrent start_break(entry) vs end_workday(emp1) -> advisory_xact_lock('workday_user') serializes; end_workday rejects open break.

-- RACE 7: Concurrent update_work_session(entry) shifting break timestamps vs pause_timer(entry) -> advisory_xact_lock serializes without torn duration_seconds.

-- ============================================================================
-- PART 3: Exception-Safe Concurrency Teardown
-- ============================================================================
DO $$
DECLARE
  v_comp uuid := '22222222-2222-4222-8222-222222220001';
  v_users uuid[] := ARRAY[
    '11111111-1111-4111-8111-111111110001'::uuid,
    '11111111-1111-4111-8111-111111110002'::uuid,
    '11111111-1111-4111-8111-111111110003'::uuid,
    '11111111-1111-4111-8111-111111110004'::uuid,
    '11111111-1111-4111-8111-111111110005'::uuid
  ];
BEGIN
  BEGIN
    ALTER TABLE public.employee_workdays DISABLE TRIGGER trg_employee_workdays_no_delete;
    ALTER TABLE public.task_assignment_history DISABLE TRIGGER trg_task_assignment_history_immutable;
    ALTER TABLE public.audit_logs DISABLE TRIGGER trg_audit_logs_append_only;

    DELETE FROM public.break_sessions WHERE company_id = v_comp;
    DELETE FROM public.time_entries WHERE company_id = v_comp;
    DELETE FROM public.employee_workdays WHERE company_id = v_comp;
    DELETE FROM public.task_assignment_history WHERE company_id = v_comp;
    DELETE FROM public.task_assignees WHERE company_id = v_comp;
    DELETE FROM public.tasks WHERE company_id = v_comp;
    DELETE FROM public.project_members WHERE project_id = '33333333-3333-4333-8333-333333330001'::uuid;
    DELETE FROM public.projects WHERE company_id = v_comp;
    DELETE FROM public.audit_logs WHERE company_id = v_comp;
    DELETE FROM public.employee_records WHERE company_id = v_comp;
    DELETE FROM public.company_memberships WHERE company_id = v_comp;
    DELETE FROM public.company_modules WHERE company_id = v_comp;
    DELETE FROM public.companies WHERE id = v_comp;
    DELETE FROM public.profiles WHERE id = ANY(v_users);

    IF to_regclass('auth.users') IS NOT NULL THEN
      DELETE FROM auth.users WHERE id = ANY(v_users);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    -- Always re-enable protection triggers even if teardown raises
    ALTER TABLE public.employee_workdays ENABLE TRIGGER trg_employee_workdays_no_delete;
    ALTER TABLE public.task_assignment_history ENABLE TRIGGER trg_task_assignment_history_immutable;
    ALTER TABLE public.audit_logs ENABLE TRIGGER trg_audit_logs_append_only;
    RAISE;
  END;

  ALTER TABLE public.employee_workdays ENABLE TRIGGER trg_employee_workdays_no_delete;
  ALTER TABLE public.task_assignment_history ENABLE TRIGGER trg_task_assignment_history_immutable;
  ALTER TABLE public.audit_logs ENABLE TRIGGER trg_audit_logs_append_only;
END $$;
