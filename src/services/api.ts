import { formatWorkspaceCreationError, validateCreatedCompanyResponse } from '@/lib/onboarding';
import { requireSupabase } from '@/lib/supabase';
import { istDateTimeToUtcIso } from '@/lib/timezone';
import type {
  AccountStatus,
  BreakCategory,
  BreakSession,
  Company,
  CompanyMembership,
  Invitation,
  InvitationLookup,
  Profile,
  Project,
  ProjectMember,
  ProjectStatus,
  Task,
  TaskStatus,
  TeamDashboardSummary,
  TimeEntryLockStatus,
  TimeEntryWithRelations,
  UserRole,
  WorkspaceRole,
} from '@/types/database';

let _activeCompanyId: string | null = null;

export function setActiveCompanyContext(companyId: string | null): void {
  _activeCompanyId = companyId;
}

export function getActiveCompanyContext(): string | null {
  return _activeCompanyId;
}

function resolveCompanyId(explicitCompanyId?: string | null): string | null {
  return explicitCompanyId ?? _activeCompanyId ?? null;
}

export const TIME_ENTRY_SELECT = `
  *,
  project:projects(id, name, code, color),
  task:tasks(id, title, status),
  profile:profiles!time_entries_user_id_fkey(id, full_name, email, department)
`;

export interface ProjectBundle {
  projects: Project[];
  tasks: Task[];
  members: ProjectMember[];
}

export async function fetchProjectsBundle(companyId?: string | null): Promise<ProjectBundle> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);

  let projectsQuery = client.from('projects').select('*').order('created_at', { ascending: false });
  let tasksQuery = client.from('tasks').select('*').order('created_at', { ascending: true });
  let membersQuery = client.from('project_members').select('*');

  if (cid) {
    projectsQuery = projectsQuery.eq('company_id', cid);
    tasksQuery = tasksQuery.eq('company_id', cid);
    membersQuery = membersQuery.eq('company_id', cid);
  }

  const [projectsRes, tasksRes, membersRes] = await Promise.all([
    projectsQuery,
    tasksQuery,
    membersQuery,
  ]);

  if (projectsRes.error) throw new Error(projectsRes.error.message);
  if (tasksRes.error) throw new Error(tasksRes.error.message);
  if (membersRes.error) throw new Error(membersRes.error.message);

  return {
    projects: (projectsRes.data ?? []) as Project[],
    tasks: (tasksRes.data ?? []) as Task[],
    members: (membersRes.data ?? []) as ProjectMember[],
  };
}

export async function createProject(payload: {
  company_id?: string;
  name: string;
  code?: string;
  description?: string;
  client_name?: string;
  color: string;
  created_by: string;
  memberIds?: string[];
}): Promise<Project> {
  const client = requireSupabase();
  const { memberIds, company_id, ...projectData } = payload;
  const cid = resolveCompanyId(company_id);
  if (!cid) {
    throw new Error('No active workspace selected.');
  }

  const { data, error } = await client
    .from('projects')
    .insert({
      company_id: cid,
      name: projectData.name.trim(),
      code: projectData.code?.trim() ?? '',
      description: projectData.description?.trim() ?? '',
      client_name: projectData.client_name?.trim() ?? '',
      color: projectData.color,
      created_by: projectData.created_by,
      status: 'active',
    })
    .select()
    .single();

  if (error) throw new Error(error.message);
  const project = data as Project;

  const uniqueMemberIds = Array.from(new Set(memberIds ?? []));
  if (uniqueMemberIds.length > 0) {
    const { error: memberError } = await client.from('project_members').insert(
      uniqueMemberIds.map((uid) => ({
        company_id: cid,
        project_id: project.id,
        user_id: uid,
        assigned_by: projectData.created_by,
      })),
    );
    if (memberError) throw new Error(memberError.message);
  }

  return project;
}

export async function updateProject(
  projectId: string,
  patch: Partial<{
    name: string;
    code: string;
    description: string;
    client_name: string;
    color: string;
    status: ProjectStatus;
  }>,
): Promise<Project> {
  const client = requireSupabase();
  const { data, error } = await client
    .from('projects')
    .update(patch)
    .eq('id', projectId)
    .select()
    .single();

  if (error) throw new Error(error.message);
  return data as Project;
}

export async function deleteProject(projectId: string): Promise<void> {
  const client = requireSupabase();
  const { error } = await client.from('projects').delete().eq('id', projectId);
  if (error) throw new Error(error.message);
}

export async function setProjectMembers(
  projectId: string,
  userIds: string[],
  assignedBy: string,
  companyId?: string | null,
): Promise<void> {
  const client = requireSupabase();
  let cid = resolveCompanyId(companyId);
  if (!cid) {
    const { data: proj, error: projErr } = await client
      .from('projects')
      .select('company_id')
      .eq('id', projectId)
      .single();
    if (projErr) throw new Error(projErr.message);
    cid = (proj as { company_id: string }).company_id;
  }

  const { error: deleteErr } = await client
    .from('project_members')
    .delete()
    .eq('company_id', cid)
    .eq('project_id', projectId);
  if (deleteErr) throw new Error(deleteErr.message);

  const uniqueIds = Array.from(new Set(userIds));
  if (uniqueIds.length === 0) return;

  const { error: insertErr } = await client.from('project_members').insert(
    uniqueIds.map((userId) => ({
      company_id: cid,
      project_id: projectId,
      user_id: userId,
      assigned_by: assignedBy,
    })),
  );
  if (insertErr) throw new Error(insertErr.message);
}

export async function createTask(payload: {
  company_id?: string;
  project_id: string;
  title: string;
  description?: string;
  status?: TaskStatus;
  created_by: string;
}): Promise<Task> {
  const client = requireSupabase();
  let cid = resolveCompanyId(payload.company_id);
  if (!cid) {
    const { data: proj, error: projErr } = await client
      .from('projects')
      .select('company_id')
      .eq('id', payload.project_id)
      .single();
    if (projErr) throw new Error(projErr.message);
    cid = (proj as { company_id: string }).company_id;
  }

  const { data, error } = await client
    .from('tasks')
    .insert({
      company_id: cid,
      project_id: payload.project_id,
      title: payload.title.trim(),
      description: payload.description?.trim() ?? '',
      status: payload.status ?? 'todo',
      created_by: payload.created_by,
    })
    .select()
    .single();

  if (error) throw new Error(error.message);
  return data as Task;
}

export async function updateTask(
  taskId: string,
  patch: Partial<{ title: string; description: string; status: TaskStatus }>,
): Promise<Task> {
  const client = requireSupabase();
  const { data, error } = await client
    .from('tasks')
    .update(patch)
    .eq('id', taskId)
    .select()
    .single();

  if (error) throw new Error(error.message);
  return data as Task;
}

export async function deleteTask(taskId: string): Promise<void> {
  const client = requireSupabase();
  const { error } = await client.from('tasks').delete().eq('id', taskId);
  if (error) throw new Error(error.message);
}

export interface TimeEntryFilters {
  companyId?: string | null;
  userId?: string;
  projectId?: string;
  startDate?: string;
  endDate?: string;
  includeActive?: boolean;
  limit?: number;
}

export async function fetchTimeEntries(
  filters: TimeEntryFilters = {},
): Promise<TimeEntryWithRelations[]> {
  const client = requireSupabase();
  const cid = resolveCompanyId(filters.companyId);
  let query = client
    .from('time_entries')
    .select(TIME_ENTRY_SELECT)
    .is('deleted_at', null)
    .order('work_date', { ascending: false })
    .order('created_at', { ascending: false });

  if (cid) query = query.eq('company_id', cid);
  if (filters.userId) query = query.eq('user_id', filters.userId);
  if (filters.projectId) query = query.eq('project_id', filters.projectId);
  if (filters.startDate) query = query.gte('work_date', filters.startDate);
  if (filters.endDate) query = query.lte('work_date', filters.endDate);
  if (!filters.includeActive) query = query.eq('status', 'completed');
  if (filters.limit) query = query.limit(filters.limit);

  const { data, error } = await query;
  if (error) throw new Error(error.message);
  return (data ?? []) as TimeEntryWithRelations[];
}

async function hydrateTimeEntry(entryId: string): Promise<TimeEntryWithRelations> {
  const client = requireSupabase();
  const { data, error } = await client
    .from('time_entries')
    .select(TIME_ENTRY_SELECT)
    .eq('id', entryId)
    .single();
  if (error) throw new Error(error.message);
  return data as TimeEntryWithRelations;
}

export async function fetchBreakSessionsForEntry(timeEntryId: string): Promise<BreakSession[]> {
  const client = requireSupabase();
  const { data, error } = await client
    .from('break_sessions')
    .select('*')
    .eq('time_entry_id', timeEntryId)
    .is('deleted_at', null)
    .order('started_at', { ascending: true });
  if (error) throw new Error(error.message);
  return (data ?? []) as BreakSession[];
}

export async function fetchBreakSessionsForEntries(
  entryIds: string[],
  companyId?: string | null,
): Promise<BreakSession[]> {
  const uniqueIds = Array.from(new Set(entryIds.filter(Boolean)));
  if (uniqueIds.length === 0) return [];

  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  const chunkSize = 200;
  const allSessions: BreakSession[] = [];

  for (let i = 0; i < uniqueIds.length; i += chunkSize) {
    const chunk = uniqueIds.slice(i, i + chunkSize);
    let query = client
      .from('break_sessions')
      .select('*')
      .in('time_entry_id', chunk)
      .is('deleted_at', null)
      .order('started_at', { ascending: true });

    if (cid) query = query.eq('company_id', cid);

    const { data, error } = await query;
    if (error) throw new Error(error.message);
    if (Array.isArray(data)) {
      allSessions.push(...(data as BreakSession[]));
    }
  }

  allSessions.sort((a, b) => a.started_at.localeCompare(b.started_at));
  return allSessions;
}

export async function attachBreakSessionsToEntries(
  entries: TimeEntryWithRelations[],
  companyId?: string | null,
): Promise<TimeEntryWithRelations[]> {
  if (entries.length === 0) return entries;

  const sessions = await fetchBreakSessionsForEntries(
    entries.map((entry) => entry.id),
    companyId,
  );

  const sessionsByEntry = new Map<string, BreakSession[]>();
  for (const session of sessions) {
    const existing = sessionsByEntry.get(session.time_entry_id) ?? [];
    existing.push(session);
    sessionsByEntry.set(session.time_entry_id, existing);
  }

  return entries.map((entry) => ({
    ...entry,
    break_sessions: sessionsByEntry.get(entry.id) ?? [],
  }));
}

export async function fetchActiveBreakSession(timeEntryId: string): Promise<BreakSession | null> {
  const client = requireSupabase();
  const { data, error } = await client
    .from('break_sessions')
    .select('*')
    .eq('time_entry_id', timeEntryId)
    .is('ended_at', null)
    .is('deleted_at', null)
    .order('started_at', { ascending: false })
    .limit(1)
    .maybeSingle();
  if (error) throw new Error(error.message);
  return (data as BreakSession | null) ?? null;
}

export async function startBreakSession(payload: {
  entryId: string;
  category?: BreakCategory;
  notes?: string;
}): Promise<TimeEntryWithRelations> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('start_break', {
    p_entry_id: payload.entryId,
    p_category: payload.category ?? 'other',
    p_notes: (payload.notes ?? '').trim(),
  });
  if (error) throw new Error(error.message);
  return hydrateTimeEntry((data as { id: string }).id);
}

export async function endBreakSession(payload: {
  entryId: string;
  breakId?: string | null;
}): Promise<TimeEntryWithRelations> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('end_break', {
    p_entry_id: payload.entryId,
    p_break_id: payload.breakId ?? null,
  });
  if (error) throw new Error(error.message);
  return hydrateTimeEntry((data as { id: string }).id);
}

export async function createManualTimeEntry(payload: {
  company_id?: string | null;
  user_id: string;
  project_id: string;
  task_id?: string | null;
  description: string;
  work_date: string;
  start_time: string;
  end_time: string;
}): Promise<TimeEntryWithRelations> {
  const client = requireSupabase();
  const startedIso = istDateTimeToUtcIso(payload.work_date, payload.start_time);
  const endedIso = istDateTimeToUtcIso(payload.work_date, payload.end_time);

  const diffSeconds = Math.floor(
    (new Date(endedIso).getTime() - new Date(startedIso).getTime()) / 1000,
  );

  if (!Number.isFinite(diffSeconds) || diffSeconds <= 0) {
    throw new Error('End time must be after start time.');
  }

  const { data, error } = await client.rpc('create_manual_time_entry', {
    p_project_id: payload.project_id,
    p_started_at: startedIso,
    p_ended_at: endedIso,
    p_task_id: payload.task_id || null,
    p_description: payload.description.trim(),
    p_target_user_id: payload.user_id,
    p_company_id: resolveCompanyId(payload.company_id),
  });

  if (error) throw new Error(error.message);
  return hydrateTimeEntry((data as { id: string }).id);
}

export async function updateTimeEntry(
  entryId: string,
  payload: {
    project_id: string;
    task_id?: string | null;
    description: string;
    work_date?: string;
    start_time?: string;
    end_time?: string;
  },
): Promise<TimeEntryWithRelations> {
  const client = requireSupabase();

  let startedIso: string | null = null;
  let endedIso: string | null = null;

  if (payload.work_date && payload.start_time && payload.end_time) {
    startedIso = istDateTimeToUtcIso(payload.work_date, payload.start_time);
    endedIso = istDateTimeToUtcIso(payload.work_date, payload.end_time);
    const diff = Math.floor(
      (new Date(endedIso).getTime() - new Date(startedIso).getTime()) / 1000,
    );
    if (!Number.isFinite(diff) || diff <= 0) {
      throw new Error('End time must be after start time.');
    }
  }

  const { data, error } = await client.rpc('update_time_entry', {
    p_entry_id: entryId,
    p_project_id: payload.project_id,
    p_task_id: payload.task_id || null,
    p_set_task_null: !payload.task_id,
    p_description: payload.description.trim(),
    p_started_at: startedIso,
    p_ended_at: endedIso,
  });

  if (error) throw new Error(error.message);
  return hydrateTimeEntry((data as { id: string }).id);
}

export async function deleteTimeEntry(entryId: string, reason = ''): Promise<void> {
  const client = requireSupabase();
  const { error } = await client.rpc('soft_delete_time_entry', {
    p_entry_id: entryId,
    p_reason: reason,
  });
  if (error) throw new Error(error.message);
}

export async function setTimeEntryLockStatus(
  entryId: string,
  lockStatus: TimeEntryLockStatus,
  reason = '',
): Promise<TimeEntryWithRelations> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('set_time_entry_lock_status', {
    p_entry_id: entryId,
    p_lock_status: lockStatus,
    p_reason: reason,
  });
  if (error) throw new Error(error.message);
  return hydrateTimeEntry((data as { id: string }).id);
}

export async function createCompanyWorkspace(payload: {
  name: string;
  slug: string;
  timezone?: string;
}): Promise<Company> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('create_company_workspace', {
    p_name: payload.name.trim(),
    p_slug: payload.slug.trim().toLowerCase(),
    p_timezone: (payload.timezone ?? 'Asia/Kolkata').trim() || 'Asia/Kolkata',
  });
  if (error) {
    throw new Error(formatWorkspaceCreationError(error));
  }
  return validateCreatedCompanyResponse(data);
}

export async function acceptCompanyInvitation(token: string): Promise<CompanyMembership> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('accept_company_invitation', {
    p_token: token,
  });
  if (error) throw new Error(error.message);
  return data as CompanyMembership;
}

export async function fetchTeamDashboardSummary(
  companyId?: string | null,
): Promise<TeamDashboardSummary> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  const { data, error } = await client.rpc('get_team_dashboard_summary', {
    p_company_id: cid,
  });
  if (error) throw new Error(error.message);
  return data as TeamDashboardSummary;
}

export async function fetchTeamProfiles(companyId?: string | null): Promise<Profile[]> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  if (cid) {
    const { data, error } = await client.rpc('get_company_directory', {
      p_company_id: cid,
    });
    if (error) throw new Error(error.message);

    return (Array.isArray(data) ? data : []).map((row) => {
      const rec = row as {
        id: string;
        email: string | null;
        full_name: string;
        workspace_role: WorkspaceRole;
        role: UserRole;
        status: string;
        department: string;
        job_title: string;
        timezone: string;
        created_at: string;
        updated_at: string;
      };
      return {
        id: rec.id,
        email: rec.email ?? '',
        full_name: rec.full_name ?? '',
        workspace_role: rec.workspace_role,
        role: rec.role,
        status: (rec.status === 'active' ? 'active' : 'inactive') as AccountStatus,
        department: rec.department ?? '',
        job_title: rec.job_title ?? '',
        timezone: rec.timezone ?? 'Asia/Kolkata',
        created_at: rec.created_at,
        updated_at: rec.updated_at,
      };
    });
  }

  const { data, error } = await client
    .from('profiles')
    .select('*')
    .order('created_at', { ascending: true });
  if (error) throw new Error(error.message);
  return (data ?? []) as Profile[];
}

export async function updateTeamMemberProfile(
  userId: string,
  patch: Partial<{
    full_name: string;
    role: UserRole | WorkspaceRole;
    status: AccountStatus;
    department: string;
    job_title: string;
  }>,
  companyId?: string | null,
): Promise<Profile> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  const {
    data: { user: authUser },
  } = await client.auth.getUser();
  const isSelf = authUser?.id === userId;

  if (isSelf) {
    const hasOwnProfilePatch =
      patch.full_name !== undefined ||
      patch.department !== undefined ||
      patch.job_title !== undefined;

    let selfProfile: Profile | null = null;
    if (hasOwnProfilePatch) {
      const { data: updatedSelf, error: selfErr } = await client.rpc('update_my_profile', {
        p_full_name: patch.full_name ?? null,
        p_department: patch.department ?? null,
        p_job_title: patch.job_title ?? null,
        p_timezone: null,
        p_company_id: cid,
      });
      if (selfErr) throw new Error(selfErr.message);
      selfProfile = updatedSelf as Profile;
    }

    if (cid && (patch.role !== undefined || patch.status !== undefined)) {
      const { error: memErr } = await client.rpc('update_company_membership', {
        p_company_id: cid,
        p_target_user_id: userId,
        p_role: patch.role ?? null,
        p_status: patch.status ?? null,
        p_department: patch.department ?? null,
        p_job_title: patch.job_title ?? null,
      });
      if (memErr) throw new Error(memErr.message);
    }

    if (cid) {
      const team = await fetchTeamProfiles(cid);
      const found = team.find((m) => m.id === userId);
      if (found) return found;
    }
    if (selfProfile) return selfProfile;
  }

  if (!cid) {
    throw new Error('Active workspace is required to update another team member.');
  }

  const { error: memErr } = await client.rpc('update_company_membership', {
    p_company_id: cid,
    p_target_user_id: userId,
    p_role: patch.role ?? null,
    p_status: patch.status ?? null,
    p_department: patch.department ?? null,
    p_job_title: patch.job_title ?? null,
  });
  if (memErr) throw new Error(memErr.message);

  const team = await fetchTeamProfiles(cid);
  const updated = team.find((m) => m.id === userId);
  if (!updated) {
    throw new Error('Updated team member record could not be loaded.');
  }
  return updated;
}

export async function fetchInvitations(companyId?: string | null): Promise<Invitation[]> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  let query = client.from('invitations').select('*').order('created_at', { ascending: false });
  if (cid) {
    query = query.eq('company_id', cid);
  }
  const { data, error } = await query;
  if (error) throw new Error(error.message);
  return (data ?? []) as Invitation[];
}

export interface InviteResult {
  invitation: Invitation;
  emailSent: boolean;
  inviteLink: string;
  note?: string;
}

async function extractFunctionError(
  err: unknown,
): Promise<{ message: string; isUnavailable: boolean }> {
  const fnErr = err as { name?: string; message?: string; context?: Response } | null;
  if (fnErr?.name === 'FunctionsFetchError' || fnErr?.name === 'FunctionsRelayError') {
    return { message: fnErr.message ?? 'Edge Function unreachable', isUnavailable: true };
  }
  if (fnErr?.context && typeof fnErr.context.json === 'function') {
    const status = fnErr.context.status;
    try {
      const body = (await fnErr.context.clone().json()) as { error?: string };
      if (body?.error) {
        return { message: body.error, isUnavailable: status === 404 };
      }
    } catch {
      // Ignore non-JSON body
    }
    if (status === 404) {
      return { message: 'invite-member Edge Function is not deployed.', isUnavailable: true };
    }
    return { message: fnErr.message ?? `Edge Function failed (HTTP ${status}).`, isUnavailable: false };
  }
  return { message: fnErr instanceof Error ? fnErr.message : 'Invitation request failed.', isUnavailable: false };
}

export async function inviteTeamMember(payload: {
  company_id?: string | null;
  email: string;
  full_name: string;
  role: UserRole | WorkspaceRole;
  department: string;
  job_title: string;
  invited_by: string;
}): Promise<InviteResult> {
  const client = requireSupabase();
  const cid = resolveCompanyId(payload.company_id);
  if (!cid) {
    throw new Error('No active workspace selected.');
  }

  const email = payload.email.trim().toLowerCase();
  const redirectTo = `${window.location.origin}/reset-password?mode=invite`;

  // 1. Call Supabase Edge Function (authorizes via company_memberships and dispatches email)
  const { data, error } = await client.functions.invoke('invite-member', {
    body: {
      company_id: cid,
      email,
      full_name: payload.full_name,
      role: payload.role,
      department: payload.department,
      job_title: payload.job_title,
      redirect_to: redirectTo,
    },
  });

  if (!error) {
    if (data?.error) {
      throw new Error(String(data.error));
    }
    if (!data?.invitation) {
      throw new Error('Invitation service returned an unexpected response.');
    }
    const inv = data.invitation as Invitation;
    return {
      invitation: inv,
      emailSent: Boolean(data.email_sent),
      inviteLink: `${window.location.origin}/signup?invite=${inv.token}`,
      note: data.warning as string | undefined,
    };
  }

  const parsedError = await extractFunctionError(error);
  if (!parsedError.isUnavailable) {
    throw new Error(parsedError.message);
  }

  // 2. Only if the Edge Function is not deployed yet, create invitation via controlled RPC
  const { data: inv, error: rpcError } = await client.rpc('create_company_invitation', {
    p_company_id: cid,
    p_email: email,
    p_full_name: payload.full_name.trim(),
    p_role: payload.role,
    p_department: payload.department.trim(),
    p_job_title: payload.job_title.trim(),
  });

  if (rpcError) throw new Error(rpcError.message);
  const invitation = inv as Invitation;

  return {
    invitation,
    emailSent: false,
    inviteLink: `${window.location.origin}/signup?invite=${invitation.token}`,
    note: 'Invitation saved. Share the invite signup link with your team member (deploy the invite-member Edge Function to also dispatch automatic emails).',
  };
}

export async function revokeInvitation(invitationId: string): Promise<void> {
  const client = requireSupabase();
  const { error } = await client.rpc('revoke_company_invitation', {
    p_invitation_id: invitationId,
  });
  if (error) throw new Error(error.message);
}

export async function lookupInvitationByToken(token: string): Promise<InvitationLookup | null> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('get_invitation_by_token', {
    p_token: token,
  });
  if (error) throw new Error(error.message);
  return (data as InvitationLookup | null) ?? null;
}
