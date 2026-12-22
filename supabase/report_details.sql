-- Report details (hidden, major, other side) and travel direction. Run once in Supabase > SQL Editor, after setup.sql.
-- Safe to run again. The app works without it; until it runs, details stay off shared reports.
alter table public.reports add column if not exists detail text;
alter table public.reports add column if not exists heading smallint check (heading between 0 and 359);

-- Uses submit_report for every anti-fake check, then adds the two new fields to a brand-new report.
create or replace function public.submit_report_v2(p_type text, p_lat double precision, p_lon double precision,
  p_my_lat double precision, p_my_lon double precision, p_detail text default null, p_heading int default null)
returns json language plpgsql security definer set search_path = public as $$
declare res json;
begin
  if p_detail is not null and p_detail not in ('Visible','Hidden','Other side','Checking trucks','Minor','Major','Slow','Heavy','Standstill',
      'On the road','On the shoulder','Wind','Ice','Fog','All lanes','One direction') then
    raise exception 'Unknown report detail'; end if;
  res := public.submit_report(p_type, p_lat, p_lon, p_my_lat, p_my_lon);
  if not (res->>'merged')::boolean then
    update public.reports set detail = p_detail, heading = ((p_heading % 360) + 360) % 360 where id = (res->>'id')::bigint;
  end if;
  return res;
end $$;
revoke execute on function public.submit_report_v2(text, double precision, double precision, double precision, double precision, text, int) from public, anon;
grant execute on function public.submit_report_v2(text, double precision, double precision, double precision, double precision, text, int) to authenticated;

create or replace view public.active_reports as
  select r.id, r.type, r.lat, r.lon, r.created_at, r.expires_at, r.ups, r.downs, r.confirmed, r.reporter,
         p.handle as reporter_handle, public.rank_name(coalesce(p.points, 0)) as reporter_rank, r.detail, r.heading
  from public.reports r left join public.profiles p on p.id = r.reporter
  where r.status = 'active' and r.expires_at > now();
