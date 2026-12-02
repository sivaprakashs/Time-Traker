
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2';

const corsHeaders = {
  'Access-Control-Allow-Origin': '*',
  'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
};

interface InvitePayload {
  email: string;
  full_name?: string;
  role?: 'admin' | 'employee';
  department?: string;
  job_title?: string;
  redirect_to?: string;
}

Deno.serve(async (req) => {
  if (req.method === 'OPTIONS') {
    return new Response('ok', { headers: corsHeaders });
  }

  try {
    const supabaseUrl = Deno.env.get('SUPABASE_URL');
    const serviceRoleKey = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY');

    if (!supabaseUrl || !serviceRoleKey) {
      return new Response(JSON.stringify({
        error: 'Server environment is not configured.',
      }), {
        status: 500,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const authHeader = req.headers.get('Authorization');
    const jwt = authHeader?.replace(/^Bearer\s+/i, '').trim();

    if (!jwt) {
      return new Response(JSON.stringify({
        error: 'Missing Authorization bearer token.',
      }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const adminClient = createClient(supabaseUrl, serviceRoleKey, {
      auth: {
        autoRefreshToken: false,
        persistSession: false,
      },
    });

    const {
      data: { user: caller },
      error: callerError,
    } = await adminClient.auth.getUser(jwt);

    if (callerError || !caller) {
      return new Response(JSON.stringify({
        error: 'Unauthorized.',
      }), {
        status: 401,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    // Verify the caller is an active administrator.
    const { data: callerProfile, error: profileError } = await adminClient
      .from('profiles')
      .select('role, status')
      .eq('id', caller.id)
      .single();

    if (
      profileError ||
      !callerProfile ||
      callerProfile.role !== 'admin' ||
      callerProfile.status !== 'active'
    ) {
      return new Response(JSON.stringify({
        error: 'Only active admins can invite team members.',
      }), {
        status: 403,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    const body = (await req.json()) as InvitePayload;
    const email = body.email?.trim().toLowerCase();
    const role = body.role === 'admin' ? 'admin' : 'employee';

    if (!email || !email.includes('@')) {
      return new Response(JSON.stringify({
        error: 'A valid email address is required.',
      }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    // Revoke any previous pending invitation for this email.
    const { error: revokeError } = await adminClient
      .from('invitations')
      .update({ status: 'revoked' })
      .ilike('email', email)
      .eq('status', 'pending');

    if (revokeError) {
      return new Response(JSON.stringify({
        error: 'Could not update the previous invitation.',
      }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    // Create the new invitation record.
    const { data: invitation, error: inviteInsertError } = await adminClient
      .from('invitations')
      .insert({
        email,
        full_name: body.full_name?.trim() ?? '',
        role,
        department: body.department?.trim() ?? '',
        job_title: body.job_title?.trim() ?? '',
        invited_by: caller.id,
        status: 'pending',
      })
      .select()
      .single();

    if (inviteInsertError) {
      return new Response(JSON.stringify({
        error: 'Could not create the invitation.',
      }), {
        status: 400,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    // Send the invitation email.
    const { data: invitedAuth, error: authInviteError } =
      await adminClient.auth.admin.inviteUserByEmail(email, {
        data: {
          full_name: body.full_name?.trim() ?? '',
          role,
        },
        redirectTo: body.redirect_to,
      });

    if (authInviteError) {
      return new Response(JSON.stringify({
        invitation,
        email_sent: false,
        warning: authInviteError.message,
      }), {
        status: 200,
        headers: { ...corsHeaders, 'Content-Type': 'application/json' },
      });
    }

    return new Response(JSON.stringify({
      invitation,
      email_sent: true,
      user_id: invitedAuth.user?.id ?? null,
    }), {
      status: 200,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });

  } catch (err) {
    const message = err instanceof Error ? err.message : 'Unexpected error';

    return new Response(JSON.stringify({
      error: message,
    }), {
      status: 500,
      headers: { ...corsHeaders, 'Content-Type': 'application/json' },
    });
  }
});
