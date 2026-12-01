-- 009: Admin console support. Needs 006, 007 (audit_log) and 008 (role_requests).
-- Admins may read all profiles. Every admin action goes through a function that checks the role
-- (my_role() is NULL for unapproved users, so the check uses IS DISTINCT FROM) and writes the audit log.

drop policy if exists "admin profiles read" on profiles;
create policy "admin profiles read" on profiles for select using (my_role() is not distinct from 'admin'::user_role);

create or replace function public.admin_stats() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if my_role() is distinct from 'admin'::user_role then raise exception 'Admins only'; end if;
  return jsonb_build_object(
    'users',            (select count(*) from profiles),
    'by_role',          (select coalesce(jsonb_object_agg(role, n), '{}'::jsonb) from (select role::text as role, count(*) as n from profiles group by 1) t),
    'farms',            (select count(*) from farms),
    'farms_verified',   (select count(*) from farms where verified),
    'products',         (select count(*) from products),
    'orders',           (select count(*) from orders),
    'pending_requests', (select count(*) from role_requests where status = 'pending'));
end $$;

create or replace function public.admin_verify_farm(p_farm uuid, p_verified boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if my_role() is distinct from 'admin'::user_role then raise exception 'Admins only'; end if;
  update farms set verified = p_verified,
         verified_by = case when p_verified then auth.uid() end,
         verified_at = case when p_verified then now() end,
         verification_status = case when p_verified then 'verified' else 'awaiting_visit' end
   where id = p_farm;
  if not found then raise exception 'Farm not found'; end if;
  insert into audit_log (actor, farm_id, action)
  values (auth.uid(), p_farm, case when p_verified then 'farm_verified' else 'farm_unverified' end);
end $$;

-- Same as 008 plus an audit entry for every decision.
create or replace function public.decide_role_request(p_id uuid, p_approve boolean) returns void
language plpgsql security definer set search_path = public as $$
declare r role_requests;
begin
  if my_role() is distinct from 'admin'::user_role then raise exception 'Only admins can decide role requests'; end if;
  select * into r from role_requests where id = p_id and status = 'pending' for update;
  if not found then raise exception 'Request not found or already decided'; end if;
  update role_requests set status = case when p_approve then 'approved' else 'rejected' end,
         decided_by = auth.uid(), decided_at = now() where id = p_id;
  if p_approve then
    perform set_config('mavuno.allow_role_change', 'on', true);
    update profiles set role = r.requested_role::user_role, approved = true where id = r.user_id;
    perform set_config('mavuno.allow_role_change', 'off', true);
  end if;
  insert into audit_log (actor, action, detail)
  values (auth.uid(), case when p_approve then 'role_approved' else 'role_rejected' end,
          jsonb_build_object('user', r.user_id, 'role', r.requested_role, 'request', p_id));
end $$;

revoke execute on function public.admin_stats(), public.admin_verify_farm(uuid, boolean), public.decide_role_request(uuid, boolean) from public, anon;
grant  execute on function public.admin_stats(), public.admin_verify_farm(uuid, boolean), public.decide_role_request(uuid, boolean) to authenticated;
