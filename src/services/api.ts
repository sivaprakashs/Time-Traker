import { formatWorkspaceCreationError, validateCreatedCompanyResponse } from '@/lib/onboarding';
import { requireSupabase } from '@/lib/supabase';
import { computeEffectiveSeconds, istDateTimeToUtcIso } from '@/lib/timezone';
import type {
  AccountStatus,
  BreakCategory,
  BreakSession,
  Company,
  CompanyMembership,
  CompanyTimeOverview,
  CompanyWorkdaysResponse,
  EmployeeWorkday,
  Invitation,
  InvitationLookup,
  Profile,
  Project,
  ProjectMember,
  ProjectMemberDirectoryResponse,
  ProjectStatus,
  Task,
  TaskAssignee,
  TaskPriority,
  TaskProgressRpcResult,
  TaskProgressSummaryRow,
  TaskStatus,
  TeamDashboardSummary,
  TimeEntryLockStatus,
  TimeEntryWithRelations,
  UserRole,
  WorkdayStatusResponse,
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
    await setProjectMembers(project.id, uniqueMemberIds);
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
  _assignedBy?: string,
  _companyId?: string | null,
): Promise<{ changed: boolean; added_count: number; removed_count: number; scoped_member_ids: string[] }> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('set_project_members', {
    p_project_id: projectId,
    p_user_ids: Array.from(new Set(userIds)),
  });
  if (error) throw new Error(error.message);
  return data as {
    changed: boolean;
    added_count: number;
    removed_count: number;
    scoped_member_ids: string[];
  };
}

export async function manageProjectMembers(
  projectId: string,
  action: 'add' | 'remove',
  userId: string,
): Promise<{ project_id: string; user_id: string; action: string }> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('manage_project_members', {
    p_project_id: projectId,
    p_action: action,
    p_user_id: userId,
  });
  if (error) throw new Error(error.message);
  return data as { project_id: string; user_id: string; action: string };
}

export async function createProjectTask(payload: {
  project_id: string;
  title: string;
  description?: string;
  primary_assignee_id?: string | null;
  collaborator_ids?: string[];
  priority?: TaskPriority;
  estimated_minutes?: number | null;
  due_date?: string | null;
  status?: TaskStatus;
}): Promise<Task> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('create_project_task', {
    p_project_id: payload.project_id,
    p_title: payload.title.trim(),
    p_description: payload.description?.trim() ?? '',
    p_primary_assignee_id: payload.primary_assignee_id ?? null,
    p_secondary_assignee_ids: payload.collaborator_ids ?? [],
    p_priority: payload.priority ?? 'medium',
    p_estimated_minutes: payload.estimated_minutes ?? null,
    p_due_date: payload.due_date ?? null,
    p_status: payload.status ?? 'todo',
  });
  if (error) throw new Error(error.message);
  return data as Task;
}

export async function createTask(payload: {
  company_id?: string;
  project_id: string;
  title: string;
  description?: string;
  status?: TaskStatus;
  primary_assignee_id?: string | null;
  collaborator_ids?: string[];
  priority?: TaskPriority;
  estimated_minutes?: number | null;
  due_date?: string | null;
  created_by: string;
}): Promise<Task> {
  return createProjectTask({
    project_id: payload.project_id,
    title: payload.title,
    description: payload.description,
    primary_assignee_id: payload.primary_assignee_id ?? null,
    collaborator_ids: payload.collaborator_ids ?? [],
    priority: payload.priority ?? 'medium',
    estimated_minutes: payload.estimated_minutes ?? null,
    due_date: payload.due_date ?? null,
    status: payload.status ?? 'todo',
  });
}

export async function assignTaskMembers(payload: {
  task_id: string;
  primary_assignee_id: string;
  collaborator_ids?: string[];
  note?: string;
}): Promise<{ task_id: string; primary_assignee_id: string; collaborator_ids: string[] }> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('assign_task_members', {
    p_task_id: payload.task_id,
    p_primary_assignee_id: payload.primary_assignee_id,
    p_secondary_assignee_ids: payload.collaborator_ids ?? [],
    p_note: payload.note ?? '',
  });
  if (error) throw new Error(error.message);
  return data as { task_id: string; primary_assignee_id: string; collaborator_ids: string[] };
}

export async function updateTaskStatus(
  taskId: string,
  status: Exclude<TaskStatus, 'archived'>,
  blockedReason?: string | null,
): Promise<Task> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('update_task_status', {
    p_task_id: taskId,
    p_status: status,
    p_blocked_reason: blockedReason ?? null,
  });
  if (error) throw new Error(error.message);
  return data as Task;
}

export async function archiveTask(taskId: string): Promise<Task> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('archive_task', {
    p_task_id: taskId,
  });
  if (error) throw new Error(error.message);
  return data as Task;
}

export async function updateTask(
  taskId: string,
  patch: Partial<{ status: TaskStatus; blocked_reason: string | null }>,
): Promise<Task> {
  if (patch.status === 'archived') {
    return archiveTask(taskId);
  }
  if (patch.status && Object.keys(patch).every((k) => k === 'status' || k === 'blocked_reason')) {
    return updateTaskStatus(taskId, patch.status, patch.blocked_reason ?? null);
  }
  throw new Error(
    'Direct table updates to task metadata are disabled by Migration 005 RLS; use updateTaskStatus or archiveTask.',
  );
}

export async function deleteTask(taskId: string): Promise<void> {
  const client = requireSupabase();
  const { error } = await client.rpc('delete_task', {
    p_task_id: taskId,
  });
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
  project_id: string | null;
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
    p_project_id: payload.project_id ?? null,
    p_started_at: startedIso,
    p_ended_at: endedIso,
    p_task_id: payload.project_id ? payload.task_id || null : null,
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
    project_id: string | null;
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

  const isAdhoc = payload.project_id === null;
  const { data, error } = await client.rpc('update_time_entry', {
    p_entry_id: entryId,
    p_project_id: payload.project_id,
    p_task_id: isAdhoc ? null : payload.task_id || null,
    p_set_task_null: isAdhoc || !payload.task_id,
    p_description: payload.description.trim(),
    p_started_at: startedIso,
    p_ended_at: endedIso,
    p_set_project_null: isAdhoc,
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

// ============================================================================
// Migration 005: Workday Workflow, Accountability & Project Assignment RPCs
// ============================================================================

export async function fetchTaskAssignees(companyId?: string | null): Promise<TaskAssignee[]> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  let query = client.from('task_assignees').select('*');
  if (cid) {
    query = query.eq('company_id', cid);
  }
  const { data, error } = await query;
  if (error) throw new Error(error.message);
  return (data ?? []) as TaskAssignee[];
}

export async function configureCompanyWorkdayWorkflow(
  companyId: string | null | undefined,
  enabled: boolean,
): Promise<{ company_id: string; workday_workflow_enabled: boolean }> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  if (!cid) throw new Error('No active company workspace selected.');
  const { data, error } = await client.rpc('configure_company_workday_workflow', {
    p_company_id: cid,
    p_enabled: enabled,
  });
  if (error) throw new Error(error.message);
  return data as { company_id: string; workday_workflow_enabled: boolean };
}

export async function getMyWorkdayStatus(
  companyId?: string | null,
  workDate?: string | null,
): Promise<WorkdayStatusResponse> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('get_my_workday_status', {
    p_company_id: resolveCompanyId(companyId),
    p_work_date: workDate ?? null,
  });
  if (error) throw new Error(error.message);
  return data as WorkdayStatusResponse;
}

export async function startWorkday(companyId?: string | null): Promise<EmployeeWorkday> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('start_workday', {
    p_company_id: resolveCompanyId(companyId),
  });
  if (error) throw new Error(error.message);
  return data as EmployeeWorkday;
}

export async function endWorkday(payload: {
  company_id?: string | null;
  daily_summary: string;
  work_date?: string | null;
}): Promise<EmployeeWorkday> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('end_workday', {
    p_company_id: resolveCompanyId(payload.company_id),
    p_eod_summary: payload.daily_summary.trim(),
    p_work_date: payload.work_date ?? null,
  });
  if (error) throw new Error(error.message);
  return data as EmployeeWorkday;
}

export async function markWorkdayMissedEod(payload: {
  company_id?: string | null;
  target_user_id: string;
  work_date: string;
  reason?: string;
}): Promise<EmployeeWorkday> {
  const client = requireSupabase();
  const cid = resolveCompanyId(payload.company_id);
  if (!cid) throw new Error('No active company workspace selected.');
  const { data, error } = await client.rpc('mark_workday_missed_eod', {
    p_company_id: cid,
    p_target_user_id: payload.target_user_id,
    p_work_date: payload.work_date,
    p_reason: payload.reason?.trim() ?? '',
  });
  if (error) throw new Error(error.message);
  return data as EmployeeWorkday;
}

export async function submitLateWorkdaySummary(payload: {
  workday_id: string;
  daily_summary: string;
  late_reason?: string;
}): Promise<EmployeeWorkday> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('submit_late_workday_summary', {
    p_workday_id: payload.workday_id,
    p_eod_summary: payload.daily_summary.trim(),
    p_late_note: payload.late_reason?.trim() ?? '',
  });
  if (error) throw new Error(error.message);
  return data as EmployeeWorkday;
}

export async function getCompanyWorkdays(payload: {
  company_id?: string | null;
  start_date?: string | null;
  end_date?: string | null;
}): Promise<CompanyWorkdaysResponse> {
  const client = requireSupabase();
  const cid = resolveCompanyId(payload.company_id);
  if (!cid) throw new Error('No active company workspace selected.');
  const { data, error } = await client.rpc('get_company_workdays', {
    p_company_id: cid,
    p_start_date: payload.start_date ?? null,
    p_end_date: payload.end_date ?? null,
  });
  if (error) throw new Error(error.message);
  return data as CompanyWorkdaysResponse;
}

export async function getProjectMemberDirectory(
  projectId: string,
): Promise<ProjectMemberDirectoryResponse> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('get_project_member_directory', {
    p_project_id: projectId,
  });
  if (error) throw new Error(error.message);
  return data as ProjectMemberDirectoryResponse;
}

export async function getTaskProgressSummary(taskId: string): Promise<TaskProgressRpcResult> {
  const client = requireSupabase();
  const { data, error } = await client.rpc('get_task_progress_summary', {
    p_task_id: taskId,
  });
  if (error) throw new Error(error.message);
  return data as TaskProgressRpcResult;
}

export function buildTaskProgressSummaries(params: {
  projects: ReadonlyArray<Project>;
  tasks: ReadonlyArray<Task>;
  assignees: ReadonlyArray<TaskAssignee>;
  entries: ReadonlyArray<TimeEntryWithRelations>;
  profiles?: ReadonlyArray<Pick<Profile, 'id' | 'full_name' | 'email'>>;
  serverNowMs?: number;
}): TaskProgressSummaryRow[] {
  const nowMs = params.serverNowMs ?? Date.now();
  const projectMap = new Map<string, Project>(params.projects.map((p) => [p.id, p]));
  const profileMap = new Map<string, string>();
  for (const prof of params.profiles ?? []) {
    profileMap.set(prof.id, prof.full_name || prof.email || prof.id);
  }
  for (const e of params.entries) {
    if (e.profile?.id) {
      profileMap.set(e.profile.id, e.profile.full_name || e.profile.email || e.profile.id);
    }
  }

  const assigneesByTask = new Map<string, TaskAssignee[]>();
  for (const a of params.assignees) {
    const arr = assigneesByTask.get(a.task_id) ?? [];
    arr.push(a);
    assigneesByTask.set(a.task_id, arr);
  }

  const entryStatsByTask = new Map<
    string,
    { logged: number; brk: number; count: number; active: number }
  >();
  for (const e of params.entries) {
    if (!e.task_id) continue;
    const st = entryStatsByTask.get(e.task_id) ?? { logged: 0, brk: 0, count: 0, active: 0 };
    st.logged += computeEffectiveSeconds(e, nowMs);
    st.brk += e.break_seconds ?? 0;
    st.count += 1;
    if (e.status === 'running' || e.status === 'paused') st.active += 1;
    entryStatsByTask.set(e.task_id, st);
  }

  return params.tasks.map((task) => {
    const taskAssigns = assigneesByTask.get(task.id) ?? [];
    const primary = taskAssigns.find((a) => a.assignee_role === 'primary');
    const secondaries = taskAssigns.filter((a) => a.assignee_role !== 'primary');
    const stats = entryStatsByTask.get(task.id) ?? { logged: 0, brk: 0, count: 0, active: 0 };
    return {
      task_id: task.id,
      project_id: task.project_id,
      project_name: projectMap.get(task.project_id)?.name || 'Project',
      title: task.title,
      description: task.description,
      status: task.status,
      priority: task.priority ?? 'medium',
      estimated_minutes: task.estimated_minutes ?? null,
      due_date: task.due_date ?? null,
      blocked_reason: task.blocked_reason ?? null,
      primary_assignee_id: primary?.user_id ?? task.primary_assignee_id ?? null,
      primary_assignee_name: primary
        ? profileMap.get(primary.user_id) ?? primary.user_id
        : null,
      collaborator_names: secondaries.map((s) => profileMap.get(s.user_id) ?? s.user_id),
      collaborator_ids: secondaries.map((s) => s.user_id),
      logged_seconds: stats.logged,
      break_seconds: stats.brk,
      entries_count: stats.count,
      active_timers_count: stats.active,
      updated_at: task.updated_at,
    };
  });
}

export async function getCompanyTimeOverview(
  companyId?: string | null,
  workDate?: string | null,
): Promise<CompanyTimeOverview> {
  const client = requireSupabase();
  const cid = resolveCompanyId(companyId);
  if (!cid) throw new Error('No active company workspace selected.');
  const { data, error } = await client.rpc('get_company_time_overview', {
    p_company_id: cid,
    p_work_date: workDate ?? null,
  });
  if (error) throw new Error(error.message);
  return data as CompanyTimeOverview;
}
