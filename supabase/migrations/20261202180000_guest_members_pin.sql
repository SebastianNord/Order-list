-- guest_members_pin
-- Electricians no longer need an account. They join with a project join code and a name and are signed in
-- anonymously (Supabase anonymous sign-in). Leads and admins keep email + password accounts.
--   * guest_profiles: one row per anonymous electrician: name (same in every project) and an optional 6-digit PIN
--   * guest_join: join a project with the join code + name; one phone can join several projects (also in
--     different companies). Names are unique per project (case-insensitive).
--   * guest_set_pin / guest_recover: a PIN lets a person take their identity (projects, items) to a new phone.
--     PIN is stored hashed; 5 wrong tries lock that person for 15 minutes.
--   * guest_reset_pin: a lead clears a member's PIN
--   * guest_set_name / guest_leave_project
--   * my_access and project_members know about guests; a guest cannot be promoted to lead (needs an account)
--   * signing up with a project join code (electrician account) is no longer possible; the lead code still is
-- Clean cut: existing electrician-only accounts (no lead, admin or owner role) are deleted. Items stay as history.
-- Access rules (RLS) are unchanged: they look at members.user_id = auth.uid(), which also works for guests.

-- 1) Remove electrician-only accounts (email + password). Leads, company admins and the owner stay.
create temp table _doomed as
select p.user_id from public.profiles p
 where not exists (select 1 from public.admins a where a.user_id = p.user_id)
   and not exists (select 1 from public.company_admins a where a.user_id = p.user_id)
   and not exists (select 1 from public.company_leads a where a.user_id = p.user_id)
   and not exists (select 1 from public.members m where m.user_id = p.user_id and m.role = 'lead');
delete from public.members   where user_id in (select user_id from _doomed);
delete from public.favorites where user_id in (select user_id from _doomed);
delete from auth.users       where id      in (select user_id from _doomed);
drop table _doomed;

-- 2) Guest profile: name, optional PIN and its lockout state. Never readable from the app.
create table public.guest_profiles (
  user_id uuid primary key references auth.users(id) on delete cascade,
  name text not null check (char_length(name) between 2 and 30),
  pin_hash text,
  pin_fails int not null default 0,
  pin_locked_until timestamptz,
  created_at timestamptz not null default now()
);
alter table public.guest_profiles enable row level security;
revoke all on public.guest_profiles from anon, authenticated;

-- 3) Helpers (internal)
create function public.is_guest_session() returns boolean
language sql stable security definer set search_path = '' as $$
  select coalesce((select auth.jwt() ->> 'is_anonymous')::boolean, false)
     and not exists (select 1 from public.profiles p where p.user_id = (select auth.uid()));
$$;
revoke all on function public.is_guest_session() from public, anon, authenticated;

create function public.clean_name(n text) returns text
language sql immutable set search_path = '' as $$
  select btrim(regexp_replace(coalesce(n, ''), '\s+', ' ', 'g'));
$$;
revoke all on function public.clean_name(text) from public, anon, authenticated;

-- is the name free in the project? (another member, or an account of the same company, does not use it)
create function public.guest_name_free(p_company text, p_project text, p_name text, p_uid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select not exists (select 1 from public.members m
                      where m.company_id = p_company and m.project_id = p_project
                        and lower(m.name) = lower(p_name) and m.user_id <> p_uid)
     and not exists (select 1 from public.profiles pr
                      where pr.company_id = p_company and lower(pr.username) = lower(p_name) and pr.user_id <> p_uid);
$$;
revoke all on function public.guest_name_free(text, text, text, uuid) from public, anon, authenticated;

-- 4) Join a project as a guest with the join code and a name (the name is only used the first time)
create function public.guest_join(p_code text, p_name text default null) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_kind text; v_co text; v_id text; v_status text; v_cname text;
  v_gp public.guest_profiles; v_name text; v_role text;
begin
  if v_uid is null or not public.is_guest_session() then raise exception 'not_guest'; end if;
  if public.attempts_blocked() then raise exception 'too_many_attempts'; end if;
  select t.kind, t.company_id, t.project_id into v_kind, v_co, v_id from public.code_target(p_code) t;
  if v_kind is null then
    perform public.note_failed_attempt();
    return json_build_object('error', 'wrong_code');
  end if;
  if v_kind <> 'member' then return json_build_object('error', 'lead_needs_account'); end if;
  select c.status, c.name into v_status, v_cname from public.companies c where c.org_nr = v_co;
  if not found then raise exception 'company_not_found'; end if;
  if v_status = 'pending' then raise exception 'company_pending'; end if;
  if v_status = 'rejected' then raise exception 'company_rejected'; end if;

  select * into v_gp from public.guest_profiles g where g.user_id = v_uid;
  v_name := coalesce(v_gp.name, public.clean_name(p_name));
  if char_length(v_name) not between 2 and 30 then return json_build_object('error', 'bad_name'); end if;

  perform pg_advisory_xact_lock(hashtext(v_co || '/' || v_id));
  select m.role into v_role from public.members m
   where m.user_id = v_uid and m.company_id = v_co and m.project_id = v_id;
  if v_role is null then
    if not public.guest_name_free(v_co, v_id, v_name, v_uid) then
      return json_build_object('error', 'name_taken', 'name', v_name, 'known', v_gp.user_id is not null);
    end if;
    if v_gp.user_id is null then
      insert into public.guest_profiles (user_id, name) values (v_uid, v_name);
    end if;
    insert into public.members (user_id, company_id, project_id, name, role)
      values (v_uid, v_co, v_id, v_name, 'electrician');
    v_role := 'electrician';
  end if;
  return json_build_object('kind', 'member', 'company_id', v_co, 'company_name', v_cname, 'project_id', v_id,
                           'name', v_name, 'role', v_role,
                           'has_pin', coalesce((select g.pin_hash is not null from public.guest_profiles g where g.user_id = v_uid), false));
end $$;
revoke all on function public.guest_join(text, text) from public, anon;
grant execute on function public.guest_join(text, text) to authenticated;

-- 5) Change my name (same in every project). Fails if the name is taken in any of my projects.
create function public.guest_set_name(p_name text) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_name text := public.clean_name(p_name);
  r record;
begin
  if v_uid is null or not public.is_guest_session()
     or not exists (select 1 from public.guest_profiles g where g.user_id = v_uid) then raise exception 'not_guest'; end if;
  if char_length(v_name) not between 2 and 30 then return json_build_object('error', 'bad_name'); end if;
  for r in select m.company_id, m.project_id from public.members m where m.user_id = v_uid
            order by m.company_id, m.project_id loop
    perform pg_advisory_xact_lock(hashtext(r.company_id || '/' || r.project_id));
    if not public.guest_name_free(r.company_id, r.project_id, v_name, v_uid) then
      return json_build_object('error', 'name_taken', 'project', r.project_id);
    end if;
  end loop;
  update public.guest_profiles set name = v_name where user_id = v_uid;
  update public.members set name = v_name where user_id = v_uid;
  return json_build_object('ok', true, 'name', v_name);
end $$;
revoke all on function public.guest_set_name(text) from public, anon;
grant execute on function public.guest_set_name(text) to authenticated;

-- 6) Set or change my PIN (6 digits, stored hashed)
create function public.guest_set_pin(p_pin text) returns json
language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := (select auth.uid());
begin
  if v_uid is null or not public.is_guest_session()
     or not exists (select 1 from public.guest_profiles g where g.user_id = v_uid) then raise exception 'not_guest'; end if;
  if coalesce(p_pin, '') !~ '^[0-9]{6}$' then return json_build_object('error', 'bad_pin'); end if;
  update public.guest_profiles
     set pin_hash = extensions.crypt(p_pin, extensions.gen_salt('bf')), pin_fails = 0, pin_locked_until = null
   where user_id = v_uid;
  return json_build_object('ok', true);
end $$;
revoke all on function public.guest_set_pin(text) from public, anon;
grant execute on function public.guest_set_pin(text) to authenticated;

-- 7) New phone: join code of one of my projects + my name + my PIN. On a match this (new, empty) anonymous
--    session takes over the old identity: projects, items and favorites move, the old session is deleted.
--    Same answer whether the name does not exist, has no PIN or the PIN is wrong.
create function public.guest_recover(p_code text, p_name text, p_pin text) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_kind text; v_co text; v_id text; v_name text := public.clean_name(p_name);
  v_old uuid; g public.guest_profiles;
begin
  if v_uid is null or not public.is_guest_session() then raise exception 'not_guest'; end if;
  if exists (select 1 from public.guest_profiles x where x.user_id = v_uid)
     or exists (select 1 from public.members m where m.user_id = v_uid) then
    return json_build_object('error', 'not_clean');
  end if;
  if public.attempts_blocked() then raise exception 'too_many_attempts'; end if;
  select t.kind, t.company_id, t.project_id into v_kind, v_co, v_id from public.code_target(p_code) t;
  if v_kind is distinct from 'member' then
    perform public.note_failed_attempt();
    return json_build_object('error', 'wrong_pin');
  end if;
  select m.user_id into v_old from public.members m
    join public.guest_profiles gp on gp.user_id = m.user_id and gp.pin_hash is not null
   where m.company_id = v_co and m.project_id = v_id and lower(m.name) = lower(v_name);
  if v_old is null then
    perform public.note_failed_attempt();
    return json_build_object('error', 'wrong_pin');
  end if;
  select * into g from public.guest_profiles where user_id = v_old for update;
  if g.pin_locked_until is not null and g.pin_locked_until > now() then
    return json_build_object('error', 'locked', 'until', g.pin_locked_until);
  end if;
  if coalesce(p_pin, '') !~ '^[0-9]{6}$' or extensions.crypt(p_pin, g.pin_hash) <> g.pin_hash then
    update public.guest_profiles
       set pin_fails = case when pin_fails + 1 >= 5 then 0 else pin_fails + 1 end,
           pin_locked_until = case when pin_fails + 1 >= 5 then now() + interval '15 minutes' else pin_locked_until end
     where user_id = v_old;
    perform public.note_failed_attempt();
    return json_build_object('error', case when g.pin_fails + 1 >= 5 then 'locked' else 'wrong_pin' end);
  end if;

  update public.guest_profiles set user_id = v_uid, pin_fails = 0, pin_locked_until = null where user_id = v_old;
  update public.members   set user_id = v_uid where user_id = v_old;
  update public.items     set by_user = v_uid where by_user = v_old;
  update public.favorites set user_id = v_uid where user_id = v_old;
  delete from auth.users where id = v_old;   -- ends the old phone's session
  return json_build_object('ok', true, 'name', g.name);
end $$;
revoke all on function public.guest_recover(text, text, text) from public, anon;
grant execute on function public.guest_recover(text, text, text) to authenticated;

-- 8) A lead clears the PIN of a member of the project (the person can then set a new one)
create function public.guest_reset_pin(p_company text, p_id text, p_user uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_co text := regexp_replace(coalesce(p_company, ''), '\D', '', 'g');
  v_id text := upper(btrim(p_id));
begin
  if not public.is_lead(v_co, v_id) then raise exception 'not_lead'; end if;
  if not exists (select 1 from public.members m
                  where m.company_id = v_co and m.project_id = v_id and m.user_id = p_user) then
    raise exception 'no_such_member';
  end if;
  update public.guest_profiles set pin_hash = null, pin_fails = 0, pin_locked_until = null where user_id = p_user;
  if not found then raise exception 'not_guest'; end if;
end $$;
revoke all on function public.guest_reset_pin(text, text, uuid) from public, anon;
grant execute on function public.guest_reset_pin(text, text, uuid) to authenticated;

-- 9) Leave a project (guests; a lead role is never removed this way). Items stay as history.
create function public.guest_leave_project(p_company text, p_id text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_co text := regexp_replace(coalesce(p_company, ''), '\D', '', 'g');
  v_id text := upper(btrim(p_id));
begin
  if v_uid is null or not exists (select 1 from public.guest_profiles g where g.user_id = v_uid) then
    raise exception 'not_guest';
  end if;
  delete from public.members where user_id = v_uid and company_id = v_co and project_id = v_id and role = 'electrician';
  delete from public.favorites where user_id = v_uid and company_id = v_co and project_id = v_id;
end $$;
revoke all on function public.guest_leave_project(text, text) from public, anon;
grant execute on function public.guest_leave_project(text, text) to authenticated;

-- 10) Where does this session belong? Guests have no profile: answer with their name and projects.
create or replace function public.my_access() returns json
language plpgsql stable security definer set search_path = '' as $$
declare v_uid uuid := (select auth.uid()); v_prof public.profiles; v_gp public.guest_profiles;
begin
  if v_uid is null then raise exception 'not_signed_in'; end if;
  select * into v_prof from public.profiles p where p.user_id = v_uid;
  if not found then
    select * into v_gp from public.guest_profiles g where g.user_id = v_uid;
    if not found then return json_build_object('profile', false, 'guest', false); end if;
    return json_build_object(
      'profile', false, 'guest', true, 'username', v_gp.name, 'has_pin', v_gp.pin_hash is not null,
      'projects', coalesce((select json_agg(y) from (
          select m.company_id, c.name as company_name, m.project_id, m.name, m.role
            from public.members m
            join public.companies c on c.org_nr = m.company_id
           where m.user_id = v_uid and c.status = 'approved'
           order by c.name, m.project_id) y), '[]'::json));
  end if;
  return json_build_object(
    'profile', true,
    'username', v_prof.username,
    'company_id', v_prof.company_id,
    'company_name', (select c.name from public.companies c where c.org_nr = v_prof.company_id),
    'is_admin', public.is_company_admin(v_prof.company_id),
    'staff', coalesce((select json_agg(x) from (
        select c.org_nr as company_id, c.name as company_name,
               exists (select 1 from public.company_admins a where a.company_id = c.org_nr and a.user_id = v_uid) as admin
          from public.companies c
         where c.status = 'approved'
           and (exists (select 1 from public.company_admins a where a.company_id = c.org_nr and a.user_id = v_uid)
             or exists (select 1 from public.company_leads l where l.company_id = c.org_nr and l.user_id = v_uid))
         order by c.name) x), '[]'::json),
    'projects', coalesce((select json_agg(y) from (
        select m.company_id, c.name as company_name, m.project_id, m.name, m.role
          from public.members m
          join public.companies c on c.org_nr = m.company_id
         where m.user_id = v_uid and c.status = 'approved'
         order by c.name, m.project_id) y), '[]'::json));
end $$;

-- 11) Team tab: say which members are guests and whether they have a PIN
drop function public.project_members(text, text);
create function public.project_members(p_company text, p_id text)
returns table (user_id uuid, name text, role text, joined_at timestamptz, last_item_at timestamptz,
               is_guest boolean, has_pin boolean)
language plpgsql stable security definer set search_path = '' as $$
declare
  v_co text := regexp_replace(coalesce(p_company, ''), '\D', '', 'g');
  v_id text := upper(btrim(p_id));
begin
  if not public.is_lead(v_co, v_id) then raise exception 'not_lead'; end if;
  return query
    select m.user_id, m.name, m.role, m.joined_at,
           (select max(i.created_at) from public.items i
             where i.company_id = m.company_id and i.project_id = m.project_id and i.by_user = m.user_id),
           (g.user_id is not null), coalesce(g.pin_hash is not null, false)
      from public.members m
      left join public.guest_profiles g on g.user_id = m.user_id
     where m.company_id = v_co and m.project_id = v_id
     order by (m.role = 'lead') desc, lower(m.name);
end $$;
revoke all on function public.project_members(text, text) from public, anon;
grant execute on function public.project_members(text, text) to authenticated;

-- 12) Only people with an account can become lead
create or replace function public.project_promote_member(p_company text, p_id text, p_user uuid)
returns void language plpgsql security definer set search_path = '' as $$
declare
  v_co text := regexp_replace(coalesce(p_company, ''), '\D', '', 'g');
  v_id text := upper(btrim(p_id));
begin
  if not public.is_lead(v_co, v_id) then raise exception 'not_lead'; end if;
  if not exists (select 1 from public.profiles p where p.user_id = p_user) then raise exception 'needs_account'; end if;
  update public.members set role = 'lead'
   where company_id = v_co and project_id = v_id and user_id = p_user;
  if not found then raise exception 'no_such_member'; end if;
end $$;

-- 13) Signing up with a project join code (electrician account) is gone: electricians use guest_join.
--     The lead code and admin code paths are unchanged.
create or replace function public.signup_resolve(p_username text, p_kind text, p_code text, p_company text, p_company_name text)
returns json language plpgsql security definer set search_path = '' as $$
declare
  v_user text := btrim(coalesce(p_username, ''));
  v_co text; v_id text; v_kind text; v_status text; v_cname text; v_name text;
begin
  if not public.valid_username(v_user) then return json_build_object('error', 'bad_username'); end if;
  if exists (select 1 from public.profiles p where lower(p.username) = lower(v_user)) then
    return json_build_object('error', 'username_taken');
  end if;
  if public.attempts_blocked() then raise exception 'too_many_attempts'; end if;

  if p_kind = 'code' then
    select t.kind, t.company_id, t.project_id into v_kind, v_co, v_id from public.code_target(p_code) t;
    if v_kind is null then
      perform public.note_failed_attempt();
      return json_build_object('error', 'wrong_code');
    end if;
    if v_kind = 'member' then return json_build_object('error', 'member_no_account'); end if;
  elsif p_kind = 'admin' then
    if public.norm_code(p_code) <> '' then
      select a.company_id into v_co from public.company_access a
       where a.admin_code_digest = public.admin_code_digest(p_code);
    end if;
    if v_co is null then
      perform public.note_failed_attempt();
      return json_build_object('error', 'wrong_code');
    end if;
    v_kind := 'admin';
  elsif p_kind = 'company' then
    v_co := regexp_replace(coalesce(p_company, ''), '\D', '', 'g');
    if char_length(v_co) = 12 and left(v_co, 2) = '16' then v_co := substr(v_co, 3); end if;
    v_name := btrim(regexp_replace(coalesce(p_company_name, ''), '\s+', ' ', 'g'));
    if not public.valid_org_nr(v_co) or v_co = '0000000000' then return json_build_object('error', 'bad_org_nr'); end if;
    if substr(v_co, 3, 1) < '2' then return json_build_object('error', 'personal_number'); end if;
    if char_length(v_name) not between 2 and 60 then return json_build_object('error', 'bad_company_name'); end if;
    if exists (select 1 from public.companies c where c.org_nr = v_co) then
      return json_build_object('error', 'company_exists');
    end if;
    return json_build_object('ok', true, 'role', 'admin', 'company_id', v_co,
                             'company_name', v_name, 'new_company', true);
  else
    raise exception 'bad_kind';
  end if;

  select c.status, c.name into v_status, v_cname from public.companies c where c.org_nr = v_co;
  if not found then return json_build_object('error', 'wrong_code'); end if;
  if v_status = 'pending' then return json_build_object('error', 'company_pending'); end if;
  if v_status = 'rejected' then return json_build_object('error', 'company_rejected'); end if;
  return json_build_object('ok', true, 'role', v_kind, 'company_id', v_co, 'company_name', v_cname, 'project_id', v_id);
end $$;
