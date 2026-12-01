-- 008: Professional role applications.
-- People still sign up as buyer or farmer (privileged roles must never be self-selected).
-- They can apply for FPO, CBF, NGO, officer or agro-dealer; an admin approves or rejects.
-- Needs 006 (adds 'officer' and 'agro_dealer' to user_role) to be applied first.
create table if not exists role_requests (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles(id) on delete cascade,
  requested_role text not null check (requested_role in ('fpo','cbf','ngo','officer','agro_dealer')),
  organisation text,
  note text,
  status text not null default 'pending' check (status in ('pending','approved','rejected')),
  decided_by uuid references profiles(id),
  decided_at timestamptz,
  created_at timestamptz not null default now()
);
create unique index if not exists role_requests_one_open on role_requests (user_id) where status = 'pending';

alter table role_requests enable row level security;
drop policy if exists rr_read on role_requests;
drop policy if exists rr_ins on role_requests;
create policy rr_read on role_requests for select using (user_id = auth.uid() or my_role()::text = 'admin');
create policy rr_ins  on role_requests for insert with check (user_id = auth.uid() and status = 'pending' and decided_by is null);
-- no update or delete policy: only decide_role_request() can change a request

-- profile_guard() (migration 002) forces approved=false for roles outside buyer/farmer/fpo/bulk/rider
-- whenever a role changes through the app. Let decide_role_request() set approved=true for admin-approved roles.
create or replace function public.profile_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or coalesce(current_setting('mavuno.allow_role_change', true), '') = 'on' then return new; end if;
  if tg_op = 'UPDATE' and new.role is not distinct from old.role then return new; end if;  -- role not changing: leave approved alone
  if new.role::text = 'admin' then raise exception 'Cannot self-assign admin'; end if;
  new.approved := new.role::text in ('buyer','farmer','fpo','bulk','rider');
  return new;
end $$;

-- Clients can never change a role (migration 003). The only exception is decide_role_request(),
-- which sets a transaction-local flag while an admin approves a request.
create or replace function public.lock_role() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and coalesce(current_setting('mavuno.allow_role_change', true), '') <> 'on' then
    new.role := old.role;
  end if;
  return new;
end $$;

create or replace function public.decide_role_request(p_id uuid, p_approve boolean) returns void
language plpgsql security definer set search_path = public as $$
declare r role_requests;
begin
  -- my_role() is NULL for unapproved users, and NULL <> 'admin' is NULL (not true), so use IS DISTINCT FROM
  if my_role() is distinct from 'admin'::user_role then raise exception 'Only admins can decide role requests'; end if;
  select * into r from role_requests where id = p_id and status = 'pending' for update;
  if not found then raise exception 'Request not found or already decided'; end if;
  update role_requests set status = case when p_approve then 'approved' else 'rejected' end,
         decided_by = auth.uid(), decided_at = now() where id = p_id;
  if p_approve then
    perform set_config('mavuno.allow_role_change', 'on', true);  -- transaction-local
    update profiles set role = r.requested_role::user_role, approved = true where id = r.user_id;
    perform set_config('mavuno.allow_role_change', 'off', true);
  end if;
end $$;
revoke execute on function public.decide_role_request(uuid, boolean) from public, anon;
grant  execute on function public.decide_role_request(uuid, boolean) to authenticated;

-- Signup: still only buyer or farmer, plus an optional pending application.
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
declare r public.user_role; rr text := new.raw_user_meta_data->>'role_request';
begin
  r := case when new.raw_user_meta_data->>'role' = 'farmer' then 'farmer'::public.user_role else 'buyer'::public.user_role end;
  insert into public.profiles (id, role, full_name, phone, county, ward)
  values (new.id, r, new.raw_user_meta_data->>'full_name', new.raw_user_meta_data->>'phone',
          new.raw_user_meta_data->>'county', new.raw_user_meta_data->>'ward')
  on conflict (id) do nothing;
  if rr in ('fpo','cbf','ngo','officer','agro_dealer') then
    insert into public.role_requests (user_id, requested_role, organisation)
    values (new.id, rr, nullif(btrim(new.raw_user_meta_data->>'organisation'), ''))
    on conflict do nothing;
  end if;
  return new;
end $$;
