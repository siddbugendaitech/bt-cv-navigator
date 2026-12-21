-- Weigh stations: adds the "Scale open" / "Scale closed" report types.
-- Run once in Supabase > SQL Editor. Safe to run again.
alter table public.reports drop constraint if exists reports_type_check;
alter table public.reports add constraint reports_type_check
  check (type in ('police','traffic','dot','hazard','crash','parking','weather','closure','weigh_open','weigh_closed'));

create or replace function public.ttl_min(t text) returns int language sql immutable as $$
  select case t when 'police' then 30 when 'traffic' then 30 when 'dot' then 30 when 'hazard' then 60
                when 'crash' then 90 when 'parking' then 45 when 'weather' then 120 when 'closure' then 240 when 'weigh_open' then 60 when 'weigh_closed' then 60 else 30 end $$;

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
