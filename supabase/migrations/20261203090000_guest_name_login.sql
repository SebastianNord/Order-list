-- guest_name_login
-- An electrician's name is now their login name: unique in the whole app (case-insensitive) and never the same as an
-- account username. A new phone needs only name + PIN (the join code is no longer asked).
--   * guest_profiles.name unique (lower(name)); guest_name_ok replaces the per-project check
--   * guest_join / guest_set_name use the global rule
--   * guest_login(name, pin) replaces guest_recover(code, name, pin); same takeover, same lockout
--     (5 wrong tries lock that person for 15 minutes), same answer for unknown name / no PIN / wrong PIN
-- Cleanup first: guests that own nothing (no project, no items) are removed, so duplicate names cannot block the index.

delete from public.guest_profiles g
 where not exists (select 1 from public.members m where m.user_id = g.user_id)
   and not exists (select 1 from public.items i where i.by_user = g.user_id);

create unique index guest_profiles_name_key on public.guest_profiles (lower(name));

create function public.guest_name_ok(p_name text, p_uid uuid) returns boolean
language sql stable security definer set search_path = '' as $$
  select not exists (select 1 from public.guest_profiles g where lower(g.name) = lower(p_name) and g.user_id <> p_uid)
     and not exists (select 1 from public.profiles pr where lower(pr.username) = lower(p_name));
$$;
revoke all on function public.guest_name_ok(text, uuid) from public, anon, authenticated;

create or replace function public.guest_join(p_code text, p_name text default null) returns json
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

  select m.role into v_role from public.members m
   where m.user_id = v_uid and m.company_id = v_co and m.project_id = v_id;
  if v_role is null then
    if v_gp.user_id is null then
      -- first time on this phone: the name becomes the login name, so it must be free in the whole app
      if not public.guest_name_ok(v_name, v_uid) then
        return json_build_object('error', 'name_taken', 'name', v_name);
      end if;
      begin
        insert into public.guest_profiles (user_id, name) values (v_uid, v_name);
      exception when unique_violation then
        return json_build_object('error', 'name_taken', 'name', v_name);
      end;
    end if;
    insert into public.members (user_id, company_id, project_id, name, role)
      values (v_uid, v_co, v_id, v_name, 'electrician');
    v_role := 'electrician';
  end if;
  return json_build_object('kind', 'member', 'company_id', v_co, 'company_name', v_cname, 'project_id', v_id,
                           'name', v_name, 'role', v_role,
                           'has_pin', coalesce((select g.pin_hash is not null from public.guest_profiles g where g.user_id = v_uid), false));
end $$;

create or replace function public.guest_set_name(p_name text) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_name text := public.clean_name(p_name);
begin
  if v_uid is null or not public.is_guest_session()
     or not exists (select 1 from public.guest_profiles g where g.user_id = v_uid) then raise exception 'not_guest'; end if;
  if char_length(v_name) not between 2 and 30 then return json_build_object('error', 'bad_name'); end if;
  if not public.guest_name_ok(v_name, v_uid) then return json_build_object('error', 'name_taken'); end if;
  begin
    update public.guest_profiles set name = v_name where user_id = v_uid;
  exception when unique_violation then
    return json_build_object('error', 'name_taken');
  end;
  update public.members set name = v_name where user_id = v_uid;
  return json_build_object('ok', true, 'name', v_name);
end $$;

-- New phone: name + PIN. On a match this (new, empty) anonymous session takes over the old identity: projects, items
-- and favorites move, the old session is deleted. Same answer whether the name does not exist, has no PIN or the PIN
-- is wrong.
create function public.guest_login(p_name text, p_pin text) returns json
language plpgsql security definer set search_path = '' as $$
declare
  v_uid uuid := (select auth.uid());
  v_name text := public.clean_name(p_name);
  g public.guest_profiles;
begin
  if v_uid is null or not public.is_guest_session() then raise exception 'not_guest'; end if;
  if exists (select 1 from public.guest_profiles x where x.user_id = v_uid)
     or exists (select 1 from public.members m where m.user_id = v_uid) then
    return json_build_object('error', 'not_clean');
  end if;
  if public.attempts_blocked() then raise exception 'too_many_attempts'; end if;
  select * into g from public.guest_profiles gp
   where lower(gp.name) = lower(v_name) and gp.pin_hash is not null for update;
  if not found then
    perform public.note_failed_attempt();
    return json_build_object('error', 'wrong_pin');
  end if;
  if g.pin_locked_until is not null and g.pin_locked_until > now() then
    return json_build_object('error', 'locked', 'until', g.pin_locked_until);
  end if;
  if coalesce(p_pin, '') !~ '^[0-9]{6}$' or extensions.crypt(p_pin, g.pin_hash) <> g.pin_hash then
    update public.guest_profiles
       set pin_fails = case when pin_fails + 1 >= 5 then 0 else pin_fails + 1 end,
           pin_locked_until = case when pin_fails + 1 >= 5 then now() + interval '15 minutes' else pin_locked_until end
     where user_id = g.user_id;
    perform public.note_failed_attempt();
    return json_build_object('error', case when g.pin_fails + 1 >= 5 then 'locked' else 'wrong_pin' end);
  end if;

  update public.guest_profiles set user_id = v_uid, pin_fails = 0, pin_locked_until = null where user_id = g.user_id;
  update public.members   set user_id = v_uid where user_id = g.user_id;
  update public.items     set by_user = v_uid where by_user = g.user_id;
  update public.favorites set user_id = v_uid where user_id = g.user_id;
  delete from auth.users where id = g.user_id;   -- ends the old phone's session
  return json_build_object('ok', true, 'name', g.name);
end $$;
revoke all on function public.guest_login(text, text) from public, anon;
grant execute on function public.guest_login(text, text) to authenticated;

drop function public.guest_recover(text, text, text);
drop function public.guest_name_free(text, text, text, uuid);
