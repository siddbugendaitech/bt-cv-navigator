-- BT_CV_Navigator: shared driver reports, login profiles, anti-fake rules, points and ranks.
-- Run once in Supabase: SQL Editor -> New query -> paste all of this -> Run.
-- Safe to run again: it creates what is missing and replaces the functions.

-- ============ Tables ============
create table if not exists public.profiles (
  id uuid primary key,
  handle text not null,
  points int not null default 0,
  reports_made int not null default 0,
  reports_removed int not null default 0,
  is_dummy boolean not null default false,
  created_at timestamptz not null default now()
);

create table if not exists public.reports (
  id bigint generated always as identity primary key,
  type text not null check (type in ('police','traffic','dot','hazard','crash','parking','weather','closure','weigh_open','weigh_closed')),
  lat double precision not null check (lat between -90 and 90),
  lon double precision not null check (lon between -180 and 180),
  reporter uuid references public.profiles(id) on delete set null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null,
  ups int not null default 0,
  downs int not null default 0,
  confirmed boolean not null default false,
  status text not null default 'active' check (status in ('active','removed'))
);
create index if not exists reports_active_idx on public.reports (status, expires_at);
create index if not exists reports_reporter_idx on public.reports (reporter, created_at);

create table if not exists public.votes (
  report_id bigint not null references public.reports(id) on delete cascade,
  user_id uuid not null references public.profiles(id) on delete cascade,
  vote smallint not null check (vote in (-1, 1)),
  created_at timestamptz not null default now(),
  primary key (report_id, user_id)
);

-- ============ Helpers ============
-- Trucker ranks (like Waze levels): points decide the rank; rank 3+ reports show as confirmed straight away.
create or replace function public.rank_level(p int) returns int language sql immutable as $$
  select case when p >= 15000 then 6 when p >= 5000 then 5 when p >= 1500 then 4
              when p >= 500 then 3 when p >= 100 then 2 else 1 end $$;
create or replace function public.rank_name(p int) returns text language sql immutable as $$
  select (array['Rookie','Road Dog','Gear Jammer','Highway Captain','Road King','Million Miler'])[public.rank_level(p)] $$;

-- Distance in metres between two points (haversine).
create or replace function public.dist_m(lat1 double precision, lon1 double precision, lat2 double precision, lon2 double precision)
returns double precision language sql immutable as $$
  select 2 * 6371000 * asin(sqrt(
    power(sin(radians(lat2 - lat1) / 2), 2) +
    cos(radians(lat1)) * cos(radians(lat2)) * power(sin(radians(lon2 - lon1) / 2), 2))) $$;

-- How long each report type stays alive (minutes), same as the app.
create or replace function public.ttl_min(t text) returns int language sql immutable as $$
  select case t when 'police' then 30 when 'traffic' then 30 when 'dot' then 30 when 'hazard' then 60
                when 'crash' then 90 when 'parking' then 45 when 'weather' then 120 when 'closure' then 240 when 'weigh_open' then 60 when 'weigh_closed' then 60 else 30 end $$;

-- ============ New user -> profile ============
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, handle)
  values (new.id, coalesce(nullif(split_part(new.email, '@', 1), ''), 'driver'))
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ============ Submit a report (all anti-fake checks happen here, on the server) ============
create or replace function public.submit_report(p_type text, p_lat double precision, p_lon double precision,
                                                p_my_lat double precision, p_my_lon double precision)
returns json language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  me public.profiles;
  dup public.reports;
  n_hour int;
  new_id bigint;
begin
  if uid is null then raise exception 'Sign in to share reports with other drivers'; end if;
  insert into public.profiles (id, handle) values (uid, 'driver') on conflict (id) do nothing;
  select * into me from public.profiles where id = uid;
  if public.ttl_min(p_type) is null or p_type not in ('police','traffic','dot','hazard','crash','parking','weather','closure','weigh_open','weigh_closed') then
    raise exception 'Unknown report type'; end if;

  -- 1. You must be there: report only near your own GPS position
  if p_my_lat is null or p_my_lon is null then raise exception 'Turn on location: reports must come from where you are'; end if;
  if public.dist_m(p_lat, p_lon, p_my_lat, p_my_lon) > 1000 then
    raise exception 'You can only report within 1 km of where you are'; end if;

  -- 2. Drivers whose reports keep getting voted away are paused
  if me.reports_removed >= 5 and me.reports_removed * 2 > me.reports_made then
    raise exception 'Reporting paused: too many of your reports were marked "not there"'; end if;

  -- 3. Rate limit: at most 10 reports per hour, and not the same type twice within 2 minutes
  select count(*) into n_hour from public.reports where reporter = uid and created_at > now() - interval '1 hour';
  if n_hour >= 10 then raise exception 'Report limit reached (10 per hour). Thanks for helping!'; end if;
  if exists (select 1 from public.reports where reporter = uid and type = p_type and created_at > now() - interval '2 minutes') then
    raise exception 'You just reported this. Wait a moment before reporting it again'; end if;

  -- 4. Duplicate: same type already reported within 300 m -> count as a confirmation instead
  select * into dup from public.reports
   where status = 'active' and expires_at > now() and type = p_type and public.dist_m(lat, lon, p_lat, p_lon) <= 300
   order by created_at desc limit 1;
  if found then
    if dup.reporter = uid then raise exception 'You already reported this'; end if;
    insert into public.votes (report_id, user_id, vote) values (dup.id, uid, 1) on conflict do nothing;
    if found then
      update public.reports set ups = ups + 1, confirmed = true,
        expires_at = greatest(expires_at, now()) + make_interval(mins => public.ttl_min(type) / 2) where id = dup.id;
      update public.profiles set points = points + 2 where id = uid;
      update public.profiles set points = points + 3 where id = dup.reporter;
    end if;
    return json_build_object('id', dup.id, 'merged', true);
  end if;

  -- 5. Trust: rank 3+ (Gear Jammer and above) shows as confirmed straight away; new drivers show as unconfirmed
  insert into public.reports (type, lat, lon, reporter, expires_at, confirmed)
  values (p_type, p_lat, p_lon, uid, now() + make_interval(mins => public.ttl_min(p_type)), public.rank_level(me.points) >= 3)
  returning id into new_id;
  update public.profiles set points = points + 5, reports_made = reports_made + 1 where id = uid;
  -- 6. Weigh station status: a fresh "open" report replaces an older "closed" one at the same scale (and the other way round)
  if p_type in ('weigh_open','weigh_closed') then
    update public.reports set status = 'removed'
     where status = 'active' and id <> new_id and public.dist_m(lat, lon, p_lat, p_lon) <= 500
       and type = case p_type when 'weigh_open' then 'weigh_closed' else 'weigh_open' end;
  end if;
  return json_build_object('id', new_id, 'merged', false);
end $$;

-- ============ Vote: still there / not there ============
create or replace function public.vote_report(p_id bigint, p_up boolean, p_my_lat double precision, p_my_lon double precision)
returns json language plpgsql security definer set search_path = public as $$
declare
  uid uuid := auth.uid();
  r public.reports;
begin
  if uid is null then raise exception 'Sign in to confirm reports'; end if;
  insert into public.profiles (id, handle) values (uid, 'driver') on conflict (id) do nothing;
  select * into r from public.reports where id = p_id and status = 'active' and expires_at > now();
  if not found then raise exception 'This report has already expired'; end if;
  if r.reporter = uid then raise exception 'You cannot vote on your own report'; end if;
  -- You must be near it to say whether it is still there (5 km)
  if p_my_lat is null or p_my_lon is null then raise exception 'Turn on location to confirm reports'; end if;
  if public.dist_m(r.lat, r.lon, p_my_lat, p_my_lon) > 5000 then
    raise exception 'You can only confirm reports within 5 km of where you are'; end if;

  insert into public.votes (report_id, user_id, vote) values (p_id, uid, case when p_up then 1 else -1 end)
    on conflict do nothing;
  if not found then raise exception 'You already voted on this report'; end if;
  update public.profiles set points = points + 1 where id = uid;

  if p_up then
    update public.reports set ups = ups + 1, confirmed = true,
      expires_at = greatest(expires_at, now()) + make_interval(mins => public.ttl_min(type) / 2) where id = p_id
      returning * into r;
    update public.profiles set points = points + 2 where id = r.reporter;
  else
    update public.reports set downs = downs + 1,
      expires_at = now() + (expires_at - now()) * 0.4 where id = p_id
      returning * into r;
    if r.downs >= 2 and r.downs > r.ups then
      update public.reports set status = 'removed' where id = p_id;
      update public.profiles set points = greatest(0, points - 10), reports_removed = reports_removed + 1 where id = r.reporter;
      return json_build_object('removed', true);
    end if;
  end if;
  return json_build_object('removed', false, 'ups', r.ups, 'downs', r.downs);
end $$;

-- ============ Change my display name ============
create or replace function public.set_handle(p_handle text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'Sign in first'; end if;
  if p_handle is null or length(trim(p_handle)) < 3 or length(trim(p_handle)) > 20 then
    raise exception 'Name must be 3 to 20 characters'; end if;
  update public.profiles set handle = trim(p_handle) where id = auth.uid();
end $$;

-- ============ Read-only views for the app ============
create or replace view public.active_reports as
  select r.id, r.type, r.lat, r.lon, r.created_at, r.expires_at, r.ups, r.downs, r.confirmed, r.reporter,
         p.handle as reporter_handle, public.rank_name(coalesce(p.points, 0)) as reporter_rank
  from public.reports r left join public.profiles p on p.id = r.reporter
  where r.status = 'active' and r.expires_at > now();

create or replace view public.leaderboard as
  select id, handle, points, public.rank_level(points) as level, public.rank_name(points) as rank,
         reports_made, is_dummy
  from public.profiles order by points desc limit 25;

-- ============ Security: nobody writes tables directly; only the functions above can ============
alter table public.profiles enable row level security;
alter table public.reports enable row level security;
alter table public.votes enable row level security;
drop policy if exists "profiles readable" on public.profiles;
create policy "profiles readable" on public.profiles for select using (true);
drop policy if exists "reports readable" on public.reports;
create policy "reports readable" on public.reports for select using (true);
revoke insert, update, delete on public.profiles, public.reports, public.votes from anon, authenticated;
grant select on public.active_reports, public.leaderboard to anon, authenticated;
revoke execute on function public.submit_report(text, double precision, double precision, double precision, double precision) from public, anon;
revoke execute on function public.vote_report(bigint, boolean, double precision, double precision) from public, anon;
revoke execute on function public.set_handle(text) from public, anon;
grant execute on function public.submit_report(text, double precision, double precision, double precision, double precision) to authenticated;
grant execute on function public.vote_report(bigint, boolean, double precision, double precision) to authenticated;
grant execute on function public.set_handle(text) to authenticated;

-- Live updates: the app is told the moment a report is added, voted on or removed
do $$ begin
  alter publication supabase_realtime add table public.reports;
exception when duplicate_object then null; when undefined_object then null; end $$;

-- ============ Dummy drivers to show the rank ladder (is_dummy = true; delete any time) ============
insert into public.profiles (id, handle, points, reports_made, is_dummy) values
  ('00000000-0000-0000-0000-000000000001', 'BigRigBobby',   18250, 2140, true),
  ('00000000-0000-0000-0000-000000000002', 'NightOwlNina',  15400, 1890, true),
  ('00000000-0000-0000-0000-000000000003', 'I80Ironhorse',   9800, 1210, true),
  ('00000000-0000-0000-0000-000000000004', 'DieselDiva',     6100,  760, true),
  ('00000000-0000-0000-0000-000000000005', 'Kenworth_Ken',   5020,  610, true),
  ('00000000-0000-0000-0000-000000000006', 'ReeferRaj',      3700,  455, true),
  ('00000000-0000-0000-0000-000000000007', 'FlatbedFrank',   2480,  300, true),
  ('00000000-0000-0000-0000-000000000008', 'TexasTina',      1620,  198, true),
  ('00000000-0000-0000-0000-000000000009', 'HazmatHank',     1100,  140, true),
  ('00000000-0000-0000-0000-000000000010', 'PeteMoreno',      840,  101, true),
  ('00000000-0000-0000-0000-000000000011', 'MidwestMaria',    560,   70, true),
  ('00000000-0000-0000-0000-000000000012', 'JerseyJay',       420,   52, true),
  ('00000000-0000-0000-0000-000000000013', 'GatorGus',        260,   33, true),
  ('00000000-0000-0000-0000-000000000014', 'LowBridgeLou',    140,   18, true),
  ('00000000-0000-0000-0000-000000000015', 'SnowChainSam',    105,   14, true),
  ('00000000-0000-0000-0000-000000000016', 'RookieRita',       45,    6, true),
  ('00000000-0000-0000-0000-000000000017', 'NewbieNate',       10,    2, true)
on conflict (id) do nothing;

-- Lets a driver take back their own report (Waze: "Remove report").
-- The +5 points from that report are taken back, so reporting and removing can't farm points.
create or replace function public.remove_my_report(p_id bigint)
returns jsonb language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); n int;
begin
  if uid is null then raise exception 'Sign in to remove reports'; end if;
  update public.reports set status = 'removed'
   where id = p_id and reporter = uid and status = 'active';
  get diagnostics n = row_count;
  if n = 0 then raise exception 'You can only remove your own active reports'; end if;
  update public.profiles set points = greatest(0, points - 5) where id = uid;
  return jsonb_build_object('removed', true);
end $$;
revoke execute on function public.remove_my_report(bigint) from public, anon;
grant execute on function public.remove_my_report(bigint) to authenticated;

-- Driver-reported diesel prices at fuel stations (Waze-style gas prices).
-- Run once in Supabase > SQL Editor. Safe to run again.
create table if not exists public.fuel_prices (
  id bigint generated always as identity primary key,
  station_key text not null,                 -- stable id: rounded coordinates of the station
  station_name text not null,
  lat double precision not null,
  lon double precision not null,
  price numeric(5,3) not null check (price between 1.5 and 9.0),
  reporter uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index if not exists fuel_prices_station_idx on public.fuel_prices (station_key, created_at desc);
create index if not exists fuel_prices_geo_idx on public.fuel_prices (lat, lon);
alter table public.fuel_prices enable row level security;
drop policy if exists "fuel prices are public" on public.fuel_prices;
create policy "fuel prices are public" on public.fuel_prices for select using (true);
revoke insert, update, delete on public.fuel_prices from anon, authenticated;

-- Latest price per station from the last 48 hours, with who reported it
create or replace view public.recent_fuel_prices as
select distinct on (f.station_key) f.station_key, f.station_name, f.lat, f.lon, f.price, f.created_at,
       p.handle as reporter_handle,
       (select count(*) from public.fuel_prices g where g.station_key = f.station_key
          and g.created_at > now() - interval '48 hours' and abs(g.price - f.price) < 0.03) as confirmations
from public.fuel_prices f join public.profiles p on p.id = f.reporter
where f.created_at > now() - interval '48 hours'
order by f.station_key, f.created_at desc;
grant select on public.recent_fuel_prices to anon, authenticated;

create or replace function public.report_fuel_price(p_name text, p_lat double precision, p_lon double precision,
  p_price numeric, p_my_lat double precision, p_my_lon double precision)
returns json language plpgsql security definer set search_path = public as $$
declare uid uuid := auth.uid(); k text; n int;
begin
  if uid is null then raise exception 'Sign in to share fuel prices'; end if;
  insert into public.profiles (id, handle) values (uid, 'driver') on conflict (id) do nothing;
  if p_price is null or p_price < 1.5 or p_price > 9 then raise exception 'Enter the diesel price per gallon, for example 3.89'; end if;
  if p_my_lat is null or p_my_lon is null then raise exception 'Turn on location: prices must come from drivers at the station'; end if;
  if public.dist_m(p_lat, p_lon, p_my_lat, p_my_lon) > 1000 then raise exception 'You can only update the price when you are at the station (within 1 km)'; end if;
  k := round(p_lat::numeric, 3)::text || ',' || round(p_lon::numeric, 3)::text;
  select count(*) into n from public.fuel_prices where reporter = uid and created_at > now() - interval '1 hour';
  if n >= 20 then raise exception 'Price update limit reached (20 per hour)'; end if;
  if exists (select 1 from public.fuel_prices where reporter = uid and station_key = k and created_at > now() - interval '10 minutes') then
    raise exception 'You just updated this station. Thanks!'; end if;
  insert into public.fuel_prices (station_key, station_name, lat, lon, price, reporter)
  values (k, left(coalesce(nullif(p_name, ''), 'Fuel station'), 80), p_lat, p_lon, round(p_price, 3), uid);
  update public.profiles set points = points + 3 where id = uid;
  return json_build_object('station', k, 'price', round(p_price, 3));
end $$;
revoke execute on function public.report_fuel_price(text, double precision, double precision, numeric, double precision, double precision) from public, anon;
grant execute on function public.report_fuel_price(text, double precision, double precision, numeric, double precision, double precision) to authenticated;
