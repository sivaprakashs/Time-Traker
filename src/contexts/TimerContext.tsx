import React, { createContext, useCallback, useContext, useEffect, useRef, useState } from 'react';
import { useAuth } from '@/contexts/AuthContext';
import {
  STOP_BLOCKED_BY_BREAK_MESSAGE,
  computeBreakElapsedSeconds,
  findActiveBreakSession,
  invokeEndBreakRpc,
  invokeStartBreakRpc,
  isBreakBlockingStop,
  subscribeToTimerRealtime,
} from '@/lib/breaks';
import { supabase } from '@/lib/supabase';
import { TIME_ENTRY_SELECT } from '@/services/api';
import { computeEffectiveSeconds } from '@/lib/timezone';
import type { BreakCategory, BreakSession, TimeEntryWithRelations } from '@/types/database';

interface TimerContextValue {
  activeTimer: TimeEntryWithRelations | null;
  activeBreak: BreakSession | null;
  entryBreaks: BreakSession[];
  isOnBreak: boolean;
  elapsedSeconds: number;
  breakElapsedSeconds: number;
  loading: boolean;
  mutating: boolean;
  refreshActiveTimer: () => Promise<void>;
  startTimer: (params: {
    projectId: string | null;
    taskId?: string | null;
    description?: string;
  }) => Promise<TimeEntryWithRelations>;
  startBreak: (params?: {
    category?: BreakCategory;
    notes?: string;
  }) => Promise<TimeEntryWithRelations>;
  endBreak: (breakId?: string | null) => Promise<TimeEntryWithRelations>;
  pauseTimer: () => Promise<TimeEntryWithRelations>;
  resumeTimer: () => Promise<TimeEntryWithRelations>;
  stopTimer: (overrides?: {
    description?: string;
    projectId?: string | null;
    taskId?: string | null;
  }) => Promise<TimeEntryWithRelations>;
  updateActiveDetails: (patch: {
    description?: string;
    project_id?: string | null;
    task_id?: string | null;
  }) => Promise<void>;
}

const TimerContext = createContext<TimerContextValue | null>(null);

const TIMER_SELECT = TIME_ENTRY_SELECT;

export function TimerProvider({ children }: { children: React.ReactNode }) {
  const { user, profile, activeCompanyId, activeWorkspace, getServerNowMs } = useAuth();
  const [activeTimer, setActiveTimer] = useState<TimeEntryWithRelations | null>(null);
  const [activeBreak, setActiveBreak] = useState<BreakSession | null>(null);
  const [entryBreaks, setEntryBreaks] = useState<BreakSession[]>([]);
  const [elapsedSeconds, setElapsedSeconds] = useState<number>(0);
  const [breakElapsedSeconds, setBreakElapsedSeconds] = useState<number>(0);
  const [loading, setLoading] = useState<boolean>(false);
  const [mutating, setMutating] = useState<boolean>(false);
  const mutatingRef = useRef<boolean>(false);

  const isMemberActive = activeWorkspace
    ? activeWorkspace.status === 'active'
    : profile?.status === 'active';

  const applyTimerSnapshot = useCallback(
    (entry: TimeEntryWithRelations | null, breaks: BreakSession[]) => {
      const nowMs = getServerNowMs();
      const openBreak = entry ? findActiveBreakSession(breaks) : null;
      const hydratedEntry = entry ? { ...entry, break_sessions: breaks } : null;
      setActiveTimer(hydratedEntry);
      setEntryBreaks(entry ? breaks : []);
      setActiveBreak(openBreak);
      setElapsedSeconds(hydratedEntry ? computeEffectiveSeconds(hydratedEntry, nowMs) : 0);
      setBreakElapsedSeconds(openBreak ? computeBreakElapsedSeconds(openBreak, nowMs) : 0);
    },
    [getServerNowMs],
  );

  const fetchBreaksForEntry = useCallback(async (timeEntryId: string): Promise<BreakSession[]> => {
    if (!supabase) return [];
    const { data, error } = await supabase
      .from('break_sessions')
      .select('*')
      .eq('time_entry_id', timeEntryId)
      .is('deleted_at', null)
      .order('started_at', { ascending: true });

    if (error) {
      console.error('Failed to fetch break sessions:', error.message);
      return [];
    }
    return (data ?? []) as BreakSession[];
  }, []);

  const fetchActiveTimer = useCallback(async () => {
    if (!supabase || !user || !isMemberActive) {
      applyTimerSnapshot(null, []);
      return;
    }
    setLoading(true);
    try {
      let query = supabase
        .from('time_entries')
        .select(TIMER_SELECT)
        .eq('user_id', user.id)
        .is('deleted_at', null)
        .in('status', ['running', 'paused']);

      if (activeCompanyId) {
        query = query.eq('company_id', activeCompanyId);
      }

      const { data, error } = await query.maybeSingle();

      if (error) {
        console.error('Failed to fetch active timer:', error.message);
        return;
      }

      const entry = (data as TimeEntryWithRelations | null) ?? null;
      if (!entry) {
        applyTimerSnapshot(null, []);
        return;
      }

      const breaks = await fetchBreaksForEntry(entry.id);
      applyTimerSnapshot(entry, breaks);
    } finally {
      setLoading(false);
    }
  }, [activeCompanyId, applyTimerSnapshot, fetchBreaksForEntry, isMemberActive, user]);

  useEffect(() => {
    void fetchActiveTimer();
  }, [fetchActiveTimer]);

  // Realtime sync across tabs/sessions for this user's active timer and break_sessions
  useEffect(() => {
    if (!supabase || !user) return;
    return subscribeToTimerRealtime(supabase, user.id, () => {
      void fetchActiveTimer();
    });
  }, [fetchActiveTimer, user]);

  // Always recompute work elapsed seconds from saved timestamps, never increment blindly
  useEffect(() => {
    if (!activeTimer) {
      setElapsedSeconds(0);
      return;
    }

    const syncTick = () => {
      setElapsedSeconds(computeEffectiveSeconds(activeTimer, getServerNowMs()));
    };

    syncTick();

    if (activeTimer.status !== 'running') {
      return;
    }

    const interval = window.setInterval(syncTick, 1000);
    const onVisibility = () => {
      if (document.visibilityState === 'visible') syncTick();
    };
    document.addEventListener('visibilitychange', onVisibility);
    window.addEventListener('focus', syncTick);

    return () => {
      window.clearInterval(interval);
      document.removeEventListener('visibilitychange', onVisibility);
      window.removeEventListener('focus', syncTick);
    };
  }, [activeTimer, getServerNowMs]);

  // Always recompute active break elapsed seconds from server-synced timestamps
  useEffect(() => {
    if (!activeBreak || activeBreak.ended_at !== null) {
      return;
    }

    const syncBreakTick = () => {
      setBreakElapsedSeconds(computeBreakElapsedSeconds(activeBreak, getServerNowMs()));
    };

    const interval = window.setInterval(syncBreakTick, 1000);
    const onVisibility = () => {
      if (document.visibilityState === 'visible') syncBreakTick();
    };
    document.addEventListener('visibilitychange', onVisibility);
    window.addEventListener('focus', syncBreakTick);

    return () => {
      window.clearInterval(interval);
      document.removeEventListener('visibilitychange', onVisibility);
      window.removeEventListener('focus', syncBreakTick);
    };
  }, [activeBreak, getServerNowMs]);

  const hydrateEntryById = async (
    id: string,
  ): Promise<{ entry: TimeEntryWithRelations; breaks: BreakSession[] }> => {
    if (!supabase) throw new Error('Supabase is not configured');
    const [{ data, error }, breaks] = await Promise.all([
      supabase.from('time_entries').select(TIMER_SELECT).eq('id', id).single(),
      fetchBreaksForEntry(id),
    ]);
    if (error) throw new Error(error.message);
    const entry = { ...(data as TimeEntryWithRelations), break_sessions: breaks };
    return { entry, breaks };
  };

  const runExclusiveMutation = async <T,>(task: () => Promise<T>): Promise<T> => {
    if (mutatingRef.current) {
      throw new Error('Another timer update is already in progress.');
    }
    mutatingRef.current = true;
    setMutating(true);
    try {
      return await task();
    } finally {
      mutatingRef.current = false;
      setMutating(false);
    }
  };

  const startTimer = async ({
    projectId,
    taskId = null,
    description = '',
  }: {
    projectId: string | null;
    taskId?: string | null;
    description?: string;
  }) => {
    if (!supabase) throw new Error('Supabase is not configured');
    return runExclusiveMutation(async () => {
      if (!supabase) throw new Error('Supabase is not configured');
      const { data, error } = await supabase.rpc('start_timer', {
        p_project_id: projectId,
        p_task_id: projectId ? taskId || null : null,
        p_description: description,
        p_company_id: activeCompanyId,
      });
      if (error) throw new Error(error.message);
      const { entry, breaks } = await hydrateEntryById((data as { id: string }).id);
      applyTimerSnapshot(entry, breaks);
      return entry;
    });
  };

  const startBreak = async (params?: { category?: BreakCategory; notes?: string }) => {
    if (!supabase || !activeTimer) throw new Error('No active timer');
    const entrySnapshot = activeTimer;
    return runExclusiveMutation(async () => {
      if (!supabase) throw new Error('Supabase is not configured');
      const data = await invokeStartBreakRpc(supabase, {
        entry: entrySnapshot,
        activeBreak,
        category: params?.category,
        notes: params?.notes,
      });
      const { entry, breaks } = await hydrateEntryById(data.id);
      applyTimerSnapshot(entry, breaks);
      return entry;
    });
  };

  const endBreak = async (breakId?: string | null) => {
    if (!supabase || !activeTimer) throw new Error('No active timer');
    const entrySnapshot = activeTimer;
    return runExclusiveMutation(async () => {
      if (!supabase) throw new Error('Supabase is not configured');
      const data = await invokeEndBreakRpc(supabase, {
        entry: entrySnapshot,
        activeBreak,
        breakId,
      });
      const { entry, breaks } = await hydrateEntryById(data.id);
      applyTimerSnapshot(entry, breaks);
      return entry;
    });
  };

  const pauseTimer = async () => {
    if (!supabase || !activeTimer) throw new Error('No active timer');
    const entrySnapshot = activeTimer;
    return runExclusiveMutation(async () => {
      if (!supabase) throw new Error('Supabase is not configured');
      if (isBreakBlockingStop(entrySnapshot, activeBreak)) {
        throw new Error('An active break is already in progress.');
      }
      const { data, error } = await supabase.rpc('pause_timer', {
        p_entry_id: entrySnapshot.id,
      });
      if (error) throw new Error(error.message);
      const { entry, breaks } = await hydrateEntryById((data as { id: string }).id);
      applyTimerSnapshot(entry, breaks);
      return entry;
    });
  };

  const resumeTimer = async () => {
    if (!supabase || !activeTimer) throw new Error('No active timer');
    const entrySnapshot = activeTimer;
    return runExclusiveMutation(async () => {
      if (!supabase) throw new Error('Supabase is not configured');
      const { data, error } = await supabase.rpc('resume_timer', {
        p_entry_id: entrySnapshot.id,
      });
      if (error) throw new Error(error.message);
      const { entry, breaks } = await hydrateEntryById((data as { id: string }).id);
      applyTimerSnapshot(entry, breaks);
      return entry;
    });
  };

  const stopTimer = async (overrides?: {
    description?: string;
    projectId?: string | null;
    taskId?: string | null;
  }) => {
    if (!supabase || !activeTimer) throw new Error('No active timer');
    if (isBreakBlockingStop(activeTimer, activeBreak)) {
      throw new Error(STOP_BLOCKED_BY_BREAK_MESSAGE);
    }
    const entrySnapshot = activeTimer;
    return runExclusiveMutation(async () => {
      if (!supabase) throw new Error('Supabase is not configured');
      try {
        const setProjectNull = overrides?.projectId === null;
        const { data, error } = await supabase.rpc('stop_timer', {
          p_entry_id: entrySnapshot.id,
          p_description: overrides?.description ?? null,
          p_project_id: overrides?.projectId ?? null,
          p_task_id: setProjectNull ? null : (overrides?.taskId ?? null),
          p_set_project_null: setProjectNull,
          p_set_task_null: setProjectNull || overrides?.taskId === null,
        });
        if (error) throw new Error(error.message);
        const { entry } = await hydrateEntryById((data as { id: string }).id);
        applyTimerSnapshot(null, []);
        return entry;
      } catch (err) {
        // Re-sync in case a concurrent tab opened a break before stop_timer ran
        void fetchActiveTimer();
        throw err;
      }
    });
  };

  const updateActiveDetails = async (patch: {
    description?: string;
    project_id?: string | null;
    task_id?: string | null;
  }) => {
    if (!supabase || !activeTimer) return;
    const setProjectNull = patch.project_id === null;
    const { data, error } = await supabase.rpc('update_time_entry', {
      p_entry_id: activeTimer.id,
      p_project_id: patch.project_id ?? null,
      p_task_id: setProjectNull ? null : (patch.task_id || null),
      p_set_task_null: setProjectNull || patch.task_id === null,
      p_description: patch.description ?? null,
      p_set_project_null: setProjectNull,
    });
    if (error) throw new Error(error.message);
    const { entry, breaks } = await hydrateEntryById((data as { id: string }).id);
    applyTimerSnapshot(entry, breaks);
  };

  const isOnBreak = Boolean(activeTimer && isBreakBlockingStop(activeTimer, activeBreak));

  return (
    <TimerContext.Provider
      value={{
        activeTimer,
        activeBreak,
        entryBreaks,
        isOnBreak,
        elapsedSeconds,
        breakElapsedSeconds: activeBreak ? breakElapsedSeconds : 0,
        loading,
        mutating,
        refreshActiveTimer: fetchActiveTimer,
        startTimer,
        startBreak,
        endBreak,
        pauseTimer,
        resumeTimer,
        stopTimer,
        updateActiveDetails,
      }}
    >
      {children}
    </TimerContext.Provider>
  );
}

export function useTimer() {
  const ctx = useContext(TimerContext);
  if (!ctx) throw new Error('useTimer must be used within TimerProvider');
  return ctx;
}
