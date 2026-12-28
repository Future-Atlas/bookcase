import type { SupabaseClient } from 'npm:@supabase/supabase-js@2'

// Call only after admin.auth.getUser(token) has verified this exact JWT.
// No caller-provided session identifier or assurance level is trusted.
export async function authorizeGuardedOperation(
  admin: SupabaseClient, token: string, verifiedUserId: string,
  request: Request, slug: string,
): Promise<401 | 403 | 503 | null> {
  try {
    const part = token.split('.')[1]
    if (!part) return 401
    const base64 = part.replace(/-/g, '+').replace(/_/g, '/')
    const claims = JSON.parse(atob(base64.padEnd(Math.ceil(base64.length / 4) * 4, '=')))
    if (claims?.sub !== verifiedUserId || claims?.role !== 'authenticated' ||
        typeof claims.session_id !== 'string' ||
        !/^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$/.test(claims.session_id)) return 401
    const {data, error} = await admin.rpc('authorize_session_operation', {
      p_user: verifiedUserId, p_session: claims.session_id, p_method: request.method,
      p_path: '/functions/' + slug, p_grant: request.headers.get('x-sharemarium-operation-grant'),
      p_aal: typeof claims.aal === 'string' ? claims.aal : '',
    })
    if (error) return 503
    return data === true ? null : 403
  } catch { return 503 }
}
