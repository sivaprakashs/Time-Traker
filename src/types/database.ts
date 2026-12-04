export type UserRole = 'admin' | 'employee';
export type WorkspaceRole = 'owner' | 'admin' | 'manager' | 'team_leader' | 'employee';
export type AccountStatus = 'active' | 'inactive';
export type MembershipStatus = 'active' | 'inactive' | 'pending';
export type InvitationStatus = 'pending' | 'accepted' | 'revoked';
export type ProjectStatus = 'active' | 'archived';
export type TaskStatus = 'todo' | 'in_progress' | 'done';
export type TimeEntryStatus = 'running' | 'paused' | 'completed';
export type TimeEntryType = 'timer' | 'manual';
export type TimeEntryLockStatus = 'unlocked' | 'locked' | 'approved';
export type BreakCategory = 'lunch' | 'tea_coffee' | 'personal' | 'meeting' | 'other';

export interface BreakSession {
  id: string;
  company_id: string;
  time_entry_id: string;
  user_id: string;
  category: BreakCategory;
  notes: string;
  started_at: string;
  ended_at: string | null;
  duration_seconds: number;
  deleted_at: string | null;
  deleted_by: string | null;
  deleted_with_parent: boolean;
  delete_batch_id: string | null;
  created_at: string;
  updated_at: string;
}

export interface Profile {
  id: string;
  email: string;
  full_name: string;
  role: UserRole;
  workspace_role?: WorkspaceRole;
  status: AccountStatus;
  department: string;
  job_title: string;
  timezone: string;
  created_at: string;
  updated_at: string;
}

export interface Company {
  id: string;
  name: string;
  slug: string;
  owner_user_id: string;
  status: 'active' | 'suspended' | 'archived';
  timezone: string;
  directory_show_email: boolean;
  created_at: string;
  updated_at: string;
}

export interface CompanyMembership {
  id: string;
  company_id: string;
  user_id: string;
  role: WorkspaceRole;
  status: MembershipStatus;
  department: string;
  job_title: string;
  joined_at: string | null;
  created_at: string;
  updated_at: string;
}

export interface WorkspaceMembership {
  membership_id: string;
  company_id: string;
  company_name: string;
  company_slug: string;
  company_timezone: string;
  company_status: 'active' | 'suspended' | 'archived';
  directory_show_email: boolean;
  role: WorkspaceRole;
  status: MembershipStatus;
  department: string;
  job_title: string;
  joined_at: string | null;
  plan_key: string;
  subscription_status: string;
  enabled_modules: string[];
}

export interface Invitation {
  id: string;
  company_id?: string;
  email: string;
  full_name: string;
  role: UserRole | WorkspaceRole;
  department: string;
  job_title: string;
  token: string;
  invited_by: string | null;
  status: InvitationStatus;
  expires_at: string;
  created_at: string;
  updated_at: string;
}

export interface InvitationLookup {
  company_id?: string;
  company_name?: string;
  company_slug?: string;
  email: string;
  full_name: string;
  role: UserRole | WorkspaceRole;
  department: string;
  job_title: string;
  status: InvitationStatus;
  expires_at: string;
  is_valid: boolean;
}

export interface Project {
  id: string;
  company_id?: string;
  name: string;
  code: string;
  description: string;
  client_name: string;
  color: string;
  status: ProjectStatus;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

export interface ProjectMember {
  id: string;
  company_id?: string;
  project_id: string;
  user_id: string;
  assigned_by: string | null;
  created_at: string;
}

export interface Task {
  id: string;
  company_id?: string;
  project_id: string;
  title: string;
  description: string;
  status: TaskStatus;
  created_by: string | null;
  created_at: string;
  updated_at: string;
}

export interface TimeEntry {
  id: string;
  company_id?: string;
  user_id: string;
  project_id: string | null;
  task_id: string | null;
  description: string;
  status: TimeEntryStatus;
  entry_type: TimeEntryType;
  lock_status?: TimeEntryLockStatus;
  deleted_at?: string | null;
  work_date: string;
  started_at: string | null;
  last_resumed_at: string | null;
  ended_at: string | null;
  accumulated_seconds: number;
  duration_seconds: number;
  break_seconds?: number;
  delete_batch_id?: string | null;
  created_at: string;
  updated_at: string;
}

export interface TimeEntryWithRelations extends TimeEntry {
  project?: Pick<Project, 'id' | 'name' | 'code' | 'color'> | null;
  task?: Pick<Task, 'id' | 'title' | 'status'> | null;
  break_sessions?: BreakSession[];
  profile?: {
    id: string;
    full_name: string;
    department: string;
    email?: string | null;
    role?: UserRole;
  } | null;
}

export interface TeamDashboardSummary {
  today_ist: string;
  active_members_count: number;
  running_timers_count: number;
  on_break_count?: number;
  team_today_seconds: number;
  team_week_seconds: number;
  team_month_seconds: number;
  team_total_seconds: number;
  team_today_break_seconds?: number;
  company_daily_target_minutes?: number | null;
}

export interface DailyWorkingSummary {
  work_date: string;
  user_id: string;
  full_name: string;
  net_working_seconds: number;
  total_break_seconds: number;
  break_count: number;
  target_minutes: number | null;
  remaining_seconds: number;
  overtime_seconds: number;
}
