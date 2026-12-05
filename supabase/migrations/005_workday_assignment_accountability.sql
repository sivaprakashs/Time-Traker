-- ============================================================================
-- Migration 005: Workday Lifecycle, Project & Task Assignment Accountability
-- Target Engine: PostgreSQL 17 (Supabase)
-- Compatibility: Builds on Migrations 001, 002, 003, and 004
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Schema Extensions, Composite Foreign Keys, Indexes & Idempotent Backfill
-- ----------------------------------------------------------------------------

-- 1a. Per-company opt-in workflow flag (safe zero-downtime default = false)
ALTER TABLE public.companies
  ADD COLUMN IF NOT EXISTS workday_workflow_enabled boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS workday_workflow_updated_at timestamptz,
  ADD COLUMN IF NOT EXISTS workday_workflow_updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL;

-- 1b. Employee Workdays (1 row per company/employee/date; nullable started_at avoids fabrication)
CREATE TABLE IF NOT EXISTS public.employee_workdays (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  work_date date NOT NULL,
  status text NOT NULL DEFAULT 'active'
    CHECK (status IN ('active', 'submitted', 'missed_eod')),
  started_at timestamptz,
  started_source text NOT NULL DEFAULT 'employee_start'
    CHECK (started_source IN ('employee_start', 'admin_manual_entry', 'missed_eod_backfill', 'legacy_backfill')),
  submitted_at timestamptz,
  eod_summary text NOT NULL DEFAULT '',
  total_work_seconds integer NOT NULL DEFAULT 0 CHECK (total_work_seconds >= 0),
  total_break_seconds integer NOT NULL DEFAULT 0 CHECK (total_break_seconds >= 0),
  missed_marked_at timestamptz,
  missed_marked_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  missed_reason text NOT NULL DEFAULT '',
  late_submitted_at timestamptz,
  late_submission_note text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT employee_workdays_company_user_date_key UNIQUE (company_id, user_id, work_date),
  CONSTRAINT employee_workdays_company_user_fkey
    FOREIGN KEY (company_id, user_id)
    REFERENCES public.company_memberships(company_id, user_id)
    ON DELETE RESTRICT,
  CONSTRAINT employee_workdays_started_at_check CHECK (
    (started_source = 'employee_start' AND started_at IS NOT NULL)
    OR (started_source IN ('admin_manual_entry', 'missed_eod_backfill', 'legacy_backfill'))
  ),
  CONSTRAINT employee_workdays_submitted_consistency CHECK (
    (status = 'submitted' AND submitted_at IS NOT NULL AND length(trim(eod_summary)) >= 15)
    OR (status <> 'submitted' AND submitted_at IS NULL)
  ),
  CONSTRAINT employee_workdays_missed_consistency CHECK (
    (status = 'missed_eod' AND missed_marked_at IS NOT NULL AND missed_marked_by IS NOT NULL)
    OR (status <> 'missed_eod')
  )
);

CREATE INDEX IF NOT EXISTS idx_employee_workdays_company_date_status
  ON public.employee_workdays (company_id, work_date DESC, status);

CREATE INDEX IF NOT EXISTS idx_employee_workdays_company_user_date
  ON public.employee_workdays (company_id, user_id, work_date DESC);

-- 1c. Link time_entries to employee_workdays
ALTER TABLE public.time_entries
  ADD COLUMN IF NOT EXISTS workday_id uuid REFERENCES public.employee_workdays(id) ON DELETE SET NULL;

CREATE INDEX IF NOT EXISTS idx_time_entries_workday_id
  ON public.time_entries (workday_id)
  WHERE deleted_at IS NULL AND workday_id IS NOT NULL;

-- 1d. Upgrade tasks (adds blocked + archived accountability fields; ensures 002 composite key)
ALTER TABLE public.tasks
  ADD COLUMN IF NOT EXISTS priority text NOT NULL DEFAULT 'medium',
  ADD COLUMN IF NOT EXISTS due_date date,
  ADD COLUMN IF NOT EXISTS estimated_minutes integer,
  ADD COLUMN IF NOT EXISTS blocked_reason text NOT NULL DEFAULT '',
  ADD COLUMN IF NOT EXISTS blocked_at timestamptz,
  ADD COLUMN IF NOT EXISTS blocked_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS archived_at timestamptz,
  ADD COLUMN IF NOT EXISTS archived_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL;

ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_status_check;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_status_check CHECK (status IN ('todo', 'in_progress', 'blocked', 'done', 'archived'));

ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_priority_check;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_priority_check CHECK (priority IN ('low', 'medium', 'high', 'urgent'));

ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_estimated_minutes_check;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_estimated_minutes_check CHECK (estimated_minutes IS NULL OR estimated_minutes > 0);

ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_blocked_consistency_check;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_blocked_consistency_check CHECK (
    (status = 'blocked' AND length(trim(blocked_reason)) > 0 AND blocked_at IS NOT NULL)
    OR (status <> 'blocked')
  );

ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_archived_consistency_check;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_archived_consistency_check CHECK (
    (status = 'archived' AND archived_at IS NOT NULL)
    OR (status <> 'archived' AND archived_at IS NULL AND archived_by IS NULL)
  );

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conrelid = 'public.tasks'::regclass
      AND conname = 'tasks_company_project_id_key'
  ) THEN
    ALTER TABLE public.tasks
      ADD CONSTRAINT tasks_company_project_id_key UNIQUE (company_id, project_id, id);
  END IF;
END;
$$;

-- 1e. Task Assignees & Immutable Assignment History
CREATE TABLE IF NOT EXISTS public.task_assignees (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL,
  task_id uuid NOT NULL,
  project_id uuid NOT NULL,
  user_id uuid NOT NULL,
  assignee_role text NOT NULL DEFAULT 'secondary' CHECK (assignee_role IN ('primary', 'secondary')),
  assigned_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  assigned_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT task_assignees_task_user_key UNIQUE (task_id, user_id),
  CONSTRAINT task_assignees_company_project_task_fkey
    FOREIGN KEY (company_id, project_id, task_id)
    REFERENCES public.tasks(company_id, project_id, id)
    ON DELETE CASCADE,
  CONSTRAINT task_assignees_company_user_fkey
    FOREIGN KEY (company_id, user_id)
    REFERENCES public.company_memberships(company_id, user_id)
    ON DELETE RESTRICT
);

CREATE UNIQUE INDEX IF NOT EXISTS uq_task_assignees_one_primary
  ON public.task_assignees (task_id)
  WHERE assignee_role = 'primary';

CREATE INDEX IF NOT EXISTS idx_task_assignees_company_user
  ON public.task_assignees (company_id, user_id, task_id);

CREATE INDEX IF NOT EXISTS idx_task_assignees_project_user
  ON public.task_assignees (project_id, user_id);

CREATE TABLE IF NOT EXISTS public.task_assignment_history (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE CASCADE,
  task_id uuid NOT NULL,
  project_id uuid NOT NULL,
  task_title_snapshot text NOT NULL DEFAULT '',
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  action text NOT NULL CHECK (
    action IN (
      'assigned_primary',
      'assigned_secondary',
      'promoted_primary',
      'demoted_secondary',
      'unassigned',
      'backfilled_primary',
      'task_deleted'
    )
  ),
  previous_role text CHECK (previous_role IS NULL OR previous_role IN ('primary', 'secondary')),
  new_role text CHECK (new_role IS NULL OR new_role IN ('primary', 'secondary')),
  changed_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  note text NOT NULL DEFAULT '',
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_task_assignment_history_company_task
  ON public.task_assignment_history (company_id, task_id, created_at DESC);

CREATE INDEX IF NOT EXISTS idx_task_assignment_history_company_user
  ON public.task_assignment_history (company_id, user_id, created_at DESC);

-- 1f. Idempotent Pre-005 Task Backfill (fails loudly if no active member exists)
DO $$
DECLARE
  v_task record;
  v_primary_uid uuid;
  v_owner_uid uuid;
BEGIN
  FOR v_task IN
    SELECT t.id, t.company_id, t.project_id, t.title, t.created_by
    FROM public.tasks t
    WHERE NOT EXISTS (
      SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = t.id
    )
    ORDER BY t.created_at ASC, t.id ASC
  LOOP
    v_primary_uid := NULL;

    IF v_task.created_by IS NOT NULL AND EXISTS (
      SELECT 1 FROM public.company_memberships cm
      JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = v_task.company_id
        AND cm.user_id = v_task.created_by
        AND cm.status = 'active'
        AND pr.status = 'active'
    ) THEN
      v_primary_uid := v_task.created_by;
    END IF;

    IF v_primary_uid IS NULL THEN
      SELECT pm.user_id INTO v_primary_uid
      FROM public.project_members pm
      JOIN public.company_memberships cm
        ON cm.company_id = pm.company_id AND cm.user_id = pm.user_id
      JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE pm.project_id = v_task.project_id
        AND pm.company_id = v_task.company_id
        AND cm.status = 'active'
        AND pr.status = 'active'
      ORDER BY pm.created_at ASC, pm.user_id ASC
      LIMIT 1;
    END IF;

    IF v_primary_uid IS NULL THEN
      SELECT c.owner_user_id INTO v_owner_uid
      FROM public.companies c WHERE c.id = v_task.company_id;

      IF v_owner_uid IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.company_memberships cm
        JOIN public.profiles pr ON pr.id = cm.user_id
        WHERE cm.company_id = v_task.company_id
          AND cm.user_id = v_owner_uid
          AND cm.status = 'active'
          AND pr.status = 'active'
      ) THEN
        v_primary_uid := v_owner_uid;
      END IF;
    END IF;

    IF v_primary_uid IS NULL THEN
      SELECT cm.user_id INTO v_primary_uid
      FROM public.company_memberships cm
      JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = v_task.company_id
        AND cm.status = 'active'
        AND pr.status = 'active'
      ORDER BY
        CASE cm.role
          WHEN 'owner' THEN 0
          WHEN 'admin' THEN 1
          WHEN 'manager' THEN 2
          WHEN 'team_leader' THEN 3
          ELSE 4
        END,
        cm.created_at ASC,
        cm.user_id ASC
      LIMIT 1;
    END IF;

    IF v_primary_uid IS NULL THEN
      RAISE EXCEPTION 'Migration 005 backfill failed: task % (company %, project %) has no eligible active company member for primary assignment.',
        v_task.id, v_task.company_id, v_task.project_id
        USING ERRCODE = 'P0001';
    END IF;

    INSERT INTO public.project_members (company_id, project_id, user_id, assigned_by)
    VALUES (v_task.company_id, v_task.project_id, v_primary_uid, v_primary_uid)
    ON CONFLICT (project_id, user_id) DO NOTHING;

    INSERT INTO public.task_assignees (company_id, task_id, project_id, user_id, assignee_role, assigned_by)
    VALUES (v_task.company_id, v_task.id, v_task.project_id, v_primary_uid, 'primary', v_primary_uid)
    ON CONFLICT (task_id, user_id) DO NOTHING;

    IF NOT EXISTS (
      SELECT 1 FROM public.task_assignment_history h
      WHERE h.task_id = v_task.id
        AND h.user_id = v_primary_uid
        AND h.action = 'backfilled_primary'
    ) THEN
      INSERT INTO public.task_assignment_history (
        company_id, task_id, project_id, task_title_snapshot,
        user_id, action, previous_role, new_role, changed_by, note
      )
      VALUES (
        v_task.company_id, v_task.id, v_task.project_id, COALESCE(v_task.title, ''),
        v_primary_uid, 'backfilled_primary', NULL, 'primary', v_primary_uid,
        'Migration 005 initial primary assignee backfill'
      );
    END IF;
  END LOOP;
END;
$$;

-- ----------------------------------------------------------------------------
-- 2. Helper Functions & Integrity Triggers
-- ----------------------------------------------------------------------------

-- 2a. Company-local calendar work date resolver (SECURITY INVOKER; closes JWT claim spoofing)
CREATE OR REPLACE FUNCTION public.get_company_work_date(
  p_company_id uuid,
  p_ts timestamptz DEFAULT now()
)
RETURNS date
LANGUAGE plpgsql
STABLE
SECURITY INVOKER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_jwt_role text;
  v_is_service_caller boolean := false;
  v_tz text;
  v_company_status text;
BEGIN
  IF p_company_id IS NULL THEN
    RAISE EXCEPTION 'Company ID is required.' USING ERRCODE = 'P0001';
  END IF;

  v_jwt_role := COALESCE(
    NULLIF(current_setting('request.jwt.claim.role', true), ''),
    NULLIF((NULLIF(current_setting('request.jwt.claims', true), '')::jsonb ->> 'role'), ''),
    ''
  );

  v_is_service_caller := (
    (pg_has_role(current_user, 'service_role', 'MEMBER') OR current_user IN ('postgres', 'supabase_admin'))
    AND v_actor_id IS NULL
    AND v_jwt_role IN ('', 'service_role')
  );

  IF NOT v_is_service_caller THEN
    IF v_actor_id IS NULL THEN
      RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001';
    END IF;

    IF NOT EXISTS (
      SELECT 1 FROM public.profiles p WHERE p.id = v_actor_id AND p.status = 'active'
    ) THEN
      RAISE EXCEPTION 'Active user profile is required.' USING ERRCODE = 'P0001';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.company_memberships cm
      JOIN public.companies c ON c.id = cm.company_id
      WHERE cm.company_id = p_company_id
        AND cm.user_id = v_actor_id
        AND cm.status = 'active'
        AND c.status = 'active'
    ) THEN
      RAISE EXCEPTION 'Active company membership is required.' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  SELECT c.timezone, c.status INTO v_tz, v_company_status
  FROM public.companies c WHERE c.id = p_company_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Company not found.' USING ERRCODE = 'P0001';
  END IF;
  IF v_company_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'Company workspace is not active.' USING ERRCODE = 'P0001';
  END IF;

  IF v_tz IS NULL OR length(trim(v_tz)) = 0 OR NOT EXISTS (
    SELECT 1 FROM pg_timezone_names tn WHERE tn.name = v_tz
  ) THEN
    v_tz := 'Asia/Kolkata';
  END IF;

  RETURN (COALESCE(p_ts, now()) AT TIME ZONE v_tz)::date;
END;
$$;

-- 2b. Centralized active profile + active company + active membership + non-null role validator
CREATE OR REPLACE FUNCTION public.require_active_actor_role(
  p_company_id uuid,
  p_actor_id uuid DEFAULT auth.uid()
)
RETURNS text
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_role text;
BEGIN
  IF p_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p WHERE p.id = p_actor_id AND p.status = 'active'
  ) THEN
    RAISE EXCEPTION 'Active user profile is required.' USING ERRCODE = 'P0001';
  END IF;

  SELECT cm.role INTO v_role
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  WHERE cm.company_id = p_company_id
    AND cm.user_id = p_actor_id
    AND cm.status = 'active'
    AND c.status = 'active';

  IF NOT FOUND OR v_role IS NULL THEN
    RAISE EXCEPTION 'Active membership in this company is required.' USING ERRCODE = 'P0001';
  END IF;

  RETURN v_role;
END;
$$;

-- 2c. Shared 15-character trimmed summary minimum validator
CREATE OR REPLACE FUNCTION public.normalize_required_summary(
  p_text text,
  p_label text DEFAULT 'Work session summary',
  p_min_len integer DEFAULT 15
)
RETURNS text
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v_clean text := trim(COALESCE(p_text, ''));
BEGIN
  IF length(v_clean) < p_min_len THEN
    RAISE EXCEPTION '% must be at least % characters after trimming whitespace (got %).',
      p_label, p_min_len, length(v_clean)
      USING ERRCODE = 'P0001';
  END IF;

  RETURN v_clean;
END;
$$;

-- 2d. Multi-company explicit resolution helper (active companies only)
CREATE OR REPLACE FUNCTION public.resolve_actor_company_id(
  p_actor_id uuid,
  p_company_id uuid DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_cnt integer := 0;
  v_resolved uuid;
BEGIN
  IF p_company_id IS NOT NULL THEN
    RETURN p_company_id;
  END IF;

  SELECT COUNT(*)::integer, (array_agg(cm.company_id ORDER BY cm.created_at ASC))[1]
  INTO v_cnt, v_resolved
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  WHERE cm.user_id = p_actor_id
    AND cm.status = 'active'
    AND c.status = 'active';

  IF v_cnt = 0 OR v_resolved IS NULL THEN
    RAISE EXCEPTION 'Active company membership required.' USING ERRCODE = 'P0001';
  END IF;

  IF v_cnt > 1 THEN
    RAISE EXCEPTION 'Multiple active company memberships found; company_id must be specified explicitly.'
      USING ERRCODE = 'P0001';
  END IF;

  RETURN v_resolved;
END;
$$;

-- 2e. Calendar-day-consistent workday totals recalculation
--     Uses Migration 004's exact calendar-day window allocation for completed entries so
--     employee_workdays, get_daily_working_summary(), get_company_workdays(), and
--     get_company_time_overview() agree 100% even across overnight midnight-spanning sessions.
CREATE OR REPLACE FUNCTION public.recalculate_workday_totals(p_workday_id uuid)
RETURNS public.employee_workdays
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_wd public.employee_workdays;
  v_tz text := 'Asia/Kolkata';
  v_day_start timestamptz;
  v_day_end timestamptz;
  v_work_seconds integer := 0;
  v_break_seconds integer := 0;
  v_updated public.employee_workdays;
BEGIN
  IF p_workday_id IS NULL THEN
    RETURN NULL;
  END IF;

  SELECT * INTO v_wd
  FROM public.employee_workdays
  WHERE id = p_workday_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  SELECT COALESCE(NULLIF(trim(c.timezone), ''), 'Asia/Kolkata')
  INTO v_tz
  FROM public.companies c
  WHERE c.id = v_wd.company_id;

  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names tn WHERE tn.name = v_tz) THEN
    v_tz := 'Asia/Kolkata';
  END IF;

  v_day_start := (v_wd.work_date::timestamp AT TIME ZONE v_tz);
  v_day_end   := ((v_wd.work_date + 1)::timestamp AT TIME ZONE v_tz);

  WITH day_entries AS (
    SELECT
      te.id,
      te.started_at,
      GREATEST(te.started_at, te.ended_at) AS effective_end,
      te.duration_seconds,
      COALESCE((
        SELECT SUM(GREATEST(0, floor(extract(epoch FROM (bs.ended_at - bs.started_at)))::bigint))
        FROM public.break_sessions bs
        WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
      ), 0) AS entry_total_breaks,
      GREATEST(0, floor(extract(epoch FROM (GREATEST(te.started_at, te.ended_at) - te.started_at)))::bigint) AS entry_total_elapsed,
      GREATEST(0, floor(extract(epoch FROM (LEAST(GREATEST(te.started_at, te.ended_at), v_day_end) - GREATEST(te.started_at, v_day_start))))::bigint) AS slice_elapsed,
      CASE
        WHEN te.started_at >= v_day_start AND GREATEST(te.started_at, te.ended_at) <= v_day_end THEN
          COALESCE((
            SELECT SUM(bs.duration_seconds::bigint)
            FROM public.break_sessions bs
            WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
          ), 0)
        ELSE
          COALESCE((
            SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(bs.ended_at, v_day_end) - GREATEST(bs.started_at, v_day_start))))::bigint))
            FROM public.break_sessions bs
            WHERE bs.time_entry_id = te.id
              AND bs.deleted_at IS NULL
              AND bs.ended_at IS NOT NULL
              AND bs.started_at < v_day_end
              AND bs.ended_at > v_day_start
          ), 0)
      END AS slice_breaks
    FROM public.time_entries te
    WHERE te.company_id = v_wd.company_id
      AND te.user_id = v_wd.user_id
      AND te.deleted_at IS NULL
      AND te.status = 'completed'
      AND (
        (te.started_at IS NOT NULL AND te.ended_at IS NOT NULL AND te.started_at < v_day_end AND GREATEST(te.started_at, te.ended_at) > v_day_start)
        OR (te.started_at IS NULL AND te.workday_id = v_wd.id)
      )
  ),
  allocated AS (
    SELECT
      de.slice_breaks,
      CASE
        WHEN de.started_at IS NULL THEN de.duration_seconds::bigint
        WHEN de.started_at >= v_day_start AND de.effective_end <= v_day_end THEN de.duration_seconds::bigint
        WHEN GREATEST(0::bigint, de.entry_total_elapsed - de.entry_total_breaks) <= de.duration_seconds::bigint + 2 THEN
          LEAST(de.duration_seconds::bigint, GREATEST(0::bigint, de.slice_elapsed - de.slice_breaks))
        ELSE
          LEAST(
            de.duration_seconds::bigint,
            round(
              (de.duration_seconds::numeric * GREATEST(0::bigint, de.slice_elapsed - de.slice_breaks)::numeric)
              / GREATEST(1::bigint, de.entry_total_elapsed - de.entry_total_breaks)::numeric
            )::bigint
          )
      END AS slice_net_seconds
    FROM day_entries de
  )
  SELECT
    COALESCE(SUM(a.slice_net_seconds), 0)::integer,
    COALESCE(SUM(a.slice_breaks), 0)::integer
  INTO v_work_seconds, v_break_seconds
  FROM allocated a;

  UPDATE public.employee_workdays
  SET total_work_seconds = v_work_seconds,
      total_break_seconds = v_break_seconds
  WHERE id = p_workday_id
  RETURNING * INTO v_updated;

  RETURN v_updated;
END;
$$;

-- Helper: Recalculate all existing employee_workdays rows overlapping an entry's date range or ID
CREATE OR REPLACE FUNCTION public.recalculate_workdays_for_interval(
  p_company_id uuid,
  p_user_id uuid,
  p_start_ts timestamptz,
  p_end_ts timestamptz,
  p_fallback_workday_id uuid DEFAULT NULL
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_tz text := 'Asia/Kolkata';
  v_d_start date;
  v_d_end date;
  v_wd_id uuid;
BEGIN
  IF p_company_id IS NULL OR p_user_id IS NULL THEN
    RETURN;
  END IF;

  SELECT COALESCE(NULLIF(trim(c.timezone), ''), 'Asia/Kolkata')
  INTO v_tz FROM public.companies c WHERE c.id = p_company_id;
  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names tn WHERE tn.name = v_tz) THEN
    v_tz := 'Asia/Kolkata';
  END IF;

  IF p_start_ts IS NOT NULL AND p_end_ts IS NOT NULL THEN
    v_d_start := (p_start_ts AT TIME ZONE v_tz)::date;
    v_d_end   := (GREATEST(p_start_ts, p_end_ts) AT TIME ZONE v_tz)::date;
  ELSIF p_start_ts IS NOT NULL THEN
    v_d_start := (p_start_ts AT TIME ZONE v_tz)::date;
    v_d_end   := v_d_start;
  END IF;

  FOR v_wd_id IN
    SELECT ew.id
    FROM public.employee_workdays ew
    WHERE ew.company_id = p_company_id
      AND ew.user_id = p_user_id
      AND (
        ew.id = p_fallback_workday_id
        OR (v_d_start IS NOT NULL AND ew.work_date BETWEEN v_d_start AND v_d_end)
      )
    ORDER BY ew.work_date ASC
  LOOP
    PERFORM public.recalculate_workday_totals(v_wd_id);
  END LOOP;
END;
$$;

-- 2f. Hierarchy & Scope Helpers (active company/profile/member checked, NULL-role safe)
CREATE OR REPLACE FUNCTION public.is_within_reporting_scope(
  p_company_id uuid,
  p_actor_id uuid,
  p_target_user_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_role text;
  v_target_role text;
BEGIN
  IF p_company_id IS NULL OR p_actor_id IS NULL OR p_target_user_id IS NULL THEN
    RETURN false;
  END IF;

  SELECT cm.role INTO v_actor_role
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = p_company_id AND cm.user_id = p_actor_id
    AND cm.status = 'active' AND c.status = 'active' AND pr.status = 'active';
  IF NOT FOUND OR v_actor_role IS NULL THEN RETURN false; END IF;

  SELECT cm.role INTO v_target_role
  FROM public.company_memberships cm
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = p_company_id AND cm.user_id = p_target_user_id
    AND cm.status = 'active' AND pr.status = 'active';
  IF NOT FOUND OR v_target_role IS NULL THEN RETURN false; END IF;

  IF v_actor_role IN ('owner', 'admin') THEN RETURN true; END IF;
  IF p_actor_id = p_target_user_id THEN RETURN true; END IF;

  IF v_actor_role = 'manager' THEN
    RETURN v_target_role IN ('team_leader', 'employee')
      AND EXISTS (
        SELECT 1 FROM public.employee_records er
        WHERE er.company_id = p_company_id AND er.user_id = p_target_user_id AND er.manager_user_id = p_actor_id
      );
  END IF;

  IF v_actor_role = 'team_leader' THEN
    RETURN v_target_role = 'employee'
      AND EXISTS (
        SELECT 1 FROM public.employee_records er
        WHERE er.company_id = p_company_id AND er.user_id = p_target_user_id AND er.team_leader_user_id = p_actor_id
      );
  END IF;

  RETURN false;
END;
$$;

CREATE OR REPLACE FUNCTION public.can_manage_project_scope(
  p_project_id uuid,
  p_actor_id uuid DEFAULT auth.uid()
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project public.projects;
  v_actor_role text;
BEGIN
  IF p_project_id IS NULL OR p_actor_id IS NULL THEN RETURN false; END IF;

  SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id;
  IF NOT FOUND THEN RETURN false; END IF;

  SELECT cm.role INTO v_actor_role
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = v_project.company_id AND cm.user_id = p_actor_id
    AND cm.status = 'active' AND c.status = 'active' AND pr.status = 'active';
  IF NOT FOUND OR v_actor_role IS NULL THEN RETURN false; END IF;

  IF v_actor_role IN ('owner', 'admin') THEN RETURN true; END IF;

  IF v_actor_role IN ('manager', 'team_leader') THEN
    RETURN v_project.created_by = p_actor_id
      OR EXISTS (
        SELECT 1 FROM public.project_members pm WHERE pm.project_id = p_project_id AND pm.user_id = p_actor_id
      );
  END IF;

  RETURN false;
END;
$$;

CREATE OR REPLACE FUNCTION public.can_manage_project(
  p_project_id uuid,
  p_actor_id uuid DEFAULT auth.uid()
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.can_manage_project_scope(p_project_id, p_actor_id);
$$;

CREATE OR REPLACE FUNCTION public.can_supervisor_manage_target_on_project(
  p_project_id uuid,
  p_actor_id uuid,
  p_target_user_id uuid
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_project public.projects;
  v_actor_role text;
  v_target_role text;
BEGIN
  IF p_project_id IS NULL OR p_actor_id IS NULL OR p_target_user_id IS NULL THEN
    RETURN false;
  END IF;

  SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id;
  IF NOT FOUND THEN RETURN false; END IF;

  SELECT cm.role INTO v_actor_role
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = v_project.company_id AND cm.user_id = p_actor_id
    AND cm.status = 'active' AND c.status = 'active' AND pr.status = 'active';
  IF NOT FOUND OR v_actor_role IS NULL THEN RETURN false; END IF;

  IF v_actor_role IN ('owner', 'admin') THEN
    RETURN EXISTS (
      SELECT 1 FROM public.company_memberships cm
      JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = v_project.company_id AND cm.user_id = p_target_user_id
        AND cm.status = 'active' AND pr.status = 'active'
    );
  END IF;

  IF v_actor_role = 'manager' THEN
    IF NOT public.can_manage_project_scope(p_project_id, p_actor_id) THEN RETURN false; END IF;
    SELECT cm.role INTO v_target_role
    FROM public.company_memberships cm
    JOIN public.profiles pr ON pr.id = cm.user_id
    WHERE cm.company_id = v_project.company_id AND cm.user_id = p_target_user_id
      AND cm.status = 'active' AND pr.status = 'active';
    RETURN v_target_role = 'employee'
      AND public.is_within_reporting_scope(v_project.company_id, p_actor_id, p_target_user_id);
  END IF;

  RETURN false;
END;
$$;

CREATE OR REPLACE FUNCTION public.is_task_assignee(
  p_task_id uuid,
  p_user_id uuid DEFAULT auth.uid()
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = p_task_id AND ta.user_id = p_user_id
  );
$$;

CREATE OR REPLACE FUNCTION public.can_access_task(
  p_task_id uuid,
  p_actor_id uuid DEFAULT auth.uid()
)
RETURNS boolean
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_task public.tasks;
  v_actor_role text;
BEGIN
  IF p_task_id IS NULL OR p_actor_id IS NULL THEN RETURN false; END IF;

  SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id;
  IF NOT FOUND THEN RETURN false; END IF;

  SELECT cm.role INTO v_actor_role
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = v_task.company_id AND cm.user_id = p_actor_id
    AND cm.status = 'active' AND c.status = 'active' AND pr.status = 'active';
  IF NOT FOUND OR v_actor_role IS NULL THEN RETURN false; END IF;

  IF v_actor_role IN ('owner', 'admin') THEN RETURN true; END IF;

  IF v_actor_role IN ('manager', 'team_leader') THEN
    IF NOT public.can_manage_project_scope(v_task.project_id, p_actor_id) THEN RETURN false; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = v_task.id) THEN RETURN false; END IF;
    RETURN NOT EXISTS (
      SELECT 1 FROM public.task_assignees ta
      WHERE ta.task_id = v_task.id
        AND NOT public.is_within_reporting_scope(v_task.company_id, p_actor_id, ta.user_id)
    );
  END IF;

  RETURN EXISTS (
    SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND ta.user_id = p_actor_id
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.can_access_task_strict(
  p_task_id uuid,
  p_actor_id uuid DEFAULT auth.uid()
)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.can_access_task(p_task_id, p_actor_id);
$$;

-- 2g. Preserved 004 consistency trigger + workday_id link consistency guard
CREATE OR REPLACE FUNCTION public.validate_time_entry_consistency()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_task_project_id uuid;
  v_task_company_id uuid;
  v_project_company_id uuid;
  v_tz text := 'Asia/Kolkata';
  v_wd_company_id uuid;
  v_wd_user_id uuid;
  v_wd_work_date date;
BEGIN
  IF NEW.project_id IS NULL THEN
    IF NEW.task_id IS NOT NULL THEN
      RAISE EXCEPTION 'A task cannot be selected without a project.' USING ERRCODE = 'P0001';
    END IF;
  ELSE
    SELECT company_id INTO v_project_company_id
    FROM public.projects
    WHERE id = NEW.project_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Selected project does not exist.' USING ERRCODE = 'P0001';
    END IF;

    IF NEW.company_id IS DISTINCT FROM v_project_company_id THEN
      RAISE EXCEPTION 'Project does not belong to the entry company.' USING ERRCODE = 'P0001';
    END IF;

    IF NEW.task_id IS NOT NULL THEN
      SELECT project_id, company_id INTO v_task_project_id, v_task_company_id
      FROM public.tasks
      WHERE id = NEW.task_id;

      IF NOT FOUND OR v_task_project_id IS DISTINCT FROM NEW.project_id OR v_task_company_id IS DISTINCT FROM NEW.company_id THEN
        RAISE EXCEPTION 'Selected task does not belong to the selected project and company.' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  IF NEW.started_at IS NOT NULL AND NEW.work_date IS NULL THEN
    SELECT timezone INTO v_tz FROM public.companies WHERE id = NEW.company_id;
    NEW.work_date := (NEW.started_at AT TIME ZONE COALESCE(NULLIF(v_tz, ''), 'Asia/Kolkata'))::date;
  END IF;

  IF NEW.workday_id IS NOT NULL THEN
    SELECT ew.company_id, ew.user_id, ew.work_date
    INTO v_wd_company_id, v_wd_user_id, v_wd_work_date
    FROM public.employee_workdays ew
    WHERE ew.id = NEW.workday_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Referenced workday % does not exist.', NEW.workday_id USING ERRCODE = 'P0001';
    END IF;

    IF v_wd_company_id IS DISTINCT FROM NEW.company_id
       OR v_wd_user_id IS DISTINCT FROM NEW.user_id
       OR v_wd_work_date IS DISTINCT FROM NEW.work_date THEN
      RAISE EXCEPTION 'Time entry workday link does not match entry company, user, or work_date.'
        USING ERRCODE = 'P0001';
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

-- 2h. Deferred single-primary-assignee trigger (explicit TG_TABLE_NAME & TG_OP)
CREATE OR REPLACE FUNCTION public.enforce_task_single_primary_assignee()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_task_id uuid;
  v_primary_count integer;
  v_total_count integer;
BEGIN
  IF TG_TABLE_NAME = 'tasks' THEN
    IF TG_OP = 'DELETE' THEN RETURN NULL; END IF;
    v_task_id := NEW.id;
  ELSIF TG_TABLE_NAME = 'task_assignees' THEN
    IF TG_OP = 'DELETE' THEN
      v_task_id := OLD.task_id;
    ELSE
      v_task_id := NEW.task_id;
    END IF;
  ELSE
    RAISE EXCEPTION 'enforce_task_single_primary_assignee called on unsupported table %', TG_TABLE_NAME
      USING ERRCODE = 'P0001';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.tasks t WHERE t.id = v_task_id) THEN
    RETURN NULL;
  END IF;

  SELECT
    COUNT(*) FILTER (WHERE ta.assignee_role = 'primary'),
    COUNT(*)
  INTO v_primary_count, v_total_count
  FROM public.task_assignees ta
  WHERE ta.task_id = v_task_id;

  IF v_total_count = 0 OR v_primary_count <> 1 THEN
    RAISE EXCEPTION 'Task % must have at least one assignee and exactly one primary assignee at commit (total=%, primary=%).',
      v_task_id, v_total_count, v_primary_count
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NULL;
END;
$$;

DROP TRIGGER IF EXISTS trg_tasks_require_primary_assignee ON public.tasks;
CREATE CONSTRAINT TRIGGER trg_tasks_require_primary_assignee
  AFTER INSERT ON public.tasks
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_task_single_primary_assignee();

DROP TRIGGER IF EXISTS trg_task_assignees_require_primary ON public.task_assignees;
CREATE CONSTRAINT TRIGGER trg_task_assignees_require_primary
  AFTER INSERT OR UPDATE OR DELETE ON public.task_assignees
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW
  EXECUTE FUNCTION public.enforce_task_single_primary_assignee();

-- 2i. Task assignee validator, immutability, no-delete, updated_at & maintenance triggers
CREATE OR REPLACE FUNCTION public.validate_task_assignee_row()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_task public.tasks;
BEGIN
  SELECT * INTO v_task FROM public.tasks t WHERE t.id = NEW.task_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task % not found.', NEW.task_id USING ERRCODE = 'P0001'; END IF;

  IF NEW.company_id <> v_task.company_id OR NEW.project_id <> v_task.project_id THEN
    RAISE EXCEPTION 'Task assignee company/project mismatch with task %.', NEW.task_id USING ERRCODE = 'P0001';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.company_memberships cm
    WHERE cm.company_id = NEW.company_id AND cm.user_id = NEW.user_id AND cm.status = 'active'
  ) THEN
    RAISE EXCEPTION 'Assignee % must be an active member of company %.', NEW.user_id, NEW.company_id
      USING ERRCODE = 'P0001';
  END IF;

  IF v_task.status <> 'archived' AND NOT EXISTS (
    SELECT 1 FROM public.project_members pm WHERE pm.project_id = NEW.project_id AND pm.user_id = NEW.user_id
  ) THEN
    RAISE EXCEPTION 'User % must be a member of project % before being assigned to active task %.',
      NEW.user_id, NEW.project_id, NEW.task_id
      USING ERRCODE = 'P0001';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_task_assignees_validate ON public.task_assignees;
CREATE TRIGGER trg_task_assignees_validate
  BEFORE INSERT OR UPDATE ON public.task_assignees
  FOR EACH ROW EXECUTE FUNCTION public.validate_task_assignee_row();

CREATE OR REPLACE FUNCTION public.protect_task_assignment_history()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'task_assignment_history is immutable and cannot be updated or deleted.' USING ERRCODE = 'P0001';
END;
$$;

DROP TRIGGER IF EXISTS trg_task_assignment_history_immutable ON public.task_assignment_history;
CREATE TRIGGER trg_task_assignment_history_immutable
  BEFORE UPDATE OR DELETE ON public.task_assignment_history
  FOR EACH ROW EXECUTE FUNCTION public.protect_task_assignment_history();

CREATE OR REPLACE FUNCTION public.protect_employee_workdays_delete()
RETURNS trigger LANGUAGE plpgsql SET search_path = public AS $$
BEGIN
  RAISE EXCEPTION 'employee_workdays records cannot be deleted; only one workday per company/employee/date is permitted.'
    USING ERRCODE = 'P0001';
END;
$$;

DROP TRIGGER IF EXISTS trg_employee_workdays_no_delete ON public.employee_workdays;
CREATE TRIGGER trg_employee_workdays_no_delete
  BEFORE DELETE ON public.employee_workdays
  FOR EACH ROW EXECUTE FUNCTION public.protect_employee_workdays_delete();

DROP TRIGGER IF EXISTS trg_employee_workdays_updated_at ON public.employee_workdays;
CREATE TRIGGER trg_employee_workdays_updated_at
  BEFORE UPDATE ON public.employee_workdays FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_task_assignees_updated_at ON public.task_assignees;
CREATE TRIGGER trg_task_assignees_updated_at
  BEFORE UPDATE ON public.task_assignees FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_maintenance_employee_workdays ON public.employee_workdays;
CREATE TRIGGER trg_maintenance_employee_workdays
  BEFORE INSERT OR UPDATE OR DELETE ON public.employee_workdays FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_task_assignees ON public.task_assignees;
CREATE TRIGGER trg_maintenance_task_assignees
  BEFORE INSERT OR UPDATE OR DELETE ON public.task_assignees FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_task_assignment_history ON public.task_assignment_history;
CREATE TRIGGER trg_maintenance_task_assignment_history
  BEFORE INSERT OR UPDATE OR DELETE ON public.task_assignment_history FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

-- ----------------------------------------------------------------------------
-- 3. Direct-Table DML Revocation & Hardened RLS Policies
-- ----------------------------------------------------------------------------

ALTER TABLE public.employee_workdays ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.task_assignees ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.task_assignment_history ENABLE ROW LEVEL SECURITY;

REVOKE INSERT, UPDATE, DELETE ON public.tasks FROM PUBLIC, authenticated, anon;
REVOKE INSERT, UPDATE, DELETE ON public.project_members FROM PUBLIC, authenticated, anon;
REVOKE INSERT, UPDATE, DELETE ON public.task_assignees FROM PUBLIC, authenticated, anon;
REVOKE INSERT, UPDATE, DELETE ON public.task_assignment_history FROM PUBLIC, authenticated, anon;
REVOKE INSERT, UPDATE, DELETE ON public.employee_workdays FROM PUBLIC, authenticated, anon;

GRANT SELECT ON public.tasks TO authenticated;
GRANT SELECT ON public.project_members TO authenticated;
GRANT SELECT ON public.task_assignees TO authenticated;
GRANT SELECT ON public.task_assignment_history TO authenticated;
GRANT SELECT ON public.employee_workdays TO authenticated;

GRANT ALL ON public.tasks TO service_role;
GRANT ALL ON public.project_members TO service_role;
GRANT ALL ON public.task_assignees TO service_role;
GRANT ALL ON public.task_assignment_history TO service_role;
GRANT ALL ON public.employee_workdays TO service_role;

DROP POLICY IF EXISTS "project_members_select_company_own_or_admin" ON public.project_members;
DROP POLICY IF EXISTS "project_members_company_admin_insert" ON public.project_members;
DROP POLICY IF EXISTS "project_members_company_admin_update" ON public.project_members;
DROP POLICY IF EXISTS "project_members_company_admin_delete" ON public.project_members;
DROP POLICY IF EXISTS "project_members_select_scoped" ON public.project_members;

CREATE POLICY "project_members_select_scoped"
  ON public.project_members FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR user_id = auth.uid()
    OR (
      public.can_manage_project_scope(project_id, auth.uid())
      AND public.is_within_reporting_scope(company_id, auth.uid(), user_id)
    )
  );

DROP POLICY IF EXISTS "tasks_select_company_assigned_or_admin" ON public.tasks;
DROP POLICY IF EXISTS "tasks_company_admin_insert" ON public.tasks;
DROP POLICY IF EXISTS "tasks_company_admin_update" ON public.tasks;
DROP POLICY IF EXISTS "tasks_company_admin_delete" ON public.tasks;
DROP POLICY IF EXISTS "tasks_select_scoped" ON public.tasks;

CREATE POLICY "tasks_select_scoped"
  ON public.tasks FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR public.is_task_assignee(id, auth.uid())
    OR (
      public.has_company_role(company_id, ARRAY['manager', 'team_leader'])
      AND public.can_manage_project_scope(project_id, auth.uid())
      AND EXISTS (SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = tasks.id)
      AND NOT EXISTS (
        SELECT 1 FROM public.task_assignees ta
        WHERE ta.task_id = tasks.id
          AND NOT public.is_within_reporting_scope(tasks.company_id, auth.uid(), ta.user_id)
      )
    )
  );

DROP POLICY IF EXISTS "task_assignees_select_scoped" ON public.task_assignees;
CREATE POLICY "task_assignees_select_scoped"
  ON public.task_assignees FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR user_id = auth.uid()
    OR (
      public.has_company_role(company_id, ARRAY['manager', 'team_leader'])
      AND public.can_manage_project_scope(project_id, auth.uid())
      AND public.is_within_reporting_scope(company_id, auth.uid(), user_id)
    )
  );

DROP POLICY IF EXISTS "task_assignment_history_select_scoped" ON public.task_assignment_history;
CREATE POLICY "task_assignment_history_select_scoped"
  ON public.task_assignment_history FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR user_id = auth.uid()
    OR (
      public.has_company_role(company_id, ARRAY['manager', 'team_leader'])
      AND public.can_manage_project_scope(project_id, auth.uid())
      AND public.is_within_reporting_scope(company_id, auth.uid(), user_id)
    )
  );

DROP POLICY IF EXISTS "employee_workdays_select_scoped" ON public.employee_workdays;
CREATE POLICY "employee_workdays_select_scoped"
  ON public.employee_workdays FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR user_id = auth.uid()
    OR (
      public.has_company_role(company_id, ARRAY['manager', 'team_leader'])
      AND public.is_within_reporting_scope(company_id, auth.uid(), user_id)
    )
  );

-- ----------------------------------------------------------------------------
-- 4. SECURITY DEFINER RPCs
-- ----------------------------------------------------------------------------

-- 4a. Workflow feature flag toggle (Owner/Admin only)
CREATE OR REPLACE FUNCTION public.configure_company_workday_workflow(
  p_company_id uuid,
  p_enabled boolean
)
RETURNS public.companies
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_old public.companies;
  v_updated public.companies;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  v_actor_role := public.require_active_actor_role(p_company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can configure workday workflow settings.' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_old FROM public.companies c WHERE c.id = p_company_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Company not found.' USING ERRCODE = 'P0001'; END IF;

  UPDATE public.companies
  SET workday_workflow_enabled = COALESCE(p_enabled, false),
      workday_workflow_updated_at = now(),
      workday_workflow_updated_by = v_actor_id
  WHERE id = p_company_id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    p_company_id, v_actor_id, v_actor_role,
    'company.workday_workflow_configured', 'companies', p_company_id::text,
    jsonb_build_object('workday_workflow_enabled', v_old.workday_workflow_enabled),
    jsonb_build_object('workday_workflow_enabled', v_updated.workday_workflow_enabled)
  );

  RETURN v_updated;
END;
$$;

-- 4b. Full/scoped project roster replacement
--     * Zero out-of-scope ID leak in RPC return and manager audit logs
--     * Allows idempotent manager self-inclusion when manager is already a project member
--     * Skips spurious audit writes on unchanged roster saves (changed = false)
CREATE OR REPLACE FUNCTION public.set_project_members(
  p_project_id uuid,
  p_user_ids uuid[]
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_project public.projects;
  v_target_ids uuid[] := ARRAY[]::uuid[];
  v_uid uuid;
  v_target_role text;
  v_old_ids uuid[];
  v_new_ids uuid[];
  v_added_count integer := 0;
  v_removed_count integer := 0;
  v_changed boolean := false;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('project_members'), hashtext(p_project_id::text));

  SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Project not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_project.company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin', 'manager') THEN
    RAISE EXCEPTION 'Only company owners, admins, or authorized managers can set project members.' USING ERRCODE = 'P0001';
  END IF;

  IF v_actor_role = 'manager' AND NOT public.can_manage_project_scope(v_project.id, v_actor_id) THEN
    RAISE EXCEPTION 'Manager is not authorized to manage membership on this project.' USING ERRCODE = 'P0001';
  END IF;

  IF p_user_ids IS NOT NULL THEN
    SELECT COALESCE(array_agg(DISTINCT u ORDER BY u), ARRAY[]::uuid[])
    INTO v_target_ids FROM unnest(p_user_ids) AS u WHERE u IS NOT NULL;
  END IF;

  FOREACH v_uid IN ARRAY v_target_ids LOOP
    SELECT cm.role INTO v_target_role
    FROM public.company_memberships cm
    JOIN public.profiles pr ON pr.id = cm.user_id
    WHERE cm.company_id = v_project.company_id AND cm.user_id = v_uid
      AND cm.status = 'active' AND pr.status = 'active';
    IF NOT FOUND OR v_target_role IS NULL THEN
      RAISE EXCEPTION 'One or more selected users are not active members of this company.' USING ERRCODE = 'P0001';
    END IF;

    IF v_actor_role = 'manager' THEN
      IF v_uid = v_actor_id AND EXISTS (
        SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = v_actor_id
      ) THEN
        NULL; -- Safe no-op self-inclusion when UI submits already-assigned manager ID
      ELSIF NOT public.can_supervisor_manage_target_on_project(v_project.id, v_actor_id, v_uid) THEN
        RAISE EXCEPTION 'Managers can only assign/manage direct-report employees on authorized projects.'
          USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END LOOP;

  SELECT COALESCE(array_agg(pm.user_id ORDER BY pm.user_id), ARRAY[]::uuid[])
  INTO v_old_ids
  FROM public.project_members pm
  WHERE pm.project_id = v_project.id
    AND (
      v_actor_role IN ('owner', 'admin')
      OR pm.user_id = v_actor_id
      OR public.is_within_reporting_scope(v_project.company_id, v_actor_id, pm.user_id)
    );

  FOR v_uid IN
    SELECT pm.user_id
    FROM public.project_members pm
    JOIN public.company_memberships cm ON cm.company_id = pm.company_id AND cm.user_id = pm.user_id
    WHERE pm.project_id = v_project.id
      AND NOT (pm.user_id = ANY(v_target_ids))
      AND (
        v_actor_role IN ('owner', 'admin')
        OR (
          v_actor_role = 'manager'
          AND cm.status = 'active' AND cm.role = 'employee'
          AND public.is_within_reporting_scope(v_project.company_id, v_actor_id, pm.user_id)
        )
      )
  LOOP
    IF EXISTS (
      SELECT 1 FROM public.task_assignees ta
      JOIN public.tasks t ON t.id = ta.task_id
      WHERE ta.project_id = v_project.id AND ta.user_id = v_uid AND t.status <> 'archived'
    ) THEN
      RAISE EXCEPTION 'Cannot remove user % from project % while assigned to active (non-archived) task(s).',
        v_uid, v_project.id USING ERRCODE = 'P0001';
    END IF;

    DELETE FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = v_uid;
    v_removed_count := v_removed_count + 1;
  END LOOP;

  FOREACH v_uid IN ARRAY v_target_ids LOOP
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = v_uid) THEN
      INSERT INTO public.project_members (company_id, project_id, user_id, assigned_by)
      VALUES (v_project.company_id, v_project.id, v_uid, v_actor_id);
      v_added_count := v_added_count + 1;
    END IF;
  END LOOP;

  v_changed := (v_added_count > 0 OR v_removed_count > 0);

  SELECT COALESCE(array_agg(pm.user_id ORDER BY pm.user_id), ARRAY[]::uuid[])
  INTO v_new_ids
  FROM public.project_members pm
  WHERE pm.project_id = v_project.id
    AND (
      v_actor_role IN ('owner', 'admin')
      OR pm.user_id = v_actor_id
      OR public.is_within_reporting_scope(v_project.company_id, v_actor_id, pm.user_id)
    );

  IF v_changed THEN
    PERFORM public.write_audit_log(
      v_project.company_id, v_actor_id, v_actor_role,
      'project_members.roster_set', 'projects', v_project.id::text,
      jsonb_build_object('member_ids', v_old_ids),
      jsonb_build_object(
        'member_ids', v_new_ids,
        'added_count', v_added_count,
        'removed_count', v_removed_count,
        'scoped_manager_mode', (v_actor_role = 'manager')
      )
    );
  END IF;

  RETURN jsonb_build_object(
    'project_id', v_project.id,
    'member_ids', v_new_ids,
    'added_count', v_added_count,
    'removed_count', v_removed_count,
    'changed', v_changed,
    'scoped_manager_mode', (v_actor_role = 'manager')
  );
END;
$$;

-- 4c. Single-member add/remove RPC
CREATE OR REPLACE FUNCTION public.manage_project_members(
  p_project_id uuid,
  p_action text,
  p_user_id uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_target_role text;
  v_project public.projects;
  v_changed boolean := false;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  IF p_action NOT IN ('add', 'remove') THEN
    RAISE EXCEPTION 'Invalid action %. Must be add or remove.', COALESCE(p_action, '<null>') USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('project_members'), hashtext(p_project_id::text));

  SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Project not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_project.company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin', 'manager') THEN
    RAISE EXCEPTION 'Only company owners, admins, or authorized managers can manage project members.' USING ERRCODE = 'P0001';
  END IF;

  IF v_actor_role = 'manager' AND NOT public.can_manage_project_scope(v_project.id, v_actor_id) THEN
    RAISE EXCEPTION 'Manager is not authorized to manage membership on this project.' USING ERRCODE = 'P0001';
  END IF;

  SELECT cm.role INTO v_target_role
  FROM public.company_memberships cm
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = v_project.company_id AND cm.user_id = p_user_id
    AND cm.status = 'active' AND pr.status = 'active';

  IF p_action = 'add' AND (NOT FOUND OR v_target_role IS NULL) THEN
    RAISE EXCEPTION 'Target user % must be an active member of this company.', p_user_id USING ERRCODE = 'P0001';
  END IF;

  IF v_actor_role = 'manager' AND NOT public.can_supervisor_manage_target_on_project(v_project.id, v_actor_id, p_user_id) THEN
    RAISE EXCEPTION 'Managers can only manage direct-report employees on authorized projects.' USING ERRCODE = 'P0001';
  END IF;

  IF p_action = 'add' THEN
    INSERT INTO public.project_members (company_id, project_id, user_id, assigned_by)
    VALUES (v_project.company_id, v_project.id, p_user_id, v_actor_id)
    ON CONFLICT (project_id, user_id) DO NOTHING;
    v_changed := FOUND;
  ELSE
    IF EXISTS (
      SELECT 1 FROM public.task_assignees ta
      JOIN public.tasks t ON t.id = ta.task_id
      WHERE ta.project_id = v_project.id AND ta.user_id = p_user_id AND t.status <> 'archived'
    ) THEN
      RAISE EXCEPTION 'Cannot remove user % from project % while assigned to active (non-archived) task(s).',
        p_user_id, v_project.id USING ERRCODE = 'P0001';
    END IF;

    DELETE FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = p_user_id;
    v_changed := FOUND;
  END IF;

  IF v_changed THEN
    PERFORM public.write_audit_log(
      v_project.company_id, v_actor_id, v_actor_role,
      CASE WHEN p_action = 'add' THEN 'project_member.added' ELSE 'project_member.removed' END,
      'project_members', v_project.id::text || ':' || p_user_id::text, NULL,
      jsonb_build_object('project_id', v_project.id, 'user_id', p_user_id, 'changed', v_changed)
    );
  END IF;

  RETURN jsonb_build_object('project_id', v_project.id, 'action', p_action, 'user_id', p_user_id, 'changed', v_changed);
END;
$$;

-- 4d. Atomic task creation
CREATE OR REPLACE FUNCTION public.create_project_task(
  p_project_id uuid,
  p_title text,
  p_description text DEFAULT '',
  p_primary_assignee_id uuid DEFAULT NULL,
  p_secondary_assignee_ids uuid[] DEFAULT ARRAY[]::uuid[],
  p_priority text DEFAULT 'medium',
  p_estimated_minutes integer DEFAULT NULL,
  p_due_date date DEFAULT NULL,
  p_status text DEFAULT 'todo'
)
RETURNS public.tasks
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_project public.projects;
  v_primary_id uuid;
  v_secondary_ids uuid[] := ARRAY[]::uuid[];
  v_uid uuid;
  v_status text := COALESCE(p_status, 'todo');
  v_priority text := COALESCE(p_priority, 'medium');
  v_task public.tasks;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  IF p_title IS NULL OR length(trim(p_title)) = 0 THEN RAISE EXCEPTION 'Task title cannot be empty.' USING ERRCODE = 'P0001'; END IF;
  IF v_status NOT IN ('todo', 'in_progress', 'done') THEN RAISE EXCEPTION 'Invalid initial task status %.', v_status USING ERRCODE = 'P0001'; END IF;
  IF v_priority NOT IN ('low', 'medium', 'high', 'urgent') THEN RAISE EXCEPTION 'Invalid task priority %.', v_priority USING ERRCODE = 'P0001'; END IF;
  IF p_primary_assignee_id IS NULL THEN RAISE EXCEPTION 'Every task requires a primary assignee.' USING ERRCODE = 'P0001'; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('project_members'), hashtext(p_project_id::text));

  SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Project not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_project.status <> 'active' THEN RAISE EXCEPTION 'Cannot create tasks in an archived project.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_project.company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin', 'manager', 'team_leader') THEN
    RAISE EXCEPTION 'Only owners, admins, managers, or team leaders can create tasks.' USING ERRCODE = 'P0001';
  END IF;

  IF v_actor_role IN ('manager', 'team_leader') AND NOT public.can_manage_project_scope(v_project.id, v_actor_id) THEN
    RAISE EXCEPTION 'Not authorized to create tasks in this project.' USING ERRCODE = 'P0001';
  END IF;

  v_primary_id := p_primary_assignee_id;
  IF p_secondary_assignee_ids IS NOT NULL THEN
    SELECT COALESCE(array_agg(DISTINCT u ORDER BY u), ARRAY[]::uuid[])
    INTO v_secondary_ids FROM unnest(p_secondary_assignee_ids) AS u WHERE u IS NOT NULL AND u <> v_primary_id;
  END IF;

  FOREACH v_uid IN ARRAY (ARRAY[v_primary_id] || v_secondary_ids) LOOP
    IF NOT EXISTS (
      SELECT 1 FROM public.company_memberships cm JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = v_project.company_id AND cm.user_id = v_uid AND cm.status = 'active' AND pr.status = 'active'
    ) THEN
      RAISE EXCEPTION 'Assignee % is not an active member of this company.', v_uid USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = v_uid) THEN
      RAISE EXCEPTION 'Assignee % is not a member of project %.', v_uid, v_project.id USING ERRCODE = 'P0001';
    END IF;
    IF v_actor_role IN ('manager', 'team_leader') AND NOT public.is_within_reporting_scope(v_project.company_id, v_actor_id, v_uid) THEN
      RAISE EXCEPTION 'Assignee % is outside your authorized direct-report scope.', v_uid USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  INSERT INTO public.tasks (company_id, project_id, title, description, status, priority, estimated_minutes, due_date, created_by)
  VALUES (v_project.company_id, v_project.id, trim(p_title), COALESCE(p_description, ''), v_status, v_priority, p_estimated_minutes, p_due_date, v_actor_id)
  RETURNING * INTO v_task;

  INSERT INTO public.task_assignees (company_id, task_id, project_id, user_id, assignee_role, assigned_by)
  VALUES (v_project.company_id, v_task.id, v_project.id, v_primary_id, 'primary', v_actor_id);

  INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
  VALUES (v_project.company_id, v_task.id, v_project.id, v_task.title, v_primary_id, 'assigned_primary', NULL, 'primary', v_actor_id, 'Task created');

  FOREACH v_uid IN ARRAY v_secondary_ids LOOP
    INSERT INTO public.task_assignees (company_id, task_id, project_id, user_id, assignee_role, assigned_by)
    VALUES (v_project.company_id, v_task.id, v_project.id, v_uid, 'secondary', v_actor_id);

    INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
    VALUES (v_project.company_id, v_task.id, v_project.id, v_task.title, v_uid, 'assigned_secondary', NULL, 'secondary', v_actor_id, 'Task created');
  END LOOP;

  PERFORM public.write_audit_log(
    v_project.company_id, v_actor_id, v_actor_role, 'task.created', 'tasks', v_task.id::text, NULL,
    jsonb_build_object('project_id', v_project.id, 'title', v_task.title, 'primary_assignee_id', v_primary_id, 'secondary_assignee_ids', v_secondary_ids)
  );

  RETURN v_task;
END;
$$;

-- 4e. Replace task assignments & atomic primary swap
CREATE OR REPLACE FUNCTION public.assign_task_members(
  p_task_id uuid,
  p_primary_assignee_id uuid,
  p_secondary_assignee_ids uuid[] DEFAULT ARRAY[]::uuid[],
  p_note text DEFAULT ''
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_task public.tasks;
  v_secondary_ids uuid[] := ARRAY[]::uuid[];
  v_target_ids uuid[];
  v_uid uuid;
  v_old_role text;
  v_new_role text;
  v_old_primary uuid;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  IF p_primary_assignee_id IS NULL THEN RAISE EXCEPTION 'A task must always have exactly one primary assignee.' USING ERRCODE = 'P0001'; END IF;

  SELECT t.project_id INTO v_uid FROM public.tasks t WHERE t.id = p_task_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found.' USING ERRCODE = 'P0001'; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('project_members'), hashtext(v_uid::text));
  PERFORM pg_advisory_xact_lock(hashtext('task_assign'), hashtext(p_task_id::text));

  SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_task.status = 'archived' THEN RAISE EXCEPTION 'Cannot reassign an archived task.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_task.company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin', 'manager', 'team_leader') THEN
    RAISE EXCEPTION 'Only owners, admins, managers, or team leaders can modify task assignments.' USING ERRCODE = 'P0001';
  END IF;

  IF v_actor_role IN ('manager', 'team_leader') AND NOT public.can_access_task(v_task.id, v_actor_id) THEN
    RAISE EXCEPTION 'Cannot modify assignments for a task outside your project or containing out-of-scope assignees.' USING ERRCODE = 'P0001';
  END IF;

  IF p_secondary_assignee_ids IS NOT NULL THEN
    SELECT COALESCE(array_agg(DISTINCT u ORDER BY u), ARRAY[]::uuid[])
    INTO v_secondary_ids FROM unnest(p_secondary_assignee_ids) AS u WHERE u IS NOT NULL AND u <> p_primary_assignee_id;
  END IF;

  v_target_ids := ARRAY[p_primary_assignee_id] || v_secondary_ids;

  FOREACH v_uid IN ARRAY v_target_ids LOOP
    IF NOT EXISTS (
      SELECT 1 FROM public.company_memberships cm JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = v_task.company_id AND cm.user_id = v_uid AND cm.status = 'active' AND pr.status = 'active'
    ) THEN
      RAISE EXCEPTION 'Assignee % is not an active member of this company.', v_uid USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_task.project_id AND pm.user_id = v_uid) THEN
      RAISE EXCEPTION 'Assignee % is not a member of project %.', v_uid, v_task.project_id USING ERRCODE = 'P0001';
    END IF;
    IF v_actor_role IN ('manager', 'team_leader') AND NOT public.is_within_reporting_scope(v_task.company_id, v_actor_id, v_uid) THEN
      RAISE EXCEPTION 'Requested assignee % is outside your authorized direct-report scope.', v_uid USING ERRCODE = 'P0001';
    END IF;
  END LOOP;

  SELECT ta.user_id INTO v_old_primary FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND ta.assignee_role = 'primary';

  FOR v_uid, v_old_role IN
    SELECT ta.user_id, ta.assignee_role FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND NOT (ta.user_id = ANY(v_target_ids))
  LOOP
    DELETE FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND ta.user_id = v_uid;
    INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
    VALUES (v_task.company_id, v_task.id, v_task.project_id, v_task.title, v_uid, 'unassigned', v_old_role, NULL, v_actor_id, COALESCE(p_note, ''));
  END LOOP;

  IF v_old_primary IS NOT NULL AND v_old_primary <> p_primary_assignee_id AND v_old_primary = ANY(v_secondary_ids) THEN
    UPDATE public.task_assignees SET assignee_role = 'secondary', assigned_by = v_actor_id, assigned_at = now()
    WHERE task_id = v_task.id AND user_id = v_old_primary;

    INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
    VALUES (v_task.company_id, v_task.id, v_task.project_id, v_task.title, v_old_primary, 'demoted_secondary', 'primary', 'secondary', v_actor_id, COALESCE(p_note, ''));
  END IF;

  FOREACH v_uid IN ARRAY v_target_ids LOOP
    v_new_role := CASE WHEN v_uid = p_primary_assignee_id THEN 'primary' ELSE 'secondary' END;
    SELECT ta.assignee_role INTO v_old_role FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND ta.user_id = v_uid;

    IF NOT FOUND THEN
      INSERT INTO public.task_assignees (company_id, task_id, project_id, user_id, assignee_role, assigned_by)
      VALUES (v_task.company_id, v_task.id, v_task.project_id, v_uid, v_new_role, v_actor_id);

      INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
      VALUES (v_task.company_id, v_task.id, v_task.project_id, v_task.title, v_uid,
        CASE WHEN v_new_role = 'primary' THEN 'assigned_primary' ELSE 'assigned_secondary' END,
        NULL, v_new_role, v_actor_id, COALESCE(p_note, ''));
    ELSIF v_old_role <> v_new_role THEN
      UPDATE public.task_assignees SET assignee_role = v_new_role, assigned_by = v_actor_id, assigned_at = now()
      WHERE task_id = v_task.id AND user_id = v_uid;

      INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
      VALUES (v_task.company_id, v_task.id, v_task.project_id, v_task.title, v_uid,
        CASE WHEN v_new_role = 'primary' THEN 'promoted_primary' ELSE 'demoted_secondary' END,
        v_old_role, v_new_role, v_actor_id, COALESCE(p_note, ''));
    END IF;
  END LOOP;

  PERFORM public.write_audit_log(
    v_task.company_id, v_actor_id, v_actor_role, 'task.assignees_updated', 'tasks', v_task.id::text,
    jsonb_build_object('previous_primary', v_old_primary),
    jsonb_build_object('primary_assignee_id', p_primary_assignee_id, 'secondary_assignee_ids', v_secondary_ids)
  );

  RETURN jsonb_build_object('task_id', v_task.id, 'primary_assignee_id', p_primary_assignee_id, 'secondary_assignee_ids', v_secondary_ids);
END;
$$;

-- 4f. Update task status (supports blocked + required blocker explanation)
CREATE OR REPLACE FUNCTION public.update_task_status(
  p_task_id uuid,
  p_status text,
  p_blocked_reason text DEFAULT NULL
)
RETURNS public.tasks
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_task public.tasks;
  v_updated public.tasks;
  v_reason text := trim(COALESCE(p_blocked_reason, ''));
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  IF p_status NOT IN ('todo', 'in_progress', 'blocked', 'done') THEN
    RAISE EXCEPTION 'Invalid task status %; use archive_task() to archive.', COALESCE(p_status, '<null>') USING ERRCODE = 'P0001';
  END IF;

  IF p_status = 'blocked' AND length(v_reason) = 0 THEN
    RAISE EXCEPTION 'Blocking a task requires a blocker explanation.' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_task.status = 'archived' THEN RAISE EXCEPTION 'Archived tasks cannot change status.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_task.company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin') THEN
    IF v_actor_role IN ('manager', 'team_leader') THEN
      IF NOT public.can_manage_project_scope(v_task.project_id, v_actor_id) THEN
        RAISE EXCEPTION 'Not authorized to update tasks on this project.' USING ERRCODE = 'P0001';
      END IF;
      IF EXISTS (
        SELECT 1 FROM public.task_assignees ta
        WHERE ta.task_id = v_task.id AND NOT public.is_within_reporting_scope(v_task.company_id, v_actor_id, ta.user_id)
      ) THEN
        RAISE EXCEPTION 'Cannot update task status when any assignee is outside your reporting scope.' USING ERRCODE = 'P0001';
      END IF;
    ELSIF NOT public.is_task_assignee(v_task.id, v_actor_id) THEN
      RAISE EXCEPTION 'Only assigned users or authorized leaders can update task status.' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  UPDATE public.tasks
  SET status = p_status,
      blocked_reason = CASE WHEN p_status = 'blocked' THEN v_reason ELSE '' END,
      blocked_at = CASE WHEN p_status = 'blocked' THEN now() ELSE NULL END,
      blocked_by = CASE WHEN p_status = 'blocked' THEN v_actor_id ELSE NULL END
  WHERE id = v_task.id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_task.company_id, v_actor_id, v_actor_role, 'task.status_updated', 'tasks', v_task.id::text,
    jsonb_build_object('status', v_task.status, 'blocked_reason', v_task.blocked_reason),
    jsonb_build_object('status', v_updated.status, 'blocked_reason', v_updated.blocked_reason)
  );

  RETURN v_updated;
END;
$$;

-- 4g. Archive & Delete task (STRICTLY Owner/Admin only; respects historical time_entries ON DELETE RESTRICT)
CREATE OR REPLACE FUNCTION public.archive_task(p_task_id uuid)
RETURNS public.tasks
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_task public.tasks;
  v_archived public.tasks;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_task.company_id, v_actor_id);
  IF v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can archive tasks.' USING ERRCODE = 'P0001';
  END IF;

  IF v_task.status = 'archived' THEN RETURN v_task; END IF;

  IF EXISTS (
    SELECT 1 FROM public.time_entries te WHERE te.task_id = v_task.id AND te.deleted_at IS NULL AND te.status IN ('running', 'paused')
  ) THEN
    RAISE EXCEPTION 'Cannot archive task while a running or paused timer is attached.' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.tasks
  SET status = 'archived', archived_at = now(), archived_by = v_actor_id,
      blocked_reason = '', blocked_at = NULL, blocked_by = NULL
  WHERE id = v_task.id
  RETURNING * INTO v_archived;

  PERFORM public.write_audit_log(
    v_task.company_id, v_actor_id, v_actor_role, 'task.archived', 'tasks', v_task.id::text,
    jsonb_build_object('status', v_task.status), jsonb_build_object('status', 'archived', 'archived_by', v_actor_id)
  );

  RETURN v_archived;
END;
$$;

CREATE OR REPLACE FUNCTION public.delete_task(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_task public.tasks;
  v_rec record;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_task.company_id, v_actor_id);
  IF v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can delete tasks.' USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (SELECT 1 FROM public.time_entries te WHERE te.task_id = v_task.id) THEN
    RAISE EXCEPTION 'Cannot delete task with active or soft-deleted historical time entries; archive the task instead.'
      USING ERRCODE = 'P0001';
  END IF;

  FOR v_rec IN SELECT ta.user_id, ta.assignee_role FROM public.task_assignees ta WHERE ta.task_id = v_task.id LOOP
    INSERT INTO public.task_assignment_history (company_id, task_id, project_id, task_title_snapshot, user_id, action, previous_role, new_role, changed_by, note)
    VALUES (v_task.company_id, v_task.id, v_task.project_id, v_task.title, v_rec.user_id, 'task_deleted', v_rec.assignee_role, NULL, v_actor_id, 'Task permanently deleted by admin/owner');
  END LOOP;

  DELETE FROM public.tasks WHERE id = v_task.id;

  PERFORM public.write_audit_log(
    v_task.company_id, v_actor_id, v_actor_role, 'task.deleted', 'tasks', v_task.id::text,
    jsonb_build_object('project_id', v_task.project_id, 'title', v_task.title), NULL
  );

  RETURN jsonb_build_object('deleted', true, 'task_id', v_task.id);
END;
$$;

-- 4h. Workday Lifecycle RPCs
CREATE OR REPLACE FUNCTION public.start_workday(p_company_id uuid DEFAULT NULL)
RETURNS public.employee_workdays
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_company_id uuid;
  v_actor_role text;
  v_now timestamptz := now();
  v_today date;
  v_workflow_enabled boolean;
  v_existing public.employee_workdays;
  v_workday public.employee_workdays;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  v_company_id := public.resolve_actor_company_id(v_actor_id, p_company_id);
  v_actor_role := public.require_active_actor_role(v_company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_company_id::text || ':' || v_actor_id::text));

  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = v_company_id;
  IF NOT COALESCE(v_workflow_enabled, false) THEN
    RAISE EXCEPTION 'Workday workflow is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  v_today := public.get_company_work_date(v_company_id, v_now);

  SELECT * INTO v_existing FROM public.employee_workdays ew
  WHERE ew.company_id = v_company_id AND ew.user_id = v_actor_id AND ew.work_date = v_today FOR UPDATE;

  IF FOUND THEN
    IF v_existing.status = 'active' THEN RAISE EXCEPTION 'Workday for % is already active.', v_today USING ERRCODE = 'P0001';
    ELSIF v_existing.status = 'submitted' THEN RAISE EXCEPTION 'Workday for % has already been submitted.', v_today USING ERRCODE = 'P0001';
    ELSE RAISE EXCEPTION 'Workday for % is marked missed_eod and requires late summary submission.', v_today USING ERRCODE = 'P0001';
    END IF;
  END IF;

  INSERT INTO public.employee_workdays (company_id, user_id, work_date, status, started_at, started_source)
  VALUES (v_company_id, v_actor_id, v_today, 'active', v_now, 'employee_start')
  RETURNING * INTO v_workday;

  -- Reconcile any post-midnight tail from an overnight session crossing into v_today
  v_workday := public.recalculate_workday_totals(v_workday.id);

  PERFORM public.write_audit_log(
    v_company_id, v_actor_id, v_actor_role, 'workday.started', 'employee_workdays', v_workday.id::text, NULL,
    jsonb_build_object('work_date', v_today, 'started_at', v_now)
  );

  RETURN v_workday;
END;
$$;

CREATE OR REPLACE FUNCTION public.end_workday(
  p_company_id uuid DEFAULT NULL,
  p_eod_summary text DEFAULT '',
  p_work_date date DEFAULT NULL
)
RETURNS public.employee_workdays
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_company_id uuid;
  v_actor_role text;
  v_now timestamptz := now();
  v_today date;
  v_target_date date;
  v_eod_summary text;
  v_workflow_enabled boolean;
  v_workday public.employee_workdays;
  v_updated public.employee_workdays;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  v_company_id := public.resolve_actor_company_id(v_actor_id, p_company_id);
  v_actor_role := public.require_active_actor_role(v_company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  v_eod_summary := public.normalize_required_summary(p_eod_summary, 'End-of-day summary', 15);

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_company_id::text || ':' || v_actor_id::text));

  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = v_company_id;
  IF NOT COALESCE(v_workflow_enabled, false) THEN
    RAISE EXCEPTION 'Workday workflow is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  v_today := public.get_company_work_date(v_company_id, v_now);
  v_target_date := COALESCE(p_work_date, v_today);

  IF v_target_date <> v_today THEN
    RAISE EXCEPTION 'Only today''s active workday (%) can be ended directly; past or future workdays (%) must use missed-EOD / late-submission recovery.',
      v_today, v_target_date USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_workday FROM public.employee_workdays ew
  WHERE ew.company_id = v_company_id AND ew.user_id = v_actor_id AND ew.work_date = v_today FOR UPDATE;

  IF NOT FOUND THEN RAISE EXCEPTION 'No active workday started for %.', v_today USING ERRCODE = 'P0001'; END IF;
  IF v_workday.status <> 'active' THEN RAISE EXCEPTION 'Workday for % cannot be ended from status %.', v_today, v_workday.status USING ERRCODE = 'P0001'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.time_entries te
    WHERE te.company_id = v_company_id AND te.user_id = v_actor_id AND te.deleted_at IS NULL AND te.status IN ('running', 'paused')
  ) THEN
    RAISE EXCEPTION 'Please stop or end any active or paused work session before ending your workday.' USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions bs JOIN public.time_entries te ON te.id = bs.time_entry_id
    WHERE bs.company_id = v_company_id AND bs.user_id = v_actor_id AND bs.deleted_at IS NULL AND bs.ended_at IS NULL AND te.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Please end your active break before ending your workday.' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.employee_workdays
  SET status = 'submitted', submitted_at = v_now, eod_summary = v_eod_summary
  WHERE id = v_workday.id;

  v_updated := public.recalculate_workday_totals(v_workday.id);

  PERFORM public.write_audit_log(
    v_company_id, v_actor_id, v_actor_role, 'workday.ended', 'employee_workdays', v_workday.id::text,
    jsonb_build_object('status', 'active'),
    jsonb_build_object('status', 'submitted', 'work_date', v_today, 'total_work_seconds', v_updated.total_work_seconds, 'total_break_seconds', v_updated.total_break_seconds)
  );

  RETURN v_updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.mark_workday_missed_eod(
  p_company_id uuid,
  p_target_user_id uuid DEFAULT NULL,
  p_work_date date DEFAULT NULL,
  p_reason text DEFAULT ''
)
RETURNS public.employee_workdays
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_target_uid uuid;
  v_actor_role text;
  v_target_role text;
  v_workflow_enabled boolean;
  v_now timestamptz := now();
  v_today date;
  v_old public.employee_workdays;
  v_result public.employee_workdays;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  IF p_company_id IS NULL THEN RAISE EXCEPTION 'Company ID is required.' USING ERRCODE = 'P0001'; END IF;
  IF p_work_date IS NULL THEN RAISE EXCEPTION 'Target work date is required.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(p_company_id, v_actor_id);

  IF NOT public.is_module_enabled(p_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = p_company_id;
  IF NOT COALESCE(v_workflow_enabled, false) THEN
    RAISE EXCEPTION 'Workday workflow is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  v_target_uid := COALESCE(p_target_user_id, v_actor_id);

  IF NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = v_target_uid AND p.status = 'active') THEN
    RAISE EXCEPTION 'Target user must have an active profile.' USING ERRCODE = 'P0001';
  END IF;

  SELECT cm.role INTO v_target_role
  FROM public.company_memberships cm
  WHERE cm.company_id = p_company_id AND cm.user_id = v_target_uid AND cm.status = 'active';
  IF NOT FOUND OR v_target_role IS NULL THEN
    RAISE EXCEPTION 'Target user is not an active member of this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_target_uid <> v_actor_id THEN
    IF v_actor_role NOT IN ('owner', 'admin', 'manager') THEN
      RAISE EXCEPTION 'Only company owners, admins, or authorized managers can mark another employee''s workday as missed.'
        USING ERRCODE = 'P0001';
    END IF;
    IF v_actor_role = 'manager' THEN
      IF v_target_role <> 'employee' OR NOT public.is_within_reporting_scope(p_company_id, v_actor_id, v_target_uid) THEN
        RAISE EXCEPTION 'Managers can only mark missed EOD for direct-report employees.' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(p_company_id::text || ':' || v_target_uid::text));

  v_today := public.get_company_work_date(p_company_id, v_now);
  IF p_work_date >= v_today THEN
    RAISE EXCEPTION 'Cannot mark today or a future date (%) as missed EOD.', p_work_date USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.time_entries te
    WHERE te.company_id = p_company_id AND te.user_id = v_target_uid AND te.deleted_at IS NULL AND te.status IN ('running', 'paused')
  ) THEN
    RAISE EXCEPTION 'Cannot mark missed EOD while employee has an active or paused work session in this company.' USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions bs JOIN public.time_entries te ON te.id = bs.time_entry_id
    WHERE bs.company_id = p_company_id AND bs.user_id = v_target_uid AND bs.deleted_at IS NULL AND bs.ended_at IS NULL AND te.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Cannot mark missed EOD while employee has an active open break.' USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_old FROM public.employee_workdays ew
  WHERE ew.company_id = p_company_id AND ew.user_id = v_target_uid AND ew.work_date = p_work_date FOR UPDATE;

  IF FOUND THEN
    IF v_old.status = 'submitted' THEN
      RAISE EXCEPTION 'Workday % is already submitted.', p_work_date USING ERRCODE = 'P0001';
    ELSIF v_old.status = 'missed_eod' THEN
      RETURN v_old;
    END IF;

    UPDATE public.employee_workdays
    SET status = 'missed_eod',
        missed_marked_at = v_now,
        missed_marked_by = v_actor_id,
        missed_reason = COALESCE(p_reason, '')
    WHERE id = v_old.id;

    v_result := public.recalculate_workday_totals(v_old.id);
  ELSE
    INSERT INTO public.employee_workdays (
      company_id, user_id, work_date, status, started_at, started_source,
      missed_marked_at, missed_marked_by, missed_reason
    )
    VALUES (
      p_company_id, v_target_uid, p_work_date, 'missed_eod', NULL, 'missed_eod_backfill',
      v_now, v_actor_id, COALESCE(p_reason, '')
    )
    RETURNING * INTO v_result;

    v_result := public.recalculate_workday_totals(v_result.id);
  END IF;

  PERFORM public.write_audit_log(
    p_company_id, v_actor_id, v_actor_role, 'workday.marked_missed_eod', 'employee_workdays', v_result.id::text,
    CASE WHEN v_old.id IS NOT NULL THEN jsonb_build_object('status', v_old.status) ELSE NULL END,
    jsonb_build_object(
      'target_user_id', v_target_uid,
      'work_date', p_work_date,
      'status', 'missed_eod',
      'self_service', (v_target_uid = v_actor_id),
      'reason', COALESCE(p_reason, '')
    )
  );

  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION public.submit_late_workday_summary(
  p_workday_id uuid,
  p_eod_summary text,
  p_late_note text DEFAULT ''
)
RETURNS public.employee_workdays
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_workflow_enabled boolean;
  v_now timestamptz := now();
  v_eod_summary text;
  v_light public.employee_workdays;
  v_workday public.employee_workdays;
  v_updated public.employee_workdays;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  v_eod_summary := public.normalize_required_summary(p_eod_summary, 'Late EOD summary', 15);

  SELECT * INTO v_light FROM public.employee_workdays ew WHERE ew.id = p_workday_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Workday not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = v_light.company_id;
  IF NOT COALESCE(v_workflow_enabled, false) THEN
    RAISE EXCEPTION 'Workday workflow is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id THEN
    RAISE EXCEPTION 'Only the employee who owns this missed workday can submit their late EOD summary.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_workday FROM public.employee_workdays ew WHERE ew.id = p_workday_id FOR UPDATE;
  IF v_workday.status <> 'missed_eod' THEN
    RAISE EXCEPTION 'Late summary submission requires missed_eod status (current: %).', v_workday.status USING ERRCODE = 'P0001';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.time_entries te
    WHERE te.company_id = v_workday.company_id AND te.user_id = v_workday.user_id AND te.deleted_at IS NULL AND te.status IN ('running', 'paused')
  ) THEN
    RAISE EXCEPTION 'Please stop any active or paused work session before submitting late summary.' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.employee_workdays
  SET status = 'submitted',
      submitted_at = v_now,
      late_submitted_at = v_now,
      eod_summary = v_eod_summary,
      late_submission_note = COALESCE(p_late_note, '')
  WHERE id = v_workday.id;

  v_updated := public.recalculate_workday_totals(v_workday.id);

  PERFORM public.write_audit_log(
    v_workday.company_id, v_actor_id, v_actor_role, 'workday.late_summary_submitted', 'employee_workdays', v_workday.id::text,
    jsonb_build_object('status', 'missed_eod'),
    jsonb_build_object('status', 'submitted', 'work_date', v_workday.work_date, 'late_note', COALESCE(p_late_note, ''), 'total_work_seconds', v_updated.total_work_seconds, 'total_break_seconds', v_updated.total_break_seconds)
  );

  RETURN v_updated;
END;
$$;

-- 4i. Work Sessions, Timers, Breaks & Manual Entries
CREATE OR REPLACE FUNCTION public.start_work_session(
  p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL,
  p_description text DEFAULT '',
  p_company_id uuid DEFAULT NULL
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_company_id uuid;
  v_actor_role text;
  v_now timestamptz := now();
  v_today date;
  v_workflow_enabled boolean;
  v_workday public.employee_workdays;
  v_project public.projects;
  v_task public.tasks;
  v_workday_id uuid := NULL;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  IF p_project_id IS NULL AND p_task_id IS NOT NULL THEN RAISE EXCEPTION 'A task cannot be selected without a project.' USING ERRCODE = 'P0001'; END IF;

  IF p_project_id IS NOT NULL THEN
    SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Project not found.' USING ERRCODE = 'P0001'; END IF;
    v_company_id := v_project.company_id;
    IF p_company_id IS NOT NULL AND p_company_id <> v_company_id THEN
      RAISE EXCEPTION 'Project does not belong to specified company.' USING ERRCODE = 'P0001';
    END IF;
  ELSE
    v_company_id := public.resolve_actor_company_id(v_actor_id, p_company_id);
  END IF;

  v_actor_role := public.require_active_actor_role(v_company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_company_id::text || ':' || v_actor_id::text));

  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = v_company_id;
  v_today := public.get_company_work_date(v_company_id, v_now);

  IF COALESCE(v_workflow_enabled, false) THEN
    SELECT * INTO v_workday FROM public.employee_workdays ew
    WHERE ew.company_id = v_company_id AND ew.user_id = v_actor_id AND ew.work_date = v_today FOR UPDATE;

    IF NOT FOUND THEN RAISE EXCEPTION 'Please start your workday before starting a work session.' USING ERRCODE = 'P0001';
    ELSIF v_workday.status = 'submitted' THEN RAISE EXCEPTION 'Workday for % has already been submitted; cannot start a new work session.', v_today USING ERRCODE = 'P0001';
    ELSIF v_workday.status = 'missed_eod' THEN RAISE EXCEPTION 'Workday for % is marked missed_eod; submit your late summary or contact admin.', v_today USING ERRCODE = 'P0001';
    END IF;
    v_workday_id := v_workday.id;
  END IF;

  IF p_project_id IS NULL THEN
    IF length(trim(COALESCE(p_description, ''))) = 0 THEN
      RAISE EXCEPTION 'Ad-hoc time entries without a project require a work description.' USING ERRCODE = 'P0001';
    END IF;
  ELSE
    IF v_project.status <> 'active' THEN RAISE EXCEPTION 'Cannot start timer on an archived project.' USING ERRCODE = 'P0001'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = v_actor_id) THEN
      RAISE EXCEPTION 'You are not a member of project %.', v_project.id USING ERRCODE = 'P0001';
    END IF;
    IF p_task_id IS NOT NULL THEN
      SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id;
      IF NOT FOUND OR v_task.project_id <> v_project.id OR v_task.company_id <> v_company_id THEN
        RAISE EXCEPTION 'Task does not belong to selected project and company.' USING ERRCODE = 'P0001';
      END IF;
      IF v_task.status = 'archived' THEN RAISE EXCEPTION 'Cannot log time against an archived task.' USING ERRCODE = 'P0001'; END IF;
      IF NOT EXISTS (SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND ta.user_id = v_actor_id) THEN
        RAISE EXCEPTION 'You are not assigned to task %.', v_task.id USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.time_entries te
    WHERE te.company_id = v_company_id AND te.user_id = v_actor_id AND te.deleted_at IS NULL AND te.status IN ('running', 'paused')
  ) THEN
    RAISE EXCEPTION 'An active or paused work session is already open.' USING ERRCODE = 'P0001';
  END IF;

  INSERT INTO public.time_entries (
    company_id, workday_id, user_id, project_id, task_id, description,
    status, entry_type, work_date, started_at, last_resumed_at
  )
  VALUES (
    v_company_id, v_workday_id, v_actor_id, p_project_id, p_task_id, trim(COALESCE(p_description, '')),
    'running', 'timer', v_today, v_now, v_now
  )
  RETURNING * INTO v_entry;

  RETURN v_entry;
END;
$$;

CREATE OR REPLACE FUNCTION public.start_timer(
  p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL,
  p_description text DEFAULT '',
  p_company_id uuid DEFAULT NULL
)
RETURNS public.time_entries
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN public.start_work_session(p_project_id, p_task_id, p_description, p_company_id);
END;
$$;

CREATE OR REPLACE FUNCTION public._internal_stop_work_session(
  p_entry_id uuid,
  p_description text DEFAULT NULL,
  p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL,
  p_set_project_null boolean DEFAULT false,
  p_set_task_null boolean DEFAULT false
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_now timestamptz := now();
  v_light public.time_entries;
  v_entry public.time_entries;
  v_new_project_id uuid;
  v_new_task_id uuid;
  v_new_desc text;
  v_elapsed integer;
  v_total_seconds integer;
  v_break_seconds integer;
  v_task public.tasks;
  v_stopped public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_light FROM public.time_entries te WHERE te.id = p_entry_id AND te.deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only the entry owner or a company owner/admin can stop this work session.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries te WHERE te.id = p_entry_id AND te.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.lock_status <> 'unlocked' THEN RAISE EXCEPTION 'Locked or approved time entries cannot be modified.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.status = 'completed' THEN RAISE EXCEPTION 'Work session is already completed.' USING ERRCODE = 'P0001'; END IF;

  IF v_entry.status = 'paused' OR EXISTS (
    SELECT 1 FROM public.break_sessions bs WHERE bs.time_entry_id = v_entry.id AND bs.deleted_at IS NULL AND bs.ended_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Please end your active break before stopping this work session.' USING ERRCODE = 'P0001';
  END IF;

  v_new_project_id := CASE WHEN p_set_project_null THEN NULL ELSE COALESCE(p_project_id, v_entry.project_id) END;
  v_new_task_id := CASE WHEN v_new_project_id IS NULL OR p_set_task_null THEN NULL ELSE COALESCE(p_task_id, v_entry.task_id) END;
  v_new_desc := public.normalize_required_summary(COALESCE(p_description, v_entry.description), 'Work session summary', 15);

  IF v_new_project_id IS NOT NULL THEN
    IF NOT EXISTS (SELECT 1 FROM public.projects p WHERE p.id = v_new_project_id AND p.company_id = v_entry.company_id AND (p.status = 'active' OR p.id = v_entry.project_id)) THEN
      RAISE EXCEPTION 'Invalid or archived project.' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_new_project_id AND pm.user_id = v_entry.user_id) THEN
      RAISE EXCEPTION 'Employee is not a member of the target project.' USING ERRCODE = 'P0001';
    END IF;
    IF v_new_task_id IS NOT NULL THEN
      SELECT * INTO v_task FROM public.tasks t WHERE t.id = v_new_task_id;
      IF NOT FOUND OR v_task.project_id <> v_new_project_id OR v_task.status = 'archived' THEN
        RAISE EXCEPTION 'Task does not belong to target project or is archived.' USING ERRCODE = 'P0001';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = v_new_task_id AND ta.user_id = v_entry.user_id) THEN
        RAISE EXCEPTION 'Employee is not assigned to target task.' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  v_elapsed := GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(v_entry.last_resumed_at, v_entry.started_at, v_now))))::integer);
  v_total_seconds := GREATEST(1, v_entry.accumulated_seconds + v_elapsed);

  SELECT COALESCE(SUM(bs.duration_seconds), 0)::integer INTO v_break_seconds
  FROM public.break_sessions bs WHERE bs.time_entry_id = v_entry.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL;

  UPDATE public.time_entries
  SET project_id = v_new_project_id,
      task_id = v_new_task_id,
      description = v_new_desc,
      status = 'completed',
      ended_at = v_now,
      last_resumed_at = NULL,
      accumulated_seconds = v_total_seconds,
      duration_seconds = v_total_seconds,
      break_seconds = v_break_seconds
  WHERE id = v_entry.id
  RETURNING * INTO v_stopped;

  PERFORM public.recalculate_workdays_for_interval(
    v_stopped.company_id, v_stopped.user_id, v_stopped.started_at, v_stopped.ended_at, v_stopped.workday_id
  );
  RETURN v_stopped;
END;
$$;

CREATE OR REPLACE FUNCTION public.stop_work_session(
  p_entry_id uuid, p_description text DEFAULT NULL, p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL, p_set_project_null boolean DEFAULT false, p_set_task_null boolean DEFAULT false
)
RETURNS public.time_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN public._internal_stop_work_session(p_entry_id, p_description, p_project_id, p_task_id, p_set_project_null, p_set_task_null);
END;
$$;

CREATE OR REPLACE FUNCTION public.stop_timer(
  p_entry_id uuid, p_description text DEFAULT NULL, p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL, p_set_project_null boolean DEFAULT false, p_set_task_null boolean DEFAULT false
)
RETURNS public.time_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN public._internal_stop_work_session(p_entry_id, p_description, p_project_id, p_task_id, p_set_project_null, p_set_task_null);
END;
$$;

CREATE OR REPLACE FUNCTION public.start_break(
  p_entry_id uuid,
  p_category text DEFAULT 'other',
  p_notes text DEFAULT ''
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_now timestamptz := now();
  v_clean_category text := lower(trim(COALESCE(p_category, 'other')));
  v_clean_notes text := trim(COALESCE(p_notes, ''));
  v_light public.time_entries;
  v_entry public.time_entries;
  v_break public.break_sessions;
  v_elapsed integer;
  v_total integer;
  v_updated public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  IF v_clean_category NOT IN ('lunch', 'tea_coffee', 'personal', 'meeting', 'other') THEN
    RAISE EXCEPTION 'Invalid break category %.', p_category USING ERRCODE = 'P0001';
  END IF;

  SELECT * INTO v_light FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Not authorized to start a break for this timer.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.lock_status <> 'unlocked' THEN RAISE EXCEPTION 'Locked or approved time entries cannot be paused for a break.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.status <> 'running' THEN RAISE EXCEPTION 'Breaks can only be started on a running work session.' USING ERRCODE = 'P0001'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions WHERE company_id = v_entry.company_id AND user_id = v_entry.user_id AND ended_at IS NULL AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'An active break is already in progress.' USING ERRCODE = 'P0001';
  END IF;

  v_elapsed := GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(v_entry.last_resumed_at, v_entry.started_at, v_now))))::integer);
  v_total := v_entry.accumulated_seconds + v_elapsed;

  INSERT INTO public.break_sessions (company_id, time_entry_id, user_id, category, notes, started_at, ended_at, duration_seconds)
  VALUES (v_entry.company_id, v_entry.id, v_entry.user_id, v_clean_category, v_clean_notes, v_now, NULL, 0)
  RETURNING * INTO v_break;

  UPDATE public.time_entries
  SET status = 'paused', accumulated_seconds = v_total, duration_seconds = v_total, last_resumed_at = NULL
  WHERE id = v_entry.id RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_entry.company_id, v_actor_id, v_actor_role, 'break_session.started', 'break_sessions', v_break.id::text, NULL,
    jsonb_build_object('time_entry_id', v_entry.id, 'user_id', v_entry.user_id, 'category', v_break.category, 'started_at', v_break.started_at)
  );

  RETURN v_updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.end_break(
  p_entry_id uuid,
  p_break_id uuid DEFAULT NULL
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_now timestamptz := now();
  v_light public.time_entries;
  v_entry public.time_entries;
  v_break public.break_sessions;
  v_break_dur integer;
  v_total_break integer;
  v_updated public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_light FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only the session owner or an admin can end this break.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.lock_status <> 'unlocked' THEN RAISE EXCEPTION 'Locked or approved time entries cannot be resumed.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.status <> 'paused' THEN RAISE EXCEPTION 'This work session is not currently on break.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_break FROM public.break_sessions bs
  WHERE bs.time_entry_id = v_entry.id AND bs.deleted_at IS NULL AND bs.ended_at IS NULL AND (p_break_id IS NULL OR bs.id = p_break_id)
  ORDER BY bs.started_at DESC LIMIT 1 FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Active break session not found for this timer.' USING ERRCODE = 'P0001'; END IF;

  v_break_dur := GREATEST(0, floor(extract(epoch FROM (v_now - v_break.started_at)))::integer);
  UPDATE public.break_sessions SET ended_at = v_now, duration_seconds = v_break_dur WHERE id = v_break.id;

  SELECT COALESCE(SUM(bs.duration_seconds), 0)::integer INTO v_total_break
  FROM public.break_sessions bs WHERE bs.time_entry_id = v_entry.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL;

  UPDATE public.time_entries
  SET status = 'running', last_resumed_at = v_now, break_seconds = v_total_break
  WHERE id = v_entry.id RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_entry.company_id, v_actor_id, v_actor_role, 'break_session.ended', 'break_sessions', v_break.id::text,
    jsonb_build_object('ended_at', NULL, 'duration_seconds', 0),
    jsonb_build_object('time_entry_id', v_entry.id, 'user_id', v_entry.user_id, 'category', v_break.category, 'ended_at', v_now, 'duration_seconds', v_break_dur)
  );

  RETURN v_updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.pause_timer(p_entry_id uuid)
RETURNS public.time_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN public.start_break(p_entry_id, 'other', '');
END;
$$;

CREATE OR REPLACE FUNCTION public.resume_timer(p_entry_id uuid)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_now timestamptz := now();
  v_light public.time_entries;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_light FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Not authorized to resume this timer.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.lock_status <> 'unlocked' THEN RAISE EXCEPTION 'Locked or approved time entries cannot be resumed.' USING ERRCODE = 'P0001'; END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions WHERE time_entry_id = v_entry.id AND ended_at IS NULL AND deleted_at IS NULL
  ) THEN
    RETURN public.end_break(p_entry_id, NULL);
  END IF;

  IF v_entry.status <> 'paused' THEN
    RAISE EXCEPTION 'Only a paused timer can be resumed.' USING ERRCODE = 'P0001';
  END IF;

  UPDATE public.time_entries SET last_resumed_at = v_now, status = 'running' WHERE id = v_entry.id RETURNING * INTO v_entry;
  RETURN v_entry;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_manual_time_entry(
  p_project_id uuid,
  p_started_at timestamptz,
  p_ended_at timestamptz,
  p_task_id uuid DEFAULT NULL,
  p_description text DEFAULT '',
  p_target_user_id uuid DEFAULT NULL,
  p_company_id uuid DEFAULT NULL
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_target_uid uuid;
  v_company_id uuid;
  v_now timestamptz := now();
  v_today date;
  v_work_date date;
  v_end_date date;
  v_days_in_past integer;
  v_duration integer;
  v_desc text;
  v_workflow_enabled boolean;
  v_project public.projects;
  v_task public.tasks;
  v_workday public.employee_workdays;
  v_workday_id uuid := NULL;
  v_backdate_override boolean := false;
  v_submitted_override boolean := false;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  IF p_started_at IS NULL OR p_ended_at IS NULL OR p_ended_at <= p_started_at THEN
    RAISE EXCEPTION 'Ended timestamp must be strictly after started timestamp.' USING ERRCODE = 'P0001';
  END IF;
  IF p_ended_at > (v_now + interval '2 minutes') THEN
    RAISE EXCEPTION 'Cannot create manual time entries in the future.' USING ERRCODE = 'P0001';
  END IF;
  IF p_project_id IS NULL AND p_task_id IS NOT NULL THEN
    RAISE EXCEPTION 'A task cannot be selected without a project.' USING ERRCODE = 'P0001';
  END IF;

  v_desc := public.normalize_required_summary(p_description, 'Work session summary', 15);

  IF p_project_id IS NOT NULL THEN
    SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Project not found.' USING ERRCODE = 'P0001'; END IF;
    v_company_id := v_project.company_id;
    IF p_company_id IS NOT NULL AND p_company_id <> v_company_id THEN
      RAISE EXCEPTION 'Project does not belong to specified company.' USING ERRCODE = 'P0001';
    END IF;
  ELSE
    v_company_id := public.resolve_actor_company_id(v_actor_id, p_company_id);
  END IF;

  v_actor_role := public.require_active_actor_role(v_company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  v_target_uid := COALESCE(p_target_user_id, v_actor_id);
  IF v_target_uid <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can create manual time entries for another employee.' USING ERRCODE = 'P0001';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.company_memberships cm JOIN public.profiles pr ON pr.id = cm.user_id
    WHERE cm.company_id = v_company_id AND cm.user_id = v_target_uid AND cm.status = 'active' AND pr.status = 'active'
  ) THEN
    RAISE EXCEPTION 'Target employee must have an active membership and active profile in this company.' USING ERRCODE = 'P0001';
  END IF;

  IF p_project_id IS NOT NULL THEN
    IF v_project.status <> 'active' THEN RAISE EXCEPTION 'Cannot log manual time on an archived project.' USING ERRCODE = 'P0001'; END IF;
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_project.id AND pm.user_id = v_target_uid) THEN
      RAISE EXCEPTION 'Target employee is not a member of project %.', v_project.id USING ERRCODE = 'P0001';
    END IF;
    IF p_task_id IS NOT NULL THEN
      SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id;
      IF NOT FOUND OR v_task.project_id <> v_project.id OR v_task.status = 'archived' THEN
        RAISE EXCEPTION 'Task is invalid, mismatched, or archived.' USING ERRCODE = 'P0001';
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = v_task.id AND ta.user_id = v_target_uid) THEN
        RAISE EXCEPTION 'Target employee is not assigned to task %.', v_task.id USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  v_today := public.get_company_work_date(v_company_id, v_now);
  v_work_date := public.get_company_work_date(v_company_id, p_started_at);
  v_end_date := public.get_company_work_date(v_company_id, p_ended_at);

  IF v_work_date > v_today OR v_end_date > v_today THEN
    RAISE EXCEPTION 'Cannot create manual time entries on future company dates.' USING ERRCODE = 'P0001';
  END IF;

  v_days_in_past := (v_today - v_work_date);
  IF v_days_in_past > 30 THEN
    IF v_actor_role NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'Employees can only create manual entries up to 30 days in the past.' USING ERRCODE = 'P0001';
    END IF;
    v_backdate_override := true;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_company_id::text || ':' || v_target_uid::text));

  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = v_company_id;

  IF COALESCE(v_workflow_enabled, false) THEN
    SELECT * INTO v_workday FROM public.employee_workdays ew
    WHERE ew.company_id = v_company_id AND ew.user_id = v_target_uid AND ew.work_date = v_work_date FOR UPDATE;

    IF NOT FOUND THEN
      IF v_actor_role IN ('owner', 'admin') THEN
        IF v_work_date = v_today THEN
          INSERT INTO public.employee_workdays (company_id, user_id, work_date, status, started_at, started_source)
          VALUES (v_company_id, v_target_uid, v_work_date, 'active', NULL, 'admin_manual_entry')
          RETURNING * INTO v_workday;
        ELSE
          INSERT INTO public.employee_workdays (company_id, user_id, work_date, status, started_at, started_source, missed_marked_at, missed_marked_by, missed_reason)
          VALUES (v_company_id, v_target_uid, v_work_date, 'missed_eod', NULL, 'admin_manual_entry', v_now, v_actor_id, 'Initialized via Owner/Admin manual backdate entry')
          RETURNING * INTO v_workday;
        END IF;
      ELSE
        IF v_work_date = v_today THEN RAISE EXCEPTION 'Please start your workday before logging manual time for today.' USING ERRCODE = 'P0001';
        ELSE RAISE EXCEPTION 'No workday exists for %; past dates require missed_eod recovery or admin entry.', v_work_date USING ERRCODE = 'P0001';
        END IF;
      END IF;
    ELSIF v_workday.status = 'submitted' THEN
      IF v_actor_role NOT IN ('owner', 'admin') THEN
        RAISE EXCEPTION 'Workday % is submitted and locked against employee manual entries.', v_work_date USING ERRCODE = 'P0001';
      END IF;
      v_submitted_override := true;
    END IF;
    v_workday_id := v_workday.id;
  END IF;

  v_duration := GREATEST(1, floor(extract(epoch FROM (p_ended_at - p_started_at)))::integer);

  INSERT INTO public.time_entries (
    company_id, workday_id, user_id, project_id, task_id, description,
    status, entry_type, work_date, started_at, ended_at, accumulated_seconds, duration_seconds
  )
  VALUES (
    v_company_id, v_workday_id, v_target_uid, p_project_id, p_task_id, v_desc,
    'completed', 'manual', v_work_date, p_started_at, p_ended_at, v_duration, v_duration
  )
  RETURNING * INTO v_entry;

  PERFORM public.recalculate_workdays_for_interval(
    v_company_id, v_target_uid, v_entry.started_at, v_entry.ended_at, v_workday_id
  );

  IF v_backdate_override OR v_submitted_override OR v_target_uid <> v_actor_id THEN
    PERFORM public.write_audit_log(
      v_company_id, v_actor_id, v_actor_role, 'time_entry.manual_created', 'time_entries', v_entry.id::text, NULL,
      jsonb_build_object(
        'target_user_id', v_target_uid, 'work_date', v_work_date, 'days_in_past', v_days_in_past,
        'admin_backdate_override', v_backdate_override, 'admin_submitted_workday_override', v_submitted_override
      )
    );
  END IF;

  RETURN v_entry;
END;
$$;

CREATE OR REPLACE FUNCTION public.update_work_session(
  p_entry_id uuid, p_project_id uuid DEFAULT NULL, p_task_id uuid DEFAULT NULL,
  p_set_task_null boolean DEFAULT false, p_description text DEFAULT NULL,
  p_started_at timestamptz DEFAULT NULL, p_ended_at timestamptz DEFAULT NULL, p_set_project_null boolean DEFAULT false
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_now timestamptz := now();
  v_today date;
  v_light public.time_entries;
  v_entry public.time_entries;
  v_old_workday public.employee_workdays;
  v_new_workday public.employee_workdays;
  v_old_workday_id uuid;
  v_new_workday_id uuid;
  v_old_work_date date;
  v_new_work_date date;
  v_new_end_date date;
  v_old_days_in_past integer := 0;
  v_new_days_in_past integer := 0;
  v_days_in_past integer := 0;
  v_workflow_enabled boolean := false;
  v_timestamps_edited boolean := false;
  v_backdate_override boolean := false;
  v_submitted_override boolean := false;
  v_new_project_id uuid;
  v_new_task_id uuid;
  v_new_desc text;
  v_new_start timestamptz;
  v_new_end timestamptz;
  v_offset interval := interval '0';
  v_brk public.break_sessions;
  v_prev_break_end timestamptz := NULL;
  v_shifted_start timestamptz;
  v_shifted_end timestamptz;
  v_breaks_shifted_count integer := 0;
  v_gross_seconds integer := 0;
  v_recorded_break_seconds integer := 0;
  v_new_dur integer;
  v_new_break_dur integer;
  v_task public.tasks;
  v_updated public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_light FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only the entry owner or company owner/admin can update this time entry.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be modified until unlocked.' USING ERRCODE = 'P0001';
  END IF;

  v_old_workday_id := v_entry.workday_id;
  v_today := public.get_company_work_date(v_entry.company_id, v_now);
  v_old_work_date := COALESCE(
    v_entry.work_date,
    public.get_company_work_date(v_entry.company_id, COALESCE(v_entry.started_at, v_now))
  );

  IF v_old_workday_id IS NOT NULL THEN
    SELECT * INTO v_old_workday FROM public.employee_workdays WHERE id = v_old_workday_id FOR UPDATE;
    IF FOUND AND v_old_workday.status = 'submitted' THEN
      IF v_actor_role NOT IN ('owner', 'admin') THEN
        RAISE EXCEPTION 'Cannot edit entries belonging to a submitted workday.' USING ERRCODE = 'P0001';
      END IF;
      v_submitted_override := true;
    END IF;
  END IF;

  v_new_project_id := CASE WHEN p_set_project_null THEN NULL ELSE COALESCE(p_project_id, v_entry.project_id) END;
  v_new_task_id := CASE WHEN v_new_project_id IS NULL OR p_set_task_null THEN NULL ELSE COALESCE(p_task_id, v_entry.task_id) END;

  IF v_entry.status = 'completed' OR p_description IS NOT NULL THEN
    v_new_desc := public.normalize_required_summary(COALESCE(p_description, v_entry.description), 'Work session summary', 15);
  ELSE
    v_new_desc := trim(COALESCE(v_entry.description, ''));
    IF v_new_project_id IS NULL AND length(v_new_desc) = 0 THEN
      RAISE EXCEPTION 'Ad-hoc time entries require a work description.' USING ERRCODE = 'P0001';
    END IF;
  END IF;

  IF v_new_project_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.projects p
      WHERE p.id = v_new_project_id AND p.company_id = v_entry.company_id AND (p.status = 'active' OR p.id = v_entry.project_id)
    ) THEN
      RAISE EXCEPTION 'Invalid or archived target project.' USING ERRCODE = 'P0001';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = v_new_project_id AND pm.user_id = v_entry.user_id) THEN
      RAISE EXCEPTION 'Employee is not a member of the target project.' USING ERRCODE = 'P0001';
    END IF;
    IF v_new_task_id IS NOT NULL THEN
      SELECT * INTO v_task FROM public.tasks t WHERE t.id = v_new_task_id;
      IF NOT FOUND OR v_task.project_id <> v_new_project_id THEN RAISE EXCEPTION 'Task does not belong to target project.' USING ERRCODE = 'P0001'; END IF;
      IF NOT EXISTS (SELECT 1 FROM public.task_assignees ta WHERE ta.task_id = v_new_task_id AND ta.user_id = v_entry.user_id) THEN
        RAISE EXCEPTION 'Employee is not assigned to target task.' USING ERRCODE = 'P0001';
      END IF;
    END IF;
  END IF;

  v_timestamps_edited := (
    (p_started_at IS NOT NULL AND p_started_at IS DISTINCT FROM v_entry.started_at)
    OR (p_ended_at IS NOT NULL AND p_ended_at IS DISTINCT FROM v_entry.ended_at)
  );

  IF v_entry.status <> 'completed' THEN
    IF p_started_at IS NOT NULL OR p_ended_at IS NOT NULL THEN
      RAISE EXCEPTION 'Cannot manually override timestamps while session is active/paused.' USING ERRCODE = 'P0001';
    END IF;
    v_new_start := v_entry.started_at;
    v_new_end := v_entry.ended_at;
    v_new_dur := v_entry.duration_seconds;
    v_new_break_dur := v_entry.break_seconds;
    v_new_work_date := v_old_work_date;
    v_new_workday_id := v_old_workday_id;
  ELSIF NOT v_timestamps_edited THEN
    v_new_start := v_entry.started_at;
    v_new_end := v_entry.ended_at;
    v_new_dur := v_entry.duration_seconds;
    v_new_break_dur := v_entry.break_seconds;
    v_new_work_date := v_old_work_date;
    v_new_workday_id := v_old_workday_id;
  ELSE
    v_new_start := COALESCE(p_started_at, v_entry.started_at);
    v_new_end := COALESCE(p_ended_at, v_entry.ended_at);

    IF v_new_start IS NULL OR v_new_end IS NULL OR v_new_end <= v_new_start THEN
      RAISE EXCEPTION 'Ended timestamp must be strictly after started timestamp.' USING ERRCODE = 'P0001';
    END IF;

    IF v_new_end > (v_now + interval '2 minutes') THEN
      RAISE EXCEPTION 'Cannot update entry timestamps into the future.' USING ERRCODE = 'P0001';
    END IF;

    v_new_work_date := public.get_company_work_date(v_entry.company_id, v_new_start);
    v_new_end_date := public.get_company_work_date(v_entry.company_id, v_new_end);

    IF v_new_work_date > v_today OR v_new_end_date > v_today THEN
      RAISE EXCEPTION 'Cannot update entry timestamps to future company dates.' USING ERRCODE = 'P0001';
    END IF;

    v_old_days_in_past := (v_today - v_old_work_date);
    v_new_days_in_past := (v_today - v_new_work_date);
    v_days_in_past := GREATEST(v_old_days_in_past, v_new_days_in_past);

    IF v_old_days_in_past > 30 OR v_new_days_in_past > 30 THEN
      IF v_actor_role NOT IN ('owner', 'admin') THEN
        RAISE EXCEPTION 'Employees can only edit entry timestamps within 30 days in the past.' USING ERRCODE = 'P0001';
      END IF;
      v_backdate_override := true;
    END IF;

    IF v_entry.started_at IS NULL THEN
      RAISE EXCEPTION 'Cannot edit timestamps of an entry missing started_at.' USING ERRCODE = 'P0001';
    END IF;

    v_offset := (v_new_start - v_entry.started_at);

    FOR v_brk IN
      SELECT * FROM public.break_sessions bs
      WHERE bs.time_entry_id = v_entry.id AND bs.deleted_at IS NULL
      ORDER BY bs.started_at ASC, bs.id ASC
      FOR UPDATE
    LOOP
      IF v_brk.ended_at IS NULL THEN
        RAISE EXCEPTION 'Cannot edit entry timestamps while an open break session exists.' USING ERRCODE = 'P0001';
      END IF;
      IF v_brk.started_at IS NULL OR v_brk.ended_at < v_brk.started_at OR v_brk.duration_seconds < 0 THEN
        RAISE EXCEPTION 'Break session % contains invalid or negative interval metadata.', v_brk.id USING ERRCODE = 'P0001';
      END IF;
      IF v_prev_break_end IS NOT NULL AND v_brk.started_at < v_prev_break_end THEN
        RAISE EXCEPTION 'Existing break sessions overlap; cannot safely adjust session timestamps.' USING ERRCODE = 'P0001';
      END IF;

      v_shifted_start := v_brk.started_at + v_offset;
      v_shifted_end   := v_brk.ended_at   + v_offset;

      IF v_shifted_end < v_shifted_start THEN
        RAISE EXCEPTION 'Shifted break session % would produce a negative duration.', v_brk.id USING ERRCODE = 'P0001';
      END IF;
      IF v_shifted_start < v_new_start OR v_shifted_end > v_new_end THEN
        RAISE EXCEPTION 'Break session % (% to %) falls outside updated work session bounds (% to %).',
          v_brk.id, v_shifted_start, v_shifted_end, v_new_start, v_new_end USING ERRCODE = 'P0001';
      END IF;
      IF v_shifted_end > (v_now + interval '2 minutes') THEN
        RAISE EXCEPTION 'Shifted break session % extends into the future.', v_brk.id USING ERRCODE = 'P0001';
      END IF;

      IF v_offset <> interval '0' THEN
        UPDATE public.break_sessions
        SET started_at = v_shifted_start,
            ended_at   = v_shifted_end
        WHERE id = v_brk.id;
        v_breaks_shifted_count := v_breaks_shifted_count + 1;
      END IF;

      v_recorded_break_seconds := v_recorded_break_seconds + v_brk.duration_seconds;
      v_prev_break_end := v_brk.ended_at;
    END LOOP;

    v_gross_seconds := GREATEST(0, floor(extract(epoch FROM (v_new_end - v_new_start)))::integer);

    IF v_gross_seconds <= v_recorded_break_seconds THEN
      RAISE EXCEPTION 'Edited time interval (% seconds) cannot accommodate recorded break duration (% seconds) with positive net work time.',
        v_gross_seconds, v_recorded_break_seconds USING ERRCODE = 'P0001';
    END IF;

    v_new_dur := v_gross_seconds - v_recorded_break_seconds;
    v_new_break_dur := v_recorded_break_seconds;

    SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = v_entry.company_id;

    IF COALESCE(v_workflow_enabled, false) THEN
      IF v_old_workday_id IS NOT NULL AND v_old_workday.id IS NOT NULL AND v_old_workday.work_date = v_new_work_date THEN
        v_new_workday_id := v_old_workday_id;
      ELSE
        SELECT * INTO v_new_workday
        FROM public.employee_workdays ew
        WHERE ew.company_id = v_entry.company_id
          AND ew.user_id = v_entry.user_id
          AND ew.work_date = v_new_work_date
        FOR UPDATE;

        IF FOUND THEN
          IF v_new_workday.status = 'submitted' THEN
            IF v_actor_role NOT IN ('owner', 'admin') THEN
              RAISE EXCEPTION 'Workday % is submitted and locked against employee timestamp edits.', v_new_work_date USING ERRCODE = 'P0001';
            END IF;
            v_submitted_override := true;
          END IF;
          v_new_workday_id := v_new_workday.id;
        ELSE
          IF v_actor_role IN ('owner', 'admin') THEN
            IF v_new_work_date = v_today THEN
              INSERT INTO public.employee_workdays (company_id, user_id, work_date, status, started_at, started_source)
              VALUES (v_entry.company_id, v_entry.user_id, v_new_work_date, 'active', NULL, 'admin_manual_entry')
              RETURNING * INTO v_new_workday;
            ELSE
              INSERT INTO public.employee_workdays (
                company_id, user_id, work_date, status, started_at, started_source,
                missed_marked_at, missed_marked_by, missed_reason
              )
              VALUES (
                v_entry.company_id, v_entry.user_id, v_new_work_date, 'missed_eod', NULL, 'admin_manual_entry',
                v_now, v_actor_id, 'Initialized via Owner/Admin timestamp-edit reassignment'
              )
              RETURNING * INTO v_new_workday;
            END IF;
            v_new_workday_id := v_new_workday.id;
          ELSE
            IF v_new_work_date = v_today THEN
              RAISE EXCEPTION 'Please start your workday before moving a time entry to today (%).', v_new_work_date USING ERRCODE = 'P0001';
            ELSE
              RAISE EXCEPTION 'No workday exists for %; moving entries to an unstarted past date requires missed_eod recovery or owner/admin entry.', v_new_work_date
                USING ERRCODE = 'P0001';
            END IF;
          END IF;
        END IF;
      END IF;
    ELSE
      v_new_workday_id := CASE WHEN v_new_work_date = v_old_work_date THEN v_old_workday_id ELSE NULL END;
    END IF;
  END IF;

  UPDATE public.time_entries
  SET project_id = v_new_project_id,
      task_id = v_new_task_id,
      description = v_new_desc,
      started_at = v_new_start,
      ended_at = v_new_end,
      work_date = v_new_work_date,
      workday_id = v_new_workday_id,
      duration_seconds = v_new_dur,
      break_seconds = v_new_break_dur,
      accumulated_seconds = CASE WHEN v_entry.status = 'completed' THEN v_new_dur ELSE v_entry.accumulated_seconds END
  WHERE id = v_entry.id
  RETURNING * INTO v_updated;

  PERFORM public.recalculate_workdays_for_interval(
    v_entry.company_id, v_entry.user_id, v_entry.started_at, v_entry.ended_at, v_old_workday_id
  );
  PERFORM public.recalculate_workdays_for_interval(
    v_updated.company_id, v_updated.user_id, v_updated.started_at, v_updated.ended_at, v_new_workday_id
  );

  IF v_backdate_override
     OR v_submitted_override
     OR v_entry.user_id <> v_actor_id
     OR v_timestamps_edited THEN
    PERFORM public.write_audit_log(
      v_entry.company_id, v_actor_id, v_actor_role, 'time_entry.updated', 'time_entries', v_entry.id::text,
      jsonb_build_object(
        'project_id', v_entry.project_id, 'task_id', v_entry.task_id,
        'started_at', v_entry.started_at, 'ended_at', v_entry.ended_at,
        'work_date', v_old_work_date, 'workday_id', v_old_workday_id,
        'duration_seconds', v_entry.duration_seconds, 'break_seconds', v_entry.break_seconds
      ),
      jsonb_build_object(
        'target_user_id', v_entry.user_id, 'project_id', v_updated.project_id, 'task_id', v_updated.task_id,
        'started_at', v_updated.started_at, 'ended_at', v_updated.ended_at,
        'work_date', v_updated.work_date, 'workday_id', v_updated.workday_id,
        'duration_seconds', v_updated.duration_seconds, 'break_seconds', v_updated.break_seconds,
        'days_in_past', v_days_in_past,
        'breaks_shifted_count', v_breaks_shifted_count,
        'admin_backdate_override', v_backdate_override,
        'admin_submitted_workday_override', v_submitted_override,
        'workday_reassigned', (v_updated.workday_id IS DISTINCT FROM v_old_workday_id)
      )
    );
  END IF;

  RETURN v_updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.update_time_entry(
  p_entry_id uuid, p_project_id uuid DEFAULT NULL, p_task_id uuid DEFAULT NULL,
  p_set_task_null boolean DEFAULT false, p_description text DEFAULT NULL,
  p_started_at timestamptz DEFAULT NULL, p_ended_at timestamptz DEFAULT NULL, p_set_project_null boolean DEFAULT false
)
RETURNS public.time_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  RETURN public.update_work_session(p_entry_id, p_project_id, p_task_id, p_set_task_null, p_description, p_started_at, p_ended_at, p_set_project_null);
END;
$$;

CREATE OR REPLACE FUNCTION public.soft_delete_time_entry(
  p_entry_id uuid,
  p_reason text DEFAULT ''
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_now timestamptz := now();
  v_batch_id uuid := gen_random_uuid();
  v_cascade_breaks integer := 0;
  v_light public.time_entries;
  v_entry public.time_entries;
  v_workday public.employee_workdays;
  v_submitted_override boolean := false;
  v_deleted public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_light FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);

  IF NOT public.is_module_enabled(v_light.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is not enabled for this company.' USING ERRCODE = 'P0001';
  END IF;

  IF v_light.user_id <> v_actor_id AND v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only the entry owner or company owner/admin can delete this time entry.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Time entry not found.' USING ERRCODE = 'P0001'; END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be deleted until unlocked.' USING ERRCODE = 'P0001';
  END IF;
  IF v_entry.status IN ('running', 'paused') OR EXISTS (
    SELECT 1 FROM public.break_sessions bs WHERE bs.time_entry_id = v_entry.id AND bs.ended_at IS NULL AND bs.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Active running or paused timers cannot be deleted. Please stop the timer first.' USING ERRCODE = 'P0001';
  END IF;
  IF v_entry.status <> 'completed' THEN RAISE EXCEPTION 'Only completed time entries can be deleted.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.started_at IS NULL OR v_entry.ended_at IS NULL OR v_entry.ended_at < v_entry.started_at OR v_entry.duration_seconds <= 0 THEN
    RAISE EXCEPTION 'Completed time entry must have valid timestamps and duration before deletion.' USING ERRCODE = 'P0001';
  END IF;

  IF v_entry.workday_id IS NOT NULL THEN
    SELECT * INTO v_workday FROM public.employee_workdays WHERE id = v_entry.workday_id FOR UPDATE;
    IF FOUND AND v_workday.status = 'submitted' THEN
      IF v_actor_role NOT IN ('owner', 'admin') THEN
        RAISE EXCEPTION 'Cannot delete entries belonging to a submitted workday.' USING ERRCODE = 'P0001';
      END IF;
      v_submitted_override := true;
    END IF;
  END IF;

  UPDATE public.time_entries
  SET deleted_at = v_now, deleted_by = v_actor_id, delete_reason = COALESCE(trim(p_reason), ''), delete_batch_id = v_batch_id
  WHERE id = v_entry.id RETURNING * INTO v_deleted;

  UPDATE public.break_sessions
  SET deleted_at = v_now, deleted_by = v_actor_id, deleted_with_parent = true, delete_batch_id = v_batch_id
  WHERE time_entry_id = v_entry.id AND deleted_at IS NULL;
  GET DIAGNOSTICS v_cascade_breaks = ROW_COUNT;

  PERFORM public.recalculate_workdays_for_interval(
    v_entry.company_id, v_entry.user_id, v_entry.started_at, v_entry.ended_at, v_entry.workday_id
  );

  PERFORM public.write_audit_log(
    v_entry.company_id, v_actor_id, v_actor_role, 'time_entry.soft_deleted', 'time_entries', v_entry.id::text,
    jsonb_build_object('user_id', v_entry.user_id, 'duration_seconds', v_entry.duration_seconds, 'break_seconds', v_entry.break_seconds, 'status', v_entry.status),
    jsonb_build_object('deleted_at', v_deleted.deleted_at, 'delete_reason', v_deleted.delete_reason, 'delete_batch_id', v_batch_id, 'cascade_deleted_breaks', v_cascade_breaks, 'admin_submitted_workday_override', v_submitted_override)
  );

  RETURN v_deleted;
END;
$$;

CREATE OR REPLACE FUNCTION public.restore_time_entry(p_entry_id uuid)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_restored_breaks integer := 0;
  v_light public.time_entries;
  v_entry public.time_entries;
  v_workday public.employee_workdays;
  v_submitted_override boolean := false;
  v_restored public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;

  SELECT * INTO v_light FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NOT NULL;
  IF NOT FOUND THEN RAISE EXCEPTION 'Soft-deleted time entry not found.' USING ERRCODE = 'P0001'; END IF;

  -- Intentional Owner/Admin recovery exception when core_time is disabled
  v_actor_role := public.require_active_actor_role(v_light.company_id, v_actor_id);
  IF v_actor_role NOT IN ('owner', 'admin') THEN
    RAISE EXCEPTION 'Only company owners and admins can restore deleted time entries.' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('workday_user'), hashtext(v_light.company_id::text || ':' || v_light.user_id::text));

  SELECT * INTO v_entry FROM public.time_entries WHERE id = p_entry_id AND deleted_at IS NOT NULL FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Soft-deleted time entry not found.' USING ERRCODE = 'P0001'; END IF;

  IF v_entry.status <> 'completed' THEN RAISE EXCEPTION 'Cannot restore an incomplete timer entry.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.project_id IS NULL AND v_entry.task_id IS NOT NULL THEN RAISE EXCEPTION 'Cannot restore time entry: task cannot belong to a null project.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.project_id IS NULL AND length(trim(COALESCE(v_entry.description, ''))) = 0 THEN RAISE EXCEPTION 'Cannot restore completed ad-hoc time entry without a work description.' USING ERRCODE = 'P0001'; END IF;
  IF v_entry.started_at IS NULL OR v_entry.ended_at IS NULL OR v_entry.ended_at < v_entry.started_at OR v_entry.duration_seconds <= 0 THEN
    RAISE EXCEPTION 'Cannot restore time entry with incomplete timestamps or invalid duration.' USING ERRCODE = 'P0001';
  END IF;
  IF EXISTS (SELECT 1 FROM public.break_sessions bs WHERE bs.time_entry_id = v_entry.id AND bs.ended_at IS NULL) THEN
    RAISE EXCEPTION 'Cannot restore time entry with an incomplete break session.' USING ERRCODE = 'P0001';
  END IF;

  IF v_entry.workday_id IS NOT NULL THEN
    SELECT * INTO v_workday FROM public.employee_workdays WHERE id = v_entry.workday_id FOR UPDATE;
    IF FOUND AND v_workday.status = 'submitted' THEN v_submitted_override := true; END IF;
  END IF;

  UPDATE public.time_entries
  SET deleted_at = NULL, deleted_by = NULL, delete_reason = '', delete_batch_id = NULL
  WHERE id = v_entry.id RETURNING * INTO v_restored;

  IF v_entry.delete_batch_id IS NOT NULL THEN
    UPDATE public.break_sessions
    SET deleted_at = NULL, deleted_by = NULL, deleted_with_parent = false, delete_batch_id = NULL
    WHERE time_entry_id = v_entry.id AND deleted_with_parent = true AND delete_batch_id = v_entry.delete_batch_id;
    GET DIAGNOSTICS v_restored_breaks = ROW_COUNT;
  END IF;

  PERFORM public.recalculate_workdays_for_interval(
    v_restored.company_id, v_restored.user_id, v_restored.started_at, v_restored.ended_at, v_restored.workday_id
  );

  PERFORM public.write_audit_log(
    v_entry.company_id, v_actor_id, v_actor_role, 'time_entry.restored', 'time_entries', v_entry.id::text,
    jsonb_build_object('deleted_at', v_entry.deleted_at, 'deleted_by', v_entry.deleted_by, 'delete_batch_id', v_entry.delete_batch_id),
    jsonb_build_object('restored_by', v_actor_id, 'restored_breaks_count', v_restored_breaks, 'admin_submitted_workday_override', v_submitted_override)
  );

  RETURN v_restored;
END;
$$;

-- 4j. Read / Accountability Summary RPCs
CREATE OR REPLACE FUNCTION public.get_task_progress_summary(p_task_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_task public.tasks;
  v_actor_role text;
  v_assignees jsonb;
  v_total_seconds integer := 0;
  v_entries_count integer := 0;
BEGIN
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO v_task FROM public.tasks t WHERE t.id = p_task_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Task not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_task.company_id, v_actor_id);

  IF NOT public.can_access_task(p_task_id, v_actor_id) THEN
    RAISE EXCEPTION 'Task access denied (outside your project or direct-report scope).' USING ERRCODE = 'P0001';
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object('user_id', ta.user_id, 'assignee_role', ta.assignee_role, 'assigned_at', ta.assigned_at)
    ORDER BY (ta.assignee_role = 'primary') DESC, ta.assigned_at ASC
  ), '[]'::jsonb)
  INTO v_assignees
  FROM public.task_assignees ta
  WHERE ta.task_id = p_task_id
    AND (v_actor_role IN ('owner', 'admin') OR ta.user_id = v_actor_id OR public.is_within_reporting_scope(v_task.company_id, v_actor_id, ta.user_id));

  SELECT COALESCE(SUM(te.duration_seconds), 0)::integer, COUNT(*)::integer
  INTO v_total_seconds, v_entries_count
  FROM public.time_entries te
  WHERE te.task_id = p_task_id AND te.deleted_at IS NULL AND te.status = 'completed'
    AND (v_actor_role IN ('owner', 'admin') OR te.user_id = v_actor_id OR public.is_within_reporting_scope(v_task.company_id, v_actor_id, te.user_id));

  RETURN jsonb_build_object(
    'task_id', v_task.id, 'project_id', v_task.project_id, 'status', v_task.status,
    'blocked_reason', v_task.blocked_reason, 'priority', v_task.priority,
    'estimated_minutes', v_task.estimated_minutes, 'logged_seconds', v_total_seconds,
    'entries_count', v_entries_count, 'assignees', v_assignees
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_workday_status(
  p_company_id uuid,
  p_work_date date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_target_date date;
  v_workflow_enabled boolean;
  v_workday public.employee_workdays;
BEGIN
  v_actor_role := public.require_active_actor_role(p_company_id, v_actor_id);
  SELECT c.workday_workflow_enabled INTO v_workflow_enabled FROM public.companies c WHERE c.id = p_company_id;
  v_target_date := COALESCE(p_work_date, public.get_company_work_date(p_company_id, now()));

  SELECT * INTO v_workday FROM public.employee_workdays ew
  WHERE ew.company_id = p_company_id AND ew.user_id = v_actor_id AND ew.work_date = v_target_date;

  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'workday_workflow_enabled', COALESCE(v_workflow_enabled, false),
    'work_date', v_target_date,
    'workday', CASE WHEN FOUND THEN to_jsonb(v_workday) ELSE NULL END
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_company_workdays(
  p_company_id uuid,
  p_start_date date DEFAULT NULL,
  p_end_date date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_tz text := 'Asia/Kolkata';
  v_today date;
  v_start date;
  v_end date;
  v_rows jsonb;
  v_roster jsonb;
BEGIN
  v_actor_role := public.require_active_actor_role(p_company_id, v_actor_id);
  SELECT COALESCE(NULLIF(trim(c.timezone), ''), 'Asia/Kolkata') INTO v_tz FROM public.companies c WHERE c.id = p_company_id;
  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names tn WHERE tn.name = v_tz) THEN
    v_tz := 'Asia/Kolkata';
  END IF;

  v_today := public.get_company_work_date(p_company_id, now());
  v_end := COALESCE(p_end_date, v_today);
  v_start := COALESCE(p_start_date, v_end - 14);

  IF v_end < v_start THEN
    RAISE EXCEPTION 'end_date (%) cannot precede start_date (%).', v_end, v_start USING ERRCODE = 'P0001';
  END IF;

  SELECT COALESCE(jsonb_agg(to_jsonb(ew) ORDER BY ew.work_date DESC, ew.user_id), '[]'::jsonb)
  INTO v_rows
  FROM public.employee_workdays ew
  WHERE ew.company_id = p_company_id
    AND ew.work_date BETWEEN v_start AND v_end
    AND (
      v_actor_role IN ('owner', 'admin')
      OR ew.user_id = v_actor_id
      OR (v_actor_role IN ('manager', 'team_leader') AND public.is_within_reporting_scope(p_company_id, v_actor_id, ew.user_id))
    );

  -- Virtual daily roster uses exact calendar-day bounds matching get_daily_working_summary()
  -- so not_started rows never fabricate started_at while reflecting overnight tails cleanly.
  WITH dates AS (
    SELECT
      ds.cal_date,
      (ds.cal_date::timestamp AT TIME ZONE v_tz) AS day_start,
      ((ds.cal_date + 1)::timestamp AT TIME ZONE v_tz) AS day_end
    FROM (SELECT generate_series(v_start, v_end, interval '1 day')::date AS cal_date) ds
  ),
  scoped_users AS (
    SELECT cm.user_id, p.full_name, cm.role
    FROM public.company_memberships cm
    JOIN public.profiles p ON p.id = cm.user_id
    WHERE cm.company_id = p_company_id
      AND cm.status = 'active'
      AND p.status = 'active'
      AND (
        v_actor_role IN ('owner', 'admin')
        OR cm.user_id = v_actor_id
        OR (v_actor_role IN ('manager', 'team_leader') AND public.is_within_reporting_scope(p_company_id, v_actor_id, cm.user_id))
      )
  ),
  cal_totals AS (
    SELECT
      d.cal_date,
      te.user_id,
      COALESCE(SUM(
        CASE
          WHEN te.started_at IS NULL THEN te.duration_seconds::bigint
          WHEN te.started_at >= d.day_start AND GREATEST(te.started_at, te.ended_at) <= d.day_end THEN te.duration_seconds::bigint
          ELSE
            LEAST(
              te.duration_seconds::bigint,
              GREATEST(0::bigint,
                GREATEST(0, floor(extract(epoch FROM (LEAST(GREATEST(te.started_at, te.ended_at), d.day_end) - GREATEST(te.started_at, d.day_start))))::bigint)
                - COALESCE((
                    SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(bs.ended_at, d.day_end) - GREATEST(bs.started_at, d.day_start))))::bigint))
                    FROM public.break_sessions bs
                    WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
                      AND bs.started_at < d.day_end AND bs.ended_at > d.day_start
                  ), 0)
              )
            )
        END
      ), 0)::integer AS cal_work_seconds,
      COALESCE(SUM(
        CASE
          WHEN te.started_at >= d.day_start AND GREATEST(te.started_at, te.ended_at) <= d.day_end THEN
            COALESCE((SELECT SUM(bs.duration_seconds::bigint) FROM public.break_sessions bs WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL), 0)
          ELSE
            COALESCE((
              SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(bs.ended_at, d.day_end) - GREATEST(bs.started_at, d.day_start))))::bigint))
              FROM public.break_sessions bs
              WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
                AND bs.started_at < d.day_end AND bs.ended_at > d.day_start
            ), 0)
        END
      ), 0)::integer AS cal_break_seconds
    FROM dates d
    JOIN public.time_entries te
      ON te.company_id = p_company_id
     AND te.deleted_at IS NULL
     AND te.status = 'completed'
     AND (
       (te.started_at IS NOT NULL AND te.ended_at IS NOT NULL AND te.started_at < d.day_end AND GREATEST(te.started_at, te.ended_at) > d.day_start)
       OR (te.started_at IS NULL AND te.work_date = d.cal_date)
     )
    GROUP BY d.cal_date, te.user_id
  )
  SELECT COALESCE(jsonb_agg(
    jsonb_build_object(
      'workday_id', ew.id,
      'company_id', p_company_id,
      'user_id', su.user_id,
      'full_name', su.full_name,
      'role', su.role,
      'work_date', d.cal_date,
      'status', COALESCE(ew.status, 'not_started'),
      'is_persisted', (ew.id IS NOT NULL),
      'started_at', ew.started_at,
      'submitted_at', ew.submitted_at,
      'late_submitted_at', ew.late_submitted_at,
      'total_work_seconds', COALESCE(ew.total_work_seconds, ct.cal_work_seconds, 0),
      'total_break_seconds', COALESCE(ew.total_break_seconds, ct.cal_break_seconds, 0),
      'eod_summary', COALESCE(ew.eod_summary, ''),
      'missed_reason', COALESCE(ew.missed_reason, '')
    )
    ORDER BY d.cal_date DESC, su.full_name ASC, su.user_id ASC
  ), '[]'::jsonb)
  INTO v_roster
  FROM dates d
  CROSS JOIN scoped_users su
  LEFT JOIN public.employee_workdays ew
    ON ew.company_id = p_company_id
   AND ew.user_id = su.user_id
   AND ew.work_date = d.cal_date
  LEFT JOIN cal_totals ct
    ON ct.cal_date = d.cal_date
   AND ct.user_id = su.user_id;

  RETURN jsonb_build_object(
    'company_id', p_company_id,
    'start_date', v_start,
    'end_date', v_end,
    'workdays', v_rows,
    'daily_roster', v_roster
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_project_member_directory(p_project_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_project public.projects;
  v_rows jsonb;
BEGIN
  IF v_actor_id IS NULL THEN RAISE EXCEPTION 'Active authenticated account required.' USING ERRCODE = 'P0001'; END IF;
  SELECT * INTO v_project FROM public.projects p WHERE p.id = p_project_id;
  IF NOT FOUND THEN RAISE EXCEPTION 'Project not found.' USING ERRCODE = 'P0001'; END IF;

  v_actor_role := public.require_active_actor_role(v_project.company_id, v_actor_id);

  IF v_actor_role NOT IN ('owner', 'admin')
     AND NOT public.can_manage_project_scope(p_project_id, v_actor_id)
     AND NOT EXISTS (SELECT 1 FROM public.project_members pm WHERE pm.project_id = p_project_id AND pm.user_id = v_actor_id) THEN
    RAISE EXCEPTION 'Access denied to project directory.' USING ERRCODE = 'P0001';
  END IF;

  SELECT COALESCE(jsonb_agg(
    jsonb_build_object('user_id', pm.user_id, 'full_name', p.full_name, 'role', cm.role, 'assigned_at', pm.created_at)
    ORDER BY pm.created_at ASC
  ), '[]'::jsonb)
  INTO v_rows
  FROM public.project_members pm
  JOIN public.profiles p ON p.id = pm.user_id
  JOIN public.company_memberships cm ON cm.company_id = pm.company_id AND cm.user_id = pm.user_id
  WHERE pm.project_id = p_project_id
    AND (
      v_actor_role IN ('owner', 'admin') OR pm.user_id = v_actor_id
      OR (v_actor_role IN ('manager', 'team_leader') AND public.can_manage_project_scope(p_project_id, v_actor_id) AND public.is_within_reporting_scope(v_project.company_id, v_actor_id, pm.user_id))
    );

  RETURN jsonb_build_object('project_id', p_project_id, 'members', v_rows);
END;
$$;

-- Calendar-window aligned company daily time overview (consistent with get_daily_working_summary & employee_workdays)
CREATE OR REPLACE FUNCTION public.get_company_time_overview(
  p_company_id uuid,
  p_work_date date DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_tz text := 'Asia/Kolkata';
  v_date date;
  v_day_start timestamptz;
  v_day_end timestamptz;
  v_total_seconds integer := 0;
  v_active_sessions integer := 0;
BEGIN
  v_actor_role := public.require_active_actor_role(p_company_id, v_actor_id);
  SELECT COALESCE(NULLIF(trim(c.timezone), ''), 'Asia/Kolkata') INTO v_tz FROM public.companies c WHERE c.id = p_company_id;
  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names tn WHERE tn.name = v_tz) THEN
    v_tz := 'Asia/Kolkata';
  END IF;

  v_date := COALESCE(p_work_date, public.get_company_work_date(p_company_id, now()));
  v_day_start := (v_date::timestamp AT TIME ZONE v_tz);
  v_day_end   := ((v_date + 1)::timestamp AT TIME ZONE v_tz);

  SELECT
    COALESCE(SUM(
      CASE
        WHEN te.status <> 'completed' THEN 0::bigint
        WHEN te.started_at IS NULL THEN te.duration_seconds::bigint
        WHEN te.started_at >= v_day_start AND GREATEST(te.started_at, te.ended_at) <= v_day_end THEN te.duration_seconds::bigint
        ELSE
          LEAST(
            te.duration_seconds::bigint,
            GREATEST(0::bigint,
              GREATEST(0, floor(extract(epoch FROM (LEAST(GREATEST(te.started_at, te.ended_at), v_day_end) - GREATEST(te.started_at, v_day_start))))::bigint)
              - COALESCE((
                  SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(bs.ended_at, v_day_end) - GREATEST(bs.started_at, v_day_start))))::bigint))
                  FROM public.break_sessions bs
                  WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
                    AND bs.started_at < v_day_end AND bs.ended_at > v_day_start
                ), 0)
            )
          )
      END
    ), 0)::integer,
    COUNT(*) FILTER (WHERE te.status IN ('running', 'paused') AND (te.work_date = v_date OR (te.started_at >= v_day_start AND te.started_at < v_day_end)))::integer
  INTO v_total_seconds, v_active_sessions
  FROM public.time_entries te
  WHERE te.company_id = p_company_id
    AND te.deleted_at IS NULL
    AND (
      (te.started_at IS NOT NULL AND te.started_at < v_day_end AND GREATEST(te.started_at, COALESCE(te.ended_at, now())) > v_day_start)
      OR (te.started_at IS NULL AND te.work_date = v_date)
    )
    AND (
      v_actor_role IN ('owner', 'admin') OR te.user_id = v_actor_id
      OR (v_actor_role IN ('manager', 'team_leader') AND public.is_within_reporting_scope(p_company_id, v_actor_id, te.user_id))
    );

  RETURN jsonb_build_object('company_id', p_company_id, 'work_date', v_date, 'total_completed_seconds', v_total_seconds, 'active_sessions_count', v_active_sessions);
END;
$$;

CREATE OR REPLACE FUNCTION public.get_my_workspaces()
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'membership_id', cm.id,
        'company_id', c.id,
        'company_name', c.name,
        'company_slug', c.slug,
        'company_timezone', c.timezone,
        'company_status', c.status,
        'directory_show_email', c.directory_show_email,
        'workday_workflow_enabled', COALESCE(c.workday_workflow_enabled, false),
        'role', cm.role,
        'status', cm.status,
        'department', cm.department,
        'job_title', cm.job_title,
        'joined_at', cm.joined_at,
        'plan_key', COALESCE(cs.plan_key, 'free'),
        'subscription_status', COALESCE(cs.status, 'active'),
        'company_daily_target_minutes', cwp.daily_target_minutes,
        'employee_daily_target_minutes', er.daily_target_minutes,
        'effective_daily_target_minutes', COALESCE(er.daily_target_minutes, cwp.daily_target_minutes),
        'work_days', COALESCE(to_jsonb(cwp.work_days), '[1,2,3,4,5]'::jsonb),
        'enabled_modules', COALESCE(
          (
            SELECT jsonb_agg(mod.module_key ORDER BY mod.module_key)
            FROM public.company_modules mod
            WHERE mod.company_id = c.id AND mod.is_enabled = true
          ),
          '[]'::jsonb
        )
      )
      ORDER BY CASE WHEN cm.role = 'owner' THEN 0 WHEN cm.role = 'admin' THEN 1 ELSE 2 END, c.created_at ASC
    ),
    '[]'::jsonb
  )
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  LEFT JOIN public.company_work_policies cwp ON cwp.company_id = c.id
  LEFT JOIN public.employee_records er ON er.company_id = c.id AND er.user_id = cm.user_id
  LEFT JOIN public.company_subscriptions cs
    ON cs.company_id = c.id
   AND cs.status IN ('trialing', 'active', 'past_due', 'comped')
  WHERE cm.user_id = auth.uid()
    AND cm.status = 'active'
    AND c.status = 'active';
$$;

-- ----------------------------------------------------------------------------
-- 5. Explicit Function ACL Hardening (Zero PUBLIC EXECUTE)
-- ----------------------------------------------------------------------------

REVOKE ALL ON FUNCTION public.require_active_actor_role(uuid, uuid) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.normalize_required_summary(text, text, integer) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.resolve_actor_company_id(uuid, uuid) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.recalculate_workday_totals(uuid) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.recalculate_workdays_for_interval(uuid, uuid, timestamptz, timestamptz, uuid) FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.enforce_task_single_primary_assignee() FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.validate_task_assignee_row() FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.protect_task_assignment_history() FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.protect_employee_workdays_delete() FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public.validate_time_entry_consistency() FROM PUBLIC, authenticated, anon;
REVOKE ALL ON FUNCTION public._internal_stop_work_session(uuid, text, uuid, uuid, boolean, boolean) FROM PUBLIC, authenticated, anon;

GRANT EXECUTE ON FUNCTION public.require_active_actor_role(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.normalize_required_summary(text, text, integer) TO service_role;
GRANT EXECUTE ON FUNCTION public.resolve_actor_company_id(uuid, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.recalculate_workday_totals(uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.recalculate_workdays_for_interval(uuid, uuid, timestamptz, timestamptz, uuid) TO service_role;
GRANT EXECUTE ON FUNCTION public.enforce_task_single_primary_assignee() TO service_role;
GRANT EXECUTE ON FUNCTION public.validate_task_assignee_row() TO service_role;
GRANT EXECUTE ON FUNCTION public.protect_task_assignment_history() TO service_role;
GRANT EXECUTE ON FUNCTION public.protect_employee_workdays_delete() TO service_role;
GRANT EXECUTE ON FUNCTION public.validate_time_entry_consistency() TO service_role;
GRANT EXECUTE ON FUNCTION public._internal_stop_work_session(uuid, text, uuid, uuid, boolean, boolean) TO service_role;

REVOKE ALL ON FUNCTION public.get_company_work_date(uuid, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_within_reporting_scope(uuid, uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_manage_project_scope(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_manage_project(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_supervisor_manage_target_on_project(uuid, uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_task_assignee(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_access_task(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_access_task_strict(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.configure_company_workday_workflow(uuid, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_project_members(uuid, uuid[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.manage_project_members(uuid, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_project_task(uuid, text, text, uuid, uuid[], text, integer, date, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.assign_task_members(uuid, uuid, uuid[], text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_task_status(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.archive_task(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.delete_task(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_workday(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.end_workday(uuid, text, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.mark_workday_missed_eod(uuid, uuid, date, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.submit_late_workday_summary(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_work_session(uuid, uuid, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_timer(uuid, uuid, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.stop_work_session(uuid, text, uuid, uuid, boolean, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.stop_timer(uuid, text, uuid, uuid, boolean, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_break(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.end_break(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.pause_timer(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.resume_timer(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_work_session(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.soft_delete_time_entry(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.restore_time_entry(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_task_progress_summary(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_my_workday_status(uuid, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_company_workdays(uuid, date, date) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_project_member_directory(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_company_time_overview(uuid, date) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.get_company_work_date(uuid, timestamptz) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_within_reporting_scope(uuid, uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_manage_project_scope(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_manage_project(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_supervisor_manage_target_on_project(uuid, uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.is_task_assignee(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_access_task(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.can_access_task_strict(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.configure_company_workday_workflow(uuid, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.set_project_members(uuid, uuid[]) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.manage_project_members(uuid, text, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_project_task(uuid, text, text, uuid, uuid[], text, integer, date, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.assign_task_members(uuid, uuid, uuid[], text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.update_task_status(uuid, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.archive_task(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.delete_task(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.start_workday(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.end_workday(uuid, text, date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.mark_workday_missed_eod(uuid, uuid, date, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.submit_late_workday_summary(uuid, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.start_work_session(uuid, uuid, text, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.start_timer(uuid, uuid, text, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.stop_work_session(uuid, text, uuid, uuid, boolean, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.stop_timer(uuid, text, uuid, uuid, boolean, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.start_break(uuid, text, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.end_break(uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.pause_timer(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.resume_timer(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.update_work_session(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz, boolean) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.soft_delete_time_entry(uuid, text) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.restore_time_entry(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_task_progress_summary(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_workday_status(uuid, date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_company_workdays(uuid, date, date) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_project_member_directory(uuid) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_company_time_overview(uuid, date) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.get_my_workspaces() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_workspaces() TO authenticated;
