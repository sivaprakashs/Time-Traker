import React, { useMemo, useRef, useState } from 'react';
import { useNavigate } from 'react-router-dom';
import { Building2, CheckCircle2, Globe, Loader2, LogOut, Mail, RefreshCw, ShieldAlert } from 'lucide-react';
import { useAuth } from '@/contexts/AuthContext';
import { useToast } from '@/components/ui/toast';
import { createCompanyWorkspace } from '@/services/api';
import {
  formatWorkspaceCreationError,
  getAvailableTimezones,
  slugifyWorkspaceName,
  validateWorkspaceInput,
  type WorkspaceValidationErrors,
} from '@/lib/onboarding';
import { DEFAULT_TIMEZONE } from '@/lib/timezone';
import type { Company } from '@/types/database';
import { BrandLogo } from '@/components/brand/BrandLogo';
import { Button } from '@/components/ui/button';
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from '@/components/ui/card';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';

export function OnboardingPage() {
  const {
    user,
    profile,
    activateWorkspace,
    signOut,
    resendVerification,
    inviteError,
    clearInviteError,
  } = useAuth();
  const { toast } = useToast();
  const navigate = useNavigate();

  const timezones = useMemo(() => getAvailableTimezones(), []);

  const [name, setName] = useState('');
  const [slug, setSlug] = useState('');
  const [slugEdited, setSlugEdited] = useState(false);
  const [timezone, setTimezone] = useState(DEFAULT_TIMEZONE);
  const [fieldErrors, setFieldErrors] = useState<WorkspaceValidationErrors>({});
  const [submitError, setSubmitError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const [createdCompany, setCreatedCompany] = useState<Company | null>(null);
  const [createdName, setCreatedName] = useState<string | null>(null);
  const [resendMessage, setResendMessage] = useState<string | null>(null);
  const [resending, setResending] = useState(false);

  const submittingRef = useRef(false);

  const isEmailVerified = Boolean(user?.email_confirmed_at);
  const userEmail = profile?.email || user?.email || '';

  const handleNameChange = (value: string) => {
    setName(value);
    if (!slugEdited) {
      setSlug(slugifyWorkspaceName(value));
    }
    if (fieldErrors.name) {
      setFieldErrors((prev) => ({ ...prev, name: undefined }));
    }
    if (submitError) setSubmitError(null);
  };

  const handleSlugChange = (value: string) => {
    setSlugEdited(true);
    setSlug(value.toLowerCase());
    if (fieldErrors.slug) {
      setFieldErrors((prev) => ({ ...prev, slug: undefined }));
    }
    if (submitError) setSubmitError(null);
  };

  const handleTimezoneChange = (value: string) => {
    setTimezone(value);
    if (fieldErrors.timezone) {
      setFieldErrors((prev) => ({ ...prev, timezone: undefined }));
    }
    if (submitError) setSubmitError(null);
  };

  const handleResendVerification = async () => {
    if (!userEmail || resending) return;
    setResending(true);
    setSubmitError(null);
    setResendMessage(null);
    const { error } = await resendVerification(userEmail);
    setResending(false);
    if (error) {
      setSubmitError(error);
    } else {
      setResendMessage('Verification email sent. Please check your inbox and sign in again after confirming.');
    }
  };

  const runWorkspaceActivation = async (company: Company) => {
    await activateWorkspace(company.id);
    setCreatedName(company.name);

    toast({
      title: 'Workspace created',
      description: `${company.name} is ready.`,
      variant: 'success',
    });

    navigate('/', { replace: true });
  };

  const handleRetryActivation = async () => {
    if (!createdCompany || submittingRef.current || submitting) return;
    setSubmitError(null);
    submittingRef.current = true;
    setSubmitting(true);
    try {
      await runWorkspaceActivation(createdCompany);
    } catch (err) {
      setCreatedName(null);
      setSubmitError(formatWorkspaceCreationError(err));
    } finally {
      submittingRef.current = false;
      setSubmitting(false);
    }
  };

  const handleSubmit = async (e: React.FormEvent) => {
    e.preventDefault();
    if (submittingRef.current || submitting) return;

    setSubmitError(null);

    if (createdCompany) {
      await handleRetryActivation();
      return;
    }

    if (!isEmailVerified) {
      setSubmitError('Please verify your email address before creating a workspace.');
      return;
    }

    const normalizedSlug = slug.trim().toLowerCase();
    const validation = validateWorkspaceInput({
      name,
      slug: normalizedSlug,
      timezone,
    });

    if (!validation.valid) {
      setFieldErrors(validation.errors);
      return;
    }

    setFieldErrors({});
    submittingRef.current = true;
    setSubmitting(true);

    try {
      const company = await createCompanyWorkspace({
        name: name.trim(),
        slug: normalizedSlug,
        timezone: timezone.trim(),
      });

      setCreatedCompany(company);
      await runWorkspaceActivation(company);
    } catch (err) {
      setCreatedName(null);
      setSubmitError(formatWorkspaceCreationError(err));
    } finally {
      submittingRef.current = false;
      setSubmitting(false);
    }
  };

  return (
    <div className="flex min-h-screen flex-col items-center justify-center bg-background px-4 py-8">
      <div className="mb-6 flex w-full max-w-lg items-center justify-between">
        <BrandLogo size="md" showWordmark showTagline />
        <Button
          type="button"
          variant="ghost"
          size="sm"
          onClick={() => void signOut()}
          className="text-muted-foreground hover:text-foreground"
        >
          <LogOut className="h-4 w-4" />
          Sign out
        </Button>
      </div>

      <Card className="w-full max-w-lg">
        <CardHeader className="space-y-1.5">
          <div className="mb-1 flex h-10 w-10 items-center justify-center rounded-lg bg-primary/10 text-primary">
            <Building2 className="h-5 w-5" />
          </div>
          <CardTitle className="text-xl">Create your workspace</CardTitle>
          <CardDescription>
            Your workspace is where your team, projects, and time tracking are managed.
          </CardDescription>
        </CardHeader>

        <CardContent className="space-y-4">
          {inviteError && (
            <div className="flex items-start justify-between gap-3 rounded-md border border-amber-200 bg-amber-50 px-3 py-2.5 text-xs text-amber-800 dark:border-amber-900/60 dark:bg-amber-950/50 dark:text-amber-200">
              <div className="flex items-start gap-2">
                <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" />
                <span>
                  Pending invitation could not be applied: {inviteError}. You can create a new workspace below instead.
                </span>
              </div>
              <button
                type="button"
                onClick={clearInviteError}
                className="shrink-0 font-medium underline cursor-pointer"
              >
                Dismiss
              </button>
            </div>
          )}

          {createdName ? (
            <div className="flex items-center gap-2.5 rounded-md border border-emerald-200 bg-emerald-50 p-3.5 text-sm text-emerald-800 dark:border-emerald-900/60 dark:bg-emerald-950/50 dark:text-emerald-300">
              <CheckCircle2 className="h-4 w-4 shrink-0" />
              <span>
                Workspace <strong>{createdName}</strong> created. Loading your dashboard...
              </span>
            </div>
          ) : createdCompany ? (
            <div className="space-y-4">
              <div className="flex items-start gap-2.5 rounded-md border border-amber-200 bg-amber-50 p-3.5 text-xs text-amber-900 dark:border-amber-900/60 dark:bg-amber-950/40 dark:text-amber-200">
                <ShieldAlert className="mt-0.5 h-4 w-4 shrink-0" />
                <div>
                  <p className="font-medium">
                    Workspace <strong>{createdCompany.name}</strong> was created, but activation did not finish.
                  </p>
                  <p className="mt-1">
                    Retry activating your membership below rather than creating another workspace.
                  </p>
                </div>
              </div>

              {submitError && (
                <div
                  role="alert"
                  className="rounded-md border border-red-200 bg-red-50 px-3 py-2.5 text-xs text-red-700 dark:border-red-900/60 dark:bg-red-950/50 dark:text-red-300"
                >
                  {submitError}
                </div>
              )}

              <Button
                type="button"
                className="w-full"
                disabled={submitting}
                onClick={() => void handleRetryActivation()}
              >
                {submitting ? <Loader2 className="h-4 w-4 animate-spin" /> : <RefreshCw className="h-4 w-4" />}
                {submitting ? 'Activating workspace...' : 'Retry workspace activation'}
              </Button>
            </div>
          ) : !isEmailVerified ? (
            <div className="space-y-4">
              <div className="flex items-start gap-2.5 rounded-md border border-amber-200 bg-amber-50 p-3.5 text-xs text-amber-900 dark:border-amber-900/60 dark:bg-amber-950/40 dark:text-amber-200">
                <Mail className="mt-0.5 h-4 w-4 shrink-0" />
                <div>
                  <p className="font-medium">Email verification required</p>
                  <p className="mt-1">
                    Only verified accounts can create a workspace. Please verify{' '}
                    <strong>{userEmail || 'your email address'}</strong> first.
                  </p>
                </div>
              </div>

              {resendMessage && (
                <p className="rounded-md border border-emerald-200 bg-emerald-50 px-3 py-2 text-xs text-emerald-700 dark:border-emerald-900/60 dark:bg-emerald-950/50 dark:text-emerald-300">
                  {resendMessage}
                </p>
              )}

              {submitError && (
                <p className="rounded-md border border-red-200 bg-red-50 px-3 py-2 text-xs text-red-700 dark:border-red-900/60 dark:bg-red-950/50 dark:text-red-300">
                  {submitError}
                </p>
              )}

              <Button
                type="button"
                variant="outline"
                className="w-full"
                disabled={resending || !userEmail}
                onClick={() => void handleResendVerification()}
              >
                {resending && <Loader2 className="h-4 w-4 animate-spin" />}
                Resend verification email
              </Button>
            </div>
          ) : (
            <form onSubmit={handleSubmit} className="space-y-4" noValidate>
              {submitError && (
                <div
                  role="alert"
                  className="rounded-md border border-red-200 bg-red-50 px-3 py-2.5 text-xs text-red-700 dark:border-red-900/60 dark:bg-red-950/50 dark:text-red-300"
                >
                  {submitError}
                </div>
              )}

              <div className="space-y-1.5">
                <Label htmlFor="workspaceName">Company / workspace name</Label>
                <Input
                  id="workspaceName"
                  required
                  minLength={2}
                  maxLength={100}
                  disabled={submitting}
                  placeholder="Acme Studio"
                  value={name}
                  onChange={(e) => handleNameChange(e.target.value)}
                />
                {fieldErrors.name && (
                  <p className="text-xs text-destructive">{fieldErrors.name}</p>
                )}
              </div>

              <div className="space-y-1.5">
                <Label htmlFor="workspaceSlug">Workspace URL slug</Label>
                <Input
                  id="workspaceSlug"
                  required
                  disabled={submitting}
                  placeholder="acme-studio"
                  value={slug}
                  onChange={(e) => handleSlugChange(e.target.value)}
                  className="font-mono text-xs"
                />
                <p className="text-[11px] text-muted-foreground">
                  Lowercase letters, numbers, and hyphens only.
                </p>
                {fieldErrors.slug && (
                  <p className="text-xs text-destructive">{fieldErrors.slug}</p>
                )}
              </div>

              <div className="space-y-1.5">
                <Label htmlFor="workspaceTimezone" className="flex items-center gap-1.5">
                  <Globe className="h-3.5 w-3.5 text-muted-foreground" />
                  Timezone
                </Label>
                <select
                  id="workspaceTimezone"
                  disabled={submitting}
                  value={timezone}
                  onChange={(e) => handleTimezoneChange(e.target.value)}
                  className="flex h-9 w-full rounded-md border border-input bg-card px-3 py-1 text-sm shadow-2xs transition-colors focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-ring disabled:cursor-not-allowed disabled:opacity-50"
                >
                  {timezones.map((tz) => (
                    <option key={tz} value={tz}>
                      {tz}
                    </option>
                  ))}
                </select>
                {fieldErrors.timezone && (
                  <p className="text-xs text-destructive">{fieldErrors.timezone}</p>
                )}
              </div>

              <Button type="submit" className="w-full" disabled={submitting}>
                {submitting && <Loader2 className="h-4 w-4 animate-spin" />}
                {submitting ? 'Creating workspace...' : 'Create workspace'}
              </Button>
            </form>
          )}
        </CardContent>
      </Card>

      {userEmail && (
        <p className="mt-4 text-center text-xs text-muted-foreground">
          Signed in as <span className="font-medium text-foreground">{userEmail}</span>
        </p>
      )}
    </div>
  );
}
