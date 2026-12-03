
begin;
select no_plan();

insert into auth.users(id,aud,role,email,created_at,updated_at)
values ('7d100000-0000-4000-8000-000000000001','authenticated','authenticated',
  'network-guard-test@example.test',now(),now());
insert into public.profiles(id,username,user_id,is_private)
values ('7d100000-0000-4000-8000-000000000001','Network Guard Test','network_guard_test',false)
on conflict(id) do nothing;
insert into auth.sessions(id,user_id,created_at,updated_at)
values
('7d100000-0000-4000-8000-000000000011','7d100000-0000-4000-8000-000000000001',now(),now()),
('7d100000-0000-4000-8000-000000000012','7d100000-0000-4000-8000-000000000001',now(),now());

select ok(not has_function_privilege('authenticated',
  'public.observe_session_network(uuid,uuid,text,text,text)','EXECUTE'),
  'signed-in callers cannot register their own network evidence');
select ok(not has_function_privilege('authenticated',
  'public.authorize_session_operation(uuid,uuid,text,text,text,text)','EXECUTE'),
  'signed-in callers cannot invoke the server-only grant validator');
select ok(not has_table_privilege('authenticated','session_security.networks','SELECT'),
  'network digests are never exposed to signed-in callers');

select is(public.observe_session_network(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  repeat('a',64))->>'status','active','first verified network establishes baseline');
select is(public.observe_session_network(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000012',
  repeat('b',64))->>'status','active','another login has an independent network baseline');
select is(public.observe_session_network(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  repeat('a',64))->>'status','active','same network stays active');

update session_security.settings set guarded_mutations=true where singleton;
select is(public.authorize_session_operation(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  'PATCH','/profiles',null,'aal2'),false,'strict mode rejects direct mutation with a bare JWT');
create temp table guard_fixture(grant_id text);
insert into guard_fixture select public.observe_session_network(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  repeat('a',64),'PATCH','/profiles')->>'grant';
select is(public.authorize_session_operation(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  'PATCH','/profiles',(select grant_id from guard_fixture),'aal2'),true,'fresh exact operation grant permits update');
select is(public.authorize_session_operation(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000012',
  'PATCH','/profiles',(select grant_id from guard_fixture),'aal2'),false,'grant cannot cross sessions');
select is(public.authorize_session_operation(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  'DELETE','/posts',(select grant_id from guard_fixture),'aal2'),false,'grant cannot cross operations');

select set_config('request.jwt.claims','{"sub":"7d100000-0000-4000-8000-000000000001","role":"authenticated","session_id":"7d100000-0000-4000-8000-000000000011","aal":"aal2"}',true);
select set_config('request.method','PATCH',true);
select set_config('request.path','/profiles',true);
select set_config('request.headers','{}',true);
set local role authenticated;
select throws_ok('select session_security.pre_request()','42501','session_verification_required',
  'direct PostgREST mutation is denied');
select is(session_security.data_mutation_allowed(),false,'restrictive RLS denies the direct mutation too');
reset role;
select set_config('request.headers',jsonb_build_object('x-sharemarium-operation-grant',
  (select grant_id from guard_fixture))::text,true);
set local role authenticated;
select lives_ok('select session_security.pre_request()','valid scoped grant passes Data API guard');
select is(session_security.data_mutation_allowed(),true,'valid scoped grant passes restrictive RLS');
reset role;
update session_security.operation_grants set expires_at=now()-interval '1 second';
select is(public.authorize_session_operation(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  'PATCH','/profiles',(select grant_id from guard_fixture),'aal2'),false,'expired grant is denied');

select is(public.observe_session_network(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  repeat('c',64))->>'status','network_changed','a verified IP change locks the old session');
select is(public.observe_session_network(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011',
  repeat('a',64))->>'status','network_changed','original network cannot unlock a blocked session');
select is(public.is_active_auth_session(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000011'),false,
  'old token is blocked even before GoTrue revocation succeeds');
select is(public.is_active_auth_session(
  '7d100000-0000-4000-8000-000000000001','7d100000-0000-4000-8000-000000000012'),true,
  'independent legitimate login stays active');
select is((select count(*) from public.notifications where recipient_id='7d100000-0000-4000-8000-000000000001'
  and type='session_security'),1::bigint,'only one security notification is generated');
select set_config('request.method','GET',true);
set local role authenticated;
select throws_ok('select session_security.pre_request()','42501','session_revoked',
  'blocked session cannot read through the Data API');
select is(session_security.current_session_allowed(),false,'blocked JWT fails RLS live-session check');
select is(session_security.storage_write_allowed(),false,'blocked JWT cannot change storage objects');
reset role;

select * from finish();
rollback;
