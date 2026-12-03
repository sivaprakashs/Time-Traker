-- ============================================================================
-- Tymvex Workspace - V6.1 Multi-Tenant SaaS Migration
-- Target: PostgreSQL 17 (Supabase)
-- Notes:
--   * Preserves existing auth.users IDs, invitations, profiles, projects,
--     project_members, tasks, and historical time_entries.
--   * Removes excessive table privileges (TRUNCATE/REFERENCES/TRIGGER/MAINTAIN)
--     from anon and authenticated, and revokes PUBLIC/anon EXECUTE on RPCs
--     and trigger functions.
--   * Removes direct table-level INSERT, UPDATE, and DELETE on time_entries
--     from authenticated; all mutations run through SECURITY DEFINER RPCs.
--   * Before enabling system_maintenance during production cutover, verify
--     actual staging SESSION_USER / CURRENT_USER identities for Auth,
--     PostgREST, Edge Functions, and SQL Editor connections.
-- ============================================================================

-- ----------------------------------------------------------------------------
-- 1. Maintenance Control, Multi-Tenant Core, Hierarchy, Billing & Audit Tables
-- ----------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS public.system_maintenance (
  id boolean PRIMARY KEY DEFAULT true CHECK (id = true),
  is_enabled boolean NOT NULL DEFAULT false,
  reason text NOT NULL DEFAULT '',
  enabled_at timestamptz,
  enabled_by text NOT NULL DEFAULT '',
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.system_maintenance (id, is_enabled, reason)
VALUES (true, false, '')
ON CONFLICT (id) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.companies (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  name text NOT NULL,
  slug text UNIQUE NOT NULL CHECK (slug ~ '^[a-z0-9]+(?:-[a-z0-9]+)*$'),
  owner_user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'suspended', 'archived')),
  timezone text NOT NULL DEFAULT 'Asia/Kolkata',
  directory_show_email boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.company_memberships (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  role text NOT NULL DEFAULT 'employee' CHECK (role IN ('owner', 'admin', 'manager', 'team_leader', 'employee')),
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'inactive', 'pending')),
  department text NOT NULL DEFAULT '',
  job_title text NOT NULL DEFAULT '',
  joined_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id, user_id),
  UNIQUE (id, company_id, user_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_company_memberships_one_active_owner
  ON public.company_memberships (company_id)
  WHERE role = 'owner' AND status = 'active';

CREATE INDEX IF NOT EXISTS idx_company_memberships_user_active
  ON public.company_memberships (user_id, company_id, status);

CREATE TABLE IF NOT EXISTS public.employee_records (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  membership_id uuid NOT NULL,
  user_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  employee_code text NOT NULL DEFAULT '',
  manager_user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  team_leader_user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  employment_type text NOT NULL DEFAULT 'full_time' CHECK (employment_type IN ('full_time', 'part_time', 'contract', 'intern')),
  hired_on date,
  terminated_on date,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id, user_id),
  CHECK (manager_user_id IS NULL OR manager_user_id <> user_id),
  CHECK (team_leader_user_id IS NULL OR team_leader_user_id <> user_id),
  CONSTRAINT employee_records_membership_consistency_fkey
    FOREIGN KEY (membership_id, company_id, user_id)
    REFERENCES public.company_memberships(id, company_id, user_id)
    ON DELETE CASCADE,
  CONSTRAINT employee_records_manager_company_fkey
    FOREIGN KEY (company_id, manager_user_id)
    REFERENCES public.company_memberships(company_id, user_id)
    ON DELETE SET NULL (manager_user_id),
  CONSTRAINT employee_records_team_leader_company_fkey
    FOREIGN KEY (company_id, team_leader_user_id)
    REFERENCES public.company_memberships(company_id, user_id)
    ON DELETE SET NULL (team_leader_user_id)
);

CREATE INDEX IF NOT EXISTS idx_employee_records_reporting
  ON public.employee_records (company_id, manager_user_id, team_leader_user_id);

CREATE TABLE IF NOT EXISTS public.modules (
  key text PRIMARY KEY,
  name text NOT NULL,
  description text NOT NULL DEFAULT '',
  is_core boolean NOT NULL DEFAULT false,
  created_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.modules (key, name, description, is_core)
VALUES
  ('core_time', 'Core Time Tracking', 'Live timers, manual entries, and personal timesheets', true),
  ('projects', 'Projects & Tasks', 'Project tracking, member assignments, and task management', true),
  ('reports', 'Reporting & Exports', 'Team analytics, timesheet summaries, and CSV/Excel export', false),
  ('team', 'Team & Hierarchy', 'Workspace members, invitations, roles, and reporting hierarchy', true),
  ('audit', 'Audit Logs', 'Append-only compliance and administrative audit trail', false)
ON CONFLICT (key) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.company_modules (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  module_key text NOT NULL REFERENCES public.modules(key) ON DELETE RESTRICT,
  is_enabled boolean NOT NULL DEFAULT true,
  enabled_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (company_id, module_key)
);

CREATE TABLE IF NOT EXISTS public.subscription_plans (
  plan_key text PRIMARY KEY,
  name text NOT NULL,
  seat_limit integer CHECK (seat_limit IS NULL OR seat_limit > 0),
  features jsonb NOT NULL DEFAULT '{}'::jsonb,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

INSERT INTO public.subscription_plans (plan_key, name, seat_limit, features, is_active)
VALUES
  ('free', 'Free', 5, '{"modules":["core_time","projects","team"]}'::jsonb, true),
  ('starter', 'Starter', 25, '{"modules":["core_time","projects","reports","team"]}'::jsonb, true),
  ('pro', 'Pro', 100, '{"modules":["core_time","projects","reports","team","audit"]}'::jsonb, true),
  ('enterprise', 'Enterprise', NULL, '{"modules":["core_time","projects","reports","team","audit"],"unlimited_seats":true}'::jsonb, true)
ON CONFLICT (plan_key) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.company_subscriptions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  plan_key text NOT NULL REFERENCES public.subscription_plans(plan_key) ON DELETE RESTRICT,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('trialing', 'active', 'past_due', 'canceled', 'expired', 'comped')),
  provider text NOT NULL DEFAULT 'manual' CHECK (provider IN ('manual', 'stripe', 'razorpay')),
  provider_customer_id text,
  provider_subscription_id text,
  plan_price_id text,
  seat_limit integer CHECK (seat_limit IS NULL OR seat_limit > 0),
  change_reason text NOT NULL DEFAULT '',
  predecessor_subscription_id uuid,
  current_period_start timestamptz NOT NULL DEFAULT now(),
  current_period_end timestamptz,
  canceled_at timestamptz,
  created_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE (id, company_id),
  CONSTRAINT company_subscriptions_predecessor_company_fkey
    FOREIGN KEY (predecessor_subscription_id, company_id)
    REFERENCES public.company_subscriptions(id, company_id)
    ON DELETE SET NULL (predecessor_subscription_id)
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_company_subscriptions_one_live
  ON public.company_subscriptions (company_id)
  WHERE status IN ('trialing', 'active', 'past_due', 'comped');

CREATE TABLE IF NOT EXISTS public.payments (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  company_id uuid NOT NULL REFERENCES public.companies(id) ON DELETE RESTRICT,
  subscription_id uuid NOT NULL,
  provider text NOT NULL CHECK (provider IN ('manual', 'stripe', 'razorpay')),
  provider_payment_id text,
  amount_cents bigint NOT NULL CHECK (amount_cents >= 0),
  currency text NOT NULL DEFAULT 'INR',
  status text NOT NULL CHECK (status IN ('pending', 'succeeded', 'failed', 'refunded')),
  paid_at timestamptz,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT payments_subscription_company_fkey
    FOREIGN KEY (subscription_id, company_id)
    REFERENCES public.company_subscriptions(id, company_id)
    ON DELETE RESTRICT
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_payments_provider_payment_unique
  ON public.payments (provider, provider_payment_id)
  WHERE provider_payment_id IS NOT NULL;

CREATE TABLE IF NOT EXISTS public.billing_webhook_events (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  provider text NOT NULL CHECK (provider IN ('stripe', 'razorpay')),
  event_id text NOT NULL,
  event_type text NOT NULL,
  company_id uuid REFERENCES public.companies(id) ON DELETE RESTRICT,
  payload jsonb NOT NULL,
  received_at timestamptz NOT NULL DEFAULT now(),
  processed_at timestamptz,
  processing_status text NOT NULL DEFAULT 'received' CHECK (processing_status IN ('received', 'processed', 'ignored', 'failed')),
  error_message text,
  UNIQUE (provider, event_id)
);

CREATE TABLE IF NOT EXISTS public.audit_logs (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  company_id uuid REFERENCES public.companies(id) ON DELETE RESTRICT,
  actor_user_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  actor_role text NOT NULL DEFAULT '',
  action text NOT NULL,
  entity_table text NOT NULL,
  entity_id text NOT NULL DEFAULT '',
  old_values jsonb,
  new_values jsonb,
  metadata jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS idx_audit_logs_company_created
  ON public.audit_logs (company_id, created_at DESC);

-- ----------------------------------------------------------------------------
-- 2. Alter Existing Tables for Multi-Tenancy, Locking & Soft Delete Retention
-- ----------------------------------------------------------------------------

ALTER TABLE public.invitations
  ADD COLUMN IF NOT EXISTS company_id uuid;

ALTER TABLE public.invitations
  DROP CONSTRAINT IF EXISTS invitations_role_check;

ALTER TABLE public.invitations
  ADD CONSTRAINT invitations_role_check
  CHECK (role IN ('admin', 'manager', 'team_leader', 'employee'));

ALTER TABLE public.projects
  ADD COLUMN IF NOT EXISTS company_id uuid;

ALTER TABLE public.project_members
  ADD COLUMN IF NOT EXISTS company_id uuid;

ALTER TABLE public.tasks
  ADD COLUMN IF NOT EXISTS company_id uuid;

ALTER TABLE public.time_entries
  ADD COLUMN IF NOT EXISTS company_id uuid,
  ADD COLUMN IF NOT EXISTS lock_status text NOT NULL DEFAULT 'unlocked',
  ADD COLUMN IF NOT EXISTS locked_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS locked_at timestamptz,
  ADD COLUMN IF NOT EXISTS deleted_at timestamptz,
  ADD COLUMN IF NOT EXISTS deleted_by uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS delete_reason text NOT NULL DEFAULT '';

ALTER TABLE public.time_entries
  DROP CONSTRAINT IF EXISTS time_entries_lock_status_check;

ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_lock_status_check
  CHECK (lock_status IN ('unlocked', 'locked', 'approved'));

-- ----------------------------------------------------------------------------
-- 3. Backfill Existing Single-Tenant Data into "Tymvex Internal"
--    If profiles is currently empty (fresh staging DB before test users),
--    no backfill rows exist and handle_new_user() initializes the workspace
--    when the first user signs up.
-- ----------------------------------------------------------------------------

DO $$
DECLARE
  v_owner_id uuid;
  v_company_id uuid;
  v_sub_id uuid;
  v_mod record;
  v_prof record;
  v_membership_id uuid;
BEGIN
  SELECT id INTO v_owner_id
  FROM public.profiles
  WHERE role = 'admin'
  ORDER BY CASE WHEN status = 'active' THEN 0 ELSE 1 END, created_at ASC
  LIMIT 1;

  IF v_owner_id IS NULL THEN
    SELECT id INTO v_owner_id
    FROM public.profiles
    ORDER BY created_at ASC
    LIMIT 1;
  END IF;

  IF v_owner_id IS NOT NULL THEN
    SELECT id INTO v_company_id
    FROM public.companies
    WHERE slug = 'tymvex-internal'
    LIMIT 1;

    IF v_company_id IS NULL THEN
      INSERT INTO public.companies (name, slug, owner_user_id, status, timezone, directory_show_email)
      VALUES ('Tymvex Internal', 'tymvex-internal', v_owner_id, 'active', 'Asia/Kolkata', false)
      RETURNING id INTO v_company_id;
    END IF;

    FOR v_prof IN
      SELECT id, role, status, department, job_title, created_at
      FROM public.profiles
      ORDER BY created_at ASC
    LOOP
      INSERT INTO public.company_memberships (
        company_id, user_id, role, status, department, job_title, joined_at
      )
      VALUES (
        v_company_id,
        v_prof.id,
        CASE
          WHEN v_prof.id = v_owner_id THEN 'owner'
          WHEN v_prof.role = 'admin' THEN 'admin'
          ELSE 'employee'
        END,
        v_prof.status,
        v_prof.department,
        v_prof.job_title,
        v_prof.created_at
      )
      ON CONFLICT (company_id, user_id) DO UPDATE
      SET role = CASE
        WHEN v_prof.id = v_owner_id THEN 'owner'
        ELSE public.company_memberships.role
      END
      RETURNING id INTO v_membership_id;

      INSERT INTO public.employee_records (company_id, membership_id, user_id)
      VALUES (v_company_id, v_membership_id, v_prof.id)
      ON CONFLICT (company_id, user_id) DO NOTHING;
    END LOOP;

    FOR v_mod IN SELECT key FROM public.modules LOOP
      INSERT INTO public.company_modules (company_id, module_key, is_enabled, enabled_by)
      VALUES (v_company_id, v_mod.key, true, v_owner_id)
      ON CONFLICT (company_id, module_key) DO NOTHING;
    END LOOP;

    SELECT id INTO v_sub_id
    FROM public.company_subscriptions
    WHERE company_id = v_company_id
      AND status IN ('trialing', 'active', 'past_due', 'comped')
    LIMIT 1;

    IF v_sub_id IS NULL THEN
      INSERT INTO public.company_subscriptions (
        company_id,
        plan_key,
        status,
        provider,
        provider_customer_id,
        provider_subscription_id,
        plan_price_id,
        seat_limit,
        change_reason,
        created_by
      )
      VALUES (
        v_company_id,
        'enterprise',
        'comped',
        'manual',
        NULL,
        NULL,
        NULL,
        NULL,
        'initial_comp',
        v_owner_id
      );
    END IF;

    UPDATE public.invitations SET company_id = v_company_id WHERE company_id IS NULL;
    UPDATE public.projects SET company_id = v_company_id WHERE company_id IS NULL;
    UPDATE public.project_members pm
      SET company_id = COALESCE(p.company_id, v_company_id)
      FROM public.projects p
      WHERE pm.project_id = p.id AND pm.company_id IS NULL;
    UPDATE public.project_members SET company_id = v_company_id WHERE company_id IS NULL;
    UPDATE public.tasks t
      SET company_id = COALESCE(p.company_id, v_company_id)
      FROM public.projects p
      WHERE t.project_id = p.id AND t.company_id IS NULL;
    UPDATE public.tasks SET company_id = v_company_id WHERE company_id IS NULL;
    UPDATE public.time_entries te
      SET company_id = COALESCE(p.company_id, v_company_id)
      FROM public.projects p
      WHERE te.project_id = p.id AND te.company_id IS NULL;
    UPDATE public.time_entries SET company_id = v_company_id WHERE company_id IS NULL;
  END IF;
END;
$$;

-- Enforce NOT NULL company_id now that existing data is backfilled (or tables are empty)
ALTER TABLE public.invitations ALTER COLUMN company_id SET NOT NULL;
ALTER TABLE public.projects ALTER COLUMN company_id SET NOT NULL;
ALTER TABLE public.project_members ALTER COLUMN company_id SET NOT NULL;
ALTER TABLE public.tasks ALTER COLUMN company_id SET NOT NULL;
ALTER TABLE public.time_entries ALTER COLUMN company_id SET NOT NULL;

-- ----------------------------------------------------------------------------
-- 4. Composite Foreign Keys & Company-Scoped Indexes
-- ----------------------------------------------------------------------------

-- Ensure composite parent uniqueness
DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'projects_company_id_id_key'
  ) THEN
    ALTER TABLE public.projects ADD CONSTRAINT projects_company_id_id_key UNIQUE (company_id, id);
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint WHERE conname = 'tasks_company_project_id_key'
  ) THEN
    ALTER TABLE public.tasks ADD CONSTRAINT tasks_company_project_id_key UNIQUE (company_id, project_id, id);
  END IF;
END;
$$;

-- Invitations company FK & scoped pending uniqueness
ALTER TABLE public.invitations DROP CONSTRAINT IF EXISTS invitations_company_id_fkey;
ALTER TABLE public.invitations
  ADD CONSTRAINT invitations_company_id_fkey
  FOREIGN KEY (company_id) REFERENCES public.companies(id) ON DELETE RESTRICT;

DROP INDEX IF EXISTS public.idx_invitations_pending_email;
CREATE UNIQUE INDEX IF NOT EXISTS idx_invitations_company_pending_email
  ON public.invitations (company_id, lower(email))
  WHERE status = 'pending';

-- Projects company FK & index
ALTER TABLE public.projects DROP CONSTRAINT IF EXISTS projects_company_id_fkey;
ALTER TABLE public.projects
  ADD CONSTRAINT projects_company_id_fkey
  FOREIGN KEY (company_id) REFERENCES public.companies(id) ON DELETE RESTRICT;

CREATE INDEX IF NOT EXISTS idx_projects_company_status
  ON public.projects (company_id, status);

-- Project Members composite FKs (cannot cross company boundaries)
ALTER TABLE public.project_members DROP CONSTRAINT IF EXISTS project_members_project_id_fkey;
ALTER TABLE public.project_members DROP CONSTRAINT IF EXISTS project_members_company_project_fkey;
ALTER TABLE public.project_members
  ADD CONSTRAINT project_members_company_project_fkey
  FOREIGN KEY (company_id, project_id)
  REFERENCES public.projects(company_id, id)
  ON DELETE CASCADE;

ALTER TABLE public.project_members DROP CONSTRAINT IF EXISTS project_members_user_id_fkey;
ALTER TABLE public.project_members DROP CONSTRAINT IF EXISTS project_members_company_user_fkey;
ALTER TABLE public.project_members
  ADD CONSTRAINT project_members_company_user_fkey
  FOREIGN KEY (company_id, user_id)
  REFERENCES public.company_memberships(company_id, user_id)
  ON DELETE CASCADE;

-- Tasks composite FK (cannot cross company boundaries)
ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_project_id_fkey;
ALTER TABLE public.tasks DROP CONSTRAINT IF EXISTS tasks_company_project_fkey;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_company_project_fkey
  FOREIGN KEY (company_id, project_id)
  REFERENCES public.projects(company_id, id)
  ON DELETE CASCADE;

CREATE INDEX IF NOT EXISTS idx_tasks_company_project
  ON public.tasks (company_id, project_id);

-- Time Entries composite FKs & retention-safe RESTRICT delete rules
ALTER TABLE public.time_entries DROP CONSTRAINT IF EXISTS time_entries_user_id_fkey;
ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_user_id_fkey
  FOREIGN KEY (user_id) REFERENCES public.profiles(id) ON DELETE RESTRICT;

ALTER TABLE public.time_entries DROP CONSTRAINT IF EXISTS time_entries_company_user_fkey;
ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_company_user_fkey
  FOREIGN KEY (company_id, user_id)
  REFERENCES public.company_memberships(company_id, user_id)
  ON DELETE RESTRICT;

ALTER TABLE public.time_entries DROP CONSTRAINT IF EXISTS time_entries_project_id_fkey;
ALTER TABLE public.time_entries DROP CONSTRAINT IF EXISTS time_entries_company_project_fkey;
ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_company_project_fkey
  FOREIGN KEY (company_id, project_id)
  REFERENCES public.projects(company_id, id)
  ON DELETE RESTRICT;

ALTER TABLE public.time_entries DROP CONSTRAINT IF EXISTS time_entries_task_id_fkey;
ALTER TABLE public.time_entries DROP CONSTRAINT IF EXISTS time_entries_company_project_task_fkey;
ALTER TABLE public.time_entries
  ADD CONSTRAINT time_entries_company_project_task_fkey
  FOREIGN KEY (company_id, project_id, task_id)
  REFERENCES public.tasks(company_id, project_id, id)
  ON DELETE RESTRICT;

-- Option A timer concurrency: strictly 1 active timer per user per company
DROP INDEX IF EXISTS public.idx_one_active_timer_per_user;
CREATE UNIQUE INDEX IF NOT EXISTS idx_one_active_timer_per_company_user
  ON public.time_entries (company_id, user_id)
  WHERE status IN ('running', 'paused') AND deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_time_entries_company_user_date
  ON public.time_entries (company_id, user_id, work_date DESC)
  WHERE deleted_at IS NULL;

CREATE INDEX IF NOT EXISTS idx_time_entries_company_project_date
  ON public.time_entries (company_id, project_id, work_date DESC)
  WHERE deleted_at IS NULL;

-- ----------------------------------------------------------------------------
-- 5. Security, Maintenance, Audit & Tenant Authorization Functions
-- ----------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.is_maintenance_mode()
RETURNS boolean
LANGUAGE sql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE((SELECT is_enabled FROM public.system_maintenance WHERE id = true), false);
$$;

CREATE OR REPLACE FUNCTION public.assert_not_in_maintenance()
RETURNS void
LANGUAGE plpgsql
VOLATILE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  -- Runtime note: verify staging SESSION_USER/CURRENT_USER across Auth, PostgREST,
  -- Edge Functions, and SQL Editor before relying on a SESSION_USER bypass allowlist.
  IF public.is_maintenance_mode()
     AND NOT (
       SESSION_USER IN ('postgres', 'supabase_admin')
       AND current_setting('app.maintenance_bypass', true) = 'on'
     ) THEN
    RAISE EXCEPTION 'Tymvex Workspace is currently in maintenance mode. Please try again shortly.'
      USING ERRCODE = '55000';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.enforce_maintenance_lock()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;
  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.protect_audit_logs()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  RAISE EXCEPTION 'audit_logs is append-only; UPDATE and DELETE are prohibited.';
END;
$$;

CREATE OR REPLACE FUNCTION public.write_audit_log(
  p_company_id uuid,
  p_actor_user_id uuid,
  p_actor_role text,
  p_action text,
  p_entity_table text,
  p_entity_id text,
  p_old_values jsonb DEFAULT NULL,
  p_new_values jsonb DEFAULT NULL,
  p_metadata jsonb DEFAULT '{}'::jsonb
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  INSERT INTO public.audit_logs (
    company_id,
    actor_user_id,
    actor_role,
    action,
    entity_table,
    entity_id,
    old_values,
    new_values,
    metadata
  )
  VALUES (
    p_company_id,
    p_actor_user_id,
    COALESCE(p_actor_role, ''),
    p_action,
    p_entity_table,
    COALESCE(p_entity_id, ''),
    p_old_values,
    p_new_values,
    COALESCE(p_metadata, '{}'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.is_company_member(p_company_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.company_memberships cm
    JOIN public.profiles p ON p.id = cm.user_id
    JOIN public.companies c ON c.id = cm.company_id
    WHERE cm.company_id = p_company_id
      AND cm.user_id = auth.uid()
      AND cm.status = 'active'
      AND p.status = 'active'
      AND c.status = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.has_company_role(p_company_id uuid, p_roles text[])
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.company_memberships cm
    JOIN public.profiles p ON p.id = cm.user_id
    JOIN public.companies c ON c.id = cm.company_id
    WHERE cm.company_id = p_company_id
      AND cm.user_id = auth.uid()
      AND cm.status = 'active'
      AND cm.role = ANY(p_roles)
      AND p.status = 'active'
      AND c.status = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.is_company_admin(p_company_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.has_company_role(p_company_id, ARRAY['owner', 'admin']);
$$;

CREATE OR REPLACE FUNCTION public.is_company_owner(p_company_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT public.has_company_role(p_company_id, ARRAY['owner']);
$$;

CREATE OR REPLACE FUNCTION public.can_view_user_in_company(p_company_id uuid, p_target_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT
    public.is_company_admin(p_company_id)
    OR (public.is_company_member(p_company_id) AND p_target_user_id = auth.uid())
    OR (
      public.has_company_role(p_company_id, ARRAY['manager', 'team_leader'])
      AND EXISTS (
        SELECT 1
        FROM public.employee_records er
        WHERE er.company_id = p_company_id
          AND er.user_id = p_target_user_id
          AND (
            er.manager_user_id = auth.uid()
            OR er.team_leader_user_id = auth.uid()
          )
      )
    );
$$;

CREATE OR REPLACE FUNCTION public.is_module_enabled(p_company_id uuid, p_module_key text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(
    (
      SELECT cm.is_enabled
      FROM public.company_modules cm
      WHERE cm.company_id = p_company_id
        AND cm.module_key = p_module_key
      LIMIT 1
    ),
    false
  );
$$;

CREATE OR REPLACE FUNCTION public.is_admin()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.company_memberships cm
    JOIN public.profiles p ON p.id = cm.user_id
    JOIN public.companies c ON c.id = cm.company_id
    WHERE cm.user_id = auth.uid()
      AND cm.role IN ('owner', 'admin')
      AND cm.status = 'active'
      AND p.status = 'active'
      AND c.status = 'active'
  );
$$;

CREATE OR REPLACE FUNCTION public.validate_company_settings()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF length(trim(COALESCE(NEW.name, ''))) < 2 THEN
    RAISE EXCEPTION 'Workspace name must be at least 2 characters.';
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = NEW.timezone) THEN
    RAISE EXCEPTION 'Unrecognized timezone: %', NEW.timezone;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.protect_invitation_immutable_fields()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.company_id IS DISTINCT FROM OLD.company_id
     OR NEW.email IS DISTINCT FROM OLD.email
     OR NEW.token IS DISTINCT FROM OLD.token
     OR NEW.invited_by IS DISTINCT FROM OLD.invited_by
     OR NEW.expires_at IS DISTINCT FROM OLD.expires_at
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Immutable invitation fields cannot be modified directly.';
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.prevent_non_admin_profile_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF auth.uid() IS NOT NULL THEN
    IF NEW.role IS DISTINCT FROM OLD.role
       OR NEW.status IS DISTINCT FROM OLD.status
       OR NEW.email IS DISTINCT FROM OLD.email
       OR NEW.id IS DISTINCT FROM OLD.id THEN
      RAISE EXCEPTION 'Global profile identity, role, status, and email cannot be modified directly.';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.handle_new_user()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_full_name text := '';
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  -- Public signup only provisions an unprivileged global profile.
  -- Company ownership requires explicit provisioning (bootstrap_initial_workspace
  -- or authenticated create_company_workspace), and joining a workspace requires
  -- email verification + explicit accept_company_invitation(token).
  v_full_name := COALESCE(
    NULLIF(trim(NEW.raw_user_meta_data->>'full_name'), ''),
    split_part(COALESCE(NEW.email, ''), '@', 1)
  );

  INSERT INTO public.profiles (id, email, full_name, role, status, department, job_title, timezone)
  VALUES (
    NEW.id,
    lower(COALESCE(NEW.email, '')),
    v_full_name,
    'employee',
    'active',
    '',
    '',
    'Asia/Kolkata'
  )
  ON CONFLICT (id) DO UPDATE
  SET email = EXCLUDED.email,
      full_name = CASE WHEN public.profiles.full_name = '' THEN EXCLUDED.full_name ELSE public.profiles.full_name END;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.validate_time_entry_consistency()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
DECLARE
  v_task_project_id uuid;
  v_task_company_id uuid;
  v_project_company_id uuid;
BEGIN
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

  IF NEW.started_at IS NOT NULL AND NEW.work_date IS NULL THEN
    NEW.work_date := (NEW.started_at AT TIME ZONE 'Asia/Kolkata')::date;
  END IF;

  RETURN NEW;
END;
$$;

-- Updated_at, audit protection, and maintenance lock triggers
DROP TRIGGER IF EXISTS trg_system_maintenance_updated_at ON public.system_maintenance;
CREATE TRIGGER trg_system_maintenance_updated_at
  BEFORE UPDATE ON public.system_maintenance
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_companies_updated_at ON public.companies;
CREATE TRIGGER trg_companies_updated_at
  BEFORE UPDATE ON public.companies
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_company_memberships_updated_at ON public.company_memberships;
CREATE TRIGGER trg_company_memberships_updated_at
  BEFORE UPDATE ON public.company_memberships
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_employee_records_updated_at ON public.employee_records;
CREATE TRIGGER trg_employee_records_updated_at
  BEFORE UPDATE ON public.employee_records
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_company_modules_updated_at ON public.company_modules;
CREATE TRIGGER trg_company_modules_updated_at
  BEFORE UPDATE ON public.company_modules
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_subscription_plans_updated_at ON public.subscription_plans;
CREATE TRIGGER trg_subscription_plans_updated_at
  BEFORE UPDATE ON public.subscription_plans
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_company_subscriptions_updated_at ON public.company_subscriptions;
CREATE TRIGGER trg_company_subscriptions_updated_at
  BEFORE UPDATE ON public.company_subscriptions
  FOR EACH ROW EXECUTE FUNCTION public.set_updated_at();

DROP TRIGGER IF EXISTS trg_audit_logs_append_only ON public.audit_logs;
CREATE TRIGGER trg_audit_logs_append_only
  BEFORE UPDATE OR DELETE ON public.audit_logs
  FOR EACH ROW EXECUTE FUNCTION public.protect_audit_logs();

-- Maintenance write-lock triggers across operational tables
DROP TRIGGER IF EXISTS trg_maintenance_profiles ON public.profiles;
CREATE TRIGGER trg_maintenance_profiles BEFORE INSERT OR UPDATE OR DELETE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_companies ON public.companies;
CREATE TRIGGER trg_maintenance_companies BEFORE INSERT OR UPDATE OR DELETE ON public.companies FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_company_memberships ON public.company_memberships;
CREATE TRIGGER trg_maintenance_company_memberships BEFORE INSERT OR UPDATE OR DELETE ON public.company_memberships FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_employee_records ON public.employee_records;
CREATE TRIGGER trg_maintenance_employee_records BEFORE INSERT OR UPDATE OR DELETE ON public.employee_records FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_company_modules ON public.company_modules;
CREATE TRIGGER trg_maintenance_company_modules BEFORE INSERT OR UPDATE OR DELETE ON public.company_modules FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_company_subscriptions ON public.company_subscriptions;
CREATE TRIGGER trg_maintenance_company_subscriptions BEFORE INSERT OR UPDATE OR DELETE ON public.company_subscriptions FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_payments ON public.payments;
CREATE TRIGGER trg_maintenance_payments BEFORE INSERT OR UPDATE OR DELETE ON public.payments FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_invitations ON public.invitations;
CREATE TRIGGER trg_maintenance_invitations BEFORE INSERT OR UPDATE OR DELETE ON public.invitations FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_projects ON public.projects;
CREATE TRIGGER trg_maintenance_projects BEFORE INSERT OR UPDATE OR DELETE ON public.projects FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_project_members ON public.project_members;
CREATE TRIGGER trg_maintenance_project_members BEFORE INSERT OR UPDATE OR DELETE ON public.project_members FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_tasks ON public.tasks;
CREATE TRIGGER trg_maintenance_tasks BEFORE INSERT OR UPDATE OR DELETE ON public.tasks FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_companies_validate_settings ON public.companies;
CREATE TRIGGER trg_companies_validate_settings
  BEFORE INSERT OR UPDATE ON public.companies
  FOR EACH ROW EXECUTE FUNCTION public.validate_company_settings();

DROP TRIGGER IF EXISTS trg_invitations_protect_immutable ON public.invitations;
CREATE TRIGGER trg_invitations_protect_immutable
  BEFORE UPDATE ON public.invitations
  FOR EACH ROW EXECUTE FUNCTION public.protect_invitation_immutable_fields();

DROP TRIGGER IF EXISTS trg_maintenance_billing_webhook_events ON public.billing_webhook_events;
CREATE TRIGGER trg_maintenance_billing_webhook_events
  BEFORE INSERT OR UPDATE OR DELETE ON public.billing_webhook_events
  FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

DROP TRIGGER IF EXISTS trg_maintenance_time_entries ON public.time_entries;
CREATE TRIGGER trg_maintenance_time_entries BEFORE INSERT OR UPDATE OR DELETE ON public.time_entries FOR EACH ROW EXECUTE FUNCTION public.enforce_maintenance_lock();

-- ----------------------------------------------------------------------------
-- 6. SECURITY DEFINER Business & Time-Entry RPCs
-- ----------------------------------------------------------------------------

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

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;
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

CREATE OR REPLACE FUNCTION public.get_company_directory(p_company_id uuid)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT COALESCE(
    jsonb_agg(
      jsonb_build_object(
        'id', pr.id,
        'email', CASE
          WHEN cm.user_id = auth.uid()
            OR public.is_company_admin(p_company_id)
            OR c.directory_show_email
          THEN pr.email
          ELSE NULL
        END,
        'full_name', pr.full_name,
        'workspace_role', cm.role,
        'role', CASE WHEN cm.role IN ('owner', 'admin') THEN 'admin' ELSE 'employee' END,
        'status', cm.status,
        'department', COALESCE(NULLIF(cm.department, ''), pr.department),
        'job_title', COALESCE(NULLIF(cm.job_title, ''), pr.job_title),
        'timezone', pr.timezone,
        'created_at', pr.created_at,
        'updated_at', pr.updated_at
      )
      ORDER BY cm.created_at ASC
    ),
    '[]'::jsonb
  )
  FROM public.company_memberships cm
  JOIN public.companies c ON c.id = cm.company_id
  JOIN public.profiles pr ON pr.id = cm.user_id
  WHERE cm.company_id = p_company_id
    AND public.is_company_member(p_company_id)
    AND (
      public.is_company_admin(p_company_id)
      OR cm.status = 'active'
    );
$$;

CREATE OR REPLACE FUNCTION public.update_my_profile(
  p_full_name text DEFAULT NULL,
  p_department text DEFAULT NULL,
  p_job_title text DEFAULT NULL,
  p_timezone text DEFAULT NULL,
  p_company_id uuid DEFAULT NULL
)
RETURNS public.profiles
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_profile public.profiles;
  v_clean_name text := CASE WHEN p_full_name IS NULL THEN NULL ELSE trim(p_full_name) END;
  v_clean_dept text := CASE WHEN p_department IS NULL THEN NULL ELSE trim(p_department) END;
  v_clean_title text := CASE WHEN p_job_title IS NULL THEN NULL ELSE trim(p_job_title) END;
  v_clean_tz text := CASE WHEN p_timezone IS NULL THEN NULL ELSE trim(p_timezone) END;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF v_clean_tz IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM pg_timezone_names WHERE name = v_clean_tz
  ) THEN
    RAISE EXCEPTION 'Unrecognized timezone: %', v_clean_tz;
  END IF;

  UPDATE public.profiles
  SET full_name = COALESCE(v_clean_name, full_name),
      department = COALESCE(v_clean_dept, department),
      job_title = COALESCE(v_clean_title, job_title),
      timezone = COALESCE(v_clean_tz, timezone)
  WHERE id = v_user_id AND status = 'active'
  RETURNING * INTO v_profile;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active user profile not found.';
  END IF;

  IF v_clean_dept IS NOT NULL OR v_clean_title IS NOT NULL THEN
    UPDATE public.company_memberships
    SET department = COALESCE(v_clean_dept, department),
        job_title = COALESCE(v_clean_title, job_title)
    WHERE user_id = v_user_id
      AND status = 'active'
      AND (p_company_id IS NULL OR company_id = p_company_id);
  END IF;

  RETURN v_profile;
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
  LEFT JOIN public.company_subscriptions cs
    ON cs.company_id = c.id
   AND cs.status IN ('trialing', 'active', 'past_due', 'comped')
  WHERE cm.user_id = auth.uid()
    AND cm.status = 'active'
    AND c.status = 'active';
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

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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

CREATE OR REPLACE FUNCTION public.accept_company_invitation(p_token text)
RETURNS public.company_memberships
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_user_id uuid := auth.uid();
  v_user_email text;
  v_auth_email text;
  v_email_confirmed timestamptz;
  v_invite public.invitations;
  v_company_status text;
  v_membership public.company_memberships;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Authentication required to accept invitation.';
  END IF;

  SELECT au.email_confirmed_at, lower(COALESCE(au.email, ''))
  INTO v_email_confirmed, v_auth_email
  FROM auth.users au
  WHERE au.id = v_user_id;

  IF v_email_confirmed IS NULL THEN
    RAISE EXCEPTION 'Email address must be verified before accepting an invitation.';
  END IF;

  SELECT lower(email) INTO v_user_email
  FROM public.profiles
  WHERE id = v_user_id AND status = 'active';

  IF v_user_email IS NULL OR v_user_email <> v_auth_email THEN
    RAISE EXCEPTION 'Active verified user profile required.';
  END IF;

  SELECT * INTO v_invite
  FROM public.invitations
  WHERE token = p_token
  FOR UPDATE;

  IF NOT FOUND OR v_invite.status <> 'pending' OR v_invite.expires_at <= now() THEN
    RAISE EXCEPTION 'Invitation is invalid or expired.';
  END IF;

  IF lower(v_invite.email) <> v_user_email THEN
    RAISE EXCEPTION 'Invitation email does not match the signed-in account.';
  END IF;

  SELECT status INTO v_company_status
  FROM public.companies
  WHERE id = v_invite.company_id;

  IF v_company_status IS DISTINCT FROM 'active' THEN
    RAISE EXCEPTION 'Target workspace is not active.';
  END IF;

  INSERT INTO public.company_memberships (
    company_id, user_id, role, status, department, job_title, joined_at
  )
  VALUES (
    v_invite.company_id,
    v_user_id,
    v_invite.role,
    'active',
    COALESCE(v_invite.department, ''),
    COALESCE(v_invite.job_title, ''),
    now()
  )
  ON CONFLICT (company_id, user_id) DO UPDATE
  SET role = EXCLUDED.role,
      status = 'active',
      department = COALESCE(NULLIF(EXCLUDED.department, ''), public.company_memberships.department),
      job_title = COALESCE(NULLIF(EXCLUDED.job_title, ''), public.company_memberships.job_title),
      joined_at = COALESCE(public.company_memberships.joined_at, now())
  RETURNING * INTO v_membership;

  UPDATE public.profiles
  SET full_name = CASE WHEN full_name = '' AND COALESCE(v_invite.full_name, '') <> '' THEN v_invite.full_name ELSE full_name END,
      department = CASE WHEN department = '' AND COALESCE(v_invite.department, '') <> '' THEN v_invite.department ELSE department END,
      job_title = CASE WHEN job_title = '' AND COALESCE(v_invite.job_title, '') <> '' THEN v_invite.job_title ELSE job_title END
  WHERE id = v_user_id;

  INSERT INTO public.employee_records (company_id, membership_id, user_id)
  VALUES (v_invite.company_id, v_membership.id, v_user_id)
  ON CONFLICT (company_id, user_id) DO NOTHING;

  UPDATE public.invitations
  SET status = 'accepted', updated_at = now()
  WHERE id = v_invite.id;

  PERFORM public.write_audit_log(
    v_invite.company_id,
    v_user_id,
    v_membership.role,
    'invitation.accepted',
    'company_memberships',
    v_membership.id::text,
    NULL,
    jsonb_build_object('invitation_id', v_invite.id, 'role', v_membership.role)
  );

  RETURN v_membership;
END;
$$;

CREATE OR REPLACE FUNCTION public.create_company_invitation(
  p_company_id uuid,
  p_email text,
  p_full_name text DEFAULT '',
  p_role text DEFAULT 'employee',
  p_department text DEFAULT '',
  p_job_title text DEFAULT ''
)
RETURNS public.invitations
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_clean_email text := lower(trim(COALESCE(p_email, '')));
  v_clean_role text := COALESCE(NULLIF(trim(p_role), ''), 'employee');
  v_invitation public.invitations;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_actor_id IS NULL OR NOT public.is_company_admin(p_company_id) THEN
    RAISE EXCEPTION 'Only active company owners or admins can create invitations.';
  END IF;

  IF v_clean_email = '' OR position('@' IN v_clean_email) = 0 THEN
    RAISE EXCEPTION 'A valid email address is required.';
  END IF;

  IF v_clean_role NOT IN ('admin', 'manager', 'team_leader', 'employee') THEN
    RAISE EXCEPTION 'Invalid invitation role.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = p_company_id AND user_id = v_actor_id AND status = 'active';

  UPDATE public.invitations
  SET status = 'revoked', updated_at = now()
  WHERE company_id = p_company_id
    AND lower(email) = v_clean_email
    AND status = 'pending';

  INSERT INTO public.invitations (
    company_id,
    email,
    full_name,
    role,
    department,
    job_title,
    invited_by,
    status
  )
  VALUES (
    p_company_id,
    v_clean_email,
    COALESCE(trim(p_full_name), ''),
    v_clean_role,
    COALESCE(trim(p_department), ''),
    COALESCE(trim(p_job_title), ''),
    v_actor_id,
    'pending'
  )
  RETURNING * INTO v_invitation;

  PERFORM public.write_audit_log(
    p_company_id,
    v_actor_id,
    v_actor_role,
    'invitation.created',
    'invitations',
    v_invitation.id::text,
    NULL,
    jsonb_build_object('email', v_clean_email, 'role', v_clean_role)
  );

  RETURN v_invitation;
END;
$$;

CREATE OR REPLACE FUNCTION public.revoke_company_invitation(p_invitation_id uuid)
RETURNS public.invitations
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_inv public.invitations;
  v_updated public.invitations;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT * INTO v_inv
  FROM public.invitations
  WHERE id = p_invitation_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Invitation not found.';
  END IF;

  IF NOT public.is_company_admin(v_inv.company_id) THEN
    RAISE EXCEPTION 'Only company owners or admins can revoke invitations.';
  END IF;

  IF v_inv.status <> 'pending' THEN
    RAISE EXCEPTION 'Only pending invitations can be revoked.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_inv.company_id AND user_id = v_actor_id AND status = 'active';

  UPDATE public.invitations
  SET status = 'revoked', updated_at = now()
  WHERE id = v_inv.id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_inv.company_id,
    v_actor_id,
    v_actor_role,
    'invitation.revoked',
    'invitations',
    v_inv.id::text,
    jsonb_build_object('status', v_inv.status),
    jsonb_build_object('status', v_updated.status)
  );

  RETURN v_updated;
END;
$$;

CREATE OR REPLACE FUNCTION public.update_company_membership(
  p_company_id uuid,
  p_target_user_id uuid,
  p_role text DEFAULT NULL,
  p_status text DEFAULT NULL,
  p_department text DEFAULT NULL,
  p_job_title text DEFAULT NULL
)
RETURNS public.company_memberships
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_actor_id uuid := auth.uid();
  v_actor_role text;
  v_target public.company_memberships;
  v_updated public.company_memberships;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_actor_id IS NULL OR NOT public.is_company_admin(p_company_id) THEN
    RAISE EXCEPTION 'Only company owners or admins can update memberships.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = p_company_id AND user_id = v_actor_id AND status = 'active';

  SELECT * INTO v_target
  FROM public.company_memberships
  WHERE company_id = p_company_id AND user_id = p_target_user_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Company membership not found.';
  END IF;

  IF v_target.role = 'owner' THEN
    IF p_role IS NOT NULL AND p_role <> 'owner' THEN
      RAISE EXCEPTION 'Owner role cannot be downgraded via standard membership update.';
    END IF;
    IF p_status IS NOT NULL AND p_status <> 'active' THEN
      RAISE EXCEPTION 'Owner account cannot be deactivated.';
    END IF;
  END IF;

  IF p_role IS NOT NULL AND p_role IS DISTINCT FROM v_target.role THEN
    IF p_role = 'owner' THEN
      RAISE EXCEPTION 'Owner assignment requires dedicated ownership transfer.';
    END IF;
    IF p_role NOT IN ('admin', 'manager', 'team_leader', 'employee') THEN
      RAISE EXCEPTION 'Invalid membership role.';
    END IF;
    IF v_actor_role <> 'owner' AND v_target.role = 'admin' AND p_target_user_id <> v_actor_id THEN
      RAISE EXCEPTION 'Only the company Owner can demote another Admin.';
    END IF;
  END IF;

  IF p_status IS NOT NULL AND p_status NOT IN ('active', 'inactive', 'pending') THEN
    RAISE EXCEPTION 'Invalid membership status.';
  END IF;

  UPDATE public.company_memberships
  SET role = COALESCE(p_role, role),
      status = COALESCE(p_status, status),
      department = COALESCE(p_department, department),
      job_title = COALESCE(p_job_title, job_title)
  WHERE id = v_target.id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    p_company_id,
    v_actor_id,
    v_actor_role,
    'membership.updated',
    'company_memberships',
    v_target.id::text,
    jsonb_build_object('role', v_target.role, 'status', v_target.status, 'department', v_target.department, 'job_title', v_target.job_title),
    jsonb_build_object('role', v_updated.role, 'status', v_updated.status, 'department', v_updated.department, 'job_title', v_updated.job_title)
  );

  RETURN v_updated;
END;
$$;

-- Drop old 3-arg start_timer so 4-arg (with DEFAULT NULL p_company_id) has no overload ambiguity
DROP FUNCTION IF EXISTS public.start_timer(uuid, uuid, text);

CREATE OR REPLACE FUNCTION public.start_timer(
  p_project_id uuid,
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
  v_now timestamptz := now();
  v_tz text := 'Asia/Kolkata';
  v_work_date date;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_user_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT p.company_id, c.timezone
  INTO v_company_id, v_tz
  FROM public.projects p
  JOIN public.companies c ON c.id = p.company_id
  WHERE p.id = p_project_id AND p.status = 'active';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active project not found.';
  END IF;

  IF p_company_id IS NOT NULL AND p_company_id IS DISTINCT FROM v_company_id THEN
    RAISE EXCEPTION 'Project does not belong to the active workspace.';
  END IF;

  IF NOT public.is_company_member(v_company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  IF NOT public.is_module_enabled(v_company_id, 'core_time') THEN
    RAISE EXCEPTION 'Core Time Tracking module is disabled for this workspace.';
  END IF;

  IF NOT public.is_company_admin(v_company_id) AND NOT EXISTS (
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
    duration_seconds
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
    0
  )
  RETURNING * INTO v_entry;

  RETURN v_entry;
END;
$$;

CREATE OR REPLACE FUNCTION public.pause_timer(p_entry_id uuid)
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
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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
    RAISE EXCEPTION 'Locked or approved time entries cannot be paused.';
  END IF;

  IF v_entry.user_id <> v_user_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Not authorized to pause this timer.';
  END IF;

  IF v_entry.status <> 'running' THEN
    RAISE EXCEPTION 'Only a running timer can be paused.';
  END IF;

  v_delta := GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(v_entry.last_resumed_at, v_now))))::integer);
  v_total := v_entry.accumulated_seconds + v_delta;

  UPDATE public.time_entries
  SET accumulated_seconds = v_total,
      duration_seconds = v_total,
      last_resumed_at = NULL,
      status = 'paused'
  WHERE id = p_entry_id
  RETURNING * INTO v_entry;

  RETURN v_entry;
END;
$$;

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

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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

CREATE OR REPLACE FUNCTION public.stop_timer(
  p_entry_id uuid,
  p_description text DEFAULT NULL,
  p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL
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
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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

  IF p_project_id IS NOT NULL THEN
    IF NOT EXISTS (
      SELECT 1 FROM public.projects
      WHERE id = p_project_id
        AND company_id = v_entry.company_id
        AND (status = 'active' OR id = v_entry.project_id)
    ) THEN
      RAISE EXCEPTION 'Target active project not found in this workspace.';
    END IF;

    IF NOT public.is_company_admin(v_entry.company_id) AND NOT EXISTS (
      SELECT 1 FROM public.project_members
      WHERE company_id = v_entry.company_id AND project_id = p_project_id AND user_id = v_entry.user_id
    ) THEN
      RAISE EXCEPTION 'You are not assigned to this project.';
    END IF;
  END IF;

  IF v_entry.status = 'running' THEN
    v_delta := GREATEST(0, floor(extract(epoch FROM (v_now - COALESCE(v_entry.last_resumed_at, v_now))))::integer);
  END IF;

  v_total := GREATEST(1, v_entry.accumulated_seconds + v_delta);
  v_next_project_id := COALESCE(p_project_id, v_entry.project_id);
  v_next_task_id := CASE WHEN p_project_id IS NOT NULL AND p_project_id <> v_entry.project_id AND p_task_id IS NULL THEN NULL ELSE COALESCE(p_task_id, v_entry.task_id) END;

  UPDATE public.time_entries
  SET project_id = v_next_project_id,
      task_id = v_next_task_id,
      description = COALESCE(p_description, v_entry.description),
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
  v_tz text := 'Asia/Kolkata';
  v_actor_role text;
  v_duration integer;
  v_work_date date;
  v_entry public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  SELECT p.company_id, c.timezone
  INTO v_company_id, v_tz
  FROM public.projects p
  JOIN public.companies c ON c.id = p.company_id
  WHERE p.id = p_project_id AND p.status = 'active';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Active project not found.';
  END IF;

  IF p_company_id IS NOT NULL AND p_company_id IS DISTINCT FROM v_company_id THEN
    RAISE EXCEPTION 'Project does not belong to the active workspace.';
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
    WHERE cm.company_id = v_company_id AND cm.user_id = v_target_user_id AND cm.status = 'active' AND pr.status = 'active'
  ) THEN
    RAISE EXCEPTION 'Target user is not an active member of this workspace.';
  END IF;

  IF NOT public.is_company_admin(v_company_id) AND NOT EXISTS (
    SELECT 1 FROM public.project_members
    WHERE company_id = v_company_id AND project_id = p_project_id AND user_id = v_target_user_id
  ) THEN
    RAISE EXCEPTION 'Target user is not assigned to this project.';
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
    duration_seconds
  )
  VALUES (
    v_company_id,
    v_target_user_id,
    p_project_id,
    p_task_id,
    COALESCE(trim(p_description), ''),
    'completed',
    'manual',
    'unlocked',
    v_work_date,
    p_started_at,
    NULL,
    p_ended_at,
    v_duration,
    v_duration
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
    jsonb_build_object('user_id', v_target_user_id, 'project_id', p_project_id, 'duration_seconds', v_duration, 'work_date', v_work_date)
  );

  RETURN v_entry;
END;
$$;

CREATE OR REPLACE FUNCTION public.update_time_entry(
  p_entry_id uuid,
  p_project_id uuid DEFAULT NULL,
  p_task_id uuid DEFAULT NULL,
  p_set_task_null boolean DEFAULT false,
  p_description text DEFAULT NULL,
  p_started_at timestamptz DEFAULT NULL,
  p_ended_at timestamptz DEFAULT NULL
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
  v_next_started timestamptz;
  v_next_ended timestamptz;
  v_duration integer;
  v_work_date date;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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

  v_next_project_id := COALESCE(p_project_id, v_entry.project_id);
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
    WHERE company_id = v_entry.company_id AND project_id = v_next_project_id AND user_id = v_entry.user_id
  ) THEN
    RAISE EXCEPTION 'User is not assigned to the selected project.';
  END IF;

  v_next_task_id := CASE
    WHEN p_set_task_null THEN NULL
    WHEN p_task_id IS NOT NULL THEN p_task_id
    WHEN p_project_id IS NOT NULL AND p_project_id <> v_entry.project_id THEN NULL
    ELSE v_entry.task_id
  END;

  -- Protect server-calculated timestamps and durations on timer-generated entries
  IF v_entry.entry_type = 'timer' THEN
    IF (p_started_at IS NOT NULL AND p_started_at IS DISTINCT FROM v_entry.started_at)
       OR (p_ended_at IS NOT NULL AND p_ended_at IS DISTINCT FROM v_entry.ended_at) THEN
      RAISE EXCEPTION 'Timestamps and duration of timer-generated entries cannot be modified.';
    END IF;

    UPDATE public.time_entries
    SET project_id = v_next_project_id,
        task_id = v_next_task_id,
        description = COALESCE(trim(p_description), description)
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
        description = COALESCE(trim(p_description), description),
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
    jsonb_build_object('project_id', v_entry.project_id, 'task_id', v_entry.task_id, 'duration_seconds', v_entry.duration_seconds, 'started_at', v_entry.started_at, 'ended_at', v_entry.ended_at),
    jsonb_build_object('project_id', v_updated.project_id, 'task_id', v_updated.task_id, 'duration_seconds', v_updated.duration_seconds, 'started_at', v_updated.started_at, 'ended_at', v_updated.ended_at)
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
  v_entry public.time_entries;
  v_deleted public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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

  -- Owner and Admin can soft-delete any unlocked entry in their company;
  -- other members can soft-delete only their own unlocked entries.
  IF v_entry.user_id <> v_actor_id AND NOT public.is_company_admin(v_entry.company_id) THEN
    RAISE EXCEPTION 'Only company owners and admins can delete another team member''s time entry.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  UPDATE public.time_entries
  SET deleted_at = now(),
      deleted_by = v_actor_id,
      delete_reason = COALESCE(trim(p_reason), ''),
      status = CASE WHEN status IN ('running', 'paused') THEN 'completed' ELSE status END,
      last_resumed_at = NULL
  WHERE id = v_entry.id
  RETURNING * INTO v_deleted;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.soft_deleted',
    'time_entries',
    v_entry.id::text,
    jsonb_build_object('user_id', v_entry.user_id, 'duration_seconds', v_entry.duration_seconds, 'status', v_entry.status),
    jsonb_build_object('deleted_at', v_deleted.deleted_at, 'delete_reason', v_deleted.delete_reason)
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
  v_entry public.time_entries;
  v_restored public.time_entries;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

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

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  UPDATE public.time_entries
  SET deleted_at = NULL,
      deleted_by = NULL,
      delete_reason = ''
  WHERE id = v_entry.id
  RETURNING * INTO v_restored;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.restored',
    'time_entries',
    v_entry.id::text,
    jsonb_build_object('deleted_at', v_entry.deleted_at, 'deleted_by', v_entry.deleted_by),
    jsonb_build_object('restored_by', v_actor_id)
  );

  RETURN v_restored;
END;
$$;

CREATE OR REPLACE FUNCTION public.set_time_entry_lock_status(
  p_entry_id uuid,
  p_lock_status text,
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
  v_entry public.time_entries;
  v_updated public.time_entries;
  v_is_assigned_report boolean := false;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  IF v_actor_id IS NULL THEN
    RAISE EXCEPTION 'Active authenticated account required.';
  END IF;

  IF p_lock_status NOT IN ('unlocked', 'locked', 'approved') THEN
    RAISE EXCEPTION 'Invalid lock status: %', p_lock_status;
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

  IF v_entry.status <> 'completed' THEN
    RAISE EXCEPTION 'Only completed time entries can be approved, locked, or unlocked.';
  END IF;

  SELECT role INTO v_actor_role
  FROM public.company_memberships
  WHERE company_id = v_entry.company_id AND user_id = v_actor_id AND status = 'active';

  IF p_lock_status = 'unlocked' THEN
    IF v_actor_role NOT IN ('owner', 'admin') THEN
      RAISE EXCEPTION 'Only company owners or admins can unlock time entries.';
    END IF;
  ELSE
    IF v_entry.user_id = v_actor_id THEN
      RAISE EXCEPTION 'Users cannot lock or approve their own time entries.';
    END IF;

    IF v_actor_role IN ('owner', 'admin') THEN
      NULL;
    ELSIF v_actor_role IN ('manager', 'team_leader') THEN
      SELECT EXISTS (
        SELECT 1
        FROM public.employee_records er
        WHERE er.company_id = v_entry.company_id
          AND er.user_id = v_entry.user_id
          AND (
            er.manager_user_id = v_actor_id
            OR er.team_leader_user_id = v_actor_id
          )
      ) INTO v_is_assigned_report;

      IF NOT v_is_assigned_report THEN
        RAISE EXCEPTION 'Managers and team leaders can only approve or lock entries for assigned direct reports.';
      END IF;

      IF v_entry.lock_status = 'locked' AND p_lock_status = 'approved' THEN
        RAISE EXCEPTION 'Only company owners or admins can alter already locked entries.';
      END IF;
    ELSE
      RAISE EXCEPTION 'Only team leaders, managers, admins, or owners can approve or lock time entries.';
    END IF;
  END IF;

  UPDATE public.time_entries
  SET lock_status = p_lock_status,
      locked_by = CASE WHEN p_lock_status = 'unlocked' THEN NULL ELSE v_actor_id END,
      locked_at = CASE WHEN p_lock_status = 'unlocked' THEN NULL ELSE now() END
  WHERE id = v_entry.id
  RETURNING * INTO v_updated;

  PERFORM public.write_audit_log(
    v_entry.company_id,
    v_actor_id,
    v_actor_role,
    'time_entry.lock_status_' || p_lock_status,
    'time_entries',
    v_entry.id::text,
    jsonb_build_object('lock_status', v_entry.lock_status, 'locked_by', v_entry.locked_by),
    jsonb_build_object('lock_status', v_updated.lock_status, 'locked_by', v_updated.locked_by, 'reason', COALESCE(trim(p_reason), ''))
  );

  RETURN v_updated;
END;
$$;

-- Drop old 0-arg get_team_dashboard_summary so 1-arg DEFAULT NULL has no overload ambiguity
DROP FUNCTION IF EXISTS public.get_team_dashboard_summary();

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
  v_tz text := 'Asia/Kolkata';
  v_today_ist date;
  v_week_start date;
  v_month_start date;
  v_active_members integer := 0;
  v_running_timers integer := 0;
  v_team_today_seconds bigint := 0;
  v_team_week_seconds bigint := 0;
  v_team_month_seconds bigint := 0;
  v_team_total_seconds bigint := 0;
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

  v_today_ist := (now() AT TIME ZONE v_tz)::date;
  v_week_start := date_trunc('week', (now() AT TIME ZONE v_tz))::date;
  v_month_start := date_trunc('month', (now() AT TIME ZONE v_tz))::date;

  SELECT count(*) INTO v_active_members
  FROM public.company_memberships
  WHERE company_id = v_company_id
    AND status = 'active'
    AND public.can_view_user_in_company(v_company_id, user_id);

  SELECT count(*) INTO v_running_timers
  FROM public.time_entries te
  WHERE te.company_id = v_company_id
    AND te.status = 'running'
    AND te.deleted_at IS NULL
    AND public.can_view_user_in_company(v_company_id, te.user_id);

  SELECT
    COALESCE(SUM(CASE WHEN work_date = v_today_ist THEN effective_seconds ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN work_date >= v_week_start AND work_date <= v_today_ist THEN effective_seconds ELSE 0 END), 0),
    COALESCE(SUM(CASE WHEN work_date >= v_month_start AND work_date <= v_today_ist THEN effective_seconds ELSE 0 END), 0),
    COALESCE(SUM(effective_seconds), 0)
  INTO
    v_team_today_seconds,
    v_team_week_seconds,
    v_team_month_seconds,
    v_team_total_seconds
  FROM (
    SELECT
      te.work_date,
      CASE
        WHEN te.status = 'running' THEN te.accumulated_seconds + GREATEST(0, floor(extract(epoch FROM (now() - COALESCE(te.last_resumed_at, now()))))::bigint)
        WHEN te.status = 'paused' THEN te.accumulated_seconds::bigint
        ELSE te.duration_seconds::bigint
      END AS effective_seconds
    FROM public.time_entries te
    WHERE te.company_id = v_company_id
      AND te.deleted_at IS NULL
      AND public.can_view_user_in_company(v_company_id, te.user_id)
  ) t;

  RETURN jsonb_build_object(
    'company_id', v_company_id,
    'today_ist', v_today_ist,
    'active_members_count', v_active_members,
    'running_timers_count', v_running_timers,
    'team_today_seconds', v_team_today_seconds,
    'team_week_seconds', v_team_week_seconds,
    'team_month_seconds', v_team_month_seconds,
    'team_total_seconds', v_team_total_seconds
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_company_subscription_summary(p_company_id uuid)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_sub record;
BEGIN
  IF auth.uid() IS NULL OR NOT public.is_company_member(p_company_id) THEN
    RAISE EXCEPTION 'Active company membership required.';
  END IF;

  SELECT
    cs.plan_key,
    sp.name AS plan_name,
    cs.status,
    cs.seat_limit,
    cs.current_period_start,
    cs.current_period_end,
    cs.provider,
    cs.provider_customer_id,
    cs.provider_subscription_id,
    cs.plan_price_id
  INTO v_sub
  FROM public.company_subscriptions cs
  JOIN public.subscription_plans sp ON sp.plan_key = cs.plan_key
  WHERE cs.company_id = p_company_id
    AND cs.status IN ('trialing', 'active', 'past_due', 'comped')
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('plan_key', 'free', 'plan_name', 'Free', 'status', 'active');
  END IF;

  IF public.is_company_owner(p_company_id) THEN
    RETURN jsonb_build_object(
      'plan_key', v_sub.plan_key,
      'plan_name', v_sub.plan_name,
      'status', v_sub.status,
      'seat_limit', v_sub.seat_limit,
      'current_period_start', v_sub.current_period_start,
      'current_period_end', v_sub.current_period_end,
      'provider', v_sub.provider,
      'provider_customer_id', v_sub.provider_customer_id,
      'provider_subscription_id', v_sub.provider_subscription_id,
      'plan_price_id', v_sub.plan_price_id
    );
  END IF;

  -- Non-owners receive non-sensitive plan entitlement state only
  RETURN jsonb_build_object(
    'plan_key', v_sub.plan_key,
    'plan_name', v_sub.plan_name,
    'status', v_sub.status,
    'seat_limit', v_sub.seat_limit
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.get_invitation_by_token(p_token text)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_inv public.invitations%ROWTYPE;
  v_company_name text := '';
  v_company_slug text := '';
  v_is_valid boolean := false;
BEGIN
  SELECT * INTO v_inv
  FROM public.invitations
  WHERE token = p_token
  LIMIT 1;

  IF NOT FOUND THEN
    RETURN NULL;
  END IF;

  v_is_valid := (v_inv.status = 'pending' AND v_inv.expires_at > now());

  IF NOT v_is_valid THEN
    RETURN jsonb_build_object(
      'company_id', v_inv.company_id,
      'company_name', NULL,
      'company_slug', NULL,
      'email', NULL,
      'full_name', NULL,
      'role', NULL,
      'department', NULL,
      'job_title', NULL,
      'status', v_inv.status,
      'expires_at', v_inv.expires_at,
      'is_valid', false
    );
  END IF;

  SELECT name, slug INTO v_company_name, v_company_slug
  FROM public.companies
  WHERE id = v_inv.company_id;

  RETURN jsonb_build_object(
    'company_id', v_inv.company_id,
    'company_name', COALESCE(v_company_name, ''),
    'company_slug', COALESCE(v_company_slug, ''),
    'email', v_inv.email,
    'full_name', v_inv.full_name,
    'role', v_inv.role,
    'department', v_inv.department,
    'job_title', v_inv.job_title,
    'status', v_inv.status,
    'expires_at', v_inv.expires_at,
    'is_valid', true
  );
END;
$$;

CREATE OR REPLACE FUNCTION public.process_billing_webhook(
  p_provider text,
  p_event_id text,
  p_event_type text,
  p_company_id uuid,
  p_payload jsonb,
  p_plan_key text DEFAULT NULL,
  p_status text DEFAULT NULL,
  p_provider_customer_id text DEFAULT NULL,
  p_provider_subscription_id text DEFAULT NULL,
  p_plan_price_id text DEFAULT NULL
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
  v_webhook_id uuid;
  v_current_sub public.company_subscriptions;
  v_new_sub_id uuid;
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF p_provider NOT IN ('stripe', 'razorpay') THEN
    RAISE EXCEPTION 'Unsupported billing provider: %', p_provider;
  END IF;

  IF trim(COALESCE(p_event_id, '')) = '' OR trim(COALESCE(p_event_type, '')) = '' THEN
    RAISE EXCEPTION 'Webhook event_id and event_type are required.';
  END IF;

  IF p_payload IS NULL THEN
    RAISE EXCEPTION 'Webhook payload is required.';
  END IF;

  IF p_company_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.companies WHERE id = p_company_id
  ) THEN
    RAISE EXCEPTION 'Target billing company not found.';
  END IF;

  INSERT INTO public.billing_webhook_events (provider, event_id, event_type, company_id, payload, processing_status)
  VALUES (p_provider, p_event_id, p_event_type, p_company_id, p_payload, 'received')
  ON CONFLICT (provider, event_id) DO NOTHING
  RETURNING id INTO v_webhook_id;

  IF v_webhook_id IS NULL THEN
    SELECT id INTO v_webhook_id
    FROM public.billing_webhook_events
    WHERE provider = p_provider AND event_id = p_event_id;
    RETURN v_webhook_id;
  END IF;

  IF p_company_id IS NOT NULL AND p_plan_key IS NOT NULL AND p_status IS NOT NULL THEN
    SELECT * INTO v_current_sub
    FROM public.company_subscriptions
    WHERE company_id = p_company_id
      AND status IN ('trialing', 'active', 'past_due', 'comped')
    FOR UPDATE;

    IF FOUND THEN
      UPDATE public.company_subscriptions
      SET status = 'expired', canceled_at = now()
      WHERE id = v_current_sub.id;
    END IF;

    INSERT INTO public.company_subscriptions (
      company_id,
      plan_key,
      status,
      provider,
      provider_customer_id,
      provider_subscription_id,
      plan_price_id,
      change_reason,
      predecessor_subscription_id
    )
    VALUES (
      p_company_id,
      p_plan_key,
      p_status,
      p_provider,
      p_provider_customer_id,
      p_provider_subscription_id,
      p_plan_price_id,
      p_event_type,
      v_current_sub.id
    )
    RETURNING id INTO v_new_sub_id;

    PERFORM public.write_audit_log(
      p_company_id,
      NULL,
      'billing_webhook',
      'subscription.webhook_' || p_event_type,
      'company_subscriptions',
      v_new_sub_id::text,
      CASE WHEN v_current_sub.id IS NOT NULL THEN jsonb_build_object('plan_key', v_current_sub.plan_key, 'status', v_current_sub.status) ELSE NULL END,
      jsonb_build_object('plan_key', p_plan_key, 'status', p_status, 'provider', p_provider),
      jsonb_build_object('webhook_event_id', v_webhook_id, 'provider_event_id', p_event_id)
    );
  END IF;

  UPDATE public.billing_webhook_events
  SET processing_status = 'processed', processed_at = now()
  WHERE id = v_webhook_id;

  RETURN v_webhook_id;
END;
$$;

-- ----------------------------------------------------------------------------
-- 7. Company-Aware RLS Policies Across All Tables
-- ----------------------------------------------------------------------------

ALTER TABLE public.system_maintenance ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.companies ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.company_memberships ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.employee_records ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.modules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.company_modules ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.subscription_plans ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.company_subscriptions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.payments ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.billing_webhook_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.audit_logs ENABLE ROW LEVEL SECURITY;

-- Remove old single-tenant policies
DROP POLICY IF EXISTS "profiles_select_self_or_admin" ON public.profiles;
DROP POLICY IF EXISTS "profiles_update_self_or_admin" ON public.profiles;
DROP POLICY IF EXISTS "invitations_admin_all" ON public.invitations;
DROP POLICY IF EXISTS "projects_select_assigned_or_admin" ON public.projects;
DROP POLICY IF EXISTS "projects_admin_insert" ON public.projects;
DROP POLICY IF EXISTS "projects_admin_update" ON public.projects;
DROP POLICY IF EXISTS "projects_admin_delete" ON public.projects;
DROP POLICY IF EXISTS "project_members_select_own_or_admin" ON public.project_members;
DROP POLICY IF EXISTS "project_members_admin_insert" ON public.project_members;
DROP POLICY IF EXISTS "project_members_admin_update" ON public.project_members;
DROP POLICY IF EXISTS "project_members_admin_delete" ON public.project_members;
DROP POLICY IF EXISTS "tasks_select_assigned_or_admin" ON public.tasks;
DROP POLICY IF EXISTS "tasks_admin_insert" ON public.tasks;
DROP POLICY IF EXISTS "tasks_admin_update" ON public.tasks;
DROP POLICY IF EXISTS "tasks_admin_delete" ON public.tasks;
DROP POLICY IF EXISTS "time_entries_select_own_or_admin" ON public.time_entries;
DROP POLICY IF EXISTS "time_entries_insert_own_or_admin" ON public.time_entries;
DROP POLICY IF EXISTS "time_entries_update_own_or_admin" ON public.time_entries;
DROP POLICY IF EXISTS "time_entries_delete_own_or_admin" ON public.time_entries;

-- Profiles: self or Company Owner/Admin only (blocks employee email/global-role enumeration)
DROP POLICY IF EXISTS "profiles_select_self_or_comember" ON public.profiles;
DROP POLICY IF EXISTS "profiles_select_self_or_company_admin" ON public.profiles;
CREATE POLICY "profiles_select_self_or_company_admin"
  ON public.profiles FOR SELECT TO authenticated
  USING (
    auth.uid() = id
    OR EXISTS (
      SELECT 1
      FROM public.company_memberships target_cm
      WHERE target_cm.user_id = profiles.id
        AND public.is_company_admin(target_cm.company_id)
    )
  );

DROP POLICY IF EXISTS "profiles_update_self" ON public.profiles;
CREATE POLICY "profiles_update_self"
  ON public.profiles FOR UPDATE TO authenticated
  USING (auth.uid() = id)
  WITH CHECK (auth.uid() = id);

-- Companies & Memberships
DROP POLICY IF EXISTS "companies_select_member" ON public.companies;
CREATE POLICY "companies_select_member"
  ON public.companies FOR SELECT TO authenticated
  USING (public.is_company_member(id));

DROP POLICY IF EXISTS "companies_update_owner" ON public.companies;
CREATE POLICY "companies_update_owner"
  ON public.companies FOR UPDATE TO authenticated
  USING (public.is_company_owner(id))
  WITH CHECK (public.is_company_owner(id));

DROP POLICY IF EXISTS "company_memberships_select_member" ON public.company_memberships;
CREATE POLICY "company_memberships_select_member"
  ON public.company_memberships FOR SELECT TO authenticated
  USING (user_id = auth.uid() OR public.is_company_member(company_id));

-- Employee records
DROP POLICY IF EXISTS "employee_records_select_scoped" ON public.employee_records;
CREATE POLICY "employee_records_select_scoped"
  ON public.employee_records FOR SELECT TO authenticated
  USING (public.can_view_user_in_company(company_id, user_id));

DROP POLICY IF EXISTS "employee_records_admin_write" ON public.employee_records;
CREATE POLICY "employee_records_admin_write"
  ON public.employee_records FOR ALL TO authenticated
  USING (public.is_company_admin(company_id))
  WITH CHECK (public.is_company_admin(company_id));

-- Modules & Plans
DROP POLICY IF EXISTS "modules_select_authenticated" ON public.modules;
CREATE POLICY "modules_select_authenticated"
  ON public.modules FOR SELECT TO authenticated
  USING (true);

DROP POLICY IF EXISTS "company_modules_select_member" ON public.company_modules;
CREATE POLICY "company_modules_select_member"
  ON public.company_modules FOR SELECT TO authenticated
  USING (public.is_company_member(company_id));

DROP POLICY IF EXISTS "subscription_plans_select_authenticated" ON public.subscription_plans;
CREATE POLICY "subscription_plans_select_authenticated"
  ON public.subscription_plans FOR SELECT TO authenticated
  USING (is_active = true);

-- Subscriptions & Payments (Owner only)
DROP POLICY IF EXISTS "company_subscriptions_select_owner_only" ON public.company_subscriptions;
CREATE POLICY "company_subscriptions_select_owner_only"
  ON public.company_subscriptions FOR SELECT TO authenticated
  USING (public.is_company_owner(company_id));

DROP POLICY IF EXISTS "payments_select_owner_only" ON public.payments;
CREATE POLICY "payments_select_owner_only"
  ON public.payments FOR SELECT TO authenticated
  USING (public.is_company_owner(company_id));

-- Audit logs (Owner/Admin read only)
DROP POLICY IF EXISTS "audit_logs_select_company_admin" ON public.audit_logs;
CREATE POLICY "audit_logs_select_company_admin"
  ON public.audit_logs FOR SELECT TO authenticated
  USING (company_id IS NOT NULL AND public.is_company_admin(company_id));

-- Invitations (SELECT only for Owner/Admin; mutations routed through RPCs/Edge Function)
DROP POLICY IF EXISTS "invitations_company_admin_select" ON public.invitations;
DROP POLICY IF EXISTS "invitations_company_admin_insert" ON public.invitations;
DROP POLICY IF EXISTS "invitations_company_admin_update" ON public.invitations;
CREATE POLICY "invitations_company_admin_select"
  ON public.invitations FOR SELECT TO authenticated
  USING (public.is_company_admin(company_id));

-- Projects (Company-scoped)
DROP POLICY IF EXISTS "projects_select_company_assigned_or_admin" ON public.projects;
CREATE POLICY "projects_select_company_assigned_or_admin"
  ON public.projects FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR (
      public.is_company_member(company_id)
      AND EXISTS (
        SELECT 1 FROM public.project_members pm
        WHERE pm.company_id = projects.company_id
          AND pm.project_id = projects.id
          AND pm.user_id = auth.uid()
      )
    )
  );

DROP POLICY IF EXISTS "projects_company_admin_insert" ON public.projects;
CREATE POLICY "projects_company_admin_insert"
  ON public.projects FOR INSERT TO authenticated
  WITH CHECK (public.is_company_admin(company_id));

DROP POLICY IF EXISTS "projects_company_admin_update" ON public.projects;
CREATE POLICY "projects_company_admin_update"
  ON public.projects FOR UPDATE TO authenticated
  USING (public.is_company_admin(company_id))
  WITH CHECK (public.is_company_admin(company_id));

DROP POLICY IF EXISTS "projects_company_admin_delete" ON public.projects;
CREATE POLICY "projects_company_admin_delete"
  ON public.projects FOR DELETE TO authenticated
  USING (public.is_company_admin(company_id));

-- Project Members (Company-scoped)
DROP POLICY IF EXISTS "project_members_select_company_own_or_admin" ON public.project_members;
CREATE POLICY "project_members_select_company_own_or_admin"
  ON public.project_members FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR (public.is_company_member(company_id) AND user_id = auth.uid())
  );

DROP POLICY IF EXISTS "project_members_company_admin_insert" ON public.project_members;
CREATE POLICY "project_members_company_admin_insert"
  ON public.project_members FOR INSERT TO authenticated
  WITH CHECK (public.is_company_admin(company_id));

DROP POLICY IF EXISTS "project_members_company_admin_update" ON public.project_members;
CREATE POLICY "project_members_company_admin_update"
  ON public.project_members FOR UPDATE TO authenticated
  USING (public.is_company_admin(company_id))
  WITH CHECK (public.is_company_admin(company_id));

DROP POLICY IF EXISTS "project_members_company_admin_delete" ON public.project_members;
CREATE POLICY "project_members_company_admin_delete"
  ON public.project_members FOR DELETE TO authenticated
  USING (public.is_company_admin(company_id));

-- Tasks (Company-scoped)
DROP POLICY IF EXISTS "tasks_select_company_assigned_or_admin" ON public.tasks;
CREATE POLICY "tasks_select_company_assigned_or_admin"
  ON public.tasks FOR SELECT TO authenticated
  USING (
    public.is_company_admin(company_id)
    OR (
      public.is_company_member(company_id)
      AND EXISTS (
        SELECT 1 FROM public.project_members pm
        WHERE pm.company_id = tasks.company_id
          AND pm.project_id = tasks.project_id
          AND pm.user_id = auth.uid()
      )
    )
  );

DROP POLICY IF EXISTS "tasks_company_admin_insert" ON public.tasks;
CREATE POLICY "tasks_company_admin_insert"
  ON public.tasks FOR INSERT TO authenticated
  WITH CHECK (public.is_company_admin(company_id));

DROP POLICY IF EXISTS "tasks_company_admin_update" ON public.tasks;
CREATE POLICY "tasks_company_admin_update"
  ON public.tasks FOR UPDATE TO authenticated
  USING (public.is_company_admin(company_id))
  WITH CHECK (public.is_company_admin(company_id));

DROP POLICY IF EXISTS "tasks_company_admin_delete" ON public.tasks;
CREATE POLICY "tasks_company_admin_delete"
  ON public.tasks FOR DELETE TO authenticated
  USING (public.is_company_admin(company_id));

-- Time Entries (SELECT only; zero client INSERT/UPDATE/DELETE)
DROP POLICY IF EXISTS "time_entries_select_company_scoped" ON public.time_entries;
CREATE POLICY "time_entries_select_company_scoped"
  ON public.time_entries FOR SELECT TO authenticated
  USING (
    deleted_at IS NULL
    AND public.can_view_user_in_company(company_id, user_id)
  );

-- ----------------------------------------------------------------------------
-- 8. Explicit ACL Hardening & Principle-of-Least-Privilege Grants
-- ----------------------------------------------------------------------------
-- Baseline audit found:
--   1. postgres pg_default_acl left TRUNCATE/REFERENCES/TRIGGER/MAINTAIN (Dxtm)
--      on anon, authenticated, and service_role while omitting DML grants.
--   2. All 13 functions allowed EXECUTE for PUBLIC and anon.
-- Below, we clean up postgres default privileges, strip all table grants from
-- PUBLIC/anon/authenticated first, grant only minimum required DML/column
-- grants, protect audit_logs from TRUNCATE/UPDATE/DELETE, and lock down RPCs.

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON TABLES FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON SEQUENCES FROM PUBLIC, anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON FUNCTIONS FROM PUBLIC, anon, authenticated;

-- Revoke all table privileges across public tables before explicit re-grant
REVOKE ALL ON ALL TABLES IN SCHEMA public FROM PUBLIC, anon, authenticated;
REVOKE ALL ON ALL SEQUENCES IN SCHEMA public FROM PUBLIC, anon, authenticated;

-- Sensitive internal tables: lock down from service_role where not needed
REVOKE ALL ON public.system_maintenance FROM PUBLIC, anon, authenticated, service_role;
REVOKE TRUNCATE, UPDATE, DELETE ON public.audit_logs FROM PUBLIC, anon, authenticated, service_role;
REVOKE TRUNCATE, TRIGGER, REFERENCES, MAINTAIN ON ALL TABLES IN SCHEMA public FROM service_role;

-- Retained grants for authenticated (explicitly documented):
GRANT SELECT, UPDATE (full_name, department, job_title, timezone) ON public.profiles TO authenticated;
GRANT SELECT, UPDATE (name, timezone, directory_show_email) ON public.companies TO authenticated;
GRANT SELECT ON public.company_memberships TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.employee_records TO authenticated;
GRANT SELECT ON public.modules, public.company_modules, public.subscription_plans TO authenticated;
GRANT SELECT ON public.company_subscriptions, public.payments, public.audit_logs TO authenticated;
-- invitations: SELECT only for authenticated (mutations go through RPCs or Edge Function)
GRANT SELECT ON public.invitations TO authenticated;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.projects, public.project_members, public.tasks TO authenticated;
-- time_entries: strictly SELECT only for authenticated (zero table/column INSERT, UPDATE, DELETE)
GRANT SELECT ON public.time_entries TO authenticated;

-- Retained grants for service_role (Edge Functions, Auth admin flows, billing webhooks):
GRANT SELECT, INSERT, UPDATE ON public.profiles TO service_role;
GRANT SELECT, INSERT, UPDATE ON public.companies, public.company_memberships, public.employee_records TO service_role;
GRANT SELECT, INSERT, UPDATE ON public.invitations, public.company_modules, public.company_subscriptions TO service_role;
GRANT SELECT, INSERT, UPDATE ON public.payments, public.billing_webhook_events TO service_role;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.projects, public.project_members, public.tasks, public.time_entries TO service_role;
GRANT SELECT ON public.modules, public.subscription_plans TO service_role;
GRANT SELECT, INSERT ON public.audit_logs TO service_role;

-- Function execution lockdown: revoke default PUBLIC/anon execution everywhere first
REVOKE ALL ON FUNCTION public.set_updated_at() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.prevent_non_admin_profile_change() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.validate_time_entry_consistency() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.validate_company_settings() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.protect_invitation_immutable_fields() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.enforce_maintenance_lock() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.protect_audit_logs() FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.is_maintenance_mode() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.assert_not_in_maintenance() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.write_audit_log(uuid, uuid, text, text, text, text, jsonb, jsonb, jsonb) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.bootstrap_initial_workspace(text) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.is_company_member(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.has_company_role(uuid, text[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_company_admin(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_company_owner(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.can_view_user_in_company(uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_module_enabled(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_active_user() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC, anon;

REVOKE ALL ON FUNCTION public.get_server_now() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_my_workspaces() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_company_directory(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_my_profile(text, text, text, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_company_workspace(text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.accept_company_invitation(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_company_invitation(uuid, text, text, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.revoke_company_invitation(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_company_membership(uuid, uuid, text, text, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.start_timer(uuid, uuid, text, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.pause_timer(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.resume_timer(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.stop_timer(uuid, text, uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.soft_delete_time_entry(uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.restore_time_entry(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_time_entry_lock_status(uuid, text, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_team_dashboard_summary(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_company_subscription_summary(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_invitation_by_token(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.process_billing_webhook(text, text, text, uuid, jsonb, text, text, text, text, text) FROM PUBLIC, anon, authenticated;

-- Re-grant EXECUTE strictly to required roles
GRANT EXECUTE ON FUNCTION public.is_maintenance_mode() TO service_role;
GRANT EXECUTE ON FUNCTION public.bootstrap_initial_workspace(text) TO service_role;

GRANT EXECUTE ON FUNCTION public.is_company_member(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.has_company_role(uuid, text[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_company_admin(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_company_owner(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.can_view_user_in_company(uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_module_enabled(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_active_user() TO authenticated;
GRANT EXECUTE ON FUNCTION public.is_admin() TO authenticated;

GRANT EXECUTE ON FUNCTION public.get_server_now() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_my_workspaces() TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_company_directory(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_my_profile(text, text, text, text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_company_workspace(text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.accept_company_invitation(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_company_invitation(uuid, text, text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.revoke_company_invitation(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_company_membership(uuid, uuid, text, text, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.start_timer(uuid, uuid, text, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.pause_timer(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.resume_timer(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.stop_timer(uuid, text, uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz) TO authenticated;
GRANT EXECUTE ON FUNCTION public.soft_delete_time_entry(uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.restore_time_entry(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_time_entry_lock_status(uuid, text, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_team_dashboard_summary(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_company_subscription_summary(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_invitation_by_token(text) TO anon, authenticated;
GRANT EXECUTE ON FUNCTION public.process_billing_webhook(text, text, text, uuid, jsonb, text, text, text, text, text) TO service_role;
