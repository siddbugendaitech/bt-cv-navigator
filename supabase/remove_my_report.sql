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
