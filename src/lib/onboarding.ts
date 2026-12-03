import { DEFAULT_TIMEZONE } from '@/lib/timezone';
import type { Company } from '@/types/database';

export const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
export const WORKSPACE_SLUG_REGEX = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;
export const RESERVED_WORKSPACE_SLUGS = new Set(['tymvex-internal']);

const FALLBACK_TIMEZONES = [
  'Asia/Kolkata',
  'UTC',
  'America/New_York',
  'America/Chicago',
  'America/Denver',
  'America/Los_Angeles',
  'Europe/London',
  'Europe/Berlin',
  'Europe/Paris',
  'Asia/Dubai',
  'Asia/Singapore',
  'Asia/Tokyo',
  'Australia/Sydney',
] as const;

export function slugifyWorkspaceName(name: string): string {
  return name
    .normalize('NFKD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/-+/g, '-')
    .replace(/^-|-$/g, '')
    .slice(0, 64);
}

export function isValidIanaTimezone(timezone: string): boolean {
  const clean = timezone.trim();
  if (!clean) return false;
  try {
    new Intl.DateTimeFormat(undefined, { timeZone: clean });
    return true;
  } catch {
    return false;
  }
}

export function getAvailableTimezones(): string[] {
  const intlWithValues = Intl as typeof Intl & {
    supportedValuesOf?: (key: string) => string[];
  };
  let supported: string[] = [];
  if (typeof intlWithValues.supportedValuesOf === 'function') {
    try {
      supported = intlWithValues.supportedValuesOf('timeZone');
    } catch {
      supported = [];
    }
  }
  const source = supported.length > 0 ? supported : [...FALLBACK_TIMEZONES];
  const unique = new Set<string>([DEFAULT_TIMEZONE, ...source]);
  return Array.from(unique);
}

export interface WorkspaceFormInput {
  name: string;
  slug: string;
  timezone: string;
}

export interface WorkspaceValidationErrors {
  name?: string;
  slug?: string;
  timezone?: string;
}

export function validateWorkspaceInput(input: WorkspaceFormInput): {
  valid: boolean;
  errors: WorkspaceValidationErrors;
} {
  const errors: WorkspaceValidationErrors = {};
  const cleanName = input.name.trim();
  const cleanSlug = input.slug.trim().toLowerCase();
  const cleanTimezone = input.timezone.trim();

  if (cleanName.length < 2) {
    errors.name = 'Workspace name must be at least 2 characters.';
  } else if (cleanName.length > 100) {
    errors.name = 'Workspace name must be 100 characters or fewer.';
  }

  if (!cleanSlug) {
    errors.slug = 'Workspace URL slug is required.';
  } else if (!WORKSPACE_SLUG_REGEX.test(cleanSlug)) {
    errors.slug = 'Use lowercase letters, numbers, and single hyphens only (for example, acme-studio).';
  } else if (RESERVED_WORKSPACE_SLUGS.has(cleanSlug)) {
    errors.slug = 'This workspace URL slug is reserved. Please choose another one.';
  }

  if (!isValidIanaTimezone(cleanTimezone)) {
    errors.timezone = 'Please select a valid IANA timezone.';
  }

  return {
    valid: Object.keys(errors).length === 0,
    errors,
  };
}

export function formatWorkspaceCreationError(err: unknown): string {
  const rawMessage =
    typeof err === 'object' && err !== null && 'message' in err
      ? String((err as { message?: unknown }).message ?? '')
      : typeof err === 'string'
        ? err
        : '';
  const code =
    typeof err === 'object' && err !== null && 'code' in err
      ? String((err as { code?: unknown }).code ?? '')
      : '';

  const lower = rawMessage.toLowerCase();

  if (
    code === '23505' ||
    lower.includes('duplicate key') ||
    lower.includes('companies_slug_key') ||
    lower.includes('already exists')
  ) {
    return 'This workspace URL slug is already taken. Please choose a different slug.';
  }

  if (lower.includes('must be verified')) {
    return 'Please verify your email address before creating a workspace.';
  }

  if (lower.includes('reserved for internal')) {
    return 'This workspace URL slug is reserved. Please choose another one.';
  }

  if (lower.includes('maintenance mode')) {
    return 'Tymvex Workspace is currently in maintenance mode. Please try again shortly.';
  }

  if (
    lower.includes('failed to fetch') ||
    lower.includes('networkerror') ||
    lower.includes('network request failed') ||
    lower.includes('load failed')
  ) {
    return 'Network error while creating your workspace. Please check your connection and try again.';
  }

  return rawMessage || 'Unable to create workspace. Please try again.';
}

export function validateCreatedCompanyResponse(data: unknown): Company {
  if (!data || typeof data !== 'object' || Array.isArray(data)) {
    throw new Error('Workspace creation returned an unexpected or malformed response.');
  }

  const record = data as Partial<Company>;
  if (typeof record.id !== 'string' || !UUID_REGEX.test(record.id.trim())) {
    throw new Error('Workspace creation returned an invalid company ID.');
  }

  if (typeof record.name !== 'string' || !record.name.trim()) {
    throw new Error('Workspace creation returned an invalid company name.');
  }

  if (typeof record.slug !== 'string' || !record.slug.trim()) {
    throw new Error('Workspace creation returned an invalid company slug.');
  }

  return record as Company;
}

export function formatInvitationError(err: unknown): string {
  const rawMessage =
    typeof err === 'object' && err !== null && 'message' in err
      ? String((err as { message?: unknown }).message ?? '')
      : typeof err === 'string'
        ? err
        : '';

  const lower = rawMessage.toLowerCase();

  if (lower.includes('invalid or expired')) {
    return 'This invitation link is invalid, expired, or has been revoked. Ask your workspace admin for a new invitation link.';
  }

  if (lower.includes('does not match')) {
    return 'This invitation was sent to a different email address than the signed-in account. Sign out and sign in with the invited email, or dismiss this notice.';
  }

  if (lower.includes('must be verified')) {
    return 'Please verify your email address before accepting this invitation.';
  }

  if (lower.includes('not active')) {
    return 'The target workspace is currently inactive or unavailable.';
  }

  if (lower.includes('maintenance mode')) {
    return 'Tymvex Workspace is currently in maintenance mode. Please try again shortly.';
  }

  return rawMessage || 'Unable to accept workspace invitation.';
}

export interface ProtectedRouteState {
  isConfigured: boolean;
  loading: boolean;
  profileLoading: boolean;
  inviteProcessing: boolean;
  isPasswordRecovery: boolean;
  pathname: string;
  hasUser: boolean;
  hasProfile: boolean;
  hasProfileError: boolean;
  isProfileInactive: boolean;
  isActiveWorkspaceInactive: boolean;
  workspaceCount: number;
  isCompanyAdmin: boolean;
  allowWithoutWorkspace?: boolean;
  requireAdmin?: boolean;
}

export type ProtectedRouteDecision =
  | 'setup_required'
  | 'loading'
  | 'redirect_recovery'
  | 'redirect_login'
  | 'profile_error'
  | 'account_deactivated'
  | 'redirect_onboarding'
  | 'redirect_home'
  | 'allow';

export function resolveProtectedRouteAccess(state: ProtectedRouteState): ProtectedRouteDecision {
  if (!state.isConfigured) {
    return 'setup_required';
  }

  if (state.loading || (state.hasUser && state.profileLoading && !state.hasProfile)) {
    return 'loading';
  }

  if (state.isPasswordRecovery && state.pathname !== '/reset-password') {
    return 'redirect_recovery';
  }

  if (!state.hasUser) {
    return 'redirect_login';
  }

  if (!state.hasProfile && state.hasProfileError) {
    return 'profile_error';
  }

  if (state.isProfileInactive || state.isActiveWorkspaceInactive) {
    return 'account_deactivated';
  }

  if (state.workspaceCount === 0 && (state.inviteProcessing || state.profileLoading)) {
    return 'loading';
  }

  if (state.hasProfileError && state.workspaceCount === 0) {
    return 'profile_error';
  }

  if (!state.allowWithoutWorkspace && state.workspaceCount === 0) {
    return 'redirect_onboarding';
  }

  if (state.allowWithoutWorkspace && state.workspaceCount > 0) {
    return 'redirect_home';
  }

  if (state.requireAdmin && !state.isCompanyAdmin) {
    return 'redirect_home';
  }

  return 'allow';
}
