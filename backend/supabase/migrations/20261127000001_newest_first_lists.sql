-- Every module list is shown newest first (by when the record was created),
-- instead of by trip date, inspection date, name or status.
-- Only the ORDER BY of each list changes; filters, paging and permissions stay the same.
-- Lists that were already newest first: vehicle requests, trip modification requests,
-- trip requests sent to an administrator, audit log.
-- Dropdown choices (vehicles, drivers, administrators) stay alphabetical so they are easy to pick from.

set check_function_bodies = off;

create index if not exists allocations_created_idx on public.allocations (created_at desc, id desc);
create index if not exists trips_created_idx on public.trips (created_at desc, id desc);
create index if not exists vehicle_maintenance_created_idx on public.vehicle_maintenance (created_at desc, id desc);

-- ================= allocations =================

create or replace function public.api_allocations_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_auth();
  v_page int := greatest(coalesce(public.try_int(p_params ->> 'page'), 1), 1);
  v_per int := least(greatest(coalesce(public.try_int(p_params ->> 'per_page'), 20), 1), 100);
  v_search text := nullif(btrim(coalesce(p_params ->> 'search', '')), '');
  v_all bigint[]; v_ids bigint[];
begin
  if nullif(p_params ->> 'status', '') is not null and (p_params ->> 'status') not in ('scheduled', 'in_progress', 'completed', 'cancelled') then
    perform public.fail_validation('status', 'The selected status is invalid.');
  end if;
  perform public.complete_finished_trips();

  select coalesce(array_agg(a.id order by a.created_at desc, a.id desc), '{}') into v_all
  from public.allocations a
  join public.trips t on t.id = a.trip_id
  join public.vehicle_requests r on r.id = t.vehicle_request_id
  left join public.vehicles v on v.id = a.vehicle_id
  left join public.drivers d on d.id = a.driver_id
  left join public.profiles q on q.id = r.requester_id
  left join public.profiles cb on cb.id = t.cancelled_by
  where (v_me.role <> 'faculty' or r.requester_id = v_me.id)
    and (nullif(p_params ->> 'status', '') is null or t.trip_status = p_params ->> 'status')
    and (v_search is null or concat_ws(chr(1), t.destination, t.purpose, t.cancellation_reason, cb.first_name, cb.last_name,
          v.vehicle_model, v.plate_number, d.first_name, d.last_name, d.contact_number, q.first_name, q.last_name, q.email,
          r.requester_name, r.requester_department, r.requester_contact) ilike '%' || v_search || '%');

  v_ids := v_all[(v_page - 1) * v_per + 1 : v_page * v_per];
  return public.page_result(public.collect('res_allocation', v_ids), v_page, v_per, cardinality(v_all));
end $$;

-- ================= vehicle requests waiting for a trip =================

create or replace function public.api_vehicle_requests_approved() returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(r.id order by r.created_at desc, r.id desc), '{}') into v_ids
  from public.vehicle_requests r
  where r.status = 'approved' and not exists (select 1 from public.trips t where t.vehicle_request_id = r.id);
  return jsonb_build_object('data', public.collect('res_vehicle_request', v_ids));
end $$;

-- ================= trips =================

create or replace function public.api_trips_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator', 'staff');
  v_page int := greatest(coalesce(public.try_int(p_params ->> 'page'), 1), 1);
  v_per int := public.try_int(p_params ->> 'per_page');
  v_search text := nullif(btrim(coalesce(p_params ->> 'search', '')), '');
  v_all bigint[]; v_ids bigint[];
begin
  if nullif(p_params ->> 'status', '') is not null and (p_params ->> 'status') not in ('scheduled', 'in_progress', 'completed', 'cancelled') then
    perform public.fail_validation('status', 'The selected status is invalid.');
  end if;
  if nullif(p_params ->> 'trip_type', '') is not null and (p_params ->> 'trip_type') not in ('inclusive', 'exclusive') then
    perform public.fail_validation('trip_type', 'The selected trip type is invalid.');
  end if;
  perform public.complete_finished_trips();

  select coalesce(array_agg(t.id order by t.created_at desc, t.id desc), '{}') into v_all
  from public.trips t
  left join public.vehicle_requests r on r.id = t.vehicle_request_id
  left join public.vehicles v on v.id = t.vehicle_id
  left join public.drivers d on d.id = t.driver_id
  left join public.profiles q on q.id = r.requester_id
  left join public.profiles cb on cb.id = t.cancelled_by
  where (case when nullif(p_params ->> 'status', '') is not null then t.trip_status = p_params ->> 'status' else t.trip_status in ('scheduled', 'in_progress') end)
    and (nullif(p_params ->> 'trip_type', '') is null or r.trip_type = p_params ->> 'trip_type')
    and (nullif(p_params ->> 'month', '') is null or extract(month from t.trip_date) = public.try_int(p_params ->> 'month'))
    and (nullif(p_params ->> 'year', '') is null or extract(year from t.trip_date) = public.try_int(p_params ->> 'year'))
    and (v_search is null or concat_ws(chr(1), t.destination, t.purpose, t.cancellation_reason, cb.first_name, cb.last_name,
          v.vehicle_model, v.plate_number, d.first_name, d.last_name, q.first_name, q.last_name,
          r.requester_name, r.requester_department, r.requester_contact) ilike '%' || v_search || '%');

  if v_per is null then
    return jsonb_build_object('data', public.collect('res_trip', v_all));
  end if;
  v_per := least(greatest(v_per, 1), 100);
  v_ids := v_all[(v_page - 1) * v_per + 1 : v_page * v_per];
  return public.page_result(public.collect('res_trip', v_ids), v_page, v_per, cardinality(v_all));
end $$;

create or replace function public.api_my_trips(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('faculty');
  v_page int := greatest(coalesce(public.try_int(p_params ->> 'page'), 1), 1);
  v_search text := nullif(btrim(coalesce(p_params ->> 'search', '')), '');
  v_all bigint[]; v_ids bigint[];
begin
  if nullif(p_params ->> 'status', '') is not null and (p_params ->> 'status') not in ('scheduled', 'in_progress', 'completed') then
    perform public.fail_validation('status', 'The selected status is invalid.');
  end if;
  perform public.complete_finished_trips();

  select coalesce(array_agg(t.id order by t.created_at desc, t.id desc), '{}') into v_all
  from public.trips t
  join public.vehicle_requests r on r.id = t.vehicle_request_id
  left join public.vehicles v on v.id = t.vehicle_id
  left join public.drivers d on d.id = t.driver_id
  where r.requester_id = v_me.id
    and t.trip_status in ('scheduled', 'in_progress', 'completed')
    and (nullif(p_params ->> 'status', '') is null or t.trip_status = p_params ->> 'status')
    and (nullif(p_params ->> 'trip_type', '') is null or r.trip_type = p_params ->> 'trip_type')
    and (nullif(p_params ->> 'month', '') is null or extract(month from t.trip_date) = public.try_int(p_params ->> 'month'))
    and (nullif(p_params ->> 'year', '') is null or extract(year from t.trip_date) = public.try_int(p_params ->> 'year'))
    and (v_search is null or concat_ws(chr(1), t.destination, t.purpose, v.vehicle_model, v.plate_number, d.first_name, d.last_name) ilike '%' || v_search || '%');

  v_ids := v_all[(v_page - 1) * 10 + 1 : v_page * 10];
  return public.page_result(public.collect('res_trip', v_ids), v_page, 10, cardinality(v_all));
end $$;

-- ================= users =================

create or replace function public.api_users_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator');
  v_page int := greatest(coalesce(public.try_int(p_params ->> 'page'), 1), 1);
  v_terms text[] := case when coalesce(btrim(p_params ->> 'search'), '') = '' then null else regexp_split_to_array(btrim(p_params ->> 'search'), '\s+') end;
  v_all bigint[]; v_ids bigint[];
begin
  if nullif(p_params ->> 'role', '') is not null and (p_params ->> 'role') not in ('administrator', 'faculty', 'staff') then
    perform public.fail_validation('role', 'The selected role is invalid.');
  end if;

  select coalesce(array_agg(p.id order by p.created_at desc, p.id desc), '{}') into v_all
  from public.profiles p
  where (nullif(p_params ->> 'role', '') is null or p.role = p_params ->> 'role')
    and (coalesce(p_params ->> 'deletion_status', '') <> 'pending' or p.deletion_requested_at is not null)
    and (v_terms is null or not exists (
      select 1 from unnest(v_terms) t where not (
        concat_ws(chr(1), p.first_name, p.last_name, p.email, p."position", p.phone_number) ilike '%' || t || '%'
        or p.role ilike '%' || case when position(lower(t) in 'user') > 0 then 'faculty' else t end || '%'
      )
    ));

  v_ids := v_all[(v_page - 1) * 10 + 1 : v_page * 10];
  return public.page_result(public.collect('res_user', v_ids), v_page, 10, cardinality(v_all));
end $$;

-- ================= maintenance =================

create or replace function public.api_maintenance_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator', 'staff');
  v_today date := public.app_today();
  v_page int := greatest(coalesce(public.try_int(p_params ->> 'page'), 1), 1);
  v_per int := least(greatest(coalesce(public.try_int(p_params ->> 'per_page'), 10), 1), 100);
  v_search text := nullif(btrim(coalesce(p_params ->> 'search', '')), '');
  v_status text := nullif(p_params ->> 'status', '');
  v_all bigint[]; v_ids bigint[]; v_summary jsonb;
begin
  if nullif(p_params ->> 'month', '') is not null and coalesce(public.try_int(p_params ->> 'month') not between 1 and 12, true) then
    perform public.fail_validation('month', 'The month field must be between 1 and 12.');
  end if;
  if nullif(p_params ->> 'year', '') is not null and coalesce(public.try_int(p_params ->> 'year') not between 1900 and 2200, true) then
    perform public.fail_validation('year', 'The year field must be between 1900 and 2200.');
  end if;

  select coalesce(array_agg(m.id order by m.created_at desc, m.id desc), '{}') into v_all
  from public.vehicle_maintenance m join public.vehicles v on v.id = m.vehicle_id
  where (nullif(p_params ->> 'vehicle_id', '') is null or m.vehicle_id = public.try_int(p_params ->> 'vehicle_id'))
    and (nullif(p_params ->> 'type', '') is null or m.maintenance_type = p_params ->> 'type')
    and (v_status is null
         or (v_status = 'upcoming' and m.status = 'scheduled' and m.maintenance_date >= v_today)
         or (v_status = 'overdue' and m.status = 'scheduled' and m.maintenance_date < v_today)
         or (v_status not in ('upcoming', 'overdue') and m.status = v_status))
    and (v_search is null or concat_ws(chr(1), m.description, m.maintenance_type, v.plate_number, v.vehicle_model) ilike '%' || v_search || '%')
    and (nullif(p_params ->> 'year', '') is null or extract(year from m.maintenance_date) = public.try_int(p_params ->> 'year'))
    and (nullif(p_params ->> 'month', '') is null or extract(month from m.maintenance_date) = public.try_int(p_params ->> 'month'));

  v_summary := jsonb_build_object(
    'total', (select count(*) from public.vehicle_maintenance),
    'this_month', (select count(*) from public.vehicle_maintenance where extract(year from maintenance_date) = extract(year from v_today) and extract(month from maintenance_date) = extract(month from v_today)),
    'upcoming', (select count(*) from public.vehicle_maintenance where status = 'scheduled' and maintenance_date >= v_today),
    'overdue', (select count(*) from public.vehicle_maintenance where status = 'scheduled' and maintenance_date < v_today)
  );

  v_ids := v_all[(v_page - 1) * v_per + 1 : v_page * v_per];
  return public.page_result(public.collect('res_maintenance', v_ids), v_page, v_per, cardinality(v_all)) || jsonb_build_object('summary', v_summary);
end $$;

create or replace function public.api_checklists_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(c.id order by c.created_at desc, c.id desc), '{}') into v_ids
  from public.preventive_maintenance_checklists c
  where nullif(p_params ->> 'vehicle_id', '') is null or c.vehicle_id = public.try_int(p_params ->> 'vehicle_id');
  return jsonb_build_object('data', public.collect('res_checklist', v_ids));
end $$;

-- ================= motor pool forms =================

create or replace function public.api_post_travel_reports_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(p.id order by p.created_at desc, p.id desc), '{}') into v_ids
  from public.post_travel_reports p
  where nullif(p_params ->> 'vehicle_id', '') is null or p.vehicle_id = public.try_int(p_params ->> 'vehicle_id');
  return jsonb_build_object('data', public.collect('res_post_travel_report', v_ids));
end $$;

create or replace function public.api_fuel_records_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(f.id order by f.created_at desc, f.id desc), '{}') into v_ids
  from public.fuel_usage_records f
  where (nullif(p_params ->> 'vehicle_id', '') is null or f.vehicle_id = public.try_int(p_params ->> 'vehicle_id'))
    and (nullif(p_params ->> 'trip_id', '') is null or f.trip_id = public.try_int(p_params ->> 'trip_id'));
  return jsonb_build_object('data', public.collect('res_fuel_record', v_ids));
end $$;
