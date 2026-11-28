-- 007: My Farm Records. Extends the existing `farms` table (no duplicate farm entity).
-- Owner has full control; anyone else gets read-only access only through an active, revocable share.

-- ---------- extend farms ----------
alter table farms
  add column if not exists farm_number   text,
  add column if not exists subcounty     text,
  add column if not exists village       text,
  add column if not exists size_acres    numeric(10,2) check (size_acres is null or size_acres >= 0),
  add column if not exists land_status   text check (land_status in ('owned','leased','family','communal','other')),
  add column if not exists farm_type     text check (farm_type in ('crop','livestock','mixed','horticulture','poultry','dairy','agroforestry','other')),
  add column if not exists soil_info     text,
  add column if not exists water_sources text[] default '{}',
  add column if not exists irrigation    text,
  add column if not exists boundary      jsonb,   -- GeoJSON Polygon. Private: never exposed in public views.
  add column if not exists notes         text;
create unique index if not exists farms_farm_number_key on farms (farm_number) where farm_number is not null;

-- ---------- access helpers (security definer so RLS does not recurse) ----------
create or replace function public.is_farm_owner(p_farm uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from farms where id = p_farm and owner_id = auth.uid())
$$;

create or replace function public.can_read_farm(p_farm uuid, p_scope text) returns boolean
language plpgsql stable security definer set search_path = public as $$
begin  -- plpgsql so the body is checked at call time (record_shares is created further down)
  return auth.uid() is not null and (
    exists (select 1 from farms where id = p_farm and owner_id = auth.uid())
    or my_role()::text = 'admin'
    or exists (
      select 1 from record_shares s
      where s.farm_id = p_farm and s.shared_with = auth.uid()
        and s.revoked_at is null and (s.expires_at is null or s.expires_at > now())
        and s.scope in (p_scope, 'all')));
end $$;
revoke execute on function public.is_farm_owner(uuid), public.can_read_farm(uuid, text) from public, anon;
grant  execute on function public.is_farm_owner(uuid), public.can_read_farm(uuid, text) to authenticated;

-- ---------- tables ----------
create table if not exists farm_plots (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  name text not null, plot_no text,
  size_acres numeric(10,2) check (size_acres is null or size_acres >= 0),
  boundary jsonb, soil_type text, irrigated boolean not null default false, notes text,
  created_at timestamptz not null default now(),
  unique (id, farm_id)
);

create table if not exists livestock_groups (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  species text not null check (species in ('poultry','dairy_cattle','beef_cattle','goats','sheep','pigs','rabbits','bees','other')),
  label text not null, breed text, acquired_on date,
  head_count integer not null default 0 check (head_count >= 0), notes text,
  created_at timestamptz not null default now(),
  unique (id, farm_id)
);

create table if not exists crop_cycles (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  plot_id uuid, crop text not null, variety text,
  planting_date date, expected_harvest date, actual_harvest date,
  seed_source text, qty_planted numeric, planting_method text,
  status text not null default 'growing' check (status in ('planned','growing','harvested','abandoned')),
  notes text, created_at timestamptz not null default now(),
  foreign key (plot_id, farm_id) references farm_plots (id, farm_id) on delete set null (plot_id)
);

create table if not exists farm_activities (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  plot_id uuid, livestock_group_id uuid,
  category text not null check (category in ('planting','fertiliser','spraying','irrigation','weeding','pruning','harvesting','feeding','vaccination','treatment','maintenance','training','officer_visit','other')),
  activity_date date not null default current_date,
  description text, quantity numeric, unit text,
  cost numeric(12,2) not null default 0 check (cost >= 0),
  responsible text, photos text[] default '{}', notes text,
  created_at timestamptz not null default now(),
  foreign key (plot_id, farm_id) references farm_plots (id, farm_id) on delete set null (plot_id),
  foreign key (livestock_group_id, farm_id) references livestock_groups (id, farm_id) on delete set null (livestock_group_id)
);

create table if not exists livestock_events (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  group_id uuid not null,
  event_type text not null check (event_type in ('birth','death','sale','feeding','vaccination','treatment','breeding','eggs','milk','weight','other')),
  event_date date not null default current_date,
  quantity numeric, unit text, amount numeric(12,2) check (amount is null or amount >= 0), notes text,
  created_at timestamptz not null default now(),
  foreign key (group_id, farm_id) references livestock_groups (id, farm_id) on delete cascade
);

create table if not exists farm_transactions (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  kind text not null check (kind in ('income','expense')),
  category text not null, tx_date date not null default current_date,
  amount numeric(12,2) not null check (amount >= 0),
  crop_cycle_id uuid references crop_cycles(id) on delete set null,
  livestock_group_id uuid, description text,
  receipt_path text,   -- path in private bucket 'farm-docs'
  created_at timestamptz not null default now(),
  foreign key (livestock_group_id, farm_id) references livestock_groups (id, farm_id) on delete set null (livestock_group_id)
);

create table if not exists harvests (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  plot_id uuid, crop_cycle_id uuid references crop_cycles(id) on delete set null,
  crop text not null, harvest_date date not null default current_date,
  qty numeric not null check (qty >= 0), unit text not null default 'kg', grade text, storage_location text,
  qty_sold numeric not null default 0 check (qty_sold >= 0),
  qty_reserved numeric not null default 0 check (qty_reserved >= 0),
  qty_lost numeric not null default 0 check (qty_lost >= 0),
  remaining numeric generated always as (qty - qty_sold - qty_reserved - qty_lost) stored,
  product_id uuid references products(id) on delete set null,
  created_at timestamptz not null default now(),
  check (qty_sold + qty_reserved + qty_lost <= qty),
  foreign key (plot_id, farm_id) references farm_plots (id, farm_id) on delete set null (plot_id)
);

create table if not exists farm_documents (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  kind text not null check (kind in ('land','photo','receipt','invoice','veterinary','soil_test','certificate','plan','other')),
  title text not null, storage_path text not null,
  created_at timestamptz not null default now()
);

create table if not exists farm_reminders (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  title text not null, category text, due_at timestamptz not null,
  done boolean not null default false,
  channel text not null default 'in_app' check (channel in ('in_app','sms','whatsapp')),
  created_at timestamptz not null default now()
);

create table if not exists record_shares (
  id uuid primary key default gen_random_uuid(),
  farm_id uuid not null references farms(id) on delete cascade,
  shared_with uuid not null references profiles(id) on delete cascade,
  scope text not null default 'summary' check (scope in ('summary','crops','livestock','finance','all')),
  expires_at timestamptz, revoked_at timestamptz,
  created_at timestamptz not null default now(),
  unique (farm_id, shared_with, scope)
);

create table if not exists audit_log (
  id bigint generated always as identity primary key,
  actor uuid, farm_id uuid, action text not null, detail jsonb, at timestamptz not null default now()
);

create index if not exists idx_farm_plots_farm on farm_plots (farm_id);
create index if not exists idx_crop_cycles_farm on crop_cycles (farm_id, status);
create index if not exists idx_activities_farm on farm_activities (farm_id, activity_date desc);
create index if not exists idx_livestock_groups_farm on livestock_groups (farm_id);
create index if not exists idx_livestock_events_farm on livestock_events (farm_id, event_date desc);
create index if not exists idx_transactions_farm on farm_transactions (farm_id, tx_date desc);
create index if not exists idx_harvests_farm on harvests (farm_id, harvest_date desc);
create index if not exists idx_documents_farm on farm_documents (farm_id);
create index if not exists idx_reminders_due on farm_reminders (farm_id, due_at) where not done;
create index if not exists idx_shares_user on record_shares (shared_with) where revoked_at is null;

-- ---------- RLS: owner writes, owner/admin/active share reads ----------
do $$
declare t record;
begin
  for t in select * from (values
    ('farm_plots','crops'),('crop_cycles','crops'),('harvests','crops'),
    ('livestock_groups','livestock'),('livestock_events','livestock'),
    ('farm_transactions','finance'),('farm_activities','all'),
    ('farm_documents','all'),('farm_reminders','all')) v(tbl, scope)
  loop
    execute format('alter table %I enable row level security', t.tbl);
    execute format('drop policy if exists %I on %I', t.tbl||'_read', t.tbl);
    execute format('drop policy if exists %I on %I', t.tbl||'_ins',  t.tbl);
    execute format('drop policy if exists %I on %I', t.tbl||'_upd',  t.tbl);
    execute format('drop policy if exists %I on %I', t.tbl||'_del',  t.tbl);
    execute format('create policy %I on %I for select using (can_read_farm(farm_id, %L))', t.tbl||'_read', t.tbl, t.scope);
    execute format('create policy %I on %I for insert with check (is_farm_owner(farm_id))', t.tbl||'_ins', t.tbl);
    execute format('create policy %I on %I for update using (is_farm_owner(farm_id)) with check (is_farm_owner(farm_id))', t.tbl||'_upd', t.tbl);
    execute format('create policy %I on %I for delete using (is_farm_owner(farm_id))', t.tbl||'_del', t.tbl);
  end loop;
end $$;

-- shares: the farm owner manages them; the recipient can see (not edit) their own
alter table record_shares enable row level security;
drop policy if exists shares_owner on record_shares;
drop policy if exists shares_recipient_read on record_shares;
create policy shares_owner on record_shares for all
  using (is_farm_owner(farm_id)) with check (is_farm_owner(farm_id) and shared_with <> auth.uid());
create policy shares_recipient_read on record_shares for select using (shared_with = auth.uid());

-- audit log: readable by the farm owner and admins; written only by the trigger below
alter table audit_log enable row level security;
drop policy if exists audit_read on audit_log;
create policy audit_read on audit_log for select using (is_farm_owner(farm_id) or my_role()::text = 'admin');

create or replace function public.audit_record_share() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    insert into audit_log (actor, farm_id, action, detail)
    values (auth.uid(), new.farm_id, 'share_granted', jsonb_build_object('to', new.shared_with, 'scope', new.scope, 'expires_at', new.expires_at));
  elsif tg_op = 'UPDATE' and old.revoked_at is null and new.revoked_at is not null then
    insert into audit_log (actor, farm_id, action, detail)
    values (auth.uid(), new.farm_id, 'share_revoked', jsonb_build_object('to', new.shared_with, 'scope', new.scope));
  end if;
  return new;
end $$;
revoke execute on function public.audit_record_share() from public, anon, authenticated;
drop trigger if exists trg_audit_share on record_shares;
create trigger trg_audit_share after insert or update on record_shares
for each row execute function public.audit_record_share();

-- ---------- private storage for receipts and farm documents ----------
-- Path convention: <auth.uid()>/<farm_id>/<file>. Shared viewers get files via short-lived signed URLs from a server function.
insert into storage.buckets (id, name, public) values ('farm-docs','farm-docs', false) on conflict (id) do nothing;
drop policy if exists "farm-docs own folder" on storage.objects;
create policy "farm-docs own folder" on storage.objects for all to authenticated
  using (bucket_id = 'farm-docs' and (storage.foldername(name))[1] = (select auth.uid())::text)
  with check (bucket_id = 'farm-docs' and (storage.foldername(name))[1] = (select auth.uid())::text);
