-- Rollback test for 20261202180000_guest_members_pin + 20261203090000_guest_name_login (name + PIN login).
-- Run it in the Supabase SQL editor (or psql) AFTER applying both migrations. Everything is
-- rolled back at the end; it prints a notice per check and stops at the first failure.
-- It signs in as test users by setting the claims auth.uid() and auth.jwt() read, so it needs a role
-- that can create users in auth.users and switch role (postgres in the SQL editor).

begin;

create schema t;
grant usage on schema t to authenticated;

-- anon = true gives an anonymous session (no account), false an account session
create function t.as_user(u uuid, anon boolean default true) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claim.sub', u::text, true);
  perform set_config('request.jwt.claims',
    json_build_object('sub', u, 'role', 'authenticated', 'is_anonymous', anon)::text, true);
  execute 'set local role authenticated';
end $$;
create function t.as_owner() returns void language plpgsql as $$
begin
  execute 'reset role';
  perform set_config('request.jwt.claim.sub', '', true);
  perform set_config('request.jwt.claims', '', true);
end $$;
create function t.fails(sql text, msg text) returns void language plpgsql as $$
begin
  begin
    execute sql;
  exception when others then
    if sqlerrm like '%' || msg || '%' then return; end if;
    raise exception 'FAIL: [%] raised [%], wanted [%]', sql, sqlerrm, msg;
  end;
  raise exception 'FAIL: [%] did not fail, wanted [%]', sql, msg;
end $$;
create function t.ok(cond boolean, what text) returns void language plpgsql as $$
begin
  if cond is not true then raise exception 'FAIL: %', what; end if;
  raise notice 'ok  %', what;
end $$;
grant execute on all functions in schema t to authenticated;

-- people: lead L and account A (accounts), guests G1 G2, new phones N1 N2 N3 (anonymous, empty)
insert into auth.users (id, is_anonymous) values
  ('11000000-0000-0000-0000-000000000000', false), ('a1000000-0000-0000-0000-000000000000', false),
  ('91000000-0000-0000-0000-000000000000', true), ('92000000-0000-0000-0000-000000000000', true),
  ('b1000000-0000-0000-0000-000000000000', true), ('b2000000-0000-0000-0000-000000000000', true),
  ('b3000000-0000-0000-0000-000000000000', true);
insert into public.companies (org_nr, name, status) values
  ('5560160680', 'Test El AB', 'approved'), ('5566770011', 'Andra El AB', 'approved');
insert into public.projects (company_id, id, lead_code_hash) values
  ('5560160680', 'P1', extensions.crypt('x', extensions.gen_salt('bf'))),
  ('5560160680', 'P2', extensions.crypt('x', extensions.gen_salt('bf'))),
  ('5560160680', 'P3', extensions.crypt('x', extensions.gen_salt('bf'))),
  ('5566770011', 'Q1', extensions.crypt('y', extensions.gen_salt('bf')));
insert into public.company_access (company_id, lead_invite_code) values ('5560160680', 'LEADCODE')
  on conflict (company_id) do update set lead_invite_code = excluded.lead_invite_code;
insert into public.project_secrets (company_id, project_id, join_code) values
  ('5560160680', 'P1', 'JOINP111'), ('5560160680', 'P2', 'JOINP222'),
  ('5560160680', 'P3', 'JOINP333'), ('5566770011', 'Q1', 'JOINQ111');
insert into public.profiles (user_id, username, company_id) values
  ('11000000-0000-0000-0000-000000000000', 'lisalead', '5560160680'),
  ('a1000000-0000-0000-0000-000000000000', 'account', '5560160680');
insert into public.members (user_id, company_id, project_id, name, role) values
  ('11000000-0000-0000-0000-000000000000', '5560160680', 'P1', 'lisalead', 'lead');

do $$
declare
  L  constant uuid := '11000000-0000-0000-0000-000000000000';
  G1 constant uuid := '91000000-0000-0000-0000-000000000000';
  G2 constant uuid := '92000000-0000-0000-0000-000000000000';
  N1 constant uuid := 'b1000000-0000-0000-0000-000000000000';
  N2 constant uuid := 'b2000000-0000-0000-0000-000000000000';
  N3 constant uuid := 'b3000000-0000-0000-0000-000000000000';
  r json; n int; i int;
begin
  -- 1) join one project, then more (also in another company); the name stays the same
  perform t.as_user(G1);
  r := public.guest_join('JOINP111', 'Erik');
  perform t.ok(r ->> 'kind' = 'member' and r ->> 'role' = 'electrician' and r ->> 'name' = 'Erik', 'guest joins P1 as Erik');
  r := public.guest_join('JOINP222', 'Somebody Else');
  perform t.ok(r ->> 'name' = 'Erik' and r ->> 'project_id' = 'P2', 'second project keeps the same name');
  r := public.guest_join('JOINQ111', null);
  perform t.ok(r ->> 'company_id' = '5566770011' and r ->> 'name' = 'Erik', 'joins a project of another company too');
  r := public.guest_join('JOINP111', null);
  perform t.ok(r ->> 'kind' = 'member', 'joining the same project again is fine');
  r := public.my_access();
  perform t.ok((r ->> 'guest')::boolean and json_array_length(r -> 'projects') = 3, 'my_access lists the three projects of the guest');

  -- 2) wrong code, lead code, unique names, bad names, non-guests
  perform t.as_user('92000000-0000-0000-0000-000000000000');
  perform t.ok(public.guest_join('NOPE1234', 'Anna') ->> 'error' = 'wrong_code', 'wrong code is refused');
  perform t.ok(public.guest_join('LEADCODE', 'Anna') ->> 'error' = 'lead_needs_account', 'lead code needs an account');
  perform t.ok(public.guest_join('JOINP111', 'erik') ->> 'error' = 'name_taken', 'name already used in the project (case-insensitive)');
  perform t.ok(public.guest_join('JOINP111', 'LISALEAD') ->> 'error' = 'name_taken', 'name of a lead is taken');
  perform t.ok(public.guest_join('JOINP111', 'Account') ->> 'error' = 'name_taken', 'username of a company account is taken');
  perform t.ok(public.guest_join('JOINP111', 'A') ->> 'error' = 'bad_name', 'name too short');
  perform t.ok(public.guest_join('JOINP222', 'erik') ->> 'error' = 'name_taken', 'a name used by someone in another project is taken (global)');
  perform t.ok(public.guest_join('JOINQ111', 'LisaLead') ->> 'error' = 'name_taken', 'username of an account in any company is taken');
  perform t.ok(public.guest_join('JOINP111', 'Anna') ->> 'role' = 'electrician', 'another name works');
  perform t.as_user(L, false);
  perform t.fails($q$select public.guest_join('JOINP111', 'Nope')$q$, 'not_guest');
  perform t.as_user(N3);
  perform t.fails($q$select public.guest_set_pin('123456')$q$, 'not_guest');

  -- 3) access rules: a guest sees and adds items only in their own projects
  perform t.as_user(G1);
  insert into public.items (company_id, project_id, text, key, by_name) values ('5560160680', 'P1', 'Kabel', 'kabel', 'Erik');
  perform t.as_user(G1);
  select count(*) into n from public.items where company_id = '5560160680' and project_id = 'P1';
  perform t.ok(n = 1, 'guest reads the items of their project');
  perform t.fails($q$insert into public.items (company_id, project_id, text, key, by_name) values ('5560160680', 'P3', 'Fel', 'fel', 'Erik')$q$,
                  'row-level security');
  perform t.as_user('92000000-0000-0000-0000-000000000000');
  select count(*) into n from public.items where company_id = '5560160680' and project_id = 'P1';
  perform t.ok(n = 1, 'another guest of the project reads it too');
  perform t.as_user(N3);
  select count(*) into n from public.items;
  perform t.ok(n = 0, 'a session that joined nothing sees no items');
  perform t.fails($q$select count(*) from public.guest_profiles$q$, 'permission denied');

  -- 4) PIN: format, set, never readable
  perform t.as_user(G1);
  perform t.ok(public.guest_set_pin('12345') ->> 'error' = 'bad_pin', 'PIN needs 6 digits');
  perform t.ok(public.guest_set_pin('12a456') ->> 'error' = 'bad_pin', 'PIN is digits only');
  perform t.ok((public.guest_set_pin('123456') ->> 'ok')::boolean, 'PIN set');
  perform t.ok((public.my_access() ->> 'has_pin')::boolean, 'my_access says the guest has a PIN');
  perform t.as_owner();
  perform t.ok((select pin_hash from public.guest_profiles where user_id = G1) <> '123456', 'PIN is stored hashed');

  -- 5) new phone (N1): wrong code, unknown name, member without PIN, wrong PIN, lockout, success
  perform t.as_user(N1);
  perform t.ok(public.guest_login('Nobody', '123456') ->> 'error' = 'wrong_pin', 'login: unknown name');
  perform t.ok(public.guest_login('Anna', '123456') ->> 'error' = 'wrong_pin', 'login: member without PIN (cannot be taken over)');
  perform t.ok(public.guest_login('lisalead', '123456') ->> 'error' = 'wrong_pin', 'login: an account (lead) cannot be taken over');
  for i in 1..4 loop
    perform t.ok(public.guest_login('Erik', '000000') ->> 'error' = 'wrong_pin', 'login: wrong PIN, try ' || i);
  end loop;
  perform t.ok(public.guest_login('Erik', '000000') ->> 'error' = 'locked', 'login: 5th wrong PIN locks');
  perform t.ok(public.guest_login('Erik', '123456') ->> 'error' = 'locked', 'login: right PIN is refused while locked');
  perform t.as_owner();
  update public.guest_profiles set pin_locked_until = now() - interval '1 minute' where user_id = G1;
  -- the failed tries counted against N1 only; use N2 for the real recovery
  perform t.as_user(N2);
  r := public.guest_login('erik', '123456');
  perform t.ok((r ->> 'ok')::boolean and r ->> 'name' = 'Erik', 'login: right PIN after the lock ended (name case-insensitive)');
  r := public.my_access();
  perform t.ok((r ->> 'guest')::boolean and json_array_length(r -> 'projects') = 3 and (r ->> 'has_pin')::boolean,
               'new phone has all three projects and the PIN');
  select count(*) into n from public.items where by_user = N2;
  perform t.ok(n = 1, 'items moved to the new phone');
  perform t.as_owner();
  perform t.ok(not exists (select 1 from auth.users where id = G1), 'old session is deleted');
  perform t.ok(not exists (select 1 from public.members where user_id = G1), 'old identity owns nothing');
  perform t.ok((select pin_fails from public.guest_profiles where user_id = N2) = 0, 'lockout state reset');

  -- 6) a phone that already joined something cannot recover (no merging)
  perform t.as_user(N3);
  perform t.ok(public.guest_join('JOINQ111', 'ERIK') ->> 'error' = 'name_taken', 'name of someone in another company is taken too');
  perform t.ok(public.guest_join('JOINP333', 'Zed') ->> 'role' = 'electrician', 'N3 joins P3 as Zed');
  perform t.ok(public.guest_login('Erik', '123456') ->> 'error' = 'not_clean', 'login refused for a phone that already joined');

  -- 7) lead tools: member list, reset PIN, promote
  perform t.as_user(L, false);
  select count(*) into n from public.project_members('5560160680', 'P1');
  perform t.ok(n = 3, 'lead sees three members of P1');
  perform t.ok((select is_guest and has_pin from public.project_members('5560160680', 'P1') where name = 'Erik'), 'list shows guest with PIN');
  perform t.ok((select is_guest and not has_pin from public.project_members('5560160680', 'P1') where name = 'Anna'), 'list shows guest without PIN');
  perform t.ok((select not is_guest from public.project_members('5560160680', 'P1') where name = 'lisalead'), 'list shows the lead as account');
  perform t.fails($q$select public.project_promote_member('5560160680', 'P1', '92000000-0000-0000-0000-000000000000')$q$, 'needs_account');
  perform public.guest_reset_pin('5560160680', 'P1', N2);
  perform t.as_owner();
  perform t.ok((select pin_hash from public.guest_profiles where user_id = N2) is null, 'lead reset the PIN');
  perform t.as_user(N2);
  perform t.ok(public.guest_login('Erik', '123456') ->> 'error' in ('wrong_pin', 'not_clean'), 'a reset PIN no longer lets anyone in');
  perform t.as_user('92000000-0000-0000-0000-000000000000');
  perform t.fails($q$select public.guest_reset_pin('5560160680', 'P1', '92000000-0000-0000-0000-000000000000')$q$, 'not_lead');
  perform t.fails($q$select public.project_members('5560160680', 'P1')$q$, 'not_lead');

  -- 8) rename: same everywhere, unique in every project; leave a project
  perform t.ok(public.guest_set_name('Anna') ->> 'ok' = 'true', 'rename to the same name is fine');
  perform t.ok(public.guest_set_name('Erik') ->> 'error' = 'name_taken', 'rename to a name used in P1 is refused');
  perform t.ok(public.guest_set_name('Anna K') ->> 'name' = 'Anna K', 'rename works');
  perform t.as_owner();
  perform t.ok((select name from public.members where user_id = G2) = 'Anna K', 'members rows follow the new name');
  perform t.as_user(N2);
  perform public.guest_leave_project('5560160680', 'P2');
  r := public.my_access();
  perform t.ok(json_array_length(r -> 'projects') = 2, 'left one project');
  perform t.as_owner();
  perform t.ok((select count(*) from public.items where by_user = N2) = 1, 'items stay after leaving');
  perform t.as_user(L, false);
  perform t.fails($q$select public.guest_leave_project('5560160680', 'P1')$q$, 'not_guest');
end $$;

-- 9) sign-up with a project join code is gone; the lead code still works
do $$
declare r json;
begin
  perform t.as_user('b3000000-0000-0000-0000-000000000000');
  r := public.signup_precheck('newuser', 'code', 'JOINP111');
  perform t.ok(r ->> 'error' = 'member_no_account', 'no account sign-up with a join code');
  r := public.signup_precheck('newuser', 'code', 'LEADCODE');
  perform t.ok((r ->> 'ok')::boolean and r ->> 'role' = 'lead', 'lead code sign-up still works');
end $$;

select t.as_owner();
rollback;
