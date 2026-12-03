
# Session network guard (staged rollout)

This is additional protection on top of Supabase Auth, not a replacement for
JWT validation, RLS, secure email change, or MFA. A network change is a risk
signal, not proof of theft. A legitimate Wi-Fi/mobile change may require
signing in again. Only the affected session is locked; separately signed-in
devices remain usable. Do not re-enable the old client-supplied IP RPC.

## Implementation

- Cloudflare signs a keyed digest of its ingress IP, the JWT digest, timestamp,
  and intended method/path. Raw IP addresses are not newly stored. The Edge
  Function verifies the JWT and HMAC before it can create or update network
  state. Never trust forwarded IP headers or user-supplied IP values.
- First trusted observation sets the session baseline. A different network
  permanently locks that session, records one owner-visible security
  notification, then attempts local-scope GoTrue sign-out. The DB lock is
  committed before sign-out. A fresh login, including the existing TOTP flow
  for enrolled users, establishes a new session, not a reset of the old one.
- Web heartbeat checks are coalesced and run on login, foreground resume, and
  once a minute. Authenticated REST mutations and protected Edge Function
  calls pass through the same-origin Worker, which observes the network
  immediately before forwarding. A short-lived operation grant is bound to
  the session, method and path; it remains server-side.
- The Data API pre-request hook always rejects revoked/locked sessions;
  restrictive RLS checks also reject them for currently existing public
  RLS-protected tables. Once strict mode is enabled, user-owned mutations
  require an operation grant; enrolled users require AAL2 for writes apart
  from legal consent and existing TOTP recovery. Storage writes check live
  session and AAL2, with the web proxy doing the IP check before upload.
  Service role is server-only. Do not grant the private schema functions
  that accept arbitrary users/session IDs to API users.
- Security events appear in the app's existing notifications. No new mail
  provider is configured and no automatic IP-change email is sent.

## Before merging or deploying

Supabase CLI generated `20261203052139_session_network_guard.sql` in
validation run 47041984969. The candidate passed all 438 local database
assertions and is now committed under that exact migration path. The
temporary generation step has been removed. CI must revalidate the committed
migration and Flutter/Worker regressions before merging.

The agreed security policy combines existing login TOTP, the existing
privacy-password RPCs for private account information and recovery, and
the new session guard. Preserve their current checks; do not introduce
another user-facing password or an additional custom email-change workflow.
Sharemarium does not expose an email-change UI. Verify the hosted Supabase
Secure Email Change setting and password-change protections; the local
double_confirm_changes setting is not proof of the hosted configuration.
Custom IP-change email notification is deferred in favor of the existing
app notification system.

## Staging first; production requires separate approval

1. Provision an independently random 32-byte-or-longer secret for each
   environment. Set the same SESSION_GUARD_EDGE_SECRET in that environment's
   GitHub deployment secrets (passed to the Cloudflare Worker only) and
   Supabase Edge Function secrets. Never put its value in Flutter defines,
   Git, logs, responses, or shared documentation. The Flutter build receives
   only a boolean feature flag. Rotating this key changes existing network
   digests and can require users to reauthenticate; plan rotation explicitly.
2. Apply the validated migration in staging before deploying the matching
   session-guard, TOTP, deletion and billing Edge Functions. Then deploy the
   Worker and web app. The DB's strict guarded_mutations switch starts false
   so an old web build is not suddenly locked out. Legacy direct session-guard
   requests can check liveness but cannot submit a network or receive a grant.
3. Verify sign-in, TOTP enrollment/challenge/recovery, consent/registration,
   posting/editing/deleting, profile update/avatar, notifications, billing
   (use test mode), and old-token rejection after an actual network change.
   Test two independent sessions, replayed/forged grants, direct REST/RPC,
   storage writes and GraphQL paths. Verify real PostgREST request settings
   and gateway behavior, not only SQL fixtures.
4. Only after those pass, an authorized database operator enables strict
   mode in the **staging** project:
   UPDATE session_security.settings SET guarded_mutations=true WHERE singleton;
   Repeat the tests. Native/old clients do not use the web proxy; do not enable
   strict mode where such clients still need to write until compatible clients
   exist. Strict mode rejects direct writes with a bare JWT. Changing the
   setting back to false restores legacy write compatibility but leaves
   session liveness and already detected blocks in place.
5. Production must follow the same reviewed ordering; no automatic enabling
   of strict mode. Confirm actual hosted Auth settings (secure email/password
   change, MFA, session/token settings and rate limits), deployment secrets,
   and the privacy policy before launch. Run database advisors after staging
   migration. Existing public-table RLS coverage must be reviewed for any
   subsequently created tables.

## Known boundaries

IP changes before the first trusted observation, attacks from the same IP,
and compromised email/MFA or a fully compromised browser are not reliably
detected by network checks. A direct authenticated read may occur before a
network change is observed, and already executing operations are not undone.
The custom Data API hook does not control GoTrue native Auth APIs (such as
changing the Auth email/password) or every other service. Storage writes
are denied after a session is locked, but a direct Storage request before
detection is not independently IP-attested. Realtime and any exposed
definer RPCs outside the tested Data API must be separately reviewed.
Do not claim universal hijacking prevention. Email security alerts and
managed Auth account-change restrictions require a separate verified setup.
