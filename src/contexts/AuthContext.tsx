import React, { createContext, useCallback, useContext, useEffect, useMemo, useRef, useState } from 'react';
import type { Session, User } from '@supabase/supabase-js';
import { isSupabaseConfigured, supabase } from '@/lib/supabase';
import {
  AuthSyncCoordinator,
  verifyActivatedOwnerMembership,
  type ProfileLoadSnapshot,
} from '@/lib/authSync';
import { setActiveCompanyContext } from '@/services/api';
import type { Profile, WorkspaceMembership, WorkspaceRole } from '@/types/database';

const ACTIVE_COMPANY_STORAGE_KEY = 'tymvex.active_company_id';
const PENDING_INVITE_STORAGE_KEY = 'tymvex.pending_invite_token';

function capturePendingInviteTokenFromUrl(): string | null {
  try {
    const urlToken = new URLSearchParams(window.location.search).get('invite')?.trim();
    if (urlToken) {
      window.localStorage.setItem(PENDING_INVITE_STORAGE_KEY, urlToken);
      return urlToken;
    }
    return window.localStorage.getItem(PENDING_INVITE_STORAGE_KEY);
  } catch {
    return null;
  }
}

interface AuthContextValue {
  session: Session | null;
  user: User | null;
  profile: Profile | null;
  workspaces: WorkspaceMembership[];
  activeWorkspace: WorkspaceMembership | null;
  activeCompanyId: string | null;
  activeRole: WorkspaceRole | null;
  isCompanyAdmin: boolean;
  switchWorkspace: (companyId: string) => void;
  activateWorkspace: (companyId: string) => Promise<void>;
  loading: boolean;
  profileLoading: boolean;
  profileError: string | null;
  inviteProcessing: boolean;
  inviteError: string | null;
  clearInviteError: () => void;
  isConfigured: boolean;
  isPasswordRecovery: boolean;
  serverClockOffsetMs: number;
  getServerNowMs: () => number;
  signIn: (email: string, password: string) => Promise<{ error: string | null }>;
  signUp: (params: {
    email: string;
    password: string;
    fullName: string;
    inviteToken?: string;
  }) => Promise<{ error: string | null; needsEmailVerification: boolean }>;
  resendVerification: (email: string, inviteToken?: string) => Promise<{ error: string | null }>;
  sendPasswordReset: (email: string) => Promise<{ error: string | null }>;
  updatePassword: (newPassword: string) => Promise<{ error: string | null }>;
  signOut: () => Promise<void>;
  refreshProfile: () => Promise<void>;
  clearPasswordRecovery: () => void;
}

const AuthContext = createContext<AuthContextValue | null>(null);

export function AuthProvider({ children }: { children: React.ReactNode }) {
  const [session, setSession] = useState<Session | null>(null);
  const [user, setUser] = useState<User | null>(null);
  const [profile, setProfile] = useState<Profile | null>(null);
  const [workspaces, setWorkspaces] = useState<WorkspaceMembership[]>([]);
  const [selectedCompanyId, setSelectedCompanyId] = useState<string | null>(() => {
    try {
      return window.localStorage.getItem(ACTIVE_COMPANY_STORAGE_KEY);
    } catch {
      return null;
    }
  });
  const [loading, setLoading] = useState<boolean>(true);
  const [profileLoading, setProfileLoading] = useState<boolean>(false);
  const [profileError, setProfileError] = useState<string | null>(null);
  const [inviteProcessing, setInviteProcessing] = useState<boolean>(() =>
    Boolean(capturePendingInviteTokenFromUrl()),
  );
  const [inviteError, setInviteError] = useState<string | null>(null);
  const [isPasswordRecovery, setIsPasswordRecovery] = useState<boolean>(false);
  const [serverClockOffsetMs, setServerClockOffsetMs] = useState<number>(0);

  const loadedUserIdRef = useRef<string | null>(null);
  const selectedCompanyIdRef = useRef<string | null>(selectedCompanyId);

  useEffect(() => {
    selectedCompanyIdRef.current = selectedCompanyId;
  }, [selectedCompanyId]);

  const syncCoordinatorRef = useRef<AuthSyncCoordinator | null>(null);
  const getCoordinator = useCallback(() => {
    if (!syncCoordinatorRef.current) {
      syncCoordinatorRef.current = new AuthSyncCoordinator();
    }
    return syncCoordinatorRef.current;
  }, []);

  const activeWorkspace = useMemo(() => {
    if (workspaces.length === 0) return null;
    const matched = selectedCompanyId
      ? workspaces.find((w) => w.company_id === selectedCompanyId)
      : undefined;
    return matched ?? workspaces[0];
  }, [selectedCompanyId, workspaces]);

  const activeCompanyId = activeWorkspace?.company_id ?? null;
  const activeRole: WorkspaceRole | null = activeWorkspace?.role ?? null;
  const isCompanyAdmin =
    activeRole === 'owner' ||
    activeRole === 'admin' ||
    (workspaces.length === 0 && profile?.role === 'admin');

  useEffect(() => {
    setActiveCompanyContext(activeCompanyId);
  }, [activeCompanyId]);

  const switchWorkspace = useCallback(
    (companyId: string) => {
      const target = workspaces.find((w) => w.company_id === companyId);
      if (!target) return;
      setActiveCompanyContext(target.company_id);
      selectedCompanyIdRef.current = target.company_id;
      setSelectedCompanyId(target.company_id);
      try {
        window.localStorage.setItem(ACTIVE_COMPANY_STORAGE_KEY, target.company_id);
      } catch {
        // Ignore storage restrictions
      }
    },
    [workspaces],
  );

  const syncServerClock = useCallback(async () => {
    if (!supabase) return;
    try {
      const t0 = Date.now();
      const { data, error } = await supabase.rpc('get_server_now');
      const t1 = Date.now();
      if (!error && typeof data === 'string') {
        const serverMs = new Date(data).getTime();
        const clientMidMs = Math.round((t0 + t1) / 2);
        setServerClockOffsetMs(serverMs - clientMidMs);
      }
    } catch {
      // Fallback to 0 offset if RPC unavailable
    }
  }, []);

  const acceptPendingInviteIfVerified = useCallback(
    async (authUser: User | null, epoch: number) => {
      const coordinator = getCoordinator();
      const token = capturePendingInviteTokenFromUrl();
      if (!supabase || !token) {
        if (coordinator.isSameEpoch(epoch)) {
          setInviteProcessing(false);
        }
        return;
      }
      if (!authUser?.email_confirmed_at) {
        if (coordinator.isSameEpoch(epoch)) {
          setInviteProcessing(false);
        }
        return;
      }

      if (coordinator.isSameEpoch(epoch)) {
        setInviteProcessing(true);
      }

      try {
        const result = await coordinator.acceptInvitationOnce(authUser.id, token, (t) =>
          supabase!.rpc('accept_company_invitation', { p_token: t }),
        );

        if (!coordinator.isSameEpoch(epoch)) {
          return;
        }

        if (result.shouldClearToken) {
          try {
            window.localStorage.removeItem(PENDING_INVITE_STORAGE_KEY);
          } catch {
            // Ignore storage error
          }
          setInviteError(null);
        } else if (result.error) {
          setInviteError(result.error);
        }
      } finally {
        if (coordinator.isSameEpoch(epoch)) {
          setInviteProcessing(false);
        }
      }
    },
    [getCoordinator],
  );

  const fetchProfileAndWorkspaces = useCallback(
    async (userId: string, epoch: number): Promise<ProfileLoadSnapshot> => {
      if (!supabase) {
        return {
          profile: null,
          workspaces: [],
          error: null,
          workspacesError: null,
        };
      }

      const {
        data: { user: currentUser },
      } = await supabase.auth.getUser();
      if (!getCoordinator().isSameEpoch(epoch)) {
        return {
          profile: null,
          workspaces: [],
          error: null,
          workspacesError: null,
        };
      }

      if (currentUser && currentUser.id === userId) {
        await acceptPendingInviteIfVerified(currentUser, epoch);
      }

      if (!getCoordinator().isSameEpoch(epoch)) {
        return {
          profile: null,
          workspaces: [],
          error: null,
          workspacesError: null,
        };
      }

      const [profileRes, workspacesRes] = await Promise.all([
        supabase.from('profiles').select('*').eq('id', userId).maybeSingle(),
        supabase.rpc('get_my_workspaces'),
      ]);

      if (profileRes.error) {
        console.error('Failed to load user profile:', profileRes.error.message);
        return {
          profile: null,
          workspaces: [],
          error: profileRes.error.message,
          workspacesError: null,
        };
      }

      if (!profileRes.data) {
        return {
          profile: null,
          workspaces: [],
          error: 'User profile was not found. Please contact your administrator.',
          workspacesError: null,
        };
      }

      if (workspacesRes.error) {
        console.error('Failed to load user workspaces:', workspacesRes.error.message);
        return {
          profile: profileRes.data as Profile,
          workspaces: [],
          error: null,
          workspacesError: workspacesRes.error.message,
        };
      }

      const workspaceList = Array.isArray(workspacesRes.data)
        ? (workspacesRes.data as WorkspaceMembership[])
        : [];

      return {
        profile: profileRes.data as Profile,
        workspaces: workspaceList,
        error: null,
        workspacesError: null,
      };
    },
    [acceptPendingInviteIfVerified, getCoordinator],
  );

  const syncUserContext = useCallback(
    async (userId: string, showSpinner: boolean) => {
      const coordinator = getCoordinator();
      const { epoch, version } = coordinator.beginRequest(userId);

      if (showSpinner) {
        setProfileLoading(true);
      }
      setProfileError(null);

      try {
        const [snapshot] = await Promise.all([
          fetchProfileAndWorkspaces(userId, epoch),
          syncServerClock(),
        ]);

        if (!coordinator.isCurrent(epoch, version)) {
          return;
        }

        if (snapshot.error || !snapshot.profile) {
          loadedUserIdRef.current = null;
          setProfile(null);
          setWorkspaces([]);
          setActiveCompanyContext(null);
          setProfileError(snapshot.error);
          return;
        }

        loadedUserIdRef.current = userId;
        setProfile(snapshot.profile);

        if (snapshot.workspacesError) {
          setProfileError((prev) => prev ?? snapshot.workspacesError);
          return;
        }

        setProfileError(null);
        setWorkspaces(snapshot.workspaces);

        if (snapshot.workspaces.length > 0) {
          let preferredId: string | null = selectedCompanyIdRef.current;
          if (!preferredId) {
            try {
              preferredId = window.localStorage.getItem(ACTIVE_COMPANY_STORAGE_KEY);
            } catch {
              preferredId = null;
            }
          }
          const nextActive =
            (preferredId && snapshot.workspaces.find((w) => w.company_id === preferredId)) ||
            snapshot.workspaces[0];
          setActiveCompanyContext(nextActive.company_id);
        } else {
          setActiveCompanyContext(null);
        }
      } finally {
        if (coordinator.isCurrent(epoch, version)) {
          setProfileLoading(false);
        }
      }
    },
    [fetchProfileAndWorkspaces, getCoordinator, syncServerClock],
  );

  const refreshProfile = useCallback(async () => {
    if (!user) return;
    await syncUserContext(user.id, false);
  }, [syncUserContext, user]);

  const activateWorkspace = useCallback(
    async (companyId: string) => {
      if (!supabase || !user) {
        throw new Error('Authentication required to activate workspace.');
      }

      const coordinator = getCoordinator();
      const { epoch, version } = coordinator.beginRequest(user.id);
      setProfileError(null);

      try {
        const snapshot = await fetchProfileAndWorkspaces(user.id, epoch);

        if (!coordinator.isCurrent(epoch, version)) {
          throw new Error('Session changed while activating your workspace. Please try again.');
        }

        if (snapshot.error || !snapshot.profile) {
          throw new Error(snapshot.error || 'Unable to load account profile during activation.');
        }

        const verified = verifyActivatedOwnerMembership(
          companyId,
          snapshot.workspaces,
          snapshot.workspacesError,
        );

        loadedUserIdRef.current = user.id;
        setProfile(snapshot.profile);
        setProfileError(null);
        setWorkspaces(verified.workspaces);
        setActiveCompanyContext(companyId);
        selectedCompanyIdRef.current = companyId;
        setSelectedCompanyId(companyId);
        try {
          window.localStorage.setItem(ACTIVE_COMPANY_STORAGE_KEY, companyId);
        } catch {
          // Ignore storage restrictions
        }
      } finally {
        if (coordinator.isCurrent(epoch, version)) {
          setProfileLoading(false);
        }
      }
    },
    [fetchProfileAndWorkspaces, getCoordinator, user],
  );

  const clearInviteError = useCallback(() => {
    setInviteError(null);
    getCoordinator().clearFailedInvites();
    try {
      window.localStorage.removeItem(PENDING_INVITE_STORAGE_KEY);
    } catch {
      // Ignore storage error
    }
  }, [getCoordinator]);

  useEffect(() => {
    if (!isSupabaseConfigured || !supabase) {
      setLoading(false);
      return;
    }

    let active = true;
    const coordinator = getCoordinator();

    const init = async () => {
      try {
        const {
          data: { session: currentSession },
        } = await supabase!.auth.getSession();

        if (!active) return;
        setSession(currentSession);
        setUser(currentSession?.user ?? null);

        if (currentSession?.user) {
          capturePendingInviteTokenFromUrl();
          await syncUserContext(currentSession.user.id, true);
        } else {
          coordinator.invalidateSession();
          setInviteProcessing(false);
        }
      } finally {
        if (active) setLoading(false);
      }
    };

    void init();

    const {
      data: { subscription },
    } = supabase.auth.onAuthStateChange((event, nextSession) => {
      if (!active) return;
      if (event === 'PASSWORD_RECOVERY') {
        setIsPasswordRecovery(true);
      }

      setSession(nextSession);
      setUser(nextSession?.user ?? null);

      if (nextSession?.user) {
        capturePendingInviteTokenFromUrl();
        const userChanged = loadedUserIdRef.current !== nextSession.user.id;
        void syncUserContext(nextSession.user.id, userChanged);
      } else {
        coordinator.invalidateSession();
        loadedUserIdRef.current = null;
        setActiveCompanyContext(null);
        setWorkspaces([]);
        setProfile(null);
        setProfileError(null);
        setProfileLoading(false);
        setInviteProcessing(false);
        setInviteError(null);
      }
    });

    return () => {
      active = false;
      subscription.unsubscribe();
    };
  }, [getCoordinator, syncUserContext]);

  const getServerNowMs = useCallback(
    () => Date.now() + serverClockOffsetMs,
    [serverClockOffsetMs],
  );

  const signIn = async (email: string, password: string) => {
    if (!supabase) return { error: 'Supabase is not configured.' };
    const { data, error } = await supabase.auth.signInWithPassword({
      email: email.trim(),
      password,
    });
    if (error) {
      return { error: error.message };
    }
    if (data.user) {
      await syncUserContext(data.user.id, true);
    }
    return { error: null };
  };

  const signUp = async ({
    email,
    password,
    fullName,
    inviteToken,
  }: {
    email: string;
    password: string;
    fullName: string;
    inviteToken?: string;
  }) => {
    if (!supabase) {
      return { error: 'Supabase is not configured.', needsEmailVerification: false };
    }
    const cleanToken = inviteToken?.trim();
    if (cleanToken) {
      try {
        window.localStorage.setItem(PENDING_INVITE_STORAGE_KEY, cleanToken);
      } catch {
        // Ignore storage error
      }
    }
    const redirectUrl = cleanToken
      ? `${window.location.origin}/login?invite=${encodeURIComponent(cleanToken)}`
      : `${window.location.origin}/login`;

    const { data, error } = await supabase.auth.signUp({
      email: email.trim(),
      password,
      options: {
        data: {
          full_name: fullName.trim(),
        },
        emailRedirectTo: redirectUrl,
      },
    });
    if (error) {
      return { error: error.message, needsEmailVerification: false };
    }
    const needsEmailVerification = !data.session;
    return { error: null, needsEmailVerification };
  };

  const resendVerification = async (email: string, inviteToken?: string) => {
    if (!supabase) return { error: 'Supabase is not configured.' };
    let cleanToken = inviteToken?.trim();
    if (!cleanToken) {
      try {
        cleanToken = window.localStorage.getItem(PENDING_INVITE_STORAGE_KEY) ?? undefined;
      } catch {
        cleanToken = undefined;
      }
    }
    const redirectUrl = cleanToken
      ? `${window.location.origin}/login?invite=${encodeURIComponent(cleanToken)}`
      : `${window.location.origin}/login`;
    const { error } = await supabase.auth.resend({
      type: 'signup',
      email: email.trim(),
      options: {
        emailRedirectTo: redirectUrl,
      },
    });
    return { error: error ? error.message : null };
  };

  const sendPasswordReset = async (email: string) => {
    if (!supabase) return { error: 'Supabase is not configured.' };
    const { error } = await supabase.auth.resetPasswordForEmail(email.trim(), {
      redirectTo: `${window.location.origin}/reset-password`,
    });
    return { error: error ? error.message : null };
  };

  const updatePassword = async (newPassword: string) => {
    if (!supabase) return { error: 'Supabase is not configured.' };
    const { error } = await supabase.auth.updateUser({ password: newPassword });
    if (!error) {
      setIsPasswordRecovery(false);
    }
    return { error: error ? error.message : null };
  };

  const signOut = async () => {
    if (!supabase) return;
    getCoordinator().invalidateSession();
    await supabase.auth.signOut();
    loadedUserIdRef.current = null;
    setActiveCompanyContext(null);
    setWorkspaces([]);
    setProfile(null);
    setProfileError(null);
    setProfileLoading(false);
    setInviteProcessing(false);
    setInviteError(null);
    setSession(null);
    setUser(null);
  };

  const clearPasswordRecovery = () => setIsPasswordRecovery(false);

  return (
    <AuthContext.Provider
      value={{
        session,
        user,
        profile,
        workspaces,
        activeWorkspace,
        activeCompanyId,
        activeRole,
        isCompanyAdmin,
        switchWorkspace,
        activateWorkspace,
        loading,
        profileLoading,
        profileError,
        inviteProcessing,
        inviteError,
        clearInviteError,
        isConfigured: isSupabaseConfigured,
        isPasswordRecovery,
        serverClockOffsetMs,
        getServerNowMs,
        signIn,
        signUp,
        resendVerification,
        sendPasswordReset,
        updatePassword,
        signOut,
        refreshProfile,
        clearPasswordRecovery,
      }}
    >
      {children}
    </AuthContext.Provider>
  );
}

export function useAuth() {
  const ctx = useContext(AuthContext);
  if (!ctx) throw new Error('useAuth must be used within AuthProvider');
  return ctx;
}
