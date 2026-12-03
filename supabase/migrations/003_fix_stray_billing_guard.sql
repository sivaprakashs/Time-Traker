-- ============================================================================
-- Tymvex Workspace - Forward Fix for Stray Billing Validation Block in 002
-- Target: PostgreSQL 17 (Supabase)
--
-- Root cause:
--   During authoring of migration 002_multitenant_workspace.sql, a 17-line
--   billing-webhook parameter guard block (referencing p_provider, p_event_id,
--   p_event_type, p_payload, p_company_id from process_billing_webhook) was
--   inadvertently duplicated immediately after PERFORM public.assert_not_in_maintenance()
--   across 19 non-webhook functions. Because PostgreSQL checks PL/pgSQL column
--   and parameter references lazily at execution time, 002 applied cleanly
--   but those 19 functions fail at runtime with:
--     ERROR: 42703: column "p_provider" does not exist
--
-- Scope of this migration:
--   * Replaces only the 19 affected non-webhook functions using
--     CREATE OR REPLACE FUNCTION, removing solely the misplaced billing block.
--   * Leaves process_billing_webhook untouched so billing webhook validation
--     remains intact.
--   * Preserves exact parameter signatures, defaults, return types, volatility,
--     SECURITY DEFINER, SET search_path = public, trigger behavior, and ACLs.
-- ============================================================================

-- 1. Trigger Functions

CREATE OR REPLACE FUNCTION public.enforce_maintenance_lock()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  PERFORM public.assert_not_in_maintenance();

  IF TG_OP = 'DELETE' THEN
    RETURN OLD;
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

-- 2. Initial Provisioning, Workspace, Profile & Membership RPCs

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

-- 3. Time-Entry & Timer RPCs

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

-- 4. Re-affirm Explicit EXECUTE Grants and Revocations (Idempotent)

REVOKE ALL ON FUNCTION public.enforce_maintenance_lock() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.prevent_non_admin_profile_change() FROM PUBLIC, anon, authenticated, service_role;
REVOKE ALL ON FUNCTION public.handle_new_user() FROM PUBLIC, anon, authenticated, service_role;

REVOKE ALL ON FUNCTION public.bootstrap_initial_workspace(text) FROM PUBLIC, anon, authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.bootstrap_initial_workspace(text) TO service_role;

REVOKE ALL ON FUNCTION public.update_my_profile(text, text, text, text, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_my_profile(text, text, text, text, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.create_company_workspace(text, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_company_workspace(text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.accept_company_invitation(text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.accept_company_invitation(text) TO authenticated;

REVOKE ALL ON FUNCTION public.create_company_invitation(uuid, text, text, text, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_company_invitation(uuid, text, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.revoke_company_invitation(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.revoke_company_invitation(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.update_company_membership(uuid, uuid, text, text, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_company_membership(uuid, uuid, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.start_timer(uuid, uuid, text, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.start_timer(uuid, uuid, text, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.pause_timer(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.pause_timer(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.resume_timer(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.resume_timer(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.stop_timer(uuid, text, uuid, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.stop_timer(uuid, text, uuid, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_manual_time_entry(uuid, timestamptz, timestamptz, uuid, text, uuid, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.update_time_entry(uuid, uuid, uuid, boolean, text, timestamptz, timestamptz) TO authenticated;

REVOKE ALL ON FUNCTION public.soft_delete_time_entry(uuid, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.soft_delete_time_entry(uuid, text) TO authenticated;

REVOKE ALL ON FUNCTION public.restore_time_entry(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.restore_time_entry(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.set_time_entry_lock_status(uuid, text, text) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.set_time_entry_lock_status(uuid, text, text) TO authenticated;
