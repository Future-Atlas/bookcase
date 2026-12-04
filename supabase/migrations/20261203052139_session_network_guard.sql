-- Session network protection. Only a trusted server may register a network.
-- Deploy in phases: guarded_mutations is initially false for older clients.
CREATE SCHEMA IF NOT EXISTS session_security;
REVOKE ALL ON SCHEMA session_security FROM PUBLIC, anon, authenticated;
GRANT USAGE ON SCHEMA session_security TO anon, authenticated, service_role;

CREATE TABLE session_security.settings (
  singleton boolean PRIMARY KEY DEFAULT true CHECK (singleton),
  guarded_mutations boolean NOT NULL DEFAULT false
);
INSERT INTO session_security.settings(singleton) VALUES (true);
CREATE TABLE session_security.networks (
  session_id uuid PRIMARY KEY REFERENCES auth.sessions(id) ON DELETE CASCADE,
  user_id uuid NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  network_digest text NOT NULL CHECK (network_digest ~ '^[0-9a-f]{64}$'),
  first_seen_at timestamptz NOT NULL DEFAULT now(),
  last_verified_at timestamptz NOT NULL DEFAULT now(),
  blocked_at timestamptz
);
CREATE TABLE session_security.operation_grants (
  grant_id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  session_id uuid NOT NULL REFERENCES auth.sessions(id) ON DELETE CASCADE,
  method text NOT NULL CHECK (method IN ('POST','PUT','PATCH','DELETE')),
  path text NOT NULL CHECK (length(path) <= 200),
  expires_at timestamptz NOT NULL
);
CREATE INDEX session_security_grants_expiry ON session_security.operation_grants(expires_at);
ALTER TABLE session_security.settings ENABLE ROW LEVEL SECURITY;
ALTER TABLE session_security.networks ENABLE ROW LEVEL SECURITY;
ALTER TABLE session_security.operation_grants ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON ALL TABLES IN SCHEMA session_security FROM PUBLIC, anon, authenticated, service_role;

-- The notification is an ordinary private notification, not raw IP history.
-- The only allowed self-notification is this system-generated security event.
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_check
  CHECK ((type = 'session_security' AND recipient_id = actor_id)
      OR (type <> 'session_security' AND recipient_id <> actor_id));
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_type_check;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_type_check
  CHECK (type IN ('reaction','want_to_read','want_to_read_completed','follow',
    'follow_request','reply','new_post','reading_session','reading_reaction','session_security'));
ALTER TABLE public.notifications DROP CONSTRAINT IF EXISTS notifications_check1;
ALTER TABLE public.notifications ADD CONSTRAINT notifications_check1 CHECK (
  (type IN ('reaction','want_to_read','want_to_read_completed','new_post') AND post_id IS NOT NULL AND reply_id IS NULL AND reading_session_id IS NULL)
  OR (type = 'reply' AND post_id IS NOT NULL AND reply_id IS NOT NULL AND reading_session_id IS NULL)
  OR (type IN ('follow','follow_request','session_security') AND post_id IS NULL AND reply_id IS NULL AND reading_session_id IS NULL)
  OR (type IN ('reading_session','reading_reaction') AND post_id IS NULL AND reply_id IS NULL AND reading_session_id IS NOT NULL)
);

CREATE FUNCTION session_security.live_session(p_user uuid, p_session uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT EXISTS (
    SELECT 1 FROM auth.sessions s WHERE s.id = p_session AND s.user_id = p_user
      AND (s.not_after IS NULL OR s.not_after > now())
  ) AND NOT EXISTS (
    SELECT 1 FROM session_security.networks n
    WHERE n.session_id = p_session AND n.blocked_at IS NOT NULL
  );
$$;
REVOKE ALL ON FUNCTION session_security.live_session(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.live_session(uuid,uuid) TO service_role;

-- Existing service-role RPC keeps its public contract. No grant to browsers.
CREATE OR REPLACE FUNCTION public.is_active_auth_session(p_profile_id uuid, p_session_id uuid)
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT session_security.live_session(p_profile_id,p_session_id);
$$;
REVOKE ALL ON FUNCTION public.is_active_auth_session(uuid,uuid) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.is_active_auth_session(uuid,uuid) TO service_role;

CREATE FUNCTION session_security.observe_network(
  p_user uuid, p_session uuid, p_digest text, p_method text DEFAULT NULL, p_path text DEFAULT NULL
) RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  observation session_security.networks%ROWTYPE;
  ticket uuid;
BEGIN
  IF p_digest IS NULL OR p_digest !~ '^[0-9a-f]{64}$' THEN
    RAISE EXCEPTION 'invalid_network_proof' USING ERRCODE='22023';
  END IF;
  IF (p_method IS NULL) <> (p_path IS NULL)
    OR (p_method IS NOT NULL AND (p_method NOT IN ('POST','PUT','PATCH','DELETE')
      OR p_path !~ '^/((rpc/)?[a-zA-Z0-9_]+|functions/[a-z0-9-]+)$')) THEN
    RAISE EXCEPTION 'invalid_operation' USING ERRCODE='22023';
  END IF;
  -- Lock the actual auth session before creating state; prevent a concurrent
  -- logout and a guard request from recreating a revoked session.
  PERFORM 1 FROM auth.sessions s WHERE s.id=p_session AND s.user_id=p_user
    AND (s.not_after IS NULL OR s.not_after > now()) FOR KEY SHARE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','revoked'); END IF;
  INSERT INTO session_security.networks(session_id,user_id,network_digest)
    VALUES(p_session,p_user,p_digest) ON CONFLICT (session_id) DO NOTHING;
  SELECT * INTO observation FROM session_security.networks n
    WHERE n.session_id=p_session AND n.user_id=p_user FOR UPDATE;
  IF NOT FOUND THEN RETURN jsonb_build_object('status','revoked'); END IF;
  IF observation.blocked_at IS NOT NULL THEN
    RETURN jsonb_build_object('status','network_changed');
  END IF;
  IF observation.network_digest <> p_digest THEN
    UPDATE session_security.networks SET blocked_at=now() WHERE session_id=p_session;
    -- A profile may not exist yet during signup. Do not prevent session locking.
    INSERT INTO public.notifications(recipient_id,actor_id,type)
      SELECT p_user,p_user,'session_security'
      WHERE EXISTS(SELECT 1 FROM public.profiles WHERE id=p_user);
    RETURN jsonb_build_object('status','network_changed');
  END IF;
  UPDATE session_security.networks SET last_verified_at=now() WHERE session_id=p_session;
  IF p_method IS NOT NULL THEN
    DELETE FROM session_security.operation_grants WHERE expires_at <= now();
    INSERT INTO session_security.operation_grants(session_id,method,path,expires_at)
      VALUES(p_session,p_method,p_path,now()+interval '30 seconds') RETURNING grant_id INTO ticket;
  END IF;
  RETURN jsonb_build_object('status','active','grant',ticket);
END;
$$;
REVOKE ALL ON FUNCTION session_security.observe_network(uuid,uuid,text,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.observe_network(uuid,uuid,text,text,text) TO service_role;

-- Invoker-only Data API bridge; the actual privileged function is private.
CREATE FUNCTION public.observe_session_network(
  p_user uuid, p_session uuid, p_digest text, p_method text DEFAULT NULL, p_path text DEFAULT NULL
) RETURNS jsonb LANGUAGE sql SECURITY INVOKER SET search_path = '' AS $$
  SELECT session_security.observe_network(p_user,p_session,p_digest,p_method,p_path);
$$;
REVOKE ALL ON FUNCTION public.observe_session_network(uuid,uuid,text,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.observe_session_network(uuid,uuid,text,text,text) TO service_role;

-- The trusted edge grant is never returned to the browser. It is scoped to
-- the authenticated session and operation; it expires even on a failed request.
CREATE FUNCTION session_security.read_only_rpc(p_path text)
RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  SELECT p_path LIKE '/rpc/%' AND EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname=substring(p_path from 6)
      AND p.provolatile IN ('s','i')
  ) AND NOT EXISTS (
    SELECT 1 FROM pg_catalog.pg_proc p JOIN pg_catalog.pg_namespace n ON n.oid=p.pronamespace
    WHERE n.nspname='public' AND p.proname=substring(p_path from 6) AND p.provolatile='v'
  );
$$;
REVOKE ALL ON FUNCTION session_security.read_only_rpc(text) FROM PUBLIC, anon, authenticated;

CREATE FUNCTION session_security.authorized_operation(
  p_user uuid,p_session uuid,p_method text,p_path text,p_grant text,p_aal text
) RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT session_security.live_session(p_user,p_session)
    AND (
      NOT coalesce((SELECT guarded_mutations FROM session_security.settings WHERE singleton),false)
      -- PostgREST runs STABLE/IMMUTABLE RPCs in read-only transactions.
      OR session_security.read_only_rpc(p_path)
      OR (
        EXISTS (SELECT 1 FROM session_security.operation_grants g
          WHERE g.session_id=p_session AND g.method=p_method AND (
            g.path=p_path OR (g.path='/functions/totp-recovery' AND p_method='POST'
              AND p_path IN ('/rpc/authorize_self_totp_reenrollment','/rpc/authorize_admin_totp_reset')))
            AND g.grant_id::text=p_grant AND g.expires_at>now())
        AND (
          coalesce(p_aal,'')='aal2'
          OR NOT EXISTS (SELECT 1 FROM auth.mfa_factors f WHERE f.user_id=p_user AND f.status='verified')
          OR (p_method='POST' AND p_path='/legal_consents')
          -- This endpoint has its own TOTP verification and recovery checks.
          OR (p_method='POST' AND p_path='/functions/totp-recovery')
          OR (p_method='POST' AND p_path IN ('/rpc/authorize_self_totp_reenrollment','/rpc/authorize_admin_totp_reset')
            AND EXISTS (SELECT 1 FROM session_security.operation_grants g
              WHERE g.session_id=p_session AND g.path='/functions/totp-recovery'
                AND g.method='POST' AND g.grant_id::text=p_grant AND g.expires_at>now()))
        )
      )
    );
$$;
REVOKE ALL ON FUNCTION session_security.authorized_operation(uuid,uuid,text,text,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.authorized_operation(uuid,uuid,text,text,text,text) TO service_role;

CREATE FUNCTION public.authorize_session_operation(
  p_user uuid,p_session uuid,p_method text,p_path text,p_grant text,p_aal text
) RETURNS boolean LANGUAGE sql STABLE SECURITY INVOKER SET search_path = '' AS $$
  SELECT session_security.authorized_operation(p_user,p_session,p_method,p_path,p_grant,p_aal);
$$;
REVOKE ALL ON FUNCTION public.authorize_session_operation(uuid,uuid,text,text,text,text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.authorize_session_operation(uuid,uuid,text,text,text,text) TO service_role;

CREATE FUNCTION session_security.pre_request()
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  claims jsonb := auth.jwt();
  session_id uuid;
  method text := current_setting('request.method',true);
  path text := current_setting('request.path',true);
  headers jsonb := coalesce(nullif(current_setting('request.headers',true),''),'{}')::jsonb;
BEGIN
  IF coalesce(claims->>'role','') <> 'authenticated' THEN RETURN; END IF;
  IF coalesce(claims->>'session_id','') !~ '^[0-9a-fA-F-]{36}$' THEN
    RAISE EXCEPTION 'session_revoked' USING ERRCODE='42501';
  END IF;
  session_id := (claims->>'session_id')::uuid;
  IF NOT session_security.live_session(auth.uid(),session_id) THEN
    RAISE EXCEPTION 'session_revoked' USING ERRCODE='42501';
  END IF;
  IF path LIKE '/rest/v1/%' THEN path:=substring(path from 9); END IF;
  IF method IN ('POST','PUT','PATCH','DELETE') AND
      coalesce((SELECT guarded_mutations FROM session_security.settings WHERE singleton),false) AND
      coalesce(headers->>'content-profile','public') <> 'public' THEN
    RAISE EXCEPTION 'session_verification_required' USING ERRCODE='42501';
  END IF;
  IF method IN ('POST','PUT','PATCH','DELETE') AND NOT coalesce(session_security.authorized_operation(
      auth.uid(),session_id,method,path,headers->>'x-sharemarium-operation-grant',claims->>'aal'),false) THEN
    RAISE EXCEPTION 'session_verification_required' USING ERRCODE='42501';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION session_security.pre_request() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.pre_request() TO anon, authenticated, service_role;

-- Do not overwrite an existing operator-defined pre-request hook.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1 FROM pg_db_role_setting s, unnest(s.setconfig) c
    WHERE s.setrole='authenticator'::regrole AND c LIKE 'pgrst.db_pre_request=%'
      AND c <> 'pgrst.db_pre_request=session_security.pre_request'
  ) THEN RAISE EXCEPTION 'existing_pre_request_hook_requires_review'; END IF;
END;
$$;
ALTER ROLE authenticator SET pgrst.db_pre_request = 'session_security.pre_request';
NOTIFY pgrst, 'reload config';

-- Defense in depth for RLS-protected Data API/GraphQL/Storage paths.
-- A genuine authenticated JWT always carries a session_id. The compatibility
-- branch for missing IDs is only available before strict rollout (local SQL
-- fixtures and older integrations); PostgREST pre-request never permits it.
CREATE FUNCTION session_security.current_session_allowed()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT CASE WHEN coalesce(auth.jwt()->>'session_id','') ~ '^[0-9a-fA-F-]{36}$'
    THEN session_security.live_session(auth.uid(),(auth.jwt()->>'session_id')::uuid)
    ELSE NOT coalesce((SELECT guarded_mutations FROM session_security.settings WHERE singleton),false)
  END;
$$;
REVOKE ALL ON FUNCTION session_security.current_session_allowed() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.current_session_allowed() TO authenticated;

CREATE FUNCTION session_security.data_mutation_allowed()
RETURNS boolean LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = '' AS $$
DECLARE
  claims jsonb := auth.jwt();
  sid uuid;
  v_method text := current_setting('request.method',true);
  v_path text := current_setting('request.path',true);
  headers jsonb := coalesce(nullif(current_setting('request.headers',true),''),'{}')::jsonb;
BEGIN
  IF NOT session_security.current_session_allowed() THEN RETURN false; END IF;
  IF NOT coalesce((SELECT guarded_mutations FROM session_security.settings WHERE singleton),false)
    THEN RETURN true; END IF;
  IF coalesce(claims->>'session_id','') !~ '^[0-9a-fA-F-]{36}$' THEN RETURN false; END IF;
  sid := (claims->>'session_id')::uuid;
  IF v_path LIKE '/rest/v1/%' THEN v_path:=substring(v_path from 9); END IF;
  -- A read-only RPC exception must never become a mutation permission.
  IF coalesce(headers->>'content-profile','public') <> 'public'
    OR v_method IS NULL OR v_path IS NULL THEN RETURN false; END IF;
  RETURN EXISTS (
    SELECT 1 FROM session_security.operation_grants g WHERE g.session_id=sid
      AND g.method=v_method AND (g.path=v_path OR (g.path='/functions/totp-recovery'
        AND v_method='POST' AND v_path IN ('/rpc/authorize_self_totp_reenrollment','/rpc/authorize_admin_totp_reset')))
      AND g.grant_id::text=headers->>'x-sharemarium-operation-grant' AND g.expires_at>now()
  ) AND coalesce(session_security.authorized_operation(
    auth.uid(),sid,v_method,v_path,headers->>'x-sharemarium-operation-grant',claims->>'aal'),false);
END;
$$;
REVOKE ALL ON FUNCTION session_security.data_mutation_allowed() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.data_mutation_allowed() TO authenticated;

-- Restrictive policies do not grant access; every existing ownership/visibility
-- policy still applies. This also protects tables accessed outside PostgREST.
DO $$
DECLARE t record;
BEGIN
  FOR t IN SELECT c.relname FROM pg_catalog.pg_class c
    JOIN pg_catalog.pg_namespace n ON n.oid=c.relnamespace
    WHERE n.nspname='public' AND c.relkind IN ('r','p') AND c.relrowsecurity
  LOOP
    EXECUTE format('CREATE POLICY session_guard_live ON public.%I AS RESTRICTIVE FOR ALL TO authenticated USING ((select session_security.current_session_allowed())) WITH CHECK ((select session_security.current_session_allowed()))',t.relname);
    EXECUTE format('CREATE POLICY session_guard_insert ON public.%I AS RESTRICTIVE FOR INSERT TO authenticated WITH CHECK ((select session_security.data_mutation_allowed()))',t.relname);
    EXECUTE format('CREATE POLICY session_guard_update ON public.%I AS RESTRICTIVE FOR UPDATE TO authenticated USING ((select session_security.data_mutation_allowed())) WITH CHECK ((select session_security.data_mutation_allowed()))',t.relname);
    EXECUTE format('CREATE POLICY session_guard_delete ON public.%I AS RESTRICTIVE FOR DELETE TO authenticated USING ((select session_security.data_mutation_allowed()))',t.relname);
  END LOOP;
END;
$$;

-- Storage does not use PostgREST's pre-request hook. For avatar writes,
-- preserve all existing ownership policies and require a live session and
-- AAL2 for enrolled accounts after strict rollout. The web client checks
-- its network immediately before each avatar write via the Worker.
CREATE FUNCTION session_security.storage_write_allowed()
RETURNS boolean LANGUAGE sql STABLE SECURITY DEFINER SET search_path = '' AS $$
  SELECT session_security.current_session_allowed() AND (
    NOT coalesce((SELECT guarded_mutations FROM session_security.settings WHERE singleton),false)
    OR coalesce(auth.jwt()->>'aal','')='aal2' OR NOT EXISTS (
      SELECT 1 FROM auth.mfa_factors WHERE user_id=auth.uid() AND status='verified')
  );
$$;
REVOKE ALL ON FUNCTION session_security.storage_write_allowed() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION session_security.storage_write_allowed() TO authenticated;
CREATE POLICY session_guard_storage_insert ON storage.objects AS RESTRICTIVE
  FOR INSERT TO authenticated WITH CHECK ((select session_security.storage_write_allowed()));
CREATE POLICY session_guard_storage_update ON storage.objects AS RESTRICTIVE
  FOR UPDATE TO authenticated USING ((select session_security.storage_write_allowed()))
  WITH CHECK ((select session_security.storage_write_allowed()));
CREATE POLICY session_guard_storage_delete ON storage.objects AS RESTRICTIVE
  FOR DELETE TO authenticated USING ((select session_security.storage_write_allowed()));
