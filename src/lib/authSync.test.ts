import { describe, expect, it, vi } from 'vitest';
import { AuthSyncCoordinator, verifyActivatedOwnerMembership } from '@/lib/authSync';
import { formatInvitationError, resolveProtectedRouteAccess } from '@/lib/onboarding';
import type { WorkspaceMembership } from '@/types/database';

function makeMembership(overrides: Partial<WorkspaceMembership> = {}): WorkspaceMembership {
  return {
    membership_id: '33333333-3333-4333-8333-333333333333',
    company_id: '11111111-1111-4111-8111-111111111111',
    company_name: 'Acme Studio',
    company_slug: 'acme-studio',
    company_timezone: 'Asia/Kolkata',
    company_status: 'active',
    directory_show_email: false,
    role: 'owner',
    status: 'active',
    department: '',
    job_title: '',
    joined_at: '2026-12-03T09:00:00Z',
    plan_key: 'free',
    subscription_status: 'active',
    enabled_modules: ['core_time', 'projects', 'team'],
    ...overrides,
  };
}

describe('verifyActivatedOwnerMembership', () => {
  const companyId = '11111111-1111-4111-8111-111111111111';

  it('succeeds when the refreshed membership exists, is active, and has role owner', () => {
    const owned = makeMembership({ company_id: companyId, status: 'active', role: 'owner' });
    const result = verifyActivatedOwnerMembership(companyId, [owned], null);

    expect(result.ok).toBe(true);
    expect(result.membership).toEqual(owned);
    expect(result.workspaces).toHaveLength(1);
  });

  it('throws loudly when get_my_workspaces fails instead of treating it as empty', () => {
    expect(() =>
      verifyActivatedOwnerMembership(companyId, [], 'Failed to query get_my_workspaces'),
    ).toThrow(/could not verify memberships/i);
  });

  it('throws when newly created company is missing from refreshed memberships', () => {
    const other = makeMembership({
      company_id: '99999999-9999-4999-8999-999999999999',
      company_slug: 'other-co',
    });
    expect(() => verifyActivatedOwnerMembership(companyId, [other], null)).toThrow(
      /membership is not visible yet/i,
    );
  });

  it('throws when membership exists but is not an active owner', () => {
    const inactive = makeMembership({ company_id: companyId, status: 'inactive', role: 'owner' });
    expect(() => verifyActivatedOwnerMembership(companyId, [inactive], null)).toThrow(
      /active Owner/i,
    );

    const nonOwner = makeMembership({ company_id: companyId, status: 'active', role: 'employee' });
    expect(() => verifyActivatedOwnerMembership(companyId, [nonOwner], null)).toThrow(
      /active Owner/i,
    );
  });
});

describe('AuthSyncCoordinator concurrency and stale-response protection', () => {
  it('rejects stale profile load completing after a newer workspace activation', async () => {
    const coordinator = new AuthSyncCoordinator();
    const userId = 'user-1';

    const staleReq = coordinator.beginRequest(userId);
    const activationReq = coordinator.beginRequest(userId);

    // Activation completes first
    expect(coordinator.isCurrent(activationReq.epoch, activationReq.version)).toBe(true);
    // Older loadProfile completes afterwards — must NOT overwrite state
    expect(coordinator.isCurrent(staleReq.epoch, staleReq.version)).toBe(false);
  });

  it('invalidates in-flight profile/activation requests when user signs out or changes', () => {
    const coordinator = new AuthSyncCoordinator();
    const pendingReq = coordinator.beginRequest('user-1');

    expect(coordinator.isCurrent(pendingReq.epoch, pendingReq.version)).toBe(true);

    // Sign out occurs while pendingReq is still awaiting network
    coordinator.invalidateSession();

    expect(coordinator.isSameEpoch(pendingReq.epoch)).toBe(false);
    expect(coordinator.isCurrent(pendingReq.epoch, pendingReq.version)).toBe(false);

    // Signing in as user-2 begins a brand new epoch
    const nextUserReq = coordinator.beginRequest('user-2');
    expect(coordinator.isCurrent(nextUserReq.epoch, nextUserReq.version)).toBe(true);
    expect(coordinator.isCurrent(pendingReq.epoch, pendingReq.version)).toBe(false);
  });

  it('deduplicates concurrent signIn + onAuthStateChange invitation acceptance calls', async () => {
    const coordinator = new AuthSyncCoordinator();
    let resolveRpc!: (val: { error: { message: string } | null }) => void;
    const rpcSpy = vi.fn(
      () =>
        new Promise<{ error: { message: string } | null }>((res) => {
          resolveRpc = res;
        }),
    );

    const call1 = coordinator.acceptInvitationOnce('user-1', 'tok-123', rpcSpy);
    const call2 = coordinator.acceptInvitationOnce('user-1', 'tok-123', rpcSpy);

    expect(rpcSpy).toHaveBeenCalledTimes(1);

    resolveRpc({ error: null });
    const [res1, res2] = await Promise.all([call1, call2]);

    expect(res1).toEqual({ accepted: true, error: null, shouldClearToken: true });
    expect(res2).toEqual({ accepted: true, error: null, shouldClearToken: true });
  });

  it('surfaces invitation errors without clearing pending token until explicit user discard or different user', async () => {
    const coordinator = new AuthSyncCoordinator();
    const wrongEmailRpc = vi.fn().mockResolvedValue({
      error: { message: 'Invitation email does not match the signed-in account.' },
    });

    const firstAttempt = await coordinator.acceptInvitationOnce('wrong-user', 'tok-abc', wrongEmailRpc);
    expect(firstAttempt.accepted).toBe(false);
    expect(firstAttempt.shouldClearToken).toBe(false);
    expect(firstAttempt.error).toMatch(/different email address/i);

    // Subsequent background auth event for the SAME wrong-user + token does not re-spam RPC
    const repeatAttempt = await coordinator.acceptInvitationOnce('wrong-user', 'tok-abc', wrongEmailRpc);
    expect(wrongEmailRpc).toHaveBeenCalledTimes(1);
    expect(repeatAttempt.shouldClearToken).toBe(false);

    // If the user switches to the invited account, the preserved token is retried and accepted
    const invitedRpc = vi.fn().mockResolvedValue({ error: null });
    const invitedAttempt = await coordinator.acceptInvitationOnce('invited-user', 'tok-abc', invitedRpc);
    expect(invitedRpc).toHaveBeenCalledTimes(1);
    expect(invitedAttempt).toEqual({ accepted: true, error: null, shouldClearToken: true });
  });

  it('surfaces rejected network promises cleanly, preserves the token, and allows later retry', async () => {
    const coordinator = new AuthSyncCoordinator();
    const flakyRpc = vi
      .fn()
      .mockRejectedValueOnce(new TypeError('Failed to fetch'))
      .mockResolvedValueOnce({ error: null });

    const networkFailure = await coordinator.acceptInvitationOnce('user-1', 'tok-net', flakyRpc);
    expect(networkFailure.accepted).toBe(false);
    expect(networkFailure.shouldClearToken).toBe(false);
    expect(networkFailure.error).toMatch(/Failed to fetch/i);

    const retryAttempt = await coordinator.acceptInvitationOnce('user-1', 'tok-net', flakyRpc);
    expect(flakyRpc).toHaveBeenCalledTimes(2);
    expect(retryAttempt).toEqual({ accepted: true, error: null, shouldClearToken: true });
  });

  it('formats expired, revoked, invalid, and unverified invitation messages clearly', () => {
    expect(formatInvitationError({ message: 'Invitation is invalid or expired.' })).toMatch(
      /invalid, expired, or has been revoked/i,
    );
    expect(formatInvitationError({ message: 'Email address must be verified before accepting an invitation.' })).toMatch(
      /verify your email/i,
    );
  });

  it('does not redirect an existing-workspace user to onboarding when an invitation fails', () => {
    expect(
      resolveProtectedRouteAccess({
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
        workspaceCount: 1,
        isCompanyAdmin: false,
      }),
    ).toBe('allow');
  });
});
