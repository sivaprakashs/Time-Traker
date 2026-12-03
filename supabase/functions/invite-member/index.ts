import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};

const UUID_REGEX =
  /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

const ALLOWED_INVITE_ROLES = new Set(['admin', 'manager', 'team_leader', 'employee']);

interface InvitePayload {
  company_id: string;
  email: string;
  full_name?: string;
  role?: 'admin' | 'manager' | 'team_leader' | 'employee';
  department?: string;
  job_title?: string;
  redirect_to?: string;
}

function jsonResponse(body: Record<string, unknown>, status: number) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, 'Content-Type': 'application/json' },
  });
}

function getAllowedRedirectOrigins(): Set<string> {
  const origins = new Set<string>([
    'http://localhost:5173',
    'http://127.0.0.1:5173',
  ]);

  const rawList = [
    Deno.env.get('ALLOWED_REDIRECT_ORIGINS') ?? '',
    Deno.env.get('SITE_URL') ?? '',
    Deno.env.get('PUBLIC_SITE_URL') ?? '',
  ]
    .filter(Boolean)
    .join(',');

  for (const entry of rawList.split(',')) {
    const trimmed = entry.trim();
    if (!trimmed) continue;
    try {
      const parsed = new URL(trimmed);
      if (parsed.protocol === 'https:' || parsed.hostname === 'localhost' || parsed.hostname === '127.0.0.1') {
        origins.add(parsed.origin);
      }
    } catch {
      // Ignore malformed origin config entries
    }
  }

  return origins;
}

function validateRedirectUrl(rawUrl: string | undefined, token: string): { ok: true; url?: string } | { ok: false; error: string } {
  if (!rawUrl || !rawUrl.trim()) {
    return { ok: true, url: undefined };
  }

  let parsed: URL;
  try {
    parsed = new URL(rawUrl.trim());
  } catch {
    return { ok: false, error: 'Invalid redirect_to URL.' };
  }

  const isLocal = parsed.hostname === 'localhost' || parsed.hostname === '127.0.0.1';
  if (parsed.protocol !== 'https:' && !(parsed.protocol === 'http:' && isLocal)) {
    return { ok: false, error: 'redirect_to must use https (or http for localhost).' };
  }

  const allowedOrigins = getAllowedRedirectOrigins();
  if (!allowedOrigins.has(parsed.origin)) {
    return { ok: false, error: `redirect_to origin "${parsed.origin}" is not in ALLOWED_REDIRECT_ORIGINS.` };
  }

  if (!parsed.searchParams.has('invite')) {
    parsed.searchParams.set('invite', token);
  }
  return { ok: true, url: parsed.toString() };
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  if (req.method !== 'POST') {
    return jsonResponse({ error: 'Method not allowed.' }, 405);
  }

  try {
    if (Deno.env.get('MAINTENANCE_MODE')?.trim().toLowerCase() === 'true') {
      return jsonResponse({ error: 'Tymvex Workspace is currently in maintenance mode.' }, 503);
    }

    const supabaseUrl = Deno.env.get('SUPABASE_URL');
    const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

    if (!supabaseUrl || !serviceRoleKey) {
      return jsonResponse({ error: 'Server environment is not configured.' }, 500);
    }

    const authHeader = req.headers.get('Authorization');
    const jwt = authHeader?.replace(/^Bearer\s+/i, '').trim();

    if (!jwt) {
      return jsonResponse({ error: 'Missing Authorization bearer token.' }, 401);
    }

    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: {
        autoRefreshToken: false,
        persistSession: false,
      },
    });

    // Enforce DB-level maintenance flag as well as environment flag
    const { data: inMaintenance, error: maintError } = await adminClient.rpc('is_maintenance_mode');
    if (maintError) {
      return jsonResponse({ error: 'Unable to verify system maintenance state.' }, 500);
    }
    if (inMaintenance === true) {
      return jsonResponse({ error: 'Tymvex Workspace is currently in maintenance mode.' }, 503);
    }

    const {
      data: { user: caller },
      error: callerError,
    } = await adminClient.auth.getUser(jwt);

    if (callerError || !caller) {
      return jsonResponse({ error: 'Unauthorized.' }, 401);
    }

    if (!caller.email_confirmed_at) {
      return jsonResponse({ error: 'Verified account email required to send invitations.' }, 403);
    }

    const body = (await req.json()) as InvitePayload;
    const companyId = body.company_id?.trim() ?? '';
    const email = body.email?.trim().toLowerCase() ?? '';
    const requestedRole = (body.role ?? 'employee').trim();

    if (!UUID_REGEX.test(companyId)) {
      return jsonResponse({ error: 'A valid company_id UUID is required.' }, 400);
    }

    if (!email || !email.includes('@')) {
      return jsonResponse({ error: 'A valid email address is required.' }, 400);
    }

    if (!ALLOWED_INVITE_ROLES.has(requestedRole)) {
      return jsonResponse({ error: 'Invalid invitation role.' }, 400);
    }

    // Verify caller profile is active
    const { data: callerProfile, error: profileError } = await adminClient
      .from('profiles')
      .select('status')
      .eq('id', caller.id)
      .single();

    if (profileError || !callerProfile || callerProfile.status !== 'active') {
      return jsonResponse({ error: 'Active account profile required.' }, 403);
    }

    // Authorize caller strictly via active company_memberships (owner or admin) and active company
    const { data: company, error: companyError } = await adminClient
      .from('companies')
      .select('id, status')
      .eq('id', companyId)
      .single();

    if (companyError || !company || company.status !== 'active') {
      return jsonResponse({ error: 'Target workspace was not found or is inactive.' }, 404);
    }

    const { data: membership, error: membershipError } = await adminClient
      .from('company_memberships')
      .select('role, status')
      .eq('company_id', companyId)
      .eq('user_id', caller.id)
      .single();

    if (
      membershipError ||
      !membership ||
      membership.status !== 'active' ||
      (membership.role !== 'owner' && membership.role !== 'admin')
    ) {
      return jsonResponse({ error: 'Only active workspace owners or admins can invite team members.' }, 403);
    }

    // Validate redirect_to origin before touching DB state
    const preCheck = validateRedirectUrl(body.redirect_to, 'preview-check');
    if (!preCheck.ok) {
      return jsonResponse({ error: preCheck.error }, 400);
    }

    // Revoke any previous pending invitation for this email within this company
    const { error: revokeError } = await adminClient
      .from('invitations')
      .update({ status: 'revoked' })
      .eq('company_id', companyId)
      .ilike('email', email)
      .eq('status', 'pending');

    if (revokeError) {
      return jsonResponse({ error: 'Could not revoke previous pending invitation.' }, 400);
    }

    // Create the company-scoped invitation record
    const { data: invitation, error: inviteInsertError } = await adminClient
      .from('invitations')
      .insert({
        company_id: companyId,
        email,
        full_name: body.full_name?.trim() ?? '',
        role: requestedRole,
        department: body.department?.trim() ?? '',
        job_title: body.job_title?.trim() ?? '',
        invited_by: caller.id,
        status: 'pending',
      })
      .select()
      .single();

    if (inviteInsertError || !invitation) {
      return jsonResponse({ error: 'Could not create the invitation record.' }, 400);
    }

    await adminClient.from('audit_logs').insert({
      company_id: companyId,
      actor_user_id: caller.id,
      actor_role: membership.role,
      action: 'invitation.created',
      entity_table: 'invitations',
      entity_id: invitation.id,
      new_values: { email, role: requestedRole },
      metadata: { source: 'edge_function' },
    });

    const resolvedRedirect = validateRedirectUrl(body.redirect_to, invitation.token);
    if (!resolvedRedirect.ok) {
      return jsonResponse({ error: resolvedRedirect.error }, 400);
    }

    // Send invitation email with explicit invitation token preserved in redirect URL
    const { data: invitedAuth, error: authInviteError } =
      await adminClient.auth.admin.inviteUserByEmail(email, {
        data: {
          full_name: body.full_name?.trim() ?? '',
        },
        redirectTo: resolvedRedirect.url,
      });

    if (authInviteError) {
      return jsonResponse({
        invitation,
        email_sent: false,
        warning: authInviteError.message,
      }, 200);
    }

    return jsonResponse({
      invitation,
      email_sent: true,
      user_id: invitedAuth.user?.id ?? null,
    }, 200);
  } catch (err) {
    const message = err instanceof Error ? err.message : 'Unexpected error';
    return jsonResponse({ error: message }, 500);
  }
});
