import React, { useEffect, useState } from 'react';
import { Loader2, Moon, Sun } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { useTheme } from '@/contexts/ThemeContext';
import { useToast } from '@/components/ui/toast';
import {
  configureCompanyWorkdayWorkflow,
  getMyWorkdayStatus,
  updateTeamMemberProfile,
} from '@/services/api';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';

export function SettingsPage() {
  const { user, profile, activeCompanyId, activeRole, activeWorkspace, refreshProfile, updatePassword } =
    useAuth();
  const { theme, toggleTheme } = useTheme();
  const { toast } = useToast();

  const isCompanyAdmin = activeRole === 'owner' || activeRole === 'admin';
  const [workdayWorkflowEnabled, setWorkdayWorkflowEnabled] = useState<boolean>(
    Boolean(activeWorkspace?.workday_workflow_enabled),
  );
  const [workflowLoadedCompanyId, setWorkflowLoadedCompanyId] = useState<string | null>(null);
  const loadingWorkflow = Boolean(activeCompanyId && workflowLoadedCompanyId !== activeCompanyId);
  const [savingWorkflow, setSavingWorkflow] = useState(false);

  const [fullName, setFullName] = useState(profile?.full_name ?? '');
  const [department, setDepartment] = useState(profile?.department ?? '');
  const [jobTitle, setJobTitle] = useState(profile?.job_title ?? '');
  const [savingProfile, setSavingProfile] = useState(false);

  const [newPassword, setNewPassword] = useState('');
  const [confirmPassword, setConfirmPassword] = useState('');
  const [savingPassword, setSavingPassword] = useState(false);

  useEffect(() => {
    if (profile) {
      setFullName(profile.full_name);
      setDepartment(profile.department);
      setJobTitle(profile.job_title);
    }
  }, [profile]);

  useEffect(() => {
    if (!activeCompanyId) return;
    let cancelled = false;
    getMyWorkdayStatus(activeCompanyId)
      .then((res) => {
        if (!cancelled) setWorkdayWorkflowEnabled(Boolean(res.workday_workflow_enabled));
      })
      .catch(() => {
        if (!cancelled) {
          setWorkdayWorkflowEnabled(Boolean(activeWorkspace?.workday_workflow_enabled));
        }
      })
      .finally(() => {
        if (!cancelled) setWorkflowLoadedCompanyId(activeCompanyId);
      });
    return () => {
      cancelled = true;
    };
  }, [activeCompanyId, activeWorkspace?.workday_workflow_enabled]);

  const handleToggleWorkdayWorkflow = async () => {
    if (!activeCompanyId || !isCompanyAdmin) return;
    setSavingWorkflow(true);
    try {
      const nextValue = !workdayWorkflowEnabled;
      const res = await configureCompanyWorkdayWorkflow(activeCompanyId, nextValue);
      setWorkdayWorkflowEnabled(res.workday_workflow_enabled);
      await refreshProfile();
      toast({
        title: res.workday_workflow_enabled
          ? 'Workday accountability workflow enabled'
          : 'Workday accountability workflow disabled',
        variant: 'success',
      });
    } catch (err) {
      toast({
        title: 'Could not update workday workflow',
        description: err instanceof Error ? err.message : 'Unexpected error',
        variant: 'error',
      });
    } finally {
      setSavingWorkflow(false);
    }
  };

  const handleProfileSave = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!user) return;
    setSavingProfile(true);
    try {
      await updateTeamMemberProfile(
        user.id,
        {
          full_name: fullName.trim(),
          department: department.trim(),
          job_title: jobTitle.trim(),
        },
        activeCompanyId,
      );
      await refreshProfile();
      toast({ title: 'Profile updated', variant: 'success' });
    } catch (err) {
      toast({
        title: 'Update failed',
        description: err instanceof Error ? err.message : 'Unexpected error',
        variant: 'error',
      });
    } finally {
      setSavingProfile(false);
    }
  };

  const handlePasswordChange = async (e: React.FormEvent) => {
    e.preventDefault();
    if (newPassword.length < 8) {
      toast({
        title: 'Password too short',
        description: 'Password must be at least 8 characters.',
        variant: 'error',
      });
      return;
    }
    if (newPassword !== confirmPassword) {
      toast({ title: 'Passwords do not match', variant: 'error' });
      return;
    }
    setSavingPassword(true);
    const { error } = await updatePassword(newPassword);
    setSavingPassword(false);

    if (error) {
      toast({ title: 'Could not update password', description: error, variant: 'error' });
      return;
    }
    setNewPassword('');
    setConfirmPassword('');
    toast({ title: 'Password updated', variant: 'success' });
  };

  return (
    <div className="mx-auto max-w-3xl space-y-6">
      <div>
        <h1 className="text-xl font-semibold tracking-tight">Settings</h1>
        <p className="text-sm text-muted-foreground">
          Manage your profile, security credentials, and display theme.
        </p>
      </div>

      <Card>
        <CardHeader>
          <div className="flex items-center justify-between">
            <div>
              <CardTitle className="text-sm font-semibold">Profile Details</CardTitle>
              <CardDescription className="text-xs">
                Default workspace timezone: Asia/Kolkata (IST)
              </CardDescription>
            </div>
            <Badge variant="default" className="capitalize">
              {(activeRole || profile?.role || 'employee').replace('_', ' ')}
            </Badge>
          </div>
        </CardHeader>
        <CardContent>
          <form onSubmit={handleProfileSave} className="space-y-4">
            <div className="grid gap-4 sm:grid-cols-2">
              <div className="space-y-1.5">
                <Label htmlFor="settingsEmail">Email</Label>
                <Input id="settingsEmail" disabled value={profile?.email || user?.email || ''} />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="settingsName">Full Name</Label>
                <Input
                  id="settingsName"
                  required
                  value={fullName}
                  onChange={(e) => setFullName(e.target.value)}
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="settingsDept">Department</Label>
                <Input
                  id="settingsDept"
                  value={department}
                  onChange={(e) => setDepartment(e.target.value)}
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="settingsTitle">Job Title</Label>
                <Input
                  id="settingsTitle"
                  value={jobTitle}
                  onChange={(e) => setJobTitle(e.target.value)}
                />
              </div>
            </div>
            <Button type="submit" size="sm" disabled={savingProfile}>
              {savingProfile && <Loader2 className="h-4 w-4 animate-spin" />}
              Save Profile
            </Button>
          </form>
        </CardContent>
      </Card>

      <Card>
        <CardHeader>
          <CardTitle className="text-sm font-semibold">Appearance</CardTitle>
          <CardDescription className="text-xs">
            Switch between the default light theme and optional dark mode.
          </CardDescription>
        </CardHeader>
        <CardContent className="flex items-center justify-between">
          <div className="text-sm">
            Current theme: <span className="font-medium capitalize">{theme}</span>
          </div>
          <Button variant="outline" size="sm" onClick={toggleTheme}>
            {theme === 'dark' ? (
              <>
                <Sun className="h-4 w-4" />
                Switch to Light
              </>
            ) : (
              <>
                <Moon className="h-4 w-4" />
                Switch to Dark
              </>
            )}
          </Button>
        </CardContent>
      </Card>

      {isCompanyAdmin && (
        <Card>
          <CardHeader>
            <div className="flex items-center justify-between gap-3">
              <div>
                <CardTitle className="text-sm font-semibold">Workday Accountability Workflow</CardTitle>
                <CardDescription className="text-xs">
                  Require team members in this workspace to start their workday before timing work and submit a daily summary at end of day.
                </CardDescription>
              </div>
              <Badge variant={workdayWorkflowEnabled ? 'success' : 'secondary'}>
                {workdayWorkflowEnabled ? 'Enabled' : 'Disabled'}
              </Badge>
            </div>
          </CardHeader>
          <CardContent className="flex items-center justify-between gap-4">
            <div className="text-xs text-muted-foreground">
              {workdayWorkflowEnabled
                ? 'Active: employees must click Start Workday and submit EOD daily summaries (15+ characters).'
                : 'Optional: employees can start work sessions directly without daily Start/End Workday steps.'}
            </div>
            <Button
              type="button"
              variant={workdayWorkflowEnabled ? 'outline' : 'default'}
              size="sm"
              disabled={loadingWorkflow || savingWorkflow}
              onClick={handleToggleWorkdayWorkflow}
            >
              {savingWorkflow && <Loader2 className="h-4 w-4 animate-spin" />}
              {workdayWorkflowEnabled ? 'Disable Workflow' : 'Enable Workflow'}
            </Button>
          </CardContent>
        </Card>
      )}

      <Card>
        <CardHeader>
          <CardTitle className="text-sm font-semibold">Change Password</CardTitle>
          <CardDescription className="text-xs">
            Update the password for your Tymvex account.
          </CardDescription>
        </CardHeader>
        <CardContent>
          <form onSubmit={handlePasswordChange} className="space-y-4">
            <div className="grid gap-4 sm:grid-cols-2">
              <div className="space-y-1.5">
                <Label htmlFor="settingsNewPw">New Password</Label>
                <Input
                  id="settingsNewPw"
                  type="password"
                  minLength={8}
                  required
                  value={newPassword}
                  onChange={(e) => setNewPassword(e.target.value)}
                />
              </div>
              <div className="space-y-1.5">
                <Label htmlFor="settingsConfirmPw">Confirm New Password</Label>
                <Input
                  id="settingsConfirmPw"
                  type="password"
                  required
                  value={confirmPassword}
                  onChange={(e) => setConfirmPassword(e.target.value)}
                />
              </div>
            </div>
            <Button type="submit" size="sm" variant="outline" disabled={savingPassword}>
              {savingPassword && <Loader2 className="h-4 w-4 animate-spin" />}
              Update Password
            </Button>
          </form>
        </CardContent>
      </Card>
    </div>
  );
}
