import React from 'react';
import { Navigate, useLocation } from 'react-router-dom';
import { Loader2, LogOut, RefreshCw, ShieldAlert } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { resolveProtectedRouteAccess } from '@/lib/onboarding';
import { BrandLogo } from '@/components/brand/BrandLogo';
import { SetupRequired } from '@/components/auth/SetupRequired';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';

interface ProtectedRouteProps {
  children: React.ReactNode;
  requireAdmin?: boolean;
  allowWithoutWorkspace?: boolean;
}

export function ProtectedRoute({
  children,
  requireAdmin = false,
  allowWithoutWorkspace = false,
}: ProtectedRouteProps) {
  const {
    isConfigured,
    loading,
    profileLoading,
    profileError,
    inviteProcessing,
    user,
    profile,
    workspaces,
    activeWorkspace,
    isCompanyAdmin,
    isPasswordRecovery,
    refreshProfile,
    signOut,
  } = useAuth();
  const location = useLocation();

  const decision = resolveProtectedRouteAccess({
    isConfigured,
    loading,
    profileLoading,
    inviteProcessing,
    isPasswordRecovery,
    pathname: location.pathname,
    hasUser: Boolean(user),
    hasProfile: Boolean(profile),
    hasProfileError: Boolean(profileError),
    isProfileInactive: profile?.status === 'inactive',
    isActiveWorkspaceInactive: activeWorkspace?.status === 'inactive',
    workspaceCount: workspaces.length,
    isCompanyAdmin,
    allowWithoutWorkspace,
    requireAdmin,
  });

  if (decision === 'setup_required') {
    return <SetupRequired />;
  }

  if (decision === 'loading') {
    return (
      <div className="flex min-h-screen flex-col items-center justify-center gap-4 bg-background">
        <BrandLogo size="lg" showWordmark showTagline />
        <div className="flex items-center gap-2 text-sm text-muted-foreground">
          <Loader2 className="h-4 w-4 animate-spin text-primary" />
          <span>{inviteProcessing ? 'Completing your workspace invitation...' : 'Loading workspace...'}</span>
        </div>
      </div>
    );
  }

  if (decision === 'redirect_recovery') {
    return <Navigate to="/reset-password" replace />;
  }

  if (decision === 'redirect_login') {
    return <Navigate to="/login" state={{ from: location.pathname }} replace />;
  }

  if (decision === 'profile_error') {
    return (
      <div className="flex min-h-screen items-center justify-center bg-background p-4">
        <Card className="w-full max-w-md">
          <CardHeader>
            <div className="flex items-center gap-2 text-destructive">
              <ShieldAlert className="h-5 w-5" />
              <CardTitle>
                {profile ? 'Unable to Load Workspace Memberships' : 'Unable to Load Account Profile'}
              </CardTitle>
            </div>
            <CardDescription>{profileError}</CardDescription>
          </CardHeader>
          <CardContent className="flex flex-col gap-2">
            <Button onClick={() => void refreshProfile()} className="w-full">
              <RefreshCw className="h-4 w-4" />
              Retry
            </Button>
            <Button variant="outline" className="w-full" onClick={() => void signOut()}>
              <LogOut className="h-4 w-4" />
              Sign out
            </Button>
          </CardContent>
        </Card>
      </div>
    );
  }

  if (decision === 'account_deactivated') {
    return (
      <div className="flex min-h-screen items-center justify-center bg-background p-4">
        <Card className="w-full max-w-md">
          <CardHeader>
            <div className="flex items-center gap-2 text-destructive">
              <ShieldAlert className="h-5 w-5" />
              <CardTitle>Account Deactivated</CardTitle>
            </div>
            <CardDescription>
              Your Tymvex workspace account has been deactivated by an administrator.
            </CardDescription>
          </CardHeader>
          <CardContent>
            <Button variant="outline" className="w-full" onClick={() => void signOut()}>
              <LogOut className="h-4 w-4" />
              Sign out
            </Button>
          </CardContent>
        </Card>
      </div>
    );
  }

  if (decision === 'redirect_onboarding') {
    return <Navigate to="/onboarding" replace />;
  }

  if (decision === 'redirect_home') {
    return <Navigate to="/" replace />;
  }

  return <>{children}</>;
}
