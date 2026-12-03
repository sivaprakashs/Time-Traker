import { beforeEach, describe, expect, it, vi } from 'vitest';
import {
  formatWorkspaceCreationError,
  getAvailableTimezones,
  resolveProtectedRouteAccess,
  slugifyWorkspaceName,
  validateWorkspaceInput,
  type ProtectedRouteState,
} from '@/lib/onboarding';

const mockRpc = vi.fn();

vi.mock('@/lib/supabase', () => ({
  requireSupabase: () => ({
    rpc: mockRpc,
  }),
}));

import { createCompanyWorkspace } from '@/services/api';

function baseRouteState(overrides: Partial<ProtectedRouteState> = {}): ProtectedRouteState {
  return {
    isConfigured: true,
    loading: false,
    profileLoading: false,
    inviteProcessing: false,
    isPasswordRecovery: false,
    pathname: '/',
    hasUser: true,
    hasProfile: true,
    hasProfileError: false,
    isProfileInactive: false,
    isActiveWorkspaceInactive: false,
    workspaceCount: 0,
    isCompanyAdmin: false,
    allowWithoutWorkspace: false,
    requireAdmin: false,
    ...overrides,
  };
}

describe('onboarding routing access control', () => {
  it('redirects authenticated zero-workspace users from app pages to /onboarding', () => {
    for (const pathname of ['/', '/tracker', '/reports', '/projects', '/team', '/settings']) {
      expect(resolveProtectedRouteAccess(baseRouteState({ pathname, workspaceCount: 0 }))).toBe(
        'redirect_onboarding',
      );
    }
  });

  it('allows zero-workspace users on /onboarding without redirecting in a loop', () => {
    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/onboarding',
          workspaceCount: 0,
          allowWithoutWorkspace: true,
        }),
      ),
    ).toBe('allow');
  });

  it('redirects users who already have a workspace away from /onboarding to /', () => {
    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/onboarding',
          workspaceCount: 1,
          allowWithoutWorkspace: true,
        }),
      ),
    ).toBe('redirect_home');
  });

  it('allows users with an active workspace to access normal and admin routes appropriately', () => {
    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/',
          workspaceCount: 1,
          isCompanyAdmin: false,
        }),
      ),
    ).toBe('allow');

    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/team',
          workspaceCount: 1,
          requireAdmin: true,
          isCompanyAdmin: false,
        }),
      ),
    ).toBe('redirect_home');

    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/team',
          workspaceCount: 1,
          requireAdmin: true,
          isCompanyAdmin: true,
        }),
      ),
    ).toBe('allow');
  });

  it('holds invited users in loading state while invitation acceptance is still in progress', () => {
    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/',
          workspaceCount: 0,
          inviteProcessing: true,
        }),
      ),
    ).toBe('loading');
  });

  it('preserves auth, password recovery, profile error, and deactivation precedence', () => {
    expect(resolveProtectedRouteAccess(baseRouteState({ isConfigured: false }))).toBe('setup_required');
    expect(resolveProtectedRouteAccess(baseRouteState({ hasUser: false }))).toBe('redirect_login');
    expect(
      resolveProtectedRouteAccess(baseRouteState({ isPasswordRecovery: true, pathname: '/onboarding' })),
    ).toBe('redirect_recovery');
    expect(
      resolveProtectedRouteAccess(baseRouteState({ hasProfile: false, hasProfileError: true })),
    ).toBe('profile_error');
    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/',
          hasProfile: true,
          hasProfileError: true,
          workspaceCount: 0,
        }),
      ),
    ).toBe('profile_error');
    expect(
      resolveProtectedRouteAccess(
        baseRouteState({
          pathname: '/onboarding',
          hasProfile: true,
          hasProfileError: true,
          workspaceCount: 0,
          allowWithoutWorkspace: true,
        }),
      ),
    ).toBe('profile_error');
    expect(resolveProtectedRouteAccess(baseRouteState({ isProfileInactive: true }))).toBe(
      'account_deactivated',
    );
  });
});

describe('workspace slug generation and form validation', () => {
  it('generates clean lowercase slugs from company names', () => {
    expect(slugifyWorkspaceName('Acme Studio & Labs!')).toBe('acme-studio-labs');
    expect(slugifyWorkspaceName('  Café   North 2026  ')).toBe('cafe-north-2026');
    expect(slugifyWorkspaceName('---Tymvex---')).toBe('tymvex');
  });

  it('validates workspace name, slug format, reserved slug, and timezone', () => {
    expect(
      validateWorkspaceInput({
        name: 'Acme Studio',
        slug: 'acme-studio',
        timezone: 'Asia/Kolkata',
      }),
    ).toEqual({ valid: true, errors: {} });

    const invalid = validateWorkspaceInput({
      name: 'A',
      slug: 'tymvex-internal',
      timezone: 'Invalid/Zone',
    });
    expect(invalid.valid).toBe(false);
    expect(invalid.errors.name).toBeDefined();
    expect(invalid.errors.slug).toContain('reserved');
    expect(invalid.errors.timezone).toBeDefined();

    const badSlug = validateWorkspaceInput({
      name: 'Acme Studio',
      slug: 'Acme_Studio!',
      timezone: 'Asia/Kolkata',
    });
    expect(badSlug.valid).toBe(false);
    expect(badSlug.errors.slug).toBeDefined();
  });

  it('defaults available timezones list with Asia/Kolkata first', () => {
    const zones = getAvailableTimezones();
    expect(zones[0]).toBe('Asia/Kolkata');
  });
});

describe('createCompanyWorkspace RPC integration', () => {
  const validMockCompany = {
    id: '11111111-1111-4111-8111-111111111111',
    name: 'Acme Studio',
    slug: 'acme-studio',
    owner_user_id: '22222222-2222-4222-8222-222222222222',
    status: 'active' as const,
    timezone: 'Asia/Kolkata',
    directory_show_email: false,
    created_at: '2026-12-03T09:00:00Z',
    updated_at: '2026-12-03T09:00:00Z',
  };

  beforeEach(() => {
    mockRpc.mockReset();
  });

  it('calls create_company_workspace with exact parameter names and returns the created company', async () => {
    mockRpc.mockResolvedValueOnce({ data: validMockCompany, error: null });

    const created = await createCompanyWorkspace({
      name: '  Acme Studio  ',
      slug: ' ACME-STUDIO ',
      timezone: 'Asia/Kolkata',
    });

    expect(mockRpc).toHaveBeenCalledTimes(1);
    expect(mockRpc).toHaveBeenCalledWith('create_company_workspace', {
      p_name: 'Acme Studio',
      p_slug: 'acme-studio',
      p_timezone: 'Asia/Kolkata',
    });
    expect(created).toEqual(validMockCompany);
  });

  it('maps duplicate slug, unverified email, network, and empty-response errors cleanly', async () => {
    mockRpc.mockResolvedValueOnce({
      data: null,
      error: { code: '23505', message: 'duplicate key value violates unique constraint "companies_slug_key"' },
    });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/already taken/i);

    mockRpc.mockResolvedValueOnce({
      data: null,
      error: { message: 'Email address must be verified before creating a workspace.' },
    });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/verify your email/i);

    mockRpc.mockResolvedValueOnce({
      data: null,
      error: { message: 'TypeError: Failed to fetch' },
    });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/Network error/i);

    mockRpc.mockResolvedValueOnce({ data: null, error: null });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/unexpected or malformed response/i);

    mockRpc.mockResolvedValueOnce({ data: [validMockCompany], error: null });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/unexpected or malformed response/i);

    mockRpc.mockResolvedValueOnce({ data: '11111111-1111-4111-8111-111111111111', error: null });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/unexpected or malformed response/i);

    mockRpc.mockResolvedValueOnce({
      data: { ...validMockCompany, id: 'not-a-valid-uuid' },
      error: null,
    });
    await expect(
      createCompanyWorkspace({ name: 'Acme', slug: 'acme', timezone: 'Asia/Kolkata' }),
    ).rejects.toThrow(/invalid company ID/i);

    expect(
      formatWorkspaceCreationError({ message: 'Workspace slug "tymvex-internal" is reserved for internal system provisioning.' }),
    ).toMatch(/reserved/i);
  });
});
