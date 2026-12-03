-- ============================================================================
-- Tymvex Workspace - Ad-Hoc Work, Dedicated Break Tracking & Daily Work Policies
-- Target: PostgreSQL 17 (Supabase)
--
-- Scope:
--   1. Allow nullable time_entries.project_id for ad-hoc / unassigned work while
--      preventing task_id without project_id and requiring non-empty descriptions
--      on completed ad-hoc entries.
--   2. Add dedicated public.break_sessions with categories, server-authoritative
--      timestamps/durations, concurrency uniqueness, RLS, and audit logging.
--   3. Add public.company_work_policies and optional per-employee overrides on
--      public.employee_records (no hardcoded 8-hour daily target).
--   4. Update timer/manual/soft-delete/workspace RPCs and add start_break,
--      end_break, upsert_company_work_policy, update_employee_work_settings,
--      and get_daily_working_summary.
--   5. Preserve pause_timer / resume_timer signatures for safe rollout, preserve
--      approval/locking protections, and keep auth login/logout separate.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Schema Extensions: time_entries, break_sessions, policies & overrides
-- ----------------------------------------------------------------------------

-- 1a. Allow unassigned/ad-hoc work on time_entries and track cached break total
ALTER TABLE public.time_entries
  ALTER COLUMN project_id DROP NOT NULL;

ALTER TABLE public.time_entries
  ADD COLUMN IF NOT EXISTS break_seconds integer NOT NULL DEFAULT 0,
  ADD COLUMN IF NOT EXISTS delete_batch_id uuid;

ALTER TABLE public.time_entries
  DROP CONSTRAINT IF EXISTS time_entries_break_seconds_check;

ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_break_seconds_check
  CHECK (break_seconds >= 0);

-- Prevent PostgreSQL MATCH SIMPLE composite FK bypass when project_id IS NULL
ALTER TABLE public.time_entries
  DROP CONSTRAINT IF EXISTS time_entries_task_requires_project_check;

ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_task_requires_project_check
  CHECK (task_id IS NULL OR project_id IS NOT NULL);

-- Require non-empty work description on completed non-deleted ad-hoc entries
ALTER TABLE public.time_entries
  DROP CONSTRAINT IF EXISTS time_entries_adhoc_description_required_check;

ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_adhoc_description_required_check
  CHECK (
    project_id IS NOT NULL
    OR status <> 'completed'
    OR deleted_at IS NOT NULL
    OR length(trim(description)) > 0
  );

-- Require completed non-deleted entries to carry valid timestamps and positive duration
ALTER TABLE public.time_entries
  DROP CONSTRAINT IF EXISTS time_entries_completed_timestamps_check;

ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_completed_timestamps_check
  CHECK (
    status <> 'completed'
    OR deleted_at IS NOT NULL
    OR (
      started_at IS NOT NULL
      AND ended_at IS NOT NULL
      AND ended_at >= started_at
      AND duration_seconds > 0
    )
  );

-- Composite parent key so break_sessions cannot cross company or user boundaries
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'time_entries_id_company_user_key'
  ) THEN
    ALTER TABLE public.time_entries
      ADD CONSTRAINT time_entries_id_company_user_key
      UNIQUE (id, company_id, user_id);
  END IF;
END;
$$;

-- 1b. Dedicated break_sessions table
CREATE TABLE IF NOT EXISTS public.break_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  time_entry_id uuid NOT NULL,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  category text NOT NULL CHECK (category IN ('lunch', 'tea_coffee', 'personal', 'meeting', 'other')),
  notes text NOT NULL DEFAULT '',
  started_at timestamptz NOT NULL DEFAULT now(),
  ended_at timestamptz,
  duration_seconds integer NOT NULL DEFAULT 0 CHECK (duration_seconds >= 0),
  deleted_at timestamptz,
  deleted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  deleted_with_parent boolean NOT NULL DEFAULT false,
  delete_batch_id uuid,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  CHECK (ended_at IS NULL OR ended_at >= started_at),
  CHECK (deleted_at IS NOT NULL OR (deleted_with_parent = false AND delete_batch_id IS NULL)),
  CHECK (NOT deleted_with_parent OR delete_batch_id IS NOT NULL),
  CONSTRAINT break_sessions_entry_company_user_fkey
    FOREIGN KEY (time_entry_id, company_id, user_id)
    REFERENCES public.time_entries(id, company_id, user_id)
    ON DELETE RESTRICT,
  CONSTRAINT break_sessions_company_user_fkey
    FOREIGN KEY (company_id, user_id)
    REFERENCES public.company_memberships(company_id, user_id)
    ON DELETE RESTRICT
);

-- At most one active (open) break per work session and per user within a company
CREATE UNIQUE INDEX IF NOT EXISTS idx_one_active_break_per_entry
  ON public.break_sessions (time_entry_id)
  WHERE ended_at IS NULL AND deleted_at IS NULL;

CREATE UNIQUE INDEX IF NOT EXISTS idx_one_active_break_per_company_user
  ON public.break_sessions (company_id, user_id)
  WHERE ended_at IS NULL AND deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_break_sessions_entry_started
  ON public.break_sessions (time_entry_id, started_at ASC)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_break_sessions_company_user_started
  ON public.break_sessions (company_id, user_id, started_at DESC)
  WHERE deleted_at IS NULL;

-- Immutable validator for ISO weekday arrays (rejects empty, NULLs, 2D arrays, out-of-range, duplicates)
CREATE OR REPLACE FUNCTION public.is_valid_work_days(p_days smallint[])
RETURNS boolean
LANGUAGE plpgsql
IMMUTABLE
SET search_path = public
AS $$
DECLARE
  v_seen smallint[] := ARRAY[]::smallint[];
  v_day smallint;
BEGIN
  IF p_days IS NULL
     OR array_ndims(p_days) IS DISTINCT FROM 1
     OR cardinality(p_days) NOT BETWEEN 1 AND 7 THEN
    RETURN false;
  END IF;

  FOREACH v_day IN ARRAY p_days LOOP
    IF v_day IS NULL OR v_day < 1 OR v_day > 7 THEN
      RETURN false;
    END IF;
    IF v_day = ANY(v_seen) THEN
      RETURN false;
    END IF;
    v_seen := v_seen || v_day;
  END LOOP;

  RETURN true;
END;
$$;

-- 1c. Company-specific working-hour policies (no hardcoded 8-hour target)
CREATE TABLE IF NOT EXISTS public.company_work_policies (
  company_id uuid PRIMARY KEY REFERENCES public.companies(id) ON DELETE RESTRICT,
  daily_target_minutes integer CHECK (daily_target_minutes IS NULL OR daily_target_minutes BETWEEN 30 AND 1440),
  work_days smallint[] NOT NULL DEFAULT ARRAY[1, 2, 3, 4, 5]::smallint[]
    CHECK (public.is_valid_work_days(work_days)),
  updated_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

-- Backfill policy rows for any pre-existing companies
INSERT INTO public.company_work_policies (company_id)
SELECT id FROM public.companies
ON CONFLICT (company_id) DO NOTHING;

-- Optional per-employee daily target override
ALTER TABLE public.employee_records
  ADD COLUMN IF NOT EXISTS daily_target_minutes integer;

ALTER TABLE public.employee_records
  DROP CONSTRAINT IF EXISTS employee_records_daily_target_minutes_check;

ALTER TABLE public.employee_records
  ADD CONSTRAINT employee_records_daily_target_minutes_check
  CHECK (daily_target_minutes IS NULL OR daily_target_minutes BETWEEN 30 AND 1440);

-- ----------------------------------------------------------------------------
-- 2. Triggers & RLS for New Tables
-- ----------------------------------------------------------------------------

DROP TRIGGER IF EXISTS trg_break_sessions_updated_at ON public.break_sessions;
CREATE TRIGGER trg_break_sessions_updated_at
  BEFORE UPDATE ON public.break_sessions
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_maintenance_break_sessions ON public.break_sessions;
CREATE TRIGGER trg_maintenance_break_sessions
  BEFORE INSERT OR UPDATE OR DELETE ON public.break_sessions
  FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_company_work_policies_updated_at ON public.company_work_policies;
CREATE TRIGGER trg_company_work_policies_updated_at
  BEFORE UPDATE ON public.company_work_policies
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_maintenance_company_work_policies ON public.company_work_policies;
CREATE TRIGGER trg_maintenance_company_work_policies
  BEFORE INSERT OR UPDATE OR DELETE ON public.company_work_policies
  FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

CREATE OR REPLACE FUNCTION public.validate_employee_hierarchy()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_has_cycle boolean := false;
BEGIN
  IF NEW.manager_user_id IS NOT NULL AND NEW.manager_user_id = NEW.user_id THEN
    RAISE EXCEPTION 'An employee cannot report to themselves.';
  END IF;

  IF NEW.team_leader_user_id IS NOT NULL AND NEW.team_leader_user_id = NEW.user_id THEN
    RAISE EXCEPTION 'An employee cannot report to themselves.';
  END IF;

  IF NEW.manager_user_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.manager_user_id IS DISTINCT FROM OLD.manager_user_id) THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.company_memberships cm
      JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = NEW.company_id
        AND cm.user_id = NEW.manager_user_id
        AND cm.status = 'active'
        AND pr.status = 'active'
        AND cm.role IN ('owner', 'admin', 'manager')
    ) THEN
      RAISE EXCEPTION 'Assigned manager must be an active owner, admin, or manager in this workspace.';
    END IF;
  END IF;

  IF NEW.team_leader_user_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.team_leader_user_id IS DISTINCT FROM OLD.team_leader_user_id) THEN
    IF NOT EXISTS (
      SELECT 1
      FROM public.company_memberships cm
      JOIN public.profiles pr ON pr.id = cm.user_id
      WHERE cm.company_id = NEW.company_id
        AND cm.user_id = NEW.team_leader_user_id
        AND cm.status = 'active'
        AND pr.status = 'active'
        AND cm.role IN ('owner', 'admin', 'manager', 'team_leader')
    ) THEN
      RAISE EXCEPTION 'Assigned team leader must be an active owner, admin, manager, or team leader in this workspace.';
    END IF;
  END IF;

  IF NEW.manager_user_id IS NULL AND NEW.team_leader_user_id IS NULL THEN
    RETURN NEW;
  END IF;

  -- Serialize hierarchy updates per company so concurrent edits cannot form cycles
  PERFORM pg_advisory_xact_lock(hashtext('employee_hierarchy:' || NEW.company_id::text));

  WITH RECURSIVE hierarchy(supervisor_id, path) AS (
    SELECT v_seed_id, ARRAY[NEW.user_id, v_seed_id]::uuid[]
    FROM unnest(ARRAY[NEW.manager_user_id, NEW.team_leader_user_id]) AS v_seed_id
    WHERE v_seed_id IS NOT NULL
    UNION ALL
    SELECT v_next_id, h.path || v_next_id
    FROM hierarchy h
    JOIN public.employee_records er
      ON er.company_id = NEW.company_id
     AND er.user_id = h.supervisor_id
    CROSS JOIN LATERAL unnest(ARRAY[er.manager_user_id, er.team_leader_user_id]) AS v_next_id
    WHERE v_next_id IS NOT NULL
      AND er.user_id <> NEW.user_id
      AND NOT (v_next_id = ANY(h.path))
  )
  SELECT EXISTS (
    SELECT 1
    FROM hierarchy h
    JOIN public.employee_records er
      ON er.company_id = NEW.company_id
     AND er.user_id = h.supervisor_id
    WHERE er.user_id <> NEW.user_id
      AND (
        er.manager_user_id = NEW.user_id
        OR er.team_leader_user_id = NEW.user_id
      )
  ) INTO v_has_cycle;

  IF v_has_cycle THEN
    RAISE EXCEPTION 'Reporting hierarchy cycle detected.';
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS trg_employee_records_validate_hierarchy ON public.employee_records;
CREATE TRIGGER trg_employee_records_validate_hierarchy
  BEFORE INSERT OR UPDATE ON public.employee_records
  FOR EACH ROW EXECUTE FUNCTION public.validate_employee_hierarchy();

ALTER TABLE public.break_sessions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.company_work_policies ENABLE ROW LEVEL SECURITY;

-- break_sessions: SELECT only (client mutations go strictly through SECURITY DEFINER RPCs)
DROP POLICY IF EXISTS "break_sessions_select_company_scoped" ON public.break_sessions;
CREATE POLICY "break_sessions_select_company_scoped"
  ON public.break_sessions FOR SELECT TO authenticated
  USING (
    deleted_at IS NULL
    AND public.can_view_user_in_company(company_id, user_id)
  );

-- company_work_policies: SELECT for company members (mutations via upsert_company_work_policy)
DROP POLICY IF EXISTS "company_work_policies_select_member" ON public.company_work_policies;
CREATE POLICY "company_work_policies_select_member"
  ON public.company_work_policies FOR SELECT TO authenticated
  USING (public.is_company_member(company_id));

-- Least-privilege table grants
REVOKE ALL ON public.break_sessions FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.break_sessions TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.break_sessions TO service_role;

REVOKE ALL ON public.company_work_policies FROM PUBLIC, anon, authenticated;
GRANT SELECT ON public.company_work_policies TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.company_work_policies TO service_role;

-- ----------------------------------------------------------------------------
-- 3. Trigger & Workspace Function Updates
-- ----------------------------------------------------------------------------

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
BEGIN
  IF NEW.project_id IS NULL THEN
    IF NEW.task_id IS NOT NULL THEN
      RAISE EXCEPTION 'A task cannot be selected without a project.';
    END IF;
  ELSE
    SELECT company_id INTO v_project_company_id
    FROM public.projects
    WHERE id = NEW.project_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Selected project does not exist.';
    END IF;

    IF NEW.company_id IS DISTINCT FROM v_project_company_id THEN
      RAISE EXCEPTION 'Project does not belong to the entry company.';
    END IF;

    IF NEW.task_id IS NOT NULL THEN
      SELECT project_id, company_id INTO v_task_project_id, v_task_company_id
      FROM public.tasks
      WHERE id = NEW.task_id;

      IF NOT FOUND OR v_task_project_id IS DISTINCT FROM NEW.project_id OR v_task_company_id IS DISTINCT FROM NEW.company_id THEN
        RAISE EXCEPTION 'Selected task does not belong to the selected project and company.';
      END IF;
    END IF;
  END IF;

  IF NEW.started_at IS NOT NULL AND NEW.work_date IS NULL THEN
    SELECT timezone INTO v_tz FROM public.companies WHERE id = NEW.company_id;
    NEW.work_date := (NEW.started_at AT TIME ZONE COALESCE(NULLIF(v_tz, ''), 'Asia/Kolkata'))::date;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.bootstrap_initial_workspace(p_owner_email text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_owner_id uuid;
  v_owner_confirmed timestamptz;
  v_company_id uuid;
  v_membership_id uuid;
  v_mod record;
BEGIN
  PERFORM public.assert_not_in_maintenance();
  PERFORM pg_advisory_xact_lock(hashtext('tymvex_bootstrap_initial_workspace'));

  SELECT id INTO v_company_id
  FROM public.companies
  WHERE slug = 'tymvex-internal'
  LIMIT 1;

  IF v_company_id IS NOT NULL THEN
    RETURN v_company_id;
  END IF;

  IF p_owner_email IS NOT NULL AND trim(p_owner_email) <> '' THEN
    SELECT p.id, au.email_confirmed_at
    INTO v_owner_id, v_owner_confirmed
    FROM public.profiles p
    JOIN auth.users au ON au.id = p.id
    WHERE lower(p.email) = lower(trim(p_owner_email))
      AND p.status = 'active'
    LIMIT 1;
  ELSE
    SELECT p.id, au.email_confirmed_at
    INTO v_owner_id, v_owner_confirmed
    FROM public.profiles p
    JOIN auth.users au ON au.id = p.id
    WHERE p.role = 'admin' AND p.status = 'active'
    ORDER BY p.created_at ASC
    LIMIT 1;
  END IF;

  IF v_owner_id IS NULL THEN
    RAISE EXCEPTION 'Target initial Owner account was not found in active profiles.';
  END IF;

  IF v_owner_confirmed IS NULL THEN
    RAISE EXCEPTION 'Initial Owner email must be verified before provisioning the workspace.';
  END IF;

  INSERT INTO public.companies (name, slug, owner_user_id, status, timezone, directory_show_email)
  VALUES ('Tymvex Internal', 'tymvex-internal', v_owner_id, 'active', 'Asia/Kolkata', false)
  RETURNING id INTO v_company_id;

  INSERT INTO public.company_work_policies (company_id, updated_by)
  VALUES (v_company_id, v_owner_id)
  ON CONFLICT (company_id) DO NOTHING;

  UPDATE public.profiles
  SET role = 'admin', updated_at = now()
  WHERE id = v_owner_id AND role <> 'admin';

  INSERT INTO public.company_memberships (company_id, user_id, role, status, joined_at)
  VALUES (v_company_id, v_owner_id, 'owner', 'active', now())
  ON CONFLICT (company_id, user_id) DO UPDATE
  SET role = 'owner', status = 'active'
  RETURNING id INTO v_membership_id;

  INSERT INTO public.employee_records (company_id, membership_id, user_id)
  VALUES (v_company_id, v_membership_id, v_owner_id)
  ON CONFLICT (company_id, user_id) DO NOTHING;

  FOR v_mod IN SELECT key FROM public.modules LOOP
    INSERT INTO public.company_modules (company_id, module_key, is_enabled, enabled_by)
    VALUES (v_company_id, v_mod.key, true, v_owner_id)
    ON CONFLICT (company_id, module_key) DO NOTHING;
  END LOOP;

  INSERT INTO public.company_subscriptions (
    company_id, plan_key, status, provider, seat_limit, change_reason, created_by
  )
  VALUES (
    v_company_id, 'enterprise', 'comped', 'manual', NULL, 'initial_comp', v_owner_id
  );

  PERFORM public.write_audit_log(
    v_company_id,
    v_owner_id,
    'owner',
    'workspace.initial_provisioned',
    'companies',
    v_company_id::text,
    NULL,
    jsonb_build_object('slug', 'tymvex-internal', 'plan_key', 'enterprise', 'change_reason', 'initial_comp')
  );

  RETURN v_company_id;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_company_workspace(
  p_name text,
  p_slug text,
  p_timezone text DEFAULT 'Asia/Kolkata'
)
RETURNS public.companies
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_email_confirmed timestamptz;
  v_clean_name text := trim(COALESCE(p_name, ''));
  v_clean_slug text := lower(trim(COALESCE(p_slug, '')));
  v_clean_tz text := COALESCE(NULLIF(trim(p_timezone), ''), 'Asia/Kolkata');
  v_company public.companies;
  v_membership_id uuid;
  v_mod record;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_user_id IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.profiles WHERE id = v_user_id AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT email_confirmed_at INTO v_email_confirmed
  FROM auth.users
  WHERE id = v_user_id;

  IF v_email_confirmed IS NULL THEN
    RAISE EXCEPTION 'Email address must be verified before creating a workspace.';
  END IF;

  IF length(v_clean_name) < 2 THEN
    RAISE EXCEPTION 'Workspace name must be at least 2 characters.';
  END IF;

  IF v_clean_slug !~ '^[a-z0-9]+(?:-[a-z0-9]+)*$' THEN
    RAISE EXCEPTION 'Workspace slug must use lowercase letters, numbers, and hyphens only.';
  END IF;

  IF v_clean_slug = 'tymvex-internal' THEN
    RAISE EXCEPTION 'Workspace slug "tymvex-internal" is reserved for internal system provisioning.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = v_clean_tz) THEN
    RAISE EXCEPTION 'Unrecognized timezone: %', v_clean_tz;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('create_company_workspace:' || v_clean_slug));

  INSERT INTO public.companies (name, slug, owner_user_id, status, timezone, directory_show_email)
  VALUES (v_clean_name, v_clean_slug, v_user_id, 'active', v_clean_tz, false)
  RETURNING * INTO v_company;

  INSERT INTO public.company_work_policies (company_id, updated_by)
  VALUES (v_company.id, v_user_id)
  ON CONFLICT (company_id) DO NOTHING;

  INSERT INTO public.company_memberships (company_id, user_id, role, status, joined_at)
  VALUES (v_company.id, v_user_id, 'owner', 'active', now())
  RETURNING id INTO v_membership_id;

  INSERT INTO public.employee_records (company_id, membership_id, user_id)
  VALUES (v_company.id, v_membership_id, v_user_id);

  FOR v_mod IN SELECT key FROM public.modules LOOP
    INSERT INTO public.company_modules (company_id, module_key, is_enabled, enabled_by)
    VALUES (
      v_company.id,
      v_mod.key,
      v_mod.key IN ('core_time', 'projects', 'team'),
      v_user_id
    );
  END LOOP;

  INSERT INTO public.company_subscriptions (
    company_id, plan_key, status, provider, seat_limit, change_reason, created_by
  )
  VALUES (
    v_company.id, 'free', 'active', 'manual', 5, 'self_service_create', v_user_id
  );

  PERFORM public.write_audit_log(
    v_company.id,
    v_user_id,
    'owner',
    'workspace.created',
    'companies',
    v_company.id::text,
    NULL,
    jsonb_build_object('name', v_company.name, 'slug', v_company.slug)
  );

  RETURN v_company;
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
-- 4. Time-Entry, Ad-Hoc, and Break Tracking RPCs
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.start_timer(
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
  v_user_id uuid := auth.uid();
  v_company_id uuid;
  v_company_count integer := 0;
  v_now timestamptz := now();
  v_tz text := 'Asia/Kolkata';
  v_work_date date;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF p_project_id IS NULL THEN
    IF p_task_id IS NOT NULL THEN
      RAISE EXCEPTION 'A task cannot be selected without a project.';
    END IF;

    IF p_company_id IS NOT NULL THEN
      v_company_id := p_company_id;
    ELSE
      SELECT count(*), (array_agg(cm.company_id ORDER BY cm.created_at ASC))[1]
      INTO v_company_count, v_company_id
      FROM public.company_memberships cm
      JOIN public.companies c ON c.id = cm.company_id
      WHERE cm.user_id = v_user_id
        AND cm.status = 'active'
        AND c.status = 'active';

      IF v_company_count = 0 THEN
        RAISE EXCEPTION 'Active company membership required.';
      ELSIF v_company_count > 1 THEN
        RAISE EXCEPTION 'Active workspace ID is required to start an unassigned timer.';
      END IF;
    END IF;

    SELECT timezone INTO v_tz
    FROM public.companies
    WHERE id = v_company_id AND status = 'active';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Active workspace not found.';
    END IF;
  ELSE
    SELECT p.company_id, c.timezone
    INTO v_company_id, v_tz
    FROM public.projects p
    JOIN public.companies c ON c.id = p.company_id
    WHERE p.id = p_project_id AND p.status = 'active' AND c.status = 'active';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Active project not found.';
    END IF;

    IF p_company_id IS NOT NULL AND p_company_id IS DISTINCT FROM v_company_id THEN
      RAISE EXCEPTION 'Project does not belong to the active workspace.';
    END IF;
  END IF;

  IF NOT public.is_company_member(v_company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF p_project_id IS NOT NULL
     AND NOT public.is_company_admin(v_company_id)
     AND NOT EXISTS (
       SELECT 1 FROM public.project_members
       WHERE company_id = v_company_id AND project_id = p_project_id AND user_id = v_user_id
     ) THEN
    RAISE EXCEPTION 'You are not assigned to this project.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.time_entries
    WHERE company_id = v_company_id
      AND user_id = v_user_id
      AND status IN ('running', 'paused')
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'An active timer already exists in this workspace. Please stop it before starting a new timer.';
  END IF;

  v_work_date := (v_now AT TIME ZONE COALESCE(NULLIF(v_tz, ''), 'Asia/Kolkata'))::date;

  INSERT INTO public.time_entries (
    company_id,
    user_id,
    project_id,
    task_id,
    description,
    status,
    entry_type,
    lock_status,
    work_date,
    started_at,
    last_resumed_at,
    ended_at,
    accumulated_seconds,
    duration_seconds,
    break_seconds
  )
  VALUES (
    v_company_id,
    v_user_id,
    p_project_id,
    p_task_id,
    COALESCE(trim(p_description), ''),
    'running',
    'timer',
    'unlocked',
    v_work_date,
    v_now,
    v_now,
    NULL,
    0,
    0,
    0
  )
  RETURNING * INTO v_entry;

  RETURN v_entry;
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
  v_clean_category text := lower(trim(COALESCE(p_category, '')));
  v_clean_notes text := trim(COALESCE(p_notes, ''));
  v_entry public.time_entries;
  v_updated public.time_entries;
  v_break public.break_sessions;
  v_delta integer := 0;
  v_total integer := 0;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF v_clean_category NOT IN ('lunch', 'tea_coffee', 'personal', 'meeting', 'other') THEN
    RAISE EXCEPTION 'Invalid break category: %', p_category;
  END IF;

  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Timer entry not found.';
  END IF;

  IF NOT public.is_company_member(v_entry.company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_entry.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be paused for a break.';
  END IF;

  IF v_entry.user_id <> v_actor_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Not authorized to start a break for this timer.';
  END IF;

  IF v_entry.status <> 'running' THEN
    RAISE EXCEPTION 'A break can only be started while the work session is running.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions
    WHERE company_id = v_entry.company_id
      AND user_id = v_entry.user_id
      AND ended_at IS NULL
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'An active break is already in progress.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  v_delta := GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(v_entry.last_resumed_at, v_now))))::integer);
  v_total := v_entry.accumulated_seconds + v_delta;

  INSERT INTO public.break_sessions (
    company_id,
    time_entry_id,
    user_id,
    category,
    notes,
    started_at,
    ended_at,
    duration_seconds
  )
  VALUES (
    v_entry.company_id,
    v_entry.id,
    v_entry.user_id,
    v_clean_category,
    v_clean_notes,
    v_now,
    NULL,
    0
  )
  RETURNING * INTO v_break;

  UPDATE public.time_entries
  SET accumulated_seconds = v_total,
      duration_seconds = v_total,
      last_resumed_at = NULL,
      status = 'paused'
  WHERE id = p_entry_id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'break_session.started',
    'break_sessions',
    v_break.id::text,
    NULL,
    jsonb_build_object(
      'time_entry_id', v_entry.id,
      'user_id', v_entry.user_id,
      'category', v_break.category,
      'started_at', v_break.started_at
    )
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
  v_entry public.time_entries;
  v_break public.break_sessions;
  v_updated public.time_entries;
  v_break_sec integer := 0;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Timer entry not found.';
  END IF;

  IF NOT public.is_company_member(v_entry.company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_entry.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be resumed.';
  END IF;

  IF v_entry.user_id <> v_actor_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Not authorized to end this break.';
  END IF;

  IF v_entry.status <> 'paused' THEN
    RAISE EXCEPTION 'This work session is not currently on break.';
  END IF;

  SELECT * INTO v_break
  FROM public.break_sessions
  WHERE time_entry_id = v_entry.id
    AND (p_break_id IS NULL OR id = p_break_id)
    AND ended_at IS NULL
    AND deleted_at IS NULL
  ORDER BY started_at DESC
  LIMIT 1
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'No active break session found for this work session.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  v_break_sec := GREATEST(0, floor(extract(epoch FROM (v_now - v_break.started_at)))::integer);

  UPDATE public.break_sessions
  SET ended_at = v_now,
      duration_seconds = v_break_sec
  WHERE id = v_break.id;

  UPDATE public.time_entries
  SET last_resumed_at = v_now,
      status = 'running',
      break_seconds = COALESCE(break_seconds, 0) + v_break_sec
  WHERE id = v_entry.id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'break_session.ended',
    'break_sessions',
    v_break.id::text,
    jsonb_build_object('ended_at', NULL, 'duration_seconds', 0),
    jsonb_build_object(
      'time_entry_id', v_entry.id,
      'user_id', v_entry.user_id,
      'category', v_break.category,
      'ended_at', v_now,
      'duration_seconds', v_break_sec
    )
  );

  RETURN v_updated;
END;
$$;

-- Compatibility bridge: pause_timer creates a categorized ('other') break_sessions row
CREATE OR REPLACE FUNCTION public.pause_timer(p_entry_id uuid)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  RETURN public.start_break(p_entry_id, 'other', '');
END;
$$;

-- Compatibility bridge: resume_timer ends any open break, or safely recovers legacy pre-004 paused rows
CREATE OR REPLACE FUNCTION public.resume_timer(p_entry_id uuid)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_now timestamptz := now();
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  -- Acquire time_entries row lock first so concurrent start_break/end_break calls serialize safely
  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Timer entry not found.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions
    WHERE time_entry_id = p_entry_id
      AND ended_at IS NULL
      AND deleted_at IS NULL
  ) THEN
    RETURN public.end_break(p_entry_id, NULL);
  END IF;

  -- Legacy recovery only when a pre-004 paused row exists with no break_sessions row
  IF NOT public.is_company_member(v_entry.company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_entry.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be resumed.';
  END IF;

  IF v_entry.user_id <> v_user_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Not authorized to resume this timer.';
  END IF;

  IF v_entry.status <> 'paused' THEN
    RAISE EXCEPTION 'Only a paused timer can be resumed.';
  END IF;

  UPDATE public.time_entries
  SET last_resumed_at = v_now,
      status = 'running'
  WHERE id = p_entry_id
  RETURNING * INTO v_entry;

  RETURN v_entry;
END;
$$;

-- Drop prior 4-arg stop_timer before recreating with optional clear flags (no overload ambiguity)
DROP FUNCTION IF EXISTS public.stop_timer(uuid, text, uuid, uuid);

CREATE OR REPLACE FUNCTION public.stop_timer(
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
  v_user_id uuid := auth.uid();
  v_now timestamptz := now();
  v_entry public.time_entries;
  v_delta integer := 0;
  v_total integer := 0;
  v_next_project_id uuid;
  v_next_task_id uuid;
  v_next_description text;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Timer entry not found.';
  END IF;

  IF NOT public.is_company_member(v_entry.company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_entry.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be modified.';
  END IF;

  IF v_entry.user_id <> v_user_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Not authorized to stop this timer.';
  END IF;

  IF v_entry.status NOT IN ('running', 'paused') THEN
    RAISE EXCEPTION 'Timer is already completed.';
  END IF;

  -- Prevent silently stopping work while a break is active
  IF v_entry.status = 'paused' OR EXISTS (
    SELECT 1 FROM public.break_sessions
    WHERE time_entry_id = v_entry.id
      AND ended_at IS NULL
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Please end your active break before stopping this work session.';
  END IF;

  v_next_project_id := CASE
    WHEN p_set_project_null THEN NULL
    ELSE COALESCE(p_project_id, v_entry.project_id)
  END;

  IF v_next_project_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.projects
      WHERE id = v_next_project_id
        AND company_id = v_entry.company_id
        AND (status = 'active' OR id = v_entry.project_id)
    ) THEN
      RAISE EXCEPTION 'Target active project not found in this workspace.';
    END IF;

    IF NOT public.is_company_admin(v_entry.company_id) AND NOT EXISTS (
      SELECT 1 FROM public.project_members
      WHERE company_id = v_entry.company_id
        AND project_id = v_next_project_id
        AND user_id = v_entry.user_id
    ) THEN
      RAISE EXCEPTION 'You are not assigned to this project.';
    END IF;
  END IF;

  v_next_task_id := CASE
    WHEN v_next_project_id IS NULL THEN NULL
    WHEN p_set_task_null THEN NULL
    WHEN p_task_id IS NOT NULL THEN p_task_id
    WHEN v_next_project_id IS DISTINCT FROM v_entry.project_id THEN NULL
    ELSE v_entry.task_id
  END;

  IF v_next_project_id IS NULL AND p_task_id IS NOT NULL THEN
    RAISE EXCEPTION 'A task cannot be selected without a project.';
  END IF;

  v_next_description := CASE
    WHEN p_description IS NOT NULL THEN trim(p_description)
    ELSE trim(COALESCE(v_entry.description, ''))
  END;

  IF v_next_project_id IS NULL AND length(v_next_description) = 0 THEN
    RAISE EXCEPTION 'Work description is required before submitting an ad-hoc time entry.';
  END IF;

  v_delta := GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(v_entry.last_resumed_at, v_now))))::integer);
  v_total := GREATEST(1, v_entry.accumulated_seconds + v_delta);

  UPDATE public.time_entries
  SET project_id = v_next_project_id,
      task_id = v_next_task_id,
      description = v_next_description,
      accumulated_seconds = v_total,
      duration_seconds = v_total,
      ended_at = v_now,
      last_resumed_at = NULL,
      status = 'completed'
  WHERE id = p_entry_id
  RETURNING * INTO v_entry;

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
  v_target_user_id uuid;
  v_company_id uuid;
  v_company_count integer := 0;
  v_tz text := 'Asia/Kolkata';
  v_actor_role text;
  v_clean_description text := COALESCE(trim(p_description), '');
  v_duration integer;
  v_work_date date;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF p_project_id IS NULL THEN
    IF p_task_id IS NOT NULL THEN
      RAISE EXCEPTION 'A task cannot be selected without a project.';
    END IF;

    IF p_company_id IS NOT NULL THEN
      v_company_id := p_company_id;
    ELSE
      SELECT count(*), (array_agg(cm.company_id ORDER BY cm.created_at ASC))[1]
      INTO v_company_count, v_company_id
      FROM public.company_memberships cm
      JOIN public.companies c ON c.id = cm.company_id
      WHERE cm.user_id = v_actor_id
        AND cm.status = 'active'
        AND c.status = 'active';

      IF v_company_count = 0 THEN
        RAISE EXCEPTION 'Active company membership required.';
      ELSIF v_company_count > 1 THEN
        RAISE EXCEPTION 'Active workspace ID is required to log an ad-hoc time entry.';
      END IF;
    END IF;

    SELECT timezone INTO v_tz
    FROM public.companies
    WHERE id = v_company_id AND status = 'active';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Active workspace not found.';
    END IF;
  ELSE
    SELECT p.company_id, c.timezone
    INTO v_company_id, v_tz
    FROM public.projects p
    JOIN public.companies c ON c.id = p.company_id
    WHERE p.id = p_project_id AND p.status = 'active' AND c.status = 'active';

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Active project not found.';
    END IF;

    IF p_company_id IS NOT NULL AND p_company_id IS DISTINCT FROM v_company_id THEN
      RAISE EXCEPTION 'Project does not belong to the active workspace.';
    END IF;
  END IF;

  IF NOT public.is_company_member(v_company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_company_id AND user_id = v_actor_id AND status = 'active';

  v_target_user_id := COALESCE(p_target_user_id, v_actor_id);
  IF v_target_user_id <> v_actor_id AND NOT public.is_company_admin(v_company_id) THEN
    RAISE EXCEPTION 'Only company owners or admins can log manual entries for other team members.';
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM public.company_memberships cm
    JOIN public.profiles pr ON pr.id = cm.user_id
    WHERE cm.company_id = v_company_id
      AND cm.user_id = v_target_user_id
      AND cm.status = 'active'
      AND pr.status = 'active'
  ) THEN
    RAISE EXCEPTION 'Target user is not an active member of this workspace.';
  END IF;

  IF p_project_id IS NOT NULL
     AND NOT public.is_company_admin(v_company_id)
     AND NOT EXISTS (
       SELECT 1 FROM public.project_members
       WHERE company_id = v_company_id AND project_id = p_project_id AND user_id = v_target_user_id
     ) THEN
    RAISE EXCEPTION 'Target user is not assigned to this project.';
  END IF;

  IF p_project_id IS NULL AND length(v_clean_description) = 0 THEN
    RAISE EXCEPTION 'Work description is required before submitting an ad-hoc time entry.';
  END IF;

  IF p_started_at IS NULL OR p_ended_at IS NULL OR p_ended_at <= p_started_at THEN
    RAISE EXCEPTION 'End time must be strictly after start time.';
  END IF;

  IF p_ended_at > now() + interval '15 minutes' THEN
    RAISE EXCEPTION 'Manual time entry cannot extend more than 15 minutes into the future.';
  END IF;

  v_duration := floor(extract(epoch FROM (p_ended_at - p_started_at)))::integer;
  IF v_duration <= 0 OR v_duration > 86400 THEN
    RAISE EXCEPTION 'Manual time entry duration must be between 1 second and 24 hours.';
  END IF;

  v_work_date := (p_started_at AT TIME ZONE COALESCE(NULLIF(v_tz, ''), 'Asia/Kolkata'))::date;

  INSERT INTO public.time_entries (
    company_id,
    user_id,
    project_id,
    task_id,
    description,
    status,
    entry_type,
    lock_status,
    work_date,
    started_at,
    last_resumed_at,
    ended_at,
    accumulated_seconds,
    duration_seconds,
    break_seconds
  )
  VALUES (
    v_company_id,
    v_target_user_id,
    p_project_id,
    p_task_id,
    v_clean_description,
    'completed',
    'manual',
    'unlocked',
    v_work_date,
    p_started_at,
    NULL,
    p_ended_at,
    v_duration,
    v_duration,
    0
  )
  RETURNING * INTO v_entry;

  PERFORM public.write_audit_log(
    v_company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.manual_created',
    'time_entries',
    v_entry.id::text,
    NULL,
    jsonb_build_object(
      'user_id', v_target_user_id,
      'project_id', p_project_id,
      'duration_seconds', v_duration,
      'work_date', v_work_date
    )
  );

  RETURN v_entry;
END;
$$;

-- Drop prior 7-arg update_time_entry before recreating with p_set_project_null (no overload ambiguity)
DROP FUNCTION IF EXISTS public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz);

CREATE OR REPLACE FUNCTION public.update_time_entry(
  p_entry_id uuid,
  p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL,
  p_set_task_null boolean DEFAULT false,
  p_description text DEFAULT NULL,
  p_started_at timestamptz DEFAULT NULL,
  p_ended_at timestamptz DEFAULT NULL,
  p_set_project_null boolean DEFAULT false
)
RETURNS public.time_entries
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_entry public.time_entries;
  v_updated public.time_entries;
  v_tz text := 'Asia/Kolkata';
  v_next_project_id uuid;
  v_next_task_id uuid;
  v_next_description text;
  v_next_started timestamptz;
  v_next_ended timestamptz;
  v_duration integer;
  v_work_date date;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Time entry not found.';
  END IF;

  IF NOT public.is_company_member(v_entry.company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_entry.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be modified.';
  END IF;

  IF v_entry.user_id <> v_actor_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Not authorized to update this time entry.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  SELECT timezone INTO v_tz FROM public.companies WHERE id = v_entry.company_id;

  v_next_project_id := CASE
    WHEN p_set_project_null THEN NULL
    ELSE COALESCE(p_project_id, v_entry.project_id)
  END;

  IF v_next_project_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.projects
      WHERE id = v_next_project_id
        AND company_id = v_entry.company_id
        AND (status = 'active' OR id = v_entry.project_id)
    ) THEN
      RAISE EXCEPTION 'Target active project not found in this workspace.';
    END IF;

    IF NOT public.is_company_admin(v_entry.company_id) AND NOT EXISTS (
      SELECT 1 FROM public.project_members
      WHERE company_id = v_entry.company_id
        AND project_id = v_next_project_id
        AND user_id = v_entry.user_id
    ) THEN
      RAISE EXCEPTION 'User is not assigned to the selected project.';
    END IF;
  END IF;

  IF v_next_project_id IS NULL AND p_task_id IS NOT NULL THEN
    RAISE EXCEPTION 'A task cannot be selected without a project.';
  END IF;

  v_next_task_id := CASE
    WHEN v_next_project_id IS NULL THEN NULL
    WHEN p_set_task_null THEN NULL
    WHEN p_task_id IS NOT NULL THEN p_task_id
    WHEN v_next_project_id IS DISTINCT FROM v_entry.project_id THEN NULL
    ELSE v_entry.task_id
  END;

  v_next_description := CASE
    WHEN p_description IS NOT NULL THEN trim(p_description)
    ELSE trim(COALESCE(v_entry.description, ''))
  END;

  IF v_entry.status = 'completed'
     AND v_next_project_id IS NULL
     AND length(v_next_description) = 0 THEN
    RAISE EXCEPTION 'Work description is required for unassigned / ad-hoc time entries.';
  END IF;

  -- Protect server-calculated timestamps and durations on timer-generated entries
  IF v_entry.entry_type = 'timer' THEN
    IF (p_started_at IS NOT NULL AND p_started_at IS DISTINCT FROM v_entry.started_at)
       OR (p_ended_at IS NOT NULL AND p_ended_at IS DISTINCT FROM v_entry.ended_at) THEN
      RAISE EXCEPTION 'Timestamps and duration of timer-generated entries cannot be modified.';
    END IF;

    UPDATE public.time_entries
    SET project_id = v_next_project_id,
        task_id = v_next_task_id,
        description = v_next_description
    WHERE id = v_entry.id
    RETURNING * INTO v_updated;
  ELSE
    -- Manual entry: allow authorized time adjustment with strict server calculation
    v_next_started := COALESCE(p_started_at, v_entry.started_at);
    v_next_ended := COALESCE(p_ended_at, v_entry.ended_at);

    IF v_next_started IS NULL OR v_next_ended IS NULL OR v_next_ended <= v_next_started THEN
      RAISE EXCEPTION 'End time must be strictly after start time.';
    END IF;

    IF v_next_ended > now() + interval '15 minutes' THEN
      RAISE EXCEPTION 'Manual time entry cannot extend more than 15 minutes into the future.';
    END IF;

    v_duration := floor(extract(epoch FROM (v_next_ended - v_next_started)))::integer;
    IF v_duration <= 0 OR v_duration > 86400 THEN
      RAISE EXCEPTION 'Manual time entry duration must be between 1 second and 24 hours.';
    END IF;

    v_work_date := (v_next_started AT TIME ZONE COALESCE(NULLIF(v_tz, ''), 'Asia/Kolkata'))::date;

    UPDATE public.time_entries
    SET project_id = v_next_project_id,
        task_id = v_next_task_id,
        description = v_next_description,
        started_at = v_next_started,
        ended_at = v_next_ended,
        work_date = v_work_date,
        accumulated_seconds = v_duration,
        duration_seconds = v_duration
    WHERE id = v_entry.id
    RETURNING * INTO v_updated;
  END IF;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.updated',
    'time_entries',
    v_entry.id::text,
    jsonb_build_object(
      'project_id', v_entry.project_id,
      'task_id', v_entry.task_id,
      'duration_seconds', v_entry.duration_seconds,
      'started_at', v_entry.started_at,
      'ended_at', v_entry.ended_at
    ),
    jsonb_build_object(
      'project_id', v_updated.project_id,
      'task_id', v_updated.task_id,
      'duration_seconds', v_updated.duration_seconds,
      'started_at', v_updated.started_at,
      'ended_at', v_updated.ended_at
    )
  );

  RETURN v_updated;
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
  v_delete_batch_id uuid := gen_random_uuid();
  v_cascade_breaks integer := 0;
  v_entry public.time_entries;
  v_deleted public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Time entry not found.';
  END IF;

  IF NOT public.is_company_member(v_entry.company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF v_entry.lock_status <> 'unlocked' THEN
    RAISE EXCEPTION 'Locked or approved time entries cannot be deleted.';
  END IF;

  IF NOT public.is_module_enabled(v_entry.company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF v_entry.user_id <> v_actor_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Only company owners and admins can delete another team member''s time entry.';
  END IF;

  -- Do not allow deleting active (running or paused) timers or sessions with an active break
  IF v_entry.status IN ('running', 'paused') OR EXISTS (
    SELECT 1 FROM public.break_sessions
    WHERE time_entry_id = v_entry.id
      AND ended_at IS NULL
      AND deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Active running or paused timers cannot be deleted. Please stop the timer first.';
  END IF;

  IF v_entry.status <> 'completed' THEN
    RAISE EXCEPTION 'Only completed time entries can be deleted.';
  END IF;

  IF v_entry.started_at IS NULL
     OR v_entry.ended_at IS NULL
     OR v_entry.ended_at < v_entry.started_at
     OR v_entry.duration_seconds <= 0 THEN
    RAISE EXCEPTION 'Completed time entry must have valid timestamps and duration before deletion.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  UPDATE public.time_entries
  SET deleted_at = v_now,
      deleted_by = v_actor_id,
      delete_reason = COALESCE(trim(p_reason), ''),
      delete_batch_id = v_delete_batch_id
  WHERE id = v_entry.id
  RETURNING * INTO v_deleted;

  -- Retain full break_sessions history; tag only rows deleted as part of this parent deletion
  UPDATE public.break_sessions
  SET deleted_at = v_now,
      deleted_by = v_actor_id,
      deleted_with_parent = true,
      delete_batch_id = v_delete_batch_id
  WHERE time_entry_id = v_entry.id
    AND deleted_at IS NULL;
  GET DIAGNOSTICS v_cascade_breaks = ROW_COUNT;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.soft_deleted',
    'time_entries',
    v_entry.id::text,
    jsonb_build_object(
      'user_id', v_entry.user_id,
      'duration_seconds', v_entry.duration_seconds,
      'break_seconds', v_entry.break_seconds,
      'status', v_entry.status
    ),
    jsonb_build_object(
      'deleted_at', v_deleted.deleted_at,
      'delete_reason', v_deleted.delete_reason,
      'delete_batch_id', v_delete_batch_id,
      'cascade_deleted_breaks', v_cascade_breaks
    )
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
  v_entry public.time_entries;
  v_restored public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT * INTO v_entry
  FROM public.time_entries
  WHERE id = p_entry_id AND deleted_at IS NOT NULL
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Soft-deleted time entry not found.';
  END IF;

  IF NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Only company owners and admins can restore deleted time entries.';
  END IF;

  -- Validate entry data before restoration rather than weakening constraints
  IF v_entry.status <> 'completed' THEN
    RAISE EXCEPTION 'Cannot restore an incomplete timer entry.';
  END IF;

  IF v_entry.project_id IS NULL AND v_entry.task_id IS NOT NULL THEN
    RAISE EXCEPTION 'Cannot restore time entry: task cannot belong to a null project.';
  END IF;

  IF v_entry.project_id IS NULL AND length(trim(COALESCE(v_entry.description, ''))) = 0 THEN
    RAISE EXCEPTION 'Cannot restore completed ad-hoc time entry without a work description.';
  END IF;

  IF v_entry.started_at IS NULL
     OR v_entry.ended_at IS NULL
     OR v_entry.ended_at < v_entry.started_at
     OR v_entry.duration_seconds <= 0 THEN
    RAISE EXCEPTION 'Cannot restore time entry with incomplete timestamps or invalid duration.';
  END IF;

  IF EXISTS (
    SELECT 1 FROM public.break_sessions
    WHERE time_entry_id = v_entry.id
      AND ended_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Cannot restore time entry with an incomplete break session.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  UPDATE public.time_entries
  SET deleted_at = NULL,
      deleted_by = NULL,
      delete_reason = '',
      delete_batch_id = NULL
  WHERE id = v_entry.id
  RETURNING * INTO v_restored;

  -- Restore ONLY break records deleted as part of this parent deletion; never restore independently deleted breaks
  IF v_entry.delete_batch_id IS NOT NULL THEN
    UPDATE public.break_sessions
    SET deleted_at = NULL,
        deleted_by = NULL,
        deleted_with_parent = false,
        delete_batch_id = NULL
    WHERE time_entry_id = v_entry.id
      AND deleted_with_parent = true
      AND delete_batch_id = v_entry.delete_batch_id;
    GET DIAGNOSTICS v_restored_breaks = ROW_COUNT;
  END IF;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.restored',
    'time_entries',
    v_entry.id::text,
    jsonb_build_object(
      'deleted_at', v_entry.deleted_at,
      'deleted_by', v_entry.deleted_by,
      'delete_batch_id', v_entry.delete_batch_id
    ),
    jsonb_build_object(
      'restored_by', v_actor_id,
      'restored_breaks', v_restored_breaks
    )
  );

  RETURN v_restored;
END;
$$;

-- ----------------------------------------------------------------------------
-- 5. Policy, Employee Target, Dashboard & Daily Summary RPCs
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.upsert_company_work_policy(
  p_company_id uuid,
  p_daily_target_minutes integer DEFAULT NULL,
  p_work_days smallint[] DEFAULT NULL
)
RETURNS public.company_work_policies
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_old public.company_work_policies;
  v_policy public.company_work_policies;
  v_next_work_days smallint[];
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_company_id IS NULL THEN
    RAISE EXCEPTION 'Workspace ID is required.';
  END IF;

  IF v_actor_id IS NULL OR NOT public.is_company_admin(p_company_id) THEN
    RAISE EXCEPTION 'Only company owners or admins can update workspace work policies.';
  END IF;

  IF p_daily_target_minutes IS NOT NULL AND (p_daily_target_minutes < 30 OR p_daily_target_minutes > 1440) THEN
    RAISE EXCEPTION 'Daily working target must be between 30 and 1440 minutes, or NULL when unconfigured.';
  END IF;

  SELECT * INTO v_old
  FROM public.company_work_policies
  WHERE company_id = p_company_id
  FOR UPDATE;

  v_next_work_days := CASE
    WHEN p_work_days IS NOT NULL THEN p_work_days
    ELSE COALESCE(v_old.work_days, ARRAY[1, 2, 3, 4, 5]::smallint[])
  END;
  IF NOT public.is_valid_work_days(v_next_work_days) THEN
    RAISE EXCEPTION 'Work days must be a non-empty array of unique ISO weekday numbers (1-7).';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = p_company_id AND user_id = v_actor_id AND status = 'active';

  INSERT INTO public.company_work_policies (
    company_id,
    daily_target_minutes,
    work_days,
    updated_by
  )
  VALUES (
    p_company_id,
    p_daily_target_minutes,
    v_next_work_days,
    v_actor_id
  )
  ON CONFLICT (company_id) DO UPDATE
  SET daily_target_minutes = EXCLUDED.daily_target_minutes,
      work_days = EXCLUDED.work_days,
      updated_by = v_actor_id
  RETURNING * INTO v_policy;

  PERFORM public.write_audit_log(
    p_company_id,
    v_actor_id,
    v_actor_role,
    'company_work_policy.updated',
    'company_work_policies',
    p_company_id::text,
    CASE WHEN v_old.company_id IS NOT NULL THEN jsonb_build_object(
      'daily_target_minutes', v_old.daily_target_minutes,
      'work_days', v_old.work_days
    ) ELSE NULL END,
    jsonb_build_object(
      'daily_target_minutes', v_policy.daily_target_minutes,
      'work_days', v_policy.work_days
    )
  );

  RETURN v_policy;
END;
$$;

CREATE OR REPLACE FUNCTION public.update_employee_work_settings(
  p_company_id uuid,
  p_target_user_id uuid,
  p_manager_user_id uuid DEFAULT NULL,
  p_clear_manager boolean DEFAULT false,
  p_team_leader_user_id uuid DEFAULT NULL,
  p_clear_team_leader boolean DEFAULT false,
  p_daily_target_minutes integer DEFAULT NULL,
  p_clear_daily_target boolean DEFAULT false
)
RETURNS public.employee_records
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_membership_id uuid;
  v_existing public.employee_records;
  v_updated public.employee_records;
  v_next_manager uuid;
  v_next_leader uuid;
  v_next_target integer;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF v_actor_id IS NULL OR NOT public.is_company_admin(p_company_id) THEN
    RAISE EXCEPTION 'Only company owners or admins can update employee reporting or target settings.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = p_company_id AND user_id = v_actor_id AND status = 'active';

  SELECT cm.id INTO v_membership_id
  FROM public.company_memberships cm
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = p_company_id
    AND cm.user_id = p_target_user_id
    AND cm.status = 'active'
    AND pr.status = 'active';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Target employee must have an active membership and profile in this workspace.';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('employee_hierarchy:' || p_company_id::text));

  INSERT INTO public.employee_records (company_id, membership_id, user_id)
  VALUES (p_company_id, v_membership_id, p_target_user_id)
  ON CONFLICT (company_id, user_id) DO NOTHING;

  SELECT * INTO v_existing
  FROM public.employee_records
  WHERE company_id = p_company_id AND user_id = p_target_user_id
  FOR UPDATE;

  v_next_manager := CASE WHEN p_clear_manager THEN NULL ELSE COALESCE(p_manager_user_id, v_existing.manager_user_id) END;
  v_next_leader := CASE WHEN p_clear_team_leader THEN NULL ELSE COALESCE(p_team_leader_user_id, v_existing.team_leader_user_id) END;
  v_next_target := CASE WHEN p_clear_daily_target THEN NULL ELSE COALESCE(p_daily_target_minutes, v_existing.daily_target_minutes) END;

  IF v_next_target IS NOT NULL AND (v_next_target < 30 OR v_next_target > 1440) THEN
    RAISE EXCEPTION 'Employee daily working target must be between 30 and 1440 minutes.';
  END IF;

  IF v_next_manager = p_target_user_id OR v_next_leader = p_target_user_id THEN
    RAISE EXCEPTION 'An employee cannot report to themselves.';
  END IF;

  IF v_next_manager IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.company_memberships cm
    JOIN public.profiles pr ON pr.id = cm.user_id
    WHERE cm.company_id = p_company_id
      AND cm.user_id = v_next_manager
      AND cm.status = 'active'
      AND pr.status = 'active'
      AND cm.role IN ('owner', 'admin', 'manager')
  ) THEN
    RAISE EXCEPTION 'Assigned manager must be an active owner, admin, or manager in this workspace.';
  END IF;

  IF v_next_leader IS NOT NULL AND NOT EXISTS (
    SELECT 1
    FROM public.company_memberships cm
    JOIN public.profiles pr ON pr.id = cm.user_id
    WHERE cm.company_id = p_company_id
      AND cm.user_id = v_next_leader
      AND cm.status = 'active'
      AND pr.status = 'active'
      AND cm.role IN ('owner', 'admin', 'manager', 'team_leader')
  ) THEN
    RAISE EXCEPTION 'Assigned team leader must be an active owner, admin, manager, or team leader in this workspace.';
  END IF;

  UPDATE public.employee_records
  SET manager_user_id = v_next_manager,
      team_leader_user_id = v_next_leader,
      daily_target_minutes = v_next_target
  WHERE id = v_existing.id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    p_company_id,
    v_actor_id,
    v_actor_role,
    'employee_record.work_settings_updated',
    'employee_records',
    v_updated.id::text,
    jsonb_build_object(
      'manager_user_id', v_existing.manager_user_id,
      'team_leader_user_id', v_existing.team_leader_user_id,
      'daily_target_minutes', v_existing.daily_target_minutes
    ),
    jsonb_build_object(
      'manager_user_id', v_updated.manager_user_id,
      'team_leader_user_id', v_updated.team_leader_user_id,
      'daily_target_minutes', v_updated.daily_target_minutes
    )
  );

  RETURN v_updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.get_team_dashboard_summary(p_company_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_company_id uuid := p_company_id;
  v_now timestamptz := now();
  v_tz text := 'Asia/Kolkata';
  v_today_ist date;
  v_week_start date;
  v_month_start date;
  v_today_start timestamptz;
  v_today_end timestamptz;
  v_week_start_ts timestamptz;
  v_month_start_ts timestamptz;
  v_active_members integer := 0;
  v_running_timers integer := 0;
  v_on_break_count integer := 0;
  v_team_today_seconds bigint := 0;
  v_team_week_seconds bigint := 0;
  v_team_month_seconds bigint := 0;
  v_team_total_seconds bigint := 0;
  v_team_today_break_seconds bigint := 0;
  v_company_target_minutes integer := NULL;
BEGIN
  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF v_company_id IS NULL THEN
    SELECT company_id INTO v_company_id
    FROM public.company_memberships
    WHERE user_id = v_user_id AND status = 'active'
    ORDER BY created_at ASC
    LIMIT 1;
  END IF;

  IF v_company_id IS NULL OR NOT public.is_company_member(v_company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_company_admin(v_company_id)
     AND NOT public.has_company_role(v_company_id, ARRAY['manager', 'team_leader']) THEN
    RAISE EXCEPTION 'Team summary requires Owner, Admin, Manager, or Team Leader role.';
  END IF;

  SELECT timezone INTO v_tz FROM public.companies WHERE id = v_company_id;
  v_tz := COALESCE(NULLIF(v_tz, ''), 'Asia/Kolkata');

  SELECT daily_target_minutes INTO v_company_target_minutes
  FROM public.company_work_policies
  WHERE company_id = v_company_id;

  v_today_ist := (v_now AT TIME ZONE v_tz)::date;
  v_week_start := date_trunc('week', (v_now AT TIME ZONE v_tz))::date;
  v_month_start := date_trunc('month', (v_now AT TIME ZONE v_tz))::date;

  v_today_start := (v_today_ist::timestamp AT TIME ZONE v_tz);
  v_today_end := ((v_today_ist + 1)::timestamp AT TIME ZONE v_tz);
  v_week_start_ts := (v_week_start::timestamp AT TIME ZONE v_tz);
  v_month_start_ts := (v_month_start::timestamp AT TIME ZONE v_tz);

  SELECT count(*) INTO v_active_members
  FROM public.company_memberships
  WHERE company_id = v_company_id
    AND status = 'active'
    AND public.can_view_user_in_company(v_company_id, user_id);

  SELECT
    count(*) FILTER (WHERE te.status = 'running'),
    count(*) FILTER (WHERE te.status = 'paused')
  INTO v_running_timers, v_on_break_count
  FROM public.time_entries te
  WHERE te.company_id = v_company_id
    AND te.status IN ('running', 'paused')
    AND te.deleted_at IS NULL
    AND public.can_view_user_in_company(v_company_id, te.user_id);

  -- Allocate net working seconds across workspace-local calendar windows without double-counting breaks or counting legacy pauses
  WITH scoped_entries AS (
    SELECT
      te.id,
      te.work_date,
      te.status,
      te.started_at,
      COALESCE(te.ended_at, v_now) AS effective_end,
      te.accumulated_seconds,
      te.duration_seconds,
      te.last_resumed_at,
      EXISTS (
        SELECT 1 FROM public.break_sessions bs
        WHERE bs.time_entry_id = te.id
          AND bs.ended_at IS NULL
          AND bs.deleted_at IS NULL
      ) AS has_open_break,
      COALESCE((
        SELECT SUM(GREATEST(0, floor(extract(epoch FROM (COALESCE(bs.ended_at, v_now) - bs.started_at)))::bigint))
        FROM public.break_sessions bs
        WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL
      ), 0) AS total_recorded_breaks,
      CASE
        WHEN te.started_at IS NULL THEN 0::bigint
        ELSE GREATEST(0, floor(extract(epoch FROM (COALESCE(te.ended_at, v_now) - te.started_at)))::bigint)
      END AS total_elapsed_span,
      CASE
        WHEN te.status = 'running' THEN te.accumulated_seconds + GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(te.last_resumed_at, v_now))))::bigint)
        WHEN te.status = 'paused' THEN te.accumulated_seconds::bigint
        ELSE te.duration_seconds::bigint
      END AS total_net_seconds
    FROM public.time_entries te
    WHERE te.company_id = v_company_id
      AND te.deleted_at IS NULL
      AND public.can_view_user_in_company(v_company_id, te.user_id)
  ),
  window_raw AS (
    SELECT
      se.*,
      GREATEST(0::bigint, se.total_elapsed_span - se.total_recorded_breaks) AS total_raw_non_break,
      CASE
        WHEN se.started_at IS NOT NULL AND se.started_at < v_today_end AND se.effective_end > v_today_start THEN
          GREATEST(0, floor(extract(epoch FROM (LEAST(se.effective_end, v_today_end) - GREATEST(se.started_at, v_today_start))))::bigint)
          - COALESCE((
              SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(COALESCE(bs.ended_at, v_now), v_today_end) - GREATEST(bs.started_at, v_today_start))))::bigint))
              FROM public.break_sessions bs
              WHERE bs.time_entry_id = se.id AND bs.deleted_at IS NULL AND bs.started_at < v_today_end AND COALESCE(bs.ended_at, v_now) > v_today_start
            ), 0)
        ELSE 0::bigint
      END AS today_raw_non_break,
      CASE
        WHEN se.started_at IS NOT NULL AND se.started_at < v_today_end AND se.effective_end > v_week_start_ts THEN
          GREATEST(0, floor(extract(epoch FROM (LEAST(se.effective_end, v_today_end) - GREATEST(se.started_at, v_week_start_ts))))::bigint)
          - COALESCE((
              SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(COALESCE(bs.ended_at, v_now), v_today_end) - GREATEST(bs.started_at, v_week_start_ts))))::bigint))
              FROM public.break_sessions bs
              WHERE bs.time_entry_id = se.id AND bs.deleted_at IS NULL AND bs.started_at < v_today_end AND COALESCE(bs.ended_at, v_now) > v_week_start_ts
            ), 0)
        ELSE 0::bigint
      END AS week_raw_non_break,
      CASE
        WHEN se.started_at IS NOT NULL AND se.started_at < v_today_end AND se.effective_end > v_month_start_ts THEN
          GREATEST(0, floor(extract(epoch FROM (LEAST(se.effective_end, v_today_end) - GREATEST(se.started_at, v_month_start_ts))))::bigint)
          - COALESCE((
              SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(COALESCE(bs.ended_at, v_now), v_today_end) - GREATEST(bs.started_at, v_month_start_ts))))::bigint))
              FROM public.break_sessions bs
              WHERE bs.time_entry_id = se.id AND bs.deleted_at IS NULL AND bs.started_at < v_today_end AND COALESCE(bs.ended_at, v_now) > v_month_start_ts
            ), 0)
        ELSE 0::bigint
      END AS month_raw_non_break
    FROM scoped_entries se
  ),
  entry_alloc AS (
    SELECT
      wr.total_net_seconds,
      CASE
        WHEN wr.status = 'paused' AND NOT wr.has_open_break THEN
          CASE WHEN wr.work_date = v_today_ist THEN wr.accumulated_seconds::bigint ELSE 0::bigint END
        WHEN wr.started_at IS NULL THEN 0::bigint
        WHEN wr.status = 'completed' AND wr.started_at >= v_today_start AND wr.effective_end <= v_today_end THEN
          wr.duration_seconds::bigint
        WHEN wr.total_raw_non_break <= wr.total_net_seconds + 2 THEN
          LEAST(wr.total_net_seconds, GREATEST(0::bigint, wr.today_raw_non_break))
        ELSE
          -- Pre-004 legacy unrecorded pause gap exists: scale so paused intervals are never counted as work
          LEAST(
            wr.total_net_seconds,
            round((wr.total_net_seconds::numeric * GREATEST(0::bigint, wr.today_raw_non_break)::numeric) / GREATEST(1::bigint, wr.total_raw_non_break)::numeric)::bigint
          )
      END AS today_net_seconds,
      CASE
        WHEN wr.status = 'paused' AND NOT wr.has_open_break THEN
          CASE WHEN wr.work_date >= v_week_start AND wr.work_date <= v_today_ist THEN wr.accumulated_seconds::bigint ELSE 0::bigint END
        WHEN wr.started_at IS NULL THEN 0::bigint
        WHEN wr.status = 'completed' AND wr.started_at >= v_week_start_ts AND wr.effective_end <= v_today_end THEN
          wr.duration_seconds::bigint
        WHEN wr.total_raw_non_break <= wr.total_net_seconds + 2 THEN
          LEAST(wr.total_net_seconds, GREATEST(0::bigint, wr.week_raw_non_break))
        ELSE
          LEAST(
            wr.total_net_seconds,
            round((wr.total_net_seconds::numeric * GREATEST(0::bigint, wr.week_raw_non_break)::numeric) / GREATEST(1::bigint, wr.total_raw_non_break)::numeric)::bigint
          )
      END AS week_net_seconds,
      CASE
        WHEN wr.status = 'paused' AND NOT wr.has_open_break THEN
          CASE WHEN wr.work_date >= v_month_start AND wr.work_date <= v_today_ist THEN wr.accumulated_seconds::bigint ELSE 0::bigint END
        WHEN wr.started_at IS NULL THEN 0::bigint
        WHEN wr.status = 'completed' AND wr.started_at >= v_month_start_ts AND wr.effective_end <= v_today_end THEN
          wr.duration_seconds::bigint
        WHEN wr.total_raw_non_break <= wr.total_net_seconds + 2 THEN
          LEAST(wr.total_net_seconds, GREATEST(0::bigint, wr.month_raw_non_break))
        ELSE
          LEAST(
            wr.total_net_seconds,
            round((wr.total_net_seconds::numeric * GREATEST(0::bigint, wr.month_raw_non_break)::numeric) / GREATEST(1::bigint, wr.total_raw_non_break)::numeric)::bigint
          )
      END AS month_net_seconds
    FROM window_raw wr
  )
  SELECT
    COALESCE(SUM(today_net_seconds), 0),
    COALESCE(SUM(week_net_seconds), 0),
    COALESCE(SUM(month_net_seconds), 0),
    COALESCE(SUM(total_net_seconds), 0)
  INTO
    v_team_today_seconds,
    v_team_week_seconds,
    v_team_month_seconds,
    v_team_total_seconds
  FROM entry_alloc;

  SELECT COALESCE(SUM(
    CASE
      WHEN bs.ended_at IS NOT NULL AND bs.started_at >= v_today_start AND bs.ended_at <= v_today_end THEN bs.duration_seconds::bigint
      ELSE GREATEST(0, floor(extract(epoch FROM (LEAST(COALESCE(bs.ended_at, v_now), v_today_end) - GREATEST(bs.started_at, v_today_start))))::bigint)
    END
  ), 0)
  INTO v_team_today_break_seconds
  FROM public.break_sessions bs
  JOIN public.time_entries te ON te.id = bs.time_entry_id
  WHERE bs.company_id = v_company_id
    AND bs.deleted_at IS NULL
    AND te.deleted_at IS NULL
    AND bs.started_at < v_today_end
    AND COALESCE(bs.ended_at, v_now) > v_today_start
    AND public.can_view_user_in_company(v_company_id, te.user_id);

  RETURN jsonb_build_object(
    'company_id', v_company_id,
    'today_ist', v_today_ist,
    'active_members_count', v_active_members,
    'running_timers_count', v_running_timers,
    'on_break_count', v_on_break_count,
    'team_today_seconds', v_team_today_seconds,
    'team_week_seconds', v_team_week_seconds,
    'team_month_seconds', v_team_month_seconds,
    'team_total_seconds', v_team_total_seconds,
    'team_today_break_seconds', v_team_today_break_seconds,
    'company_daily_target_minutes', v_company_target_minutes
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_daily_working_summary(
  p_company_id uuid,
  p_start_date date,
  p_end_date date,
  p_target_user_id uuid DEFAULT NULL
)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_now timestamptz := now();
  v_tz text := 'Asia/Kolkata';
  v_work_days smallint[] := ARRAY[1, 2, 3, 4, 5]::smallint[];
  v_window_start timestamptz;
  v_window_end timestamptz;
  v_result jsonb;
BEGIN
  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF p_company_id IS NULL THEN
    RAISE EXCEPTION 'Workspace ID is required.';
  END IF;

  IF NOT public.is_company_member(p_company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF p_start_date IS NULL OR p_end_date IS NULL OR p_end_date < p_start_date THEN
    RAISE EXCEPTION 'Valid date range is required.';
  END IF;

  IF (p_end_date - p_start_date) > 366 THEN
    RAISE EXCEPTION 'Date range cannot exceed 366 days.';
  END IF;

  SELECT COALESCE(NULLIF(timezone, ''), 'Asia/Kolkata')
  INTO v_tz
  FROM public.companies
  WHERE id = p_company_id;

  SELECT COALESCE(work_days, ARRAY[1, 2, 3, 4, 5]::smallint[])
  INTO v_work_days
  FROM public.company_work_policies
  WHERE company_id = p_company_id;

  v_work_days := COALESCE(v_work_days, ARRAY[1, 2, 3, 4, 5]::smallint[]);
  v_window_start := (p_start_date::timestamp AT TIME ZONE v_tz);
  v_window_end := ((p_end_date + 1)::timestamp AT TIME ZONE v_tz);

  WITH date_series AS (
    SELECT (p_start_date + gs.day_offset)::date AS cal_date
    FROM generate_series(0, (p_end_date - p_start_date)) AS gs(day_offset)
  ),
  calendar_days AS (
    SELECT
      ds.cal_date,
      (ds.cal_date::timestamp AT TIME ZONE v_tz) AS day_start,
      ((ds.cal_date + 1)::timestamp AT TIME ZONE v_tz) AS day_end,
      (EXTRACT(ISODOW FROM ds.cal_date)::smallint = ANY(v_work_days)) AS is_scheduled_workday
    FROM date_series ds
  ),
  overlapping_entries AS (
    SELECT
      te.id,
      te.user_id,
      te.work_date,
      te.started_at,
      te.ended_at,
      GREATEST(te.started_at, COALESCE(te.ended_at, v_now)) AS effective_end,
      te.status,
      te.accumulated_seconds,
      te.duration_seconds,
      te.last_resumed_at,
      EXISTS (
        SELECT 1 FROM public.break_sessions bs
        WHERE bs.time_entry_id = te.id
          AND bs.ended_at IS NULL
          AND bs.deleted_at IS NULL
      ) AS has_open_break,
      COALESCE((
        SELECT SUM(GREATEST(0, floor(extract(epoch FROM (COALESCE(bs.ended_at, v_now) - bs.started_at)))::bigint))
        FROM public.break_sessions bs
        WHERE bs.time_entry_id = te.id AND bs.deleted_at IS NULL
      ), 0) AS entry_total_breaks,
      GREATEST(0, floor(extract(epoch FROM (GREATEST(te.started_at, COALESCE(te.ended_at, v_now)) - te.started_at)))::bigint) AS entry_total_elapsed,
      CASE
        WHEN te.status = 'running' THEN te.accumulated_seconds + GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(te.last_resumed_at, v_now))))::bigint)
        WHEN te.status = 'paused' THEN te.accumulated_seconds::bigint
        ELSE te.duration_seconds::bigint
      END AS entry_net_seconds
    FROM public.time_entries te
    WHERE te.company_id = p_company_id
      AND te.deleted_at IS NULL
      AND te.started_at IS NOT NULL
      AND (p_target_user_id IS NULL OR te.user_id = p_target_user_id)
      AND public.can_view_user_in_company(p_company_id, te.user_id)
      AND (
        (te.started_at < v_window_end AND GREATEST(te.started_at, COALESCE(te.ended_at, v_now)) > v_window_start)
        OR te.work_date BETWEEN p_start_date AND p_end_date
      )
  ),
  target_users AS (
    SELECT cm.user_id
    FROM public.company_memberships cm
    WHERE cm.company_id = p_company_id
      AND cm.status = 'active'
      AND (p_target_user_id IS NULL OR cm.user_id = p_target_user_id)
      AND public.can_view_user_in_company(p_company_id, cm.user_id)
    UNION
    SELECT DISTINCT oe.user_id
    FROM overlapping_entries oe
  ),
  entry_day_raw AS (
    SELECT
      oe.id AS time_entry_id,
      oe.user_id,
      cd.cal_date,
      cd.day_start,
      cd.day_end,
      oe.status,
      oe.has_open_break,
      oe.started_at,
      oe.effective_end,
      oe.accumulated_seconds,
      oe.duration_seconds,
      oe.entry_net_seconds,
      GREATEST(0::bigint, oe.entry_total_elapsed - oe.entry_total_breaks) AS entry_raw_non_break,
      CASE
        WHEN oe.status = 'paused' AND NOT oe.has_open_break THEN oe.started_at
        ELSE GREATEST(oe.started_at, cd.day_start)
      END AS slice_start,
      CASE
        WHEN oe.status = 'paused' AND NOT oe.has_open_break THEN
          LEAST(v_now, cd.day_end, oe.started_at + make_interval(secs => GREATEST(0, oe.accumulated_seconds)))
        ELSE LEAST(oe.effective_end, cd.day_end)
      END AS slice_end,
      (oe.status IN ('running', 'paused') AND v_now >= cd.day_start AND v_now < cd.day_end) AS slice_is_live,
      (oe.has_open_break AND v_now >= cd.day_start AND v_now < cd.day_end) AS slice_break_is_live,
      CASE
        WHEN oe.status = 'paused' AND NOT oe.has_open_break THEN oe.accumulated_seconds::bigint
        ELSE GREATEST(0, floor(extract(epoch FROM (LEAST(oe.effective_end, cd.day_end) - GREATEST(oe.started_at, cd.day_start))))::bigint)
      END AS slice_elapsed_seconds,
      CASE
        WHEN oe.status = 'paused' AND NOT oe.has_open_break THEN
          COALESCE((
            SELECT SUM(bs.duration_seconds::bigint)
            FROM public.break_sessions bs
            WHERE bs.time_entry_id = oe.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
          ), 0)
        WHEN oe.status = 'completed' AND oe.started_at >= cd.day_start AND oe.effective_end <= cd.day_end THEN
          COALESCE((
            SELECT SUM(bs.duration_seconds::bigint)
            FROM public.break_sessions bs
            WHERE bs.time_entry_id = oe.id AND bs.deleted_at IS NULL AND bs.ended_at IS NOT NULL
          ), 0)
        ELSE
          COALESCE((
            SELECT SUM(GREATEST(0, floor(extract(epoch FROM (LEAST(COALESCE(bs.ended_at, v_now), cd.day_end) - GREATEST(bs.started_at, cd.day_start))))::bigint))
            FROM public.break_sessions bs
            WHERE bs.time_entry_id = oe.id
              AND bs.deleted_at IS NULL
              AND bs.started_at < cd.day_end
              AND COALESCE(bs.ended_at, v_now) > cd.day_start
          ), 0)
      END AS slice_break_seconds,
      CASE
        WHEN oe.status = 'paused' AND NOT oe.has_open_break THEN
          (SELECT count(*)::integer FROM public.break_sessions bs WHERE bs.time_entry_id = oe.id AND bs.deleted_at IS NULL)
        ELSE
          (
            SELECT count(*)::integer
            FROM public.break_sessions bs
            WHERE bs.time_entry_id = oe.id
              AND bs.deleted_at IS NULL
              AND bs.started_at < cd.day_end
              AND COALESCE(bs.ended_at, v_now) > cd.day_start
          )
      END AS slice_break_count
    FROM overlapping_entries oe
    JOIN calendar_days cd
      ON (
        (oe.status = 'paused' AND NOT oe.has_open_break AND oe.work_date = cd.cal_date)
        OR (
          NOT (oe.status = 'paused' AND NOT oe.has_open_break)
          AND oe.started_at < cd.day_end
          AND oe.effective_end > cd.day_start
        )
      )
  ),
  entry_day_slices AS (
    SELECT
      edr.time_entry_id,
      edr.user_id,
      edr.cal_date,
      edr.slice_start,
      edr.slice_end,
      edr.slice_is_live,
      edr.slice_break_is_live,
      edr.slice_elapsed_seconds,
      edr.slice_break_seconds,
      edr.slice_break_count,
      CASE
        WHEN edr.status = 'paused' AND NOT edr.has_open_break THEN edr.accumulated_seconds::bigint
        WHEN edr.status = 'completed' AND edr.started_at >= edr.day_start AND edr.effective_end <= edr.day_end THEN edr.duration_seconds::bigint
        WHEN edr.entry_raw_non_break <= edr.entry_net_seconds + 2 THEN
          LEAST(edr.entry_net_seconds, GREATEST(0::bigint, edr.slice_elapsed_seconds - edr.slice_break_seconds))
        ELSE
          -- Pre-004 legacy unrecorded pause gap exists: scale so paused time is never counted as work
          LEAST(
            edr.entry_net_seconds,
            round(
              (edr.entry_net_seconds::numeric * GREATEST(0::bigint, edr.slice_elapsed_seconds - edr.slice_break_seconds)::numeric)
              / GREATEST(1::bigint, edr.entry_raw_non_break)::numeric
            )::bigint
          )
      END AS slice_net_seconds
    FROM entry_day_raw edr
  ),
  daily_agg AS (
    SELECT
      eds.user_id,
      eds.cal_date,
      MIN(eds.slice_start) AS first_work_start,
      CASE
        WHEN bool_or(eds.slice_is_live) THEN NULL
        ELSE MAX(eds.slice_end)
      END AS last_work_stop,
      bool_or(eds.slice_is_live) AS has_active_session,
      bool_or(eds.slice_break_is_live) AS has_active_break,
      COALESCE(SUM(eds.slice_elapsed_seconds), 0)::bigint AS total_session_elapsed_seconds,
      CASE
        WHEN MIN(eds.slice_start) IS NULL THEN 0::bigint
        ELSE GREATEST(0, floor(extract(epoch FROM (MAX(eds.slice_end) - MIN(eds.slice_start))))::bigint)
      END AS total_wall_span_seconds,
      COALESCE(SUM(eds.slice_break_seconds), 0)::bigint AS total_break_seconds,
      COALESCE(SUM(eds.slice_break_count), 0)::integer AS break_count,
      COALESCE(SUM(eds.slice_net_seconds), 0)::bigint AS net_working_seconds,
      count(DISTINCT eds.time_entry_id)::integer AS entries_count
    FROM entry_day_slices eds
    GROUP BY eds.user_id, eds.cal_date
  ),
  report_rows AS (
    SELECT
      tu.user_id,
      cd.cal_date AS work_date,
      cd.is_scheduled_workday,
      da.first_work_start,
      da.last_work_stop,
      COALESCE(da.has_active_session, false) AS has_active_session,
      COALESCE(da.has_active_break, false) AS has_active_break,
      COALESCE(da.entries_count, 0) AS entries_count,
      COALESCE(da.break_count, 0) AS break_count,
      COALESCE(da.total_session_elapsed_seconds, 0)::bigint AS total_session_elapsed_seconds,
      COALESCE(da.total_wall_span_seconds, 0)::bigint AS total_wall_span_seconds,
      COALESCE(da.total_break_seconds, 0)::bigint AS total_break_seconds,
      COALESCE(da.net_working_seconds, 0)::bigint AS net_working_seconds,
      COALESCE(er.daily_target_minutes, cwp.daily_target_minutes) AS configured_target_minutes,
      CASE
        WHEN COALESCE(er.daily_target_minutes, cwp.daily_target_minutes) IS NULL THEN NULL
        WHEN cd.is_scheduled_workday THEN COALESCE(er.daily_target_minutes, cwp.daily_target_minutes)
        ELSE 0
      END AS scheduled_target_minutes
    FROM target_users tu
    CROSS JOIN calendar_days cd
    LEFT JOIN daily_agg da
      ON da.user_id = tu.user_id
     AND da.cal_date = cd.cal_date
    LEFT JOIN public.company_work_policies cwp
      ON cwp.company_id = p_company_id
    LEFT JOIN public.employee_records er
      ON er.company_id = p_company_id
     AND er.user_id = tu.user_id
    WHERE cd.is_scheduled_workday OR COALESCE(da.entries_count, 0) > 0
  )
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'company_id', p_company_id,
        'user_id', rr.user_id,
        'work_date', rr.work_date,
        'is_scheduled_workday', rr.is_scheduled_workday,
        'first_work_start', rr.first_work_start,
        'last_work_stop', rr.last_work_stop,
        'has_active_session', rr.has_active_session,
        'has_active_break', rr.has_active_break,
        'entries_count', rr.entries_count,
        'break_count', rr.break_count,
        'total_session_elapsed_seconds', rr.total_session_elapsed_seconds,
        'total_wall_span_seconds', rr.total_wall_span_seconds,
        'total_break_seconds', rr.total_break_seconds,
        'net_working_seconds', rr.net_working_seconds,
        'configured_target_minutes', rr.configured_target_minutes,
        'target_minutes', rr.scheduled_target_minutes,
        'target_seconds', CASE
          WHEN rr.scheduled_target_minutes IS NULL THEN NULL
          ELSE (rr.scheduled_target_minutes::bigint * 60)
        END,
        'remaining_seconds', CASE
          WHEN rr.scheduled_target_minutes IS NULL THEN NULL
          ELSE GREATEST(0, (rr.scheduled_target_minutes::bigint * 60) - rr.net_working_seconds)
        END,
        'overtime_seconds', CASE
          WHEN rr.scheduled_target_minutes IS NULL THEN NULL
          ELSE GREATEST(0, rr.net_working_seconds - (rr.scheduled_target_minutes::bigint * 60))
        END
      )
      ORDER BY rr.work_date DESC, rr.user_id ASC
    ),
    '[]'::jsonb
  )
  INTO v_result
  FROM report_rows rr;

  RETURN v_result;
END;
$$;

-- ----------------------------------------------------------------------------
-- 6. Explicit Function ACL Hygiene
-- ----------------------------------------------------------------------------

REVOKE ALL ON FUNCTION public.is_valid_work_days(smallint[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_valid_work_days(smallint[]) TO authenticated, service_role;

REVOKE ALL ON FUNCTION public.validate_time_entry_consistency() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.validate_employee_hierarchy() FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.bootstrap_initial_workspace(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.bootstrap_initial_workspace(text) TO service_role;

REVOKE ALL ON FUNCTION public.create_company_workspace(text, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_company_workspace(text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.get_my_workspaces() FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_my_workspaces() TO authenticated;

REVOKE ALL ON FUNCTION public.start_timer(uuid, uuid, text, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.start_timer(uuid, uuid, text, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.start_break(uuid, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.start_break(uuid, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.end_break(uuid, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.end_break(uuid, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.pause_timer(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.pause_timer(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.resume_timer(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.resume_timer(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.stop_timer(uuid, text, uuid, uuid, boolean, boolean) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.stop_timer(uuid, text, uuid, uuid, boolean, boolean) TO authenticated;

REVOKE ALL ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz, boolean) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz, boolean) TO authenticated;

REVOKE ALL ON FUNCTION public.soft_delete_time_entry(uuid, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.soft_delete_time_entry(uuid, text) TO authenticated;

REVOKE ALL ON FUNCTION public.restore_time_entry(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.restore_time_entry(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.upsert_company_work_policy(uuid, integer, smallint[]) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.upsert_company_work_policy(uuid, integer, smallint[]) TO authenticated;

REVOKE ALL ON FUNCTION public.update_employee_work_settings(uuid, uuid, uuid, boolean, uuid, boolean, integer, boolean) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_employee_work_settings(uuid, uuid, uuid, boolean, uuid, boolean, integer, boolean) TO authenticated;

REVOKE ALL ON FUNCTION public.get_team_dashboard_summary(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_team_dashboard_summary(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.get_daily_working_summary(uuid, date, date, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.get_daily_working_summary(uuid, date, date, uuid) TO authenticated;
