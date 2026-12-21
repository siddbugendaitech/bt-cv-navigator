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
