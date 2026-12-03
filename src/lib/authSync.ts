import { formatInvitationError } from '@/lib/onboarding';
import type { Profile, WorkspaceMembership } from '@/types/database';

export interface InviteRpcResult {
  error: { message: string } | null;
}

export interface InviteAcceptanceResult {
  accepted: boolean;
  error: string | null;
  shouldClearToken: boolean;
}

export interface ProfileLoadSnapshot {
  profile: Profile | null;
  workspaces: WorkspaceMembership[];
  error: string | null;
  workspacesError: string | null;
}

export interface ActivationVerificationResult {
  ok: true;
  membership: WorkspaceMembership;
  workspaces: WorkspaceMembership[];
}

/**
 * Coordinates async AuthContext synchronization so:
 * - Concurrent signIn() and onAuthStateChange() calls do not invoke
 *   accept_company_invitation twice for the same user+token pair.
 * - Stale loadProfile() requests from earlier epochs/versions cannot
 *   overwrite newer workspace or session state.
 * - Signed-out sessions invalidate any in-flight profile/activation calls.
 */
export class AuthSyncCoordinator {
  private epoch = 0;
  private version = 0;
  private activeUserId: string | null = null;
  private inFlightInvites = new Map<string, Promise<InviteAcceptanceResult>>();
  private failedInviteKeys = new Set<string>();

  getCurrentEpoch(): number {
    return this.epoch;
  }

  getCurrentVersion(): number {
    return this.version;
  }

  beginRequest(userId: string): { epoch: number; version: number } {
    if (this.activeUserId !== userId) {
      this.epoch += 1;
      this.activeUserId = userId;
    }
    this.version += 1;
    return { epoch: this.epoch, version: this.version };
  }

  invalidateSession(): number {
    this.epoch += 1;
    this.version += 1;
    this.activeUserId = null;
    this.inFlightInvites.clear();
    this.failedInviteKeys.clear();
    return this.epoch;
  }

  isCurrent(epoch: number, version: number): boolean {
    return this.epoch === epoch && this.version === version;
  }

  isSameEpoch(epoch: number): boolean {
    return this.epoch === epoch;
  }

  clearFailedInvites(): void {
    this.failedInviteKeys.clear();
  }

  async acceptInvitationOnce(
    userId: string,
    token: string,
    callRpc: (token: string) => PromiseLike<InviteRpcResult>,
  ): Promise<InviteAcceptanceResult> {
    const key = `${userId}:${token}`;

    const existing = this.inFlightInvites.get(key);
    if (existing) {
      return existing;
    }

    if (this.failedInviteKeys.has(key)) {
      return {
        accepted: false,
        error: null,
        shouldClearToken: false,
      };
    }

    const promise = (async (): Promise<InviteAcceptanceResult> => {
      try {
        const { error } = await callRpc(token);
        if (!error) {
          this.failedInviteKeys.delete(key);
          return {
            accepted: true,
            error: null,
            shouldClearToken: true,
          };
        }

        this.failedInviteKeys.add(key);
        return {
          accepted: false,
          error: formatInvitationError(error),
          shouldClearToken: false,
        };
      } catch (err) {
        return {
          accepted: false,
          error: formatInvitationError(err),
          shouldClearToken: false,
        };
      } finally {
        this.inFlightInvites.delete(key);
      }
    })();

    this.inFlightInvites.set(key, promise);
    return promise;
  }
}

export function verifyActivatedOwnerMembership(
  companyId: string,
  workspaces: WorkspaceMembership[],
  workspacesError: string | null,
): ActivationVerificationResult {
  if (workspacesError) {
    throw new Error(
      `Your workspace was created, but we could not verify memberships: ${workspacesError}`,
    );
  }

  const membership = workspaces.find((w) => w.company_id === companyId);
  if (!membership) {
    throw new Error(
      'Your workspace was created, but its membership is not visible yet. Please retry activating the workspace.',
    );
  }

  if (membership.status !== 'active' || membership.role !== 'owner') {
    throw new Error(
      'Workspace membership could not be verified as an active Owner. Please retry.',
    );
  }

  return {
    ok: true,
    membership,
    workspaces,
  };
}
