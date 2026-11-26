-- Faster dashboard: one call returns the request counts and the upcoming pending requests.
-- Before, the dashboard made three list calls (each building 20 full rows only to read a total),
-- waited for them, then loaded every pending request just to show five.
-- The numbers follow the same rules as the vehicle request list:
--  * faculty only count their own requests
--  * "approved" leaves out requests whose trip is already completed
--  * the search only narrows the upcoming list, not the counts

set check_function_bodies = off;

create or replace function public.api_dashboard_summary(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_auth();
  v_today date := public.app_today();
  v_terms text[] := case when coalesce(btrim(p_params ->> 'search'), '') = '' then null else regexp_split_to_array(btrim(p_params ->> 'search'), '\s+') end;
  v_counts jsonb; v_upcoming bigint[];
begin
  perform public.complete_finished_trips();

  select jsonb_build_object(
    'pending', count(*) filter (where r.status = 'pending'),
    'approved', count(*) filter (where r.status = 'approved' and coalesce(t.trip_status, '') <> 'completed'),
    'disapproved', count(*) filter (where r.status = 'disapproved')
  ) into v_counts
  from public.vehicle_requests r
  left join public.trips t on t.vehicle_request_id = r.id
  where v_me.role <> 'faculty' or r.requester_id = v_me.id;

  select coalesce(array_agg(x.id order by x.created_at desc, x.id desc), '{}') into v_upcoming from (
    select r.id, r.created_at
    from public.vehicle_requests r
    left join public.profiles q on q.id = r.requester_id
    where (v_me.role <> 'faculty' or r.requester_id = v_me.id)
      and r.status = 'pending'
      and coalesce(r.trip_end_date, r.trip_date) >= v_today
      and (v_terms is null or not exists (
        select 1 from unnest(v_terms) s where not (
          concat_ws(chr(1), r.destination, r.purpose, r.disapproval_reason, r.requester_name, r.requester_department,
                    r.requester_contact, q.first_name, q.last_name, q.email) ilike '%' || s || '%'
        )
      ))
    order by r.created_at desc, r.id desc
    limit 5
  ) x;

  return jsonb_build_object('data', jsonb_build_object(
    'counts', v_counts,
    'upcoming', public.collect('res_vehicle_request', v_upcoming)
  ));
end $$;
