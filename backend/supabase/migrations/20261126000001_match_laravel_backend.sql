-- Brings the Supabase backend in line with the Laravel backend (codebase-backend):
--  * Trip Modification Requests (date, end date, times, destination, purpose, passengers, trip type)
--  * Editing an approved request creates a pending Date Change Request instead of resetting the request
--  * New endpoints: trip edit/show, allocation show, drivers, vehicle status, approved requests,
--    post-travel reports, fuel usage records, checklist update
--  * Staff get the same access the Laravel routes give them
--  * Account deletion processing (Laravel: users:process-deletions)

set check_function_bodies = off;

-- ================= schema =================

alter table public.reschedule_requests
  add column if not exists old_trip_end_date date,
  add column if not exists new_trip_end_date date,
  add column if not exists old_departure_time time,
  add column if not exists new_departure_time time,
  add column if not exists old_estimated_return_time time,
  add column if not exists new_estimated_return_time time,
  add column if not exists old_destination varchar(255),
  add column if not exists new_destination varchar(255),
  add column if not exists old_purpose varchar(255),
  add column if not exists new_purpose varchar(255),
  add column if not exists old_number_of_passengers int,
  add column if not exists new_number_of_passengers int,
  add column if not exists old_trip_type varchar(20),
  add column if not exists new_trip_type varchar(20),
  add column if not exists old_authorized_passengers varchar(255),
  add column if not exists new_authorized_passengers varchar(255);

create index if not exists reschedule_requests_trip_status_idx on public.reschedule_requests (trip_id, status);

-- ================= small helpers =================

-- Laravel keeps times as HH:MM (no seconds)
create or replace function public.hm(t time) returns time language sql immutable as $$
  select make_time(extract(hour from t)::int, extract(minute from t)::int, 0) $$;

-- A date-time from a form. Without an offset it is read as Philippine time.
create or replace function public.try_ts(t text) returns timestamptz language plpgsql stable as $$
begin
  if t is null or btrim(t) = '' then return null; end if;
  if t ~ '\d{2}:\d{2}(:\d{2}(\.\d+)?)?\s*(Z|[+-]\d{2}(:?\d{2})?)$' then return t::timestamptz; end if;
  return t::timestamp at time zone 'Asia/Manila';
exception when others then
  return null;
end $$;

-- Only the allowed keys, with "" turned into null (like Laravel's ConvertEmptyStringsToNull)
create or replace function public.body_patch(p_body jsonb, p_allowed text[]) returns jsonb language sql immutable as $$
  select coalesce(jsonb_object_agg(e.key, case when e.value = '""'::jsonb then 'null'::jsonb else e.value end), '{}'::jsonb)
  from jsonb_each(coalesce(p_body, '{}'::jsonb)) e where e.key = any (p_allowed) $$;

create or replace function public.v_label(f text) returns text language sql immutable as $$
  select replace(f, '_', ' ') $$;

create or replace function public.v_required(e jsonb, b jsonb, f text) returns jsonb language sql immutable as $$
  select case when coalesce(btrim(b ->> f), '') = ''
    then public.err_add(e, f, 'The ' || public.v_label(f) || ' field is required.') else e end $$;

create or replace function public.v_date(e jsonb, b jsonb, f text) returns jsonb language sql immutable as $$
  select case when coalesce(b ->> f, '') <> '' and public.try_date(b ->> f) is null
    then public.err_add(e, f, 'The ' || public.v_label(f) || ' field must be a valid date.') else e end $$;

create or replace function public.v_min0(e jsonb, b jsonb, f text) returns jsonb language sql immutable as $$
  select case
    when coalesce(b ->> f, '') = '' then e
    when public.try_num(b ->> f) is null then public.err_add(e, f, 'The ' || public.v_label(f) || ' field must be a number.')
    when public.try_num(b ->> f) < 0 then public.err_add(e, f, 'The ' || public.v_label(f) || ' field must be at least 0.')
    else e end $$;

create or replace function public.v_max(e jsonb, b jsonb, f text, n int) returns jsonb language sql immutable as $$
  select case when length(coalesce(b ->> f, '')) > n
    then public.err_add(e, f, 'The ' || public.v_label(f) || ' field must not be greater than ' || n || ' characters.') else e end $$;

create or replace function public.v_time(e jsonb, b jsonb, f text) returns jsonb language sql immutable as $$
  select case when coalesce(b ->> f, '') <> '' and public.try_time(b ->> f) is null
    then public.err_add(e, f, 'The ' || public.v_label(f) || ' field must match the format H:i.') else e end $$;

create or replace function public.v_min1(e jsonb, b jsonb, f text) returns jsonb language sql immutable as $$
  select case when coalesce(b ->> f, '') <> '' and coalesce(public.try_int(b ->> f) < 1, true)
    then public.err_add(e, f, 'The ' || public.v_label(f) || ' field must be at least 1.') else e end $$;

-- ================= resources =================

create or replace function public.res_vehicle_request(p_id bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', r.id, 'status', r.status, 'trip_status', t.trip_status, 'booking_source', coalesce(r.booking_source, 'online'),
    'requester_name', coalesce(nullif(r.requester_name, ''), public.full_name(q.first_name, q.last_name)),
    'requester_department', r.requester_department, 'requester_contact', r.requester_contact,
    'destination', r.destination, 'purpose', r.purpose,
    'trip_date', r.trip_date::text, 'trip_end_date', r.trip_end_date::text,
    'travel_days', (r.trip_end_date - r.trip_date) + 1,
    'trip_type', r.trip_type, 'departure_time', r.departure_time::text, 'return_time', r.estimated_return_time::text,
    'passengers', r.passengers, 'number_of_passengers', r.number_of_passengers,
    'disapproval_reason', r.disapproval_reason, 'edit_reason', r.edit_reason,
    'approved_by', r.approved_by, 'approved_date', public.iso(r.approved_date),
    'modification_pending', pm.id is not null,
    'pending_modification_request', case when pm.id is null then null else jsonb_build_object(
      'id', pm.id, 'new_date', pm.new_date::text, 'new_departure_time', pm.new_departure_time::text,
      'new_estimated_return_time', pm.new_estimated_return_time::text, 'new_destination', pm.new_destination,
      'new_purpose', pm.new_purpose, 'new_number_of_passengers', pm.new_number_of_passengers, 'reason', pm.reason
    ) end,
    'requested_by', case when q.id is null then null else jsonb_build_object('id', q.id, 'first_name', q.first_name, 'last_name', q.last_name) end,
    'created_at', public.iso(r.created_at)
  ) from public.vehicle_requests r
  left join public.profiles q on q.id = r.requester_id
  left join public.trips t on t.vehicle_request_id = r.id
  left join lateral (
    select x.* from public.reschedule_requests x where x.trip_id = t.id and x.status = 'pending' order by x.id desc limit 1
  ) pm on true
  where r.id = p_id $$;

create or replace function public.res_trip(p_id bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', t.id, 'allocation_id', a.id,
    'modification_pending', pm.id is not null,
    'pending_modification_request', case when pm.id is null then null else jsonb_build_object(
      'id', pm.id, 'old_date', pm.old_date::text, 'new_date', pm.new_date::text,
      'new_departure_time', pm.new_departure_time::text, 'new_estimated_return_time', pm.new_estimated_return_time::text,
      'new_destination', pm.new_destination, 'new_purpose', pm.new_purpose,
      'new_number_of_passengers', pm.new_number_of_passengers, 'reason', pm.reason
    ) end,
    'vehicle_request_id', t.vehicle_request_id, 'vehicle_id', t.vehicle_id, 'driver_id', t.driver_id,
    'trip_date', t.trip_date::text, 'departure_time', t.departure_time::text,
    'estimated_return_time', t.estimated_return_time::text, 'destination', t.destination, 'purpose', t.purpose,
    'trip_status', t.trip_status, 'actual_departure_time', t.actual_departure_time::text,
    'actual_return_time', t.actual_return_time::text, 'actual_mileage', t.actual_mileage, 'notes', t.notes,
    'cancellation_reason', t.cancellation_reason,
    'cancelled_by', public.full_name(cb.first_name, cb.last_name),
    'cancelled_at', public.iso(t.cancelled_at),
    'vehicle_request', case when r.id is null then null else jsonb_build_object(
      'id', r.id, 'status', r.status, 'trip_type', r.trip_type, 'trip_date', r.trip_date::text,
      'trip_end_date', r.trip_end_date::text, 'number_of_passengers', r.number_of_passengers,
      'booking_source', coalesce(r.booking_source, 'online'),
      'requester_name', coalesce(nullif(r.requester_name, ''), public.full_name(q.first_name, q.last_name)),
      'requester_department', r.requester_department, 'requester_contact', r.requester_contact,
      'requester', case when q.id is null then null else jsonb_build_object('id', q.id, 'first_name', q.first_name, 'last_name', q.last_name) end
    ) end,
    'vehicle', case when v.id is null then null else jsonb_build_object('id', v.id, 'plate_number', v.plate_number, 'vehicle_model', v.vehicle_model) end,
    'driver', case when d.id is null then null else jsonb_build_object(
      'id', d.id, 'first_name', d.first_name, 'last_name', d.last_name,
      'name', public.full_name(d.first_name, d.last_name), 'contact_number', d.contact_number) end
  ) from public.trips t
  left join public.allocations a on a.trip_id = t.id
  left join public.vehicle_requests r on r.id = t.vehicle_request_id
  left join public.profiles q on q.id = r.requester_id
  left join public.profiles cb on cb.id = t.cancelled_by
  left join public.vehicles v on v.id = t.vehicle_id
  left join public.drivers d on d.id = t.driver_id
  left join lateral (
    select x.* from public.reschedule_requests x where x.trip_id = t.id and x.status = 'pending' order by x.id desc limit 1
  ) pm on true
  where t.id = p_id $$;

create or replace function public.res_reschedule(p_id bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', x.id, 'status', x.status, 'old_date', x.old_date::text, 'new_date', x.new_date::text,
    'old_departure_time', x.old_departure_time::text, 'new_departure_time', x.new_departure_time::text,
    'old_estimated_return_time', x.old_estimated_return_time::text, 'new_estimated_return_time', x.new_estimated_return_time::text,
    'old_destination', x.old_destination, 'new_destination', x.new_destination,
    'old_purpose', x.old_purpose, 'new_purpose', x.new_purpose,
    'old_number_of_passengers', x.old_number_of_passengers, 'new_number_of_passengers', x.new_number_of_passengers,
    'old_trip_end_date', x.old_trip_end_date::text, 'new_trip_end_date', x.new_trip_end_date::text,
    'old_trip_type', x.old_trip_type, 'new_trip_type', x.new_trip_type,
    'old_authorized_passengers', x.old_authorized_passengers, 'new_authorized_passengers', x.new_authorized_passengers,
    'reason', x.reason, 'admin_reason', x.admin_reason,
    'requested_by', nullif(public.full_name(rq.first_name, rq.last_name), ''),
    'handled_by', nullif(public.full_name(h.first_name, h.last_name), ''),
    'handled_at', public.iso(x.handled_at), 'created_at', public.iso(x.created_at),
    'allocation_id', (select a.id from public.allocations a where a.trip_id = x.trip_id),
    'trip', jsonb_build_object(
      'id', t.id, 'destination', t.destination, 'trip_date', t.trip_date::text,
      'trip_end_date', coalesce(vr.trip_end_date, t.trip_date)::text,
      'departure_time', t.departure_time::text, 'estimated_return_time', t.estimated_return_time::text,
      'vehicle', jsonb_build_object('id', v.id, 'plate_number', v.plate_number, 'vehicle_model', v.vehicle_model, 'capacity', v.capacity),
      'driver', jsonb_build_object('id', d.id, 'name', nullif(public.full_name(d.first_name, d.last_name), ''), 'contact_number', d.contact_number)
    )
  ) from public.reschedule_requests x
  left join public.trips t on t.id = x.trip_id
  left join public.vehicle_requests vr on vr.id = t.vehicle_request_id
  left join public.vehicles v on v.id = t.vehicle_id
  left join public.drivers d on d.id = t.driver_id
  left join public.profiles rq on rq.id = x.requested_by
  left join public.profiles h on h.id = x.handled_by
  where x.id = p_id $$;

create or replace function public.res_driver(p_id bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', d.id, 'first_name', d.first_name, 'last_name', d.last_name, 'name', public.full_name(d.first_name, d.last_name),
    'license_number', d.license_number, 'license_expiry_date', d.license_expiry_date::text,
    'contact_number', d.contact_number, 'address', d.address,
    'assigned_vehicle_id', d.assigned_vehicle_id, 'is_available', d.is_available
  ) from public.drivers d where d.id = p_id $$;

create or replace function public.res_post_travel_report(p_id bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', p.id,
    'vehicle', jsonb_build_object('id', v.id, 'plate_number', v.plate_number, 'vehicle_model', v.vehicle_model),
    'trip_id', p.trip_id, 'travel_date_from', p.travel_date_from::text, 'travel_date_to', p.travel_date_to::text,
    'places_of_travel', p.places_of_travel, 'defects_observed', p.defects_observed, 'defects_incurred', p.defects_incurred,
    'remarks', p.remarks, 'drivers', p.drivers, 'arrival_at', public.iso(p.arrival_at), 'created_at', public.iso(p.created_at)
  ) from public.post_travel_reports p join public.vehicles v on v.id = p.vehicle_id where p.id = p_id $$;

create or replace function public.res_fuel_record(p_id bigint) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', f.id,
    'vehicle', jsonb_build_object('id', v.id, 'plate_number', v.plate_number, 'vehicle_model', v.vehicle_model),
    'trip_id', f.trip_id, 'record_date', f.record_date::text,
    'balance_in_tank', f.balance_in_tank::float8, 'issuance_from_stock', f.issuance_from_stock::float8,
    'fuel_purchased', f.fuel_purchased::float8, 'fuel_used', f.fuel_used::float8, 'end_trip_balance', f.end_trip_balance::float8,
    'riv_no', f.riv_no, 'riv_date', f.riv_date::text, 'or_no', f.or_no, 'or_date', f.or_date::text,
    'lubricating_oil', f.lubricating_oil::float8, 'diesel_water', f.diesel_water::float8, 'gear_oil', f.gear_oil::float8,
    'brake_fluid', f.brake_fluid::float8, 'flushing_oil', f.flushing_oil::float8, 'grease', f.grease::float8,
    'drivers', f.drivers, 'created_at', public.iso(f.created_at)
  ) from public.fuel_usage_records f join public.vehicles v on v.id = f.vehicle_id where f.id = p_id $$;

-- ================= allocation logic =================

-- New optional arguments change the signatures, so the old versions are removed first
-- (otherwise calls with default arguments become ambiguous).
drop function if exists public.trip_range(bigint, date);
drop function if exists public.shift_trip_date(bigint, date);
drop function if exists public.assert_assignable(bigint, bigint, bigint, bigint, date, boolean);

-- First and last day of a request's trip. With p_new the whole range moves to start on that date;
-- with p_new_end the last day is set explicitly.
create or replace function public.trip_range(p_request bigint, p_new date default null, p_new_end date default null, out o_start date, out o_end date)
language plpgsql stable as $$
declare r public.vehicle_requests;
begin
  select * into r from public.vehicle_requests where id = p_request;
  o_start := r.trip_date;
  o_end := coalesce(r.trip_end_date, r.trip_date);
  if p_new is not null then
    o_end := o_end + (p_new - o_start);
    o_start := p_new;
  end if;
  if p_new_end is not null then
    o_end := p_new_end;
  end if;
end $$;

-- Writes the new date on the trip and its request. The end date moves by the same number of days
-- unless an explicit end date is given. No checks here.
create or replace function public.shift_trip_date(p_trip bigint, p_new date, p_new_end date default null) returns date language plpgsql as $$
declare t public.trips; v_old date;
begin
  select * into t from public.trips where id = p_trip;
  v_old := t.trip_date;
  update public.trips set trip_date = p_new where id = p_trip;
  update public.vehicle_requests
    set trip_date = p_new,
        trip_end_date = coalesce(p_new_end, coalesce(trip_end_date, v_old) + (p_new - v_old))
    where id = t.vehicle_request_id;
  return v_old;
end $$;

-- p_departure / p_return replace the request's times when the trip times are also being changed
create or replace function public.assert_assignable(
  p_request bigint, p_vehicle bigint, p_driver bigint,
  p_current_trip bigint default null, p_new_date date default null, p_allow_pending boolean default false,
  p_new_end date default null, p_departure time default null, p_return time default null
) returns void language plpgsql as $$
declare
  r public.vehicle_requests; v public.vehicles; d public.drivers; ct public.trips;
  v_start date; v_end date; v_existing bigint;
begin
  select * into r from public.vehicle_requests where id = p_request;
  select * into v from public.vehicles where id = p_vehicle;
  select * into d from public.drivers where id = p_driver;
  if p_current_trip is not null then
    select * into ct from public.trips where id = p_current_trip;
  end if;
  select o_start, o_end into v_start, v_end from public.trip_range(p_request, p_new_date, p_new_end);

  if not (p_allow_pending and r.status = 'pending') and r.status <> 'approved' then
    perform public.fail_validation('vehicle_request_id', 'Only approved vehicle requests can be allocated a vehicle and driver.');
  end if;

  select id into v_existing from public.trips where vehicle_request_id = p_request limit 1;
  if v_existing is not null and v_existing is distinct from p_current_trip then
    perform public.fail_validation('vehicle_request_id', 'This request already has a trip allocated (trip #' || v_existing || ').');
  end if;

  perform public.assert_no_conflicts(p_vehicle, p_driver, v_start, v_end, p_current_trip,
    coalesce(p_departure, r.departure_time), coalesce(p_return, r.estimated_return_time));

  if ct.id is null or p_vehicle <> ct.vehicle_id then
    if not v.is_active or v.status not in ('available', 'in_use') then
      perform public.fail_validation('vehicle_id', 'This vehicle is currently ''' || v.status || ''' and is not ready for dispatch.');
    end if;
  end if;

  if ct.id is null or p_driver <> ct.driver_id then
    if not d.is_available and not exists (
      select 1 from public.trips where driver_id = p_driver and trip_status in ('scheduled', 'in_progress')
    ) then
      perform public.fail_validation('driver_id', 'This driver is currently marked unavailable.');
    end if;
    perform public.assert_license(p_driver, v_end);
  end if;

  if p_new_date is not null then
    perform public.assert_license(p_driver, v_end);
  end if;
end $$;

-- Marks finished trips as completed. A pending trip modification pauses completion until it is reviewed.
create or replace function public.complete_finished_trips() returns int language plpgsql security definer set search_path = public as $$
declare v_ids bigint[]; t record;
begin
  select coalesce(array_agg(x.id), '{}') into v_ids
  from public.trips x
  left join public.vehicle_requests r on r.id = x.vehicle_request_id
  where x.trip_status in ('scheduled', 'in_progress')
    and x.estimated_return_time is not null
    and x.trip_date <= public.app_today()
    and (coalesce(r.trip_end_date, x.trip_date) + x.estimated_return_time) <= public.app_now()
    and not exists (select 1 from public.reschedule_requests p where p.trip_id = x.id and p.status = 'pending');

  if cardinality(v_ids) = 0 then
    return 0;
  end if;

  update public.trips set trip_status = 'completed' where id = any (v_ids);

  for t in select vehicle_id, driver_id from public.trips where id = any (v_ids) loop
    perform public.free_vehicle_and_driver(t.vehicle_id, t.driver_id);
  end loop;

  return cardinality(v_ids);
end $$;

-- ================= notifications =================

create or replace function public.api_notifications_summary() returns jsonb language plpgsql stable security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff');
begin
  return jsonb_build_object('data', jsonb_build_object(
    'pending_requests', (select count(*) from public.vehicle_requests where status = 'pending'),
    'open_maintenance', (select count(*) from public.vehicle_maintenance where status = 'in_progress'),
    'needs_allocation', (select count(*) from public.vehicle_requests r where r.status in ('pending', 'approved') and not exists (select 1 from public.trips t where t.vehicle_request_id = r.id)),
    'pending_date_changes', (select count(*) from public.reschedule_requests where status = 'pending')
  ));
end $$;

-- ================= vehicle requests =================

create or replace function public.api_vehicle_requests_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_auth();
  v_page int := greatest(coalesce(public.try_int(p_params ->> 'page'), 1), 1);
  v_per int := least(greatest(coalesce(public.try_int(p_params ->> 'per_page'), 10), 1), 100);
  v_status text := nullif(p_params ->> 'status', '');
  v_terms text[] := case when coalesce(btrim(p_params ->> 'search'), '') = '' then null else regexp_split_to_array(btrim(p_params ->> 'search'), '\s+') end;
  v_all bigint[]; v_ids bigint[];
begin
  perform public.complete_finished_trips();

  select coalesce(array_agg(r.id order by r.created_at desc, r.id desc), '{}') into v_all
  from public.vehicle_requests r
  left join public.profiles q on q.id = r.requester_id
  where (v_me.role <> 'faculty' or r.requester_id = v_me.id)
    -- "completed" = approved with a completed trip; "approved" leaves those out
    and (
      v_status is null
      or (v_status = 'completed' and r.status = 'approved'
          and exists (select 1 from public.trips t where t.vehicle_request_id = r.id and t.trip_status = 'completed'))
      or (v_status = 'approved' and r.status = 'approved'
          and not exists (select 1 from public.trips t where t.vehicle_request_id = r.id and t.trip_status = 'completed'))
      or (v_status not in ('completed', 'approved') and r.status = v_status)
    )
    and (nullif(p_params ->> 'trip_type', '') is null or r.trip_type = p_params ->> 'trip_type')
    and (nullif(p_params ->> 'year', '') is null or extract(year from r.trip_date) = public.try_int(p_params ->> 'year'))
    and (nullif(p_params ->> 'month', '') is null or extract(month from r.trip_date) = public.try_int(p_params ->> 'month'))
    and (v_terms is null or not exists (
      select 1 from unnest(v_terms) t where not (
        concat_ws(chr(1), r.destination, r.purpose, r.disapproval_reason, r.requester_name, r.requester_department,
                  r.requester_contact, q.first_name, q.last_name, q.email) ilike '%' || t || '%'
      )
    ));

  v_ids := v_all[(v_page - 1) * v_per + 1 : v_page * v_per];
  return public.page_result(public.collect('res_vehicle_request', v_ids), v_page, v_per, cardinality(v_all));
end $$;

create or replace function public.api_vehicle_request_show(p_id bigint) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_auth(); r public.vehicle_requests;
begin
  select * into r from public.vehicle_requests where id = p_id;
  if r.id is null then perform public.fail(404, 'No query results for model [App\Models\VehicleRequest] ' || p_id); end if;
  if v_me.role = 'faculty' and r.requester_id is distinct from v_me.id then
    perform public.fail(403, 'You are not authorized to view this request.');
  end if;
  perform public.complete_finished_trips();
  return jsonb_build_object('data', public.res_vehicle_request(p_id));
end $$;

-- Approved requests that do not have a trip yet
create or replace function public.api_vehicle_requests_approved() returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(r.id order by r.trip_date, r.departure_time, r.id), '{}') into v_ids
  from public.vehicle_requests r
  where r.status = 'approved' and not exists (select 1 from public.trips t where t.vehicle_request_id = r.id);
  return jsonb_build_object('data', public.collect('res_vehicle_request', v_ids));
end $$;

-- Faculty edit their own request.
-- A pending request is updated directly. An approved request (reason required) is left as it is,
-- and a pending Date Change Request is created; the trip keeps its assignment until it is reviewed.
create or replace function public.api_vehicle_request_edit(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('faculty');
  b jsonb := public.strip_empty(coalesce(p_body, '{}'::jsonb));
  r public.vehicle_requests; t public.trips; v_errs jsonb := '{}'::jsonb; v_approved boolean;
  d1 date; d2 date; t1 time; t2 time;
  v_old_end date; v_new_end date; v_old_ret time; v_new_ret time; v_new_pax int;
begin
  select * into r from public.vehicle_requests where id = p_id;
  if r.id is null then perform public.fail(404, 'No query results for model [App\Models\VehicleRequest] ' || p_id); end if;
  if r.requester_id is distinct from v_me.id or r.status not in ('pending', 'approved') then
    perform public.fail(403, 'This action is unauthorized.');
  end if;
  v_approved := r.status = 'approved';

  if v_approved then
    -- Only the dates and times can change here; the other details are optional.
    d1 := public.try_date(b ->> 'trip_date');
    d2 := public.try_date(b ->> 'trip_end_date');
    t1 := public.try_time(b ->> 'departure_time');
    t2 := public.try_time(b ->> 'estimated_return_time');
    v_errs := public.v_required(v_errs, b, 'trip_date');
    v_errs := public.v_date(v_errs, b, 'trip_date');
    v_errs := public.v_date(v_errs, b, 'trip_end_date');
    if d1 is not null and d2 is not null and d2 < d1 then
      v_errs := public.err_add(v_errs, 'trip_end_date', 'The trip end date field must be a date after or equal to trip date.');
    end if;
    if b ? 'trip_type' and (b ->> 'trip_type') not in ('inclusive', 'exclusive') then
      v_errs := public.err_add(v_errs, 'trip_type', 'The selected trip type is invalid.');
    end if;
    v_errs := public.v_required(v_errs, b, 'departure_time');
    v_errs := public.v_time(v_errs, b, 'departure_time');
    v_errs := public.v_time(v_errs, b, 'estimated_return_time');
    if t1 is not null and t2 is not null and t2 <= t1 then
      v_errs := public.err_add(v_errs, 'estimated_return_time', 'The estimated return time field must be a time after departure time.');
    end if;
    v_errs := public.v_max(v_errs, b, 'destination', 255);
    v_errs := public.v_max(v_errs, b, 'purpose', 255);
    v_errs := public.v_max(v_errs, b, 'passengers', 255);
    v_errs := public.v_min1(v_errs, b, 'number_of_passengers');
    if coalesce(btrim(b ->> 'edit_reason'), '') = '' then
      v_errs := public.err_add(v_errs, 'edit_reason', 'Please give a reason for this Date Change Request.');
    end if;
  else
    v_errs := public.validate_trip_fields(b, false);
  end if;
  v_errs := public.v_max(v_errs, b, 'edit_reason', 500);
  perform public.throw_if_errors(v_errs);

  select * into t from public.trips where vehicle_request_id = p_id;
  if t.id is not null and t.trip_status <> 'scheduled' then
    perform public.fail(422, 'This request can no longer be edited because its trip is already ' || t.trip_status || '.');
  end if;

  if v_approved then
    if t.id is null then perform public.fail(422, 'An approved request with no trip cannot create a date change.'); end if;
    if exists (select 1 from public.reschedule_requests where trip_id = t.id and status = 'pending') then
      perform public.fail(422, 'This trip already has a pending Date Change Request.');
    end if;

    v_old_end := coalesce(r.trip_end_date, t.trip_date);
    select o_end into v_new_end from public.trip_range(r.id, d1, d2);
    v_old_ret := public.hm(t.estimated_return_time);
    v_new_ret := coalesce(public.hm(t2), v_old_ret);
    v_new_pax := coalesce(public.try_int(b ->> 'number_of_passengers'), r.number_of_passengers);

    if d1 = t.trip_date and v_new_end = v_old_end and public.hm(t1) = public.hm(t.departure_time)
       and v_new_ret is not distinct from v_old_ret then
      perform public.fail(422, 'No trip dates or times were changed.');
    end if;

    insert into public.reschedule_requests (
      trip_id, requested_by, old_date, new_date, old_trip_end_date, new_trip_end_date,
      old_trip_type, new_trip_type, old_departure_time, new_departure_time,
      old_estimated_return_time, new_estimated_return_time, old_destination, new_destination,
      old_purpose, new_purpose, old_number_of_passengers, new_number_of_passengers,
      old_authorized_passengers, new_authorized_passengers, reason, status
    ) values (
      t.id, v_me.id, t.trip_date, d1, v_old_end, v_new_end,
      r.trip_type, r.trip_type, public.hm(t.departure_time), public.hm(t1),
      v_old_ret, v_new_ret, t.destination, t.destination,
      t.purpose, t.purpose, r.number_of_passengers, v_new_pax,
      r.passengers, r.passengers, btrim(b ->> 'edit_reason'), 'pending'
    );

    perform public.log_action(v_me.id, 'EDIT_VEHICLE_REQUEST', 'vehicle_requests', p_id::text);
    return jsonb_build_object('message', 'Date Change Request submitted successfully.', 'data', public.res_vehicle_request(p_id));
  end if;

  if t.id is not null then
    delete from public.trips where id = t.id;
    perform public.free_vehicle_and_driver(t.vehicle_id, t.driver_id);
  end if;

  update public.vehicle_requests set
    trip_date = (b ->> 'trip_date')::date, trip_end_date = (b ->> 'trip_end_date')::date,
    trip_type = b ->> 'trip_type', departure_time = (b ->> 'departure_time')::time,
    destination = b ->> 'destination', purpose = b ->> 'purpose',
    estimated_return_time = (b ->> 'estimated_return_time')::time, passengers = b ->> 'passengers',
    number_of_passengers = (b ->> 'number_of_passengers')::int,
    edit_reason = case when p_body ? 'edit_reason' then nullif(btrim(p_body ->> 'edit_reason'), '') else edit_reason end
  where id = p_id;

  perform public.log_action(v_me.id, 'EDIT_VEHICLE_REQUEST', 'vehicle_requests', p_id::text);
  return jsonb_build_object('message', 'Vehicle request updated successfully.', 'data', public.res_vehicle_request(p_id));
end $$;

-- ================= allocations =================

create or replace function public.api_allocation_show(p_id bigint) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_auth(); v_requester bigint; v_found boolean;
begin
  select true, r.requester_id into v_found, v_requester
  from public.allocations a
  left join public.trips t on t.id = a.trip_id
  left join public.vehicle_requests r on r.id = t.vehicle_request_id
  where a.id = p_id;
  if v_found is null then perform public.fail(404, 'No query results for model [App\Models\Allocation] ' || p_id); end if;
  if v_me.role = 'faculty' and v_requester is distinct from v_me.id then
    perform public.fail(403, 'You may only view the trips of your own requests.');
  end if;
  return jsonb_build_object('data', public.res_allocation(p_id));
end $$;

create or replace function public.api_allocation_update(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator'); v_errs jsonb := '{}'::jsonb;
  a public.allocations; t public.trips; v_veh bigint; v_drv bigint; v_status text; v_new date; v_reason text;
  v_vchg boolean; v_dchg boolean; v_schg boolean; v_active boolean; v_datechg boolean; v_old date;
begin
  select * into a from public.allocations where id = p_id;
  if a.id is null then perform public.fail(404, 'No query results for model [App\Models\Allocation] ' || p_id); end if;
  select * into t from public.trips where id = a.trip_id;

  v_veh := coalesce(public.try_int(p_body ->> 'vehicle_id'), a.vehicle_id);
  v_drv := coalesce(public.try_int(p_body ->> 'driver_id'), a.driver_id);
  v_status := coalesce(nullif(p_body ->> 'status', ''), t.trip_status);
  v_new := public.try_date(p_body ->> 'new_date');
  v_reason := nullif(btrim(coalesce(p_body ->> 'reason', '')), '');

  if not exists (select 1 from public.vehicles where id = v_veh) then v_errs := public.err_add(v_errs, 'vehicle_id', 'Vehicle not found.'); end if;
  if not exists (select 1 from public.drivers where id = v_drv) then v_errs := public.err_add(v_errs, 'driver_id', 'Driver not found.'); end if;
  if nullif(p_body ->> 'status', '') is not null and (p_body ->> 'status') not in ('scheduled', 'in_progress', 'completed') then
    v_errs := public.err_add(v_errs, 'status', 'The selected status is invalid.');
  end if;
  if nullif(p_body ->> 'new_date', '') is not null then
    if v_new is null then v_errs := public.err_add(v_errs, 'new_date', 'The new date field must match the format Y-m-d.');
    elsif v_new < public.app_today() then v_errs := public.err_add(v_errs, 'new_date', 'The new date field must be a date after or equal to today.'); end if;
    if v_reason is null then v_errs := public.err_add(v_errs, 'reason', 'Please give a reason for changing the date.'); end if;
  end if;
  perform public.throw_if_errors(v_errs);

  v_vchg := v_veh <> t.vehicle_id;
  v_dchg := v_drv <> t.driver_id;
  v_schg := v_status <> t.trip_status;
  v_active := t.trip_status in ('scheduled', 'in_progress');
  v_datechg := v_new is not null and v_new <> t.trip_date;

  -- Approved trips change their date through a Date Change Request
  if v_datechg and exists (select 1 from public.vehicle_requests where id = t.vehicle_request_id and status = 'approved') then
    perform public.fail_validation('new_date', 'Approved trips cannot be updated directly. Submit a Date Change Request.');
  end if;
  if not v_active and (v_vchg or v_dchg or v_schg or v_datechg) then
    perform public.fail_validation('status', 'This trip is already ' || t.trip_status || ' and can no longer be changed. Create a new request instead.');
  end if;
  if v_datechg and t.trip_status <> 'scheduled' then
    perform public.fail_validation('new_date', 'Only scheduled trips can have their date changed (this trip is ' || t.trip_status || ').');
  end if;

  if v_active and (v_vchg or v_dchg or v_datechg) then
    perform 1 from public.vehicles where id = v_veh for update;
    perform 1 from public.drivers where id = v_drv for update;
    perform public.assert_assignable(t.vehicle_request_id, v_veh, v_drv, t.id, case when v_datechg then v_new end, false);
  end if;

  if v_vchg then
    update public.vehicles set status = 'available' where id = t.vehicle_id;
    update public.vehicles set status = 'in_use' where id = v_veh;
  end if;
  if v_dchg then
    update public.drivers set is_available = true where id = t.driver_id;
    update public.drivers set is_available = false, assigned_vehicle_id = v_veh where id = v_drv;
  elsif v_vchg then
    update public.drivers set assigned_vehicle_id = v_veh where id = v_drv;
  end if;

  update public.trips set vehicle_id = v_veh, driver_id = v_drv, trip_status = v_status where id = t.id;
  update public.allocations set vehicle_id = v_veh, driver_id = v_drv,
    notes = case when p_body ? 'notes' then nullif(p_body ->> 'notes', '') else notes end
    where id = p_id;

  if v_datechg then
    v_old := public.shift_trip_date(t.id, v_new);
    delete from public.reschedule_requests where trip_id = t.id and status = 'pending';
    insert into public.reschedule_requests (trip_id, requested_by, old_date, new_date, reason, status, handled_by, handled_at)
    values (t.id, v_me.id, v_old, v_new, v_reason, 'approved', v_me.id, now());
  end if;

  if v_status = 'completed' then
    update public.vehicles set status = 'available' where id = v_veh;
    update public.drivers set is_available = true where id = v_drv;
  end if;

  perform public.log_action(v_me.id, 'UPDATE_ALLOCATION', 'allocations', p_id::text);
  return jsonb_build_object('data', public.res_allocation(p_id));
end $$;

-- Quick add from the allocation page: administrators and staff (as in the Laravel routes)
create or replace function public.api_create_driver(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_errs jsonb := '{}'::jsonb; v_parts text[]; v_last text; v_first text; v_id bigint;
begin
  if coalesce(btrim(p_body ->> 'name'), '') = '' then v_errs := public.err_add(v_errs, 'name', 'The name field is required.');
  elsif length(p_body ->> 'name') > 120 then v_errs := public.err_add(v_errs, 'name', 'The name field must not be greater than 120 characters.'); end if;
  if coalesce(p_body ->> 'contact_number', '') = '' then v_errs := public.err_add(v_errs, 'contact_number', 'The contact number field is required.');
  elsif (p_body ->> 'contact_number') !~ '^09[0-9]{9}$' then v_errs := public.err_add(v_errs, 'contact_number', 'The contact number field format is invalid.'); end if;
  if coalesce(btrim(p_body ->> 'license_number'), '') = '' then v_errs := public.err_add(v_errs, 'license_number', 'The license number field is required.');
  elsif length(p_body ->> 'license_number') > 50 then v_errs := public.err_add(v_errs, 'license_number', 'The license number field must not be greater than 50 characters.');
  elsif exists (select 1 from public.drivers where license_number = p_body ->> 'license_number') then v_errs := public.err_add(v_errs, 'license_number', 'The license number has already been taken.'); end if;
  if public.try_date(p_body ->> 'license_expiry_date') is null then v_errs := public.err_add(v_errs, 'license_expiry_date', 'The license expiry date field must match the format Y-m-d.'); end if;
  perform public.throw_if_errors(v_errs);

  v_parts := regexp_split_to_array(btrim(p_body ->> 'name'), '\s+');
  v_last := v_parts[array_length(v_parts, 1)];
  v_first := case when array_length(v_parts, 1) > 1 then array_to_string(v_parts[1 : array_length(v_parts, 1) - 1], ' ') else v_parts[1] end;

  insert into public.drivers (first_name, last_name, contact_number, license_number, license_expiry_date, is_available)
  values (v_first, v_last, p_body ->> 'contact_number', p_body ->> 'license_number', (p_body ->> 'license_expiry_date')::date, true)
  returning id into v_id;
  perform public.log_action(v_me.id, 'CREATE_DRIVER', 'drivers', v_id::text);
  return jsonb_build_object('data', public.driver_option(v_id));
end $$;

create or replace function public.api_create_vehicle(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_errs jsonb := '{}'::jsonb; v_cap int := public.try_int(p_body ->> 'capacity'); v_id bigint;
begin
  if coalesce(btrim(p_body ->> 'plate_number'), '') = '' then v_errs := public.err_add(v_errs, 'plate_number', 'The plate number field is required.');
  elsif length(p_body ->> 'plate_number') > 20 then v_errs := public.err_add(v_errs, 'plate_number', 'The plate number field must not be greater than 20 characters.');
  elsif exists (select 1 from public.vehicles where plate_number = p_body ->> 'plate_number') then v_errs := public.err_add(v_errs, 'plate_number', 'The plate number has already been taken.'); end if;
  if coalesce(btrim(p_body ->> 'vehicle_model'), '') = '' then v_errs := public.err_add(v_errs, 'vehicle_model', 'The vehicle model field is required.');
  elsif length(p_body ->> 'vehicle_model') > 100 then v_errs := public.err_add(v_errs, 'vehicle_model', 'The vehicle model field must not be greater than 100 characters.'); end if;
  if length(coalesce(p_body ->> 'vehicle_type', '')) > 50 then v_errs := public.err_add(v_errs, 'vehicle_type', 'The vehicle type field must not be greater than 50 characters.'); end if;
  if v_cap is null then v_errs := public.err_add(v_errs, 'capacity', 'The capacity field is required.');
  elsif v_cap < 1 or v_cap > 100 then v_errs := public.err_add(v_errs, 'capacity', 'The capacity field must be between 1 and 100.'); end if;
  perform public.throw_if_errors(v_errs);

  insert into public.vehicles (plate_number, vehicle_model, vehicle_type, capacity, status, is_active)
  values (p_body ->> 'plate_number', p_body ->> 'vehicle_model', coalesce(nullif(p_body ->> 'vehicle_type', ''), 'Not specified'), v_cap, 'available', true)
  returning id into v_id;
  perform public.log_action(v_me.id, 'CREATE_VEHICLE', 'vehicles', v_id::text);
  return jsonb_build_object('data', public.vehicle_option(v_id));
end $$;

-- ================= trip modification requests =================

-- Faculty ask for a change to their own scheduled trip; they do not move the trip themselves.
create or replace function public.reschedule_request_store(p_allocation bigint, p_body jsonb, p_action text) returns jsonb language plpgsql as $$
declare
  v_me public.profiles := public.require_role('faculty');
  b jsonb := public.strip_empty(coalesce(p_body, '{}'::jsonb));
  t public.trips; r public.vehicle_requests; v_errs jsonb := '{}'::jsonb; v_id bigint; f text;
  v_new_date date; v_new_end date; v_old_end date; v_new_dep time; v_new_ret time;
  v_new_dest text; v_new_purpose text; v_new_pax int;
begin
  select tr.* into t from public.allocations a join public.trips tr on tr.id = a.trip_id where a.id = p_allocation;
  if t.id is null then perform public.fail(404, 'No query results for model [App\Models\Allocation] ' || p_allocation); end if;
  select * into r from public.vehicle_requests where id = t.vehicle_request_id;
  if r.requester_id is distinct from v_me.id then
    perform public.fail(403, 'You may only request date changes for your own trips.');
  end if;

  foreach f in array array['new_date', 'date'] loop
    if b ? f then
      if public.try_date(b ->> f) is null then v_errs := public.err_add(v_errs, f, 'The ' || public.v_label(f) || ' field must match the format Y-m-d.');
      elsif public.try_date(b ->> f) < public.app_today() then v_errs := public.err_add(v_errs, f, 'The ' || public.v_label(f) || ' field must be a date after or equal to today.'); end if;
    end if;
  end loop;
  foreach f in array array['time', 'new_departure_time', 'new_estimated_return_time'] loop
    v_errs := public.v_time(v_errs, b, f);
  end loop;
  foreach f in array array['passengers', 'new_number_of_passengers', 'new_passengers'] loop
    v_errs := public.v_min1(v_errs, b, f);
  end loop;
  v_errs := public.v_max(v_errs, b, 'new_destination', 255);
  v_errs := public.v_max(v_errs, b, 'new_purpose', 255);
  v_errs := public.v_required(v_errs, b, 'reason');
  v_errs := public.v_max(v_errs, b, 'reason', 500);
  perform public.throw_if_errors(v_errs);

  if t.trip_status <> 'scheduled' then
    perform public.fail(422, 'A ' || t.trip_status || ' trip can no longer be modified.');
  end if;
  if exists (select 1 from public.reschedule_requests where trip_id = t.id and status = 'pending') then
    perform public.fail(422, 'This trip already has a pending Date Change Request.');
  end if;

  v_new_date := coalesce(public.try_date(b ->> 'new_date'), public.try_date(b ->> 'date'), t.trip_date);
  v_new_dep := public.hm(coalesce(public.try_time(b ->> 'new_departure_time'), public.try_time(b ->> 'time'), t.departure_time));
  v_new_ret := public.hm(coalesce(public.try_time(b ->> 'new_estimated_return_time'), t.estimated_return_time));
  v_new_dest := coalesce(b ->> 'new_destination', t.destination);
  v_new_purpose := coalesce(b ->> 'new_purpose', t.purpose);
  v_new_pax := coalesce(public.try_int(b ->> 'new_number_of_passengers'), public.try_int(b ->> 'new_passengers'),
                        public.try_int(b ->> 'passengers'), r.number_of_passengers);
  v_old_end := coalesce(r.trip_end_date, t.trip_date);
  select o_end into v_new_end from public.trip_range(r.id, v_new_date);

  if v_new_date = t.trip_date
     and v_new_dep = public.hm(t.departure_time)
     and v_new_ret is not distinct from public.hm(t.estimated_return_time)
     and v_new_dest = t.destination
     and v_new_purpose = t.purpose
     and v_new_pax is not distinct from r.number_of_passengers then
    perform public.fail(422, 'No trip details were changed.');
  end if;

  insert into public.reschedule_requests (
    trip_id, requested_by, old_date, new_date, old_trip_end_date, new_trip_end_date,
    old_trip_type, new_trip_type, old_authorized_passengers, new_authorized_passengers,
    old_departure_time, new_departure_time, old_estimated_return_time, new_estimated_return_time,
    old_destination, new_destination, old_purpose, new_purpose,
    old_number_of_passengers, new_number_of_passengers, reason, status
  ) values (
    t.id, v_me.id, t.trip_date, v_new_date, v_old_end, v_new_end,
    r.trip_type, r.trip_type, r.passengers, r.passengers,
    public.hm(t.departure_time), v_new_dep, public.hm(t.estimated_return_time), v_new_ret,
    t.destination, v_new_dest, t.purpose, v_new_purpose,
    r.number_of_passengers, v_new_pax, btrim(b ->> 'reason'), 'pending'
  ) returning id into v_id;

  perform public.log_action(v_me.id, p_action, 'reschedule_requests', v_id::text);
  return jsonb_build_object('data', public.res_reschedule(v_id));
end $$;

-- POST /allocations/{id}/reschedule-requests
create or replace function public.api_reschedule_request_create(p_allocation bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  return public.reschedule_request_store(p_allocation, p_body, 'CREATE_RESCHEDULE_REQUEST');
end $$;

-- POST /allocations/{id}/trip-modification-requests
create or replace function public.api_trip_modification_request_create(p_allocation bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  return public.reschedule_request_store(p_allocation, p_body, 'CREATE_TRIP_MODIFICATION_REQUEST');
end $$;

-- Applies the requested trip changes after checking the new schedule and assignment.
-- A different vehicle or driver may be chosen at the same time. The reviewer's note is optional.
create or replace function public.api_reschedule_approve(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator', 'staff');
  b jsonb := public.strip_empty(coalesce(p_body, '{}'::jsonb));
  x public.reschedule_requests; t public.trips; r public.vehicle_requests; a public.allocations; v_errs jsonb := '{}'::jsonb;
  v_new_date date; v_new_end date; v_old_end date; v_new_dep time; v_new_ret time;
  v_veh bigint; v_drv bigint; v_old_veh bigint; v_old_drv bigint;
begin
  if b ? 'vehicle_id' and not exists (select 1 from public.vehicles where id = public.try_int(b ->> 'vehicle_id')) then
    v_errs := public.err_add(v_errs, 'vehicle_id', 'The selected vehicle id is invalid.');
  end if;
  if b ? 'driver_id' and not exists (select 1 from public.drivers where id = public.try_int(b ->> 'driver_id')) then
    v_errs := public.err_add(v_errs, 'driver_id', 'The selected driver id is invalid.');
  end if;
  v_errs := public.v_max(v_errs, b, 'admin_reason', 500);
  perform public.throw_if_errors(v_errs);

  select * into x from public.reschedule_requests where id = p_id for update;
  if x.id is null then perform public.fail(404, 'No query results for model [App\Models\RescheduleRequest] ' || p_id); end if;
  if x.status <> 'pending' then perform public.fail(422, 'This request is already ' || x.status || '.'); end if;

  select * into t from public.trips where id = x.trip_id for update;
  select * into r from public.vehicle_requests where id = t.vehicle_request_id for update;
  select * into a from public.allocations where trip_id = t.id for update;

  if t.trip_status <> 'scheduled' then
    perform public.fail_validation('new_date', 'Only scheduled trips can be modified (this trip is ' || t.trip_status || ').');
  end if;
  if a.id is null then
    perform public.fail_validation('allocation', 'This trip has no allocation to update.');
  end if;

  v_new_date := coalesce(x.new_date, t.trip_date);
  v_old_end := coalesce(r.trip_end_date, t.trip_date);
  v_new_end := x.new_trip_end_date;
  if v_new_end is null then
    select o_end into v_new_end from public.trip_range(r.id, v_new_date);
  end if;
  v_new_dep := public.hm(coalesce(x.new_departure_time, t.departure_time));
  v_new_ret := public.hm(coalesce(x.new_estimated_return_time, t.estimated_return_time));
  v_old_veh := t.vehicle_id;
  v_old_drv := t.driver_id;
  v_veh := coalesce(public.try_int(b ->> 'vehicle_id'), t.vehicle_id);
  v_drv := coalesce(public.try_int(b ->> 'driver_id'), t.driver_id);

  perform 1 from public.vehicles where id = v_veh for update;
  perform 1 from public.drivers where id = v_drv for update;
  perform public.assert_assignable(r.id, v_veh, v_drv, t.id, v_new_date, false, v_new_end, v_new_dep, v_new_ret);

  if v_new_date <> t.trip_date or v_new_end <> v_old_end then
    perform public.shift_trip_date(t.id, v_new_date, v_new_end);
  end if;

  update public.trips set
    vehicle_id = v_veh, driver_id = v_drv, departure_time = v_new_dep, estimated_return_time = v_new_ret,
    destination = coalesce(x.new_destination, destination), purpose = coalesce(x.new_purpose, purpose)
  where id = t.id;
  update public.vehicle_requests set
    departure_time = v_new_dep, estimated_return_time = v_new_ret,
    destination = coalesce(x.new_destination, t.destination), purpose = coalesce(x.new_purpose, t.purpose),
    trip_type = coalesce(x.new_trip_type, trip_type), passengers = coalesce(x.new_authorized_passengers, passengers),
    number_of_passengers = coalesce(x.new_number_of_passengers, number_of_passengers)
  where id = r.id;
  update public.allocations set vehicle_id = v_veh, driver_id = v_drv where id = a.id;

  if v_veh <> v_old_veh then
    if not exists (select 1 from public.trips where vehicle_id = v_old_veh and trip_status in ('scheduled', 'in_progress') and id <> t.id) then
      update public.vehicles set status = 'available' where id = v_old_veh and status = 'in_use';
    end if;
    update public.vehicles set status = 'in_use' where id = v_veh;
  end if;

  if v_drv <> v_old_drv then
    if not exists (select 1 from public.trips where driver_id = v_old_drv and trip_status in ('scheduled', 'in_progress') and id <> t.id) then
      update public.drivers set is_available = true, assigned_vehicle_id = null where id = v_old_drv;
    end if;
    update public.drivers set is_available = false, assigned_vehicle_id = v_veh where id = v_drv;
  elsif v_veh <> v_old_veh then
    update public.drivers set assigned_vehicle_id = v_veh where id = v_drv;
  end if;

  update public.reschedule_requests
    set status = 'approved', handled_by = v_me.id, handled_at = now(), admin_reason = nullif(btrim(b ->> 'admin_reason'), '')
    where id = p_id;
  perform public.log_action(v_me.id, 'APPROVE_TRIP_MODIFICATION_REQUEST', 'reschedule_requests', p_id::text);
  return jsonb_build_object('data', public.res_reschedule(p_id));
end $$;

-- The trip is not touched. The reason is required and the faculty member can see it.
create or replace function public.api_reschedule_disapprove(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); x public.reschedule_requests; v_reason text := nullif(btrim(coalesce(p_body ->> 'admin_reason', '')), '');
begin
  select * into x from public.reschedule_requests where id = p_id;
  if x.id is null then perform public.fail(404, 'No query results for model [App\Models\RescheduleRequest] ' || p_id); end if;
  if x.status <> 'pending' then perform public.fail(422, 'This request is already ' || x.status || '.'); end if;
  if v_reason is null then perform public.fail_validation('admin_reason', 'The admin reason field is required.'); end if;
  if length(v_reason) > 500 then perform public.fail_validation('admin_reason', 'The admin reason field must not be greater than 500 characters.'); end if;

  update public.reschedule_requests set status = 'disapproved', handled_by = v_me.id, handled_at = now(), admin_reason = v_reason where id = p_id;
  -- The trip was kept from completing while the request was pending
  perform public.complete_finished_trips();
  perform public.log_action(v_me.id, 'REJECT_TRIP_MODIFICATION_REQUEST', 'reschedule_requests', p_id::text);
  return jsonb_build_object('data', public.res_reschedule(p_id));
end $$;

-- Administrators and staff move the date directly. A reason is required.
create or replace function public.api_reschedule_direct(p_allocation bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); t public.trips; v_new date := public.try_date(p_body ->> 'new_date'); v_reason text := nullif(btrim(coalesce(p_body ->> 'reason', '')), ''); v_errs jsonb := '{}'::jsonb; v_old date; v_id bigint;
begin
  if v_new is null then v_errs := public.err_add(v_errs, 'new_date', 'The new date field must match the format Y-m-d.');
  elsif v_new < public.app_today() then v_errs := public.err_add(v_errs, 'new_date', 'The new date field must be a date after or equal to today.'); end if;
  if v_reason is null then v_errs := public.err_add(v_errs, 'reason', 'The reason field is required.');
  elsif length(v_reason) > 500 then v_errs := public.err_add(v_errs, 'reason', 'The reason field must not be greater than 500 characters.'); end if;
  perform public.throw_if_errors(v_errs);

  select tr.* into t from public.allocations a join public.trips tr on tr.id = a.trip_id where a.id = p_allocation;
  if t.id is null then perform public.fail(404, 'No query results for model [App\Models\Allocation] ' || p_allocation); end if;

  v_old := public.move_trip(t.id, v_new);
  delete from public.reschedule_requests where trip_id = t.id and status = 'pending';
  insert into public.reschedule_requests (trip_id, requested_by, old_date, new_date, reason, status, handled_by, handled_at)
  values (t.id, v_me.id, v_old, v_new, v_reason, 'approved', v_me.id, now()) returning id into v_id;
  perform public.log_action(v_me.id, 'RESCHEDULE_ALLOCATION', 'allocations', p_allocation::text);
  return jsonb_build_object('data', public.res_reschedule(v_id));
end $$;

-- ================= trips =================

create or replace function public.api_trip_show(p_id bigint) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff');
begin
  if not exists (select 1 from public.trips where id = p_id) then perform public.fail(404, 'No query results for model [App\Models\Trip] ' || p_id); end if;
  return jsonb_build_object('data', public.res_trip(p_id));
end $$;

-- Faculty edit their own trip while its request is not yet approved.
create or replace function public.api_trip_edit(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('faculty');
  b jsonb := public.strip_empty(coalesce(p_body, '{}'::jsonb));
  t public.trips; r public.vehicle_requests; v_errs jsonb := '{}'::jsonb; f text;
  v_date date; v_dep time; v_ret time; v_pax int;
begin
  select * into t from public.trips where id = p_id;
  if t.id is null then perform public.fail(404, 'No query results for model [App\Models\Trip] ' || p_id); end if;
  select * into r from public.vehicle_requests where id = t.vehicle_request_id;
  if r.requester_id is distinct from v_me.id then
    perform public.fail(403, 'You may only edit your own trips.');
  end if;
  if t.trip_status in ('in_progress', 'completed') or r.status = 'approved' then
    perform public.fail(422, 'This trip can no longer be edited directly. Use Date Change Request instead.');
  end if;

  v_errs := public.v_date(v_errs, b, 'trip_date');
  v_errs := public.v_date(v_errs, b, 'date');
  foreach f in array array['departure_time', 'time', 'estimated_return_time'] loop
    v_errs := public.v_time(v_errs, b, f);
  end loop;
  v_errs := public.v_max(v_errs, b, 'destination', 255);
  v_errs := public.v_max(v_errs, b, 'purpose', 255);
  v_errs := public.v_min1(v_errs, b, 'number_of_passengers');
  v_errs := public.v_min1(v_errs, b, 'passengers');
  perform public.throw_if_errors(v_errs);

  v_date := coalesce(public.try_date(b ->> 'trip_date'), public.try_date(b ->> 'date'));
  v_dep := coalesce(public.try_time(b ->> 'departure_time'), public.try_time(b ->> 'time'));
  v_ret := public.try_time(b ->> 'estimated_return_time');
  v_pax := coalesce(public.try_int(b ->> 'number_of_passengers'), public.try_int(b ->> 'passengers'));

  update public.trips set
    trip_date = coalesce(v_date, trip_date), departure_time = coalesce(v_dep, departure_time),
    estimated_return_time = coalesce(v_ret, estimated_return_time),
    destination = coalesce(b ->> 'destination', destination), purpose = coalesce(b ->> 'purpose', purpose)
  where id = p_id;
  update public.vehicle_requests set
    trip_date = coalesce(v_date, trip_date), departure_time = coalesce(v_dep, departure_time),
    estimated_return_time = coalesce(v_ret, estimated_return_time),
    destination = coalesce(b ->> 'destination', destination), purpose = coalesce(b ->> 'purpose', purpose),
    number_of_passengers = coalesce(v_pax, number_of_passengers)
  where id = r.id;

  perform public.log_action(v_me.id, 'EDIT_PENDING_TRIP', 'trips', p_id::text);
  return jsonb_build_object('data', public.res_trip(p_id));
end $$;

-- ================= fleet =================

create or replace function public.api_drivers_list() returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff');
begin
  return jsonb_build_object('data', coalesce((
    select jsonb_agg(public.res_driver(d.id) order by d.last_name, d.first_name, d.id) from public.drivers d
  ), '[]'::jsonb));
end $$;

-- "Is this vehicle ready to dispatch"
create or replace function public.api_vehicle_status(p_id bigint) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v public.vehicles; m public.vehicle_maintenance;
begin
  select * into v from public.vehicles where id = p_id;
  if v.id is null then perform public.fail(404, 'No query results for model [App\Models\Vehicle] ' || p_id); end if;
  select * into m from public.vehicle_maintenance where vehicle_id = p_id order by maintenance_date desc, id desc limit 1;
  return jsonb_build_object(
    'id', v.id, 'plate_number', v.plate_number, 'status', v.status,
    'last_maintenance', case when m.id is null then null else jsonb_build_object('type', m.maintenance_type, 'date_performed', m.maintenance_date::text) end,
    'next_due_date', m.next_due_date::text
  );
end $$;

-- ================= maintenance (lists are open to staff, as in the Laravel routes) =================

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

  select coalesce(array_agg(m.id order by
      case when m.status = 'in_progress' then 0 when m.status = 'scheduled' and m.maintenance_date >= v_today then 1
           when m.status = 'scheduled' then 2 when m.status = 'cancelled' then 3 when m.status = 'completed' then 4 else 5 end,
      case when m.status in ('cancelled', 'completed') then m.maintenance_date end desc nulls last,
      m.maintenance_date, m.id), '{}') into v_all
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
  select coalesce(array_agg(c.id order by c.inspection_date desc, c.id desc), '{}') into v_ids
  from public.preventive_maintenance_checklists c
  where nullif(p_params ->> 'vehicle_id', '') is null or c.vehicle_id = public.try_int(p_params ->> 'vehicle_id');
  return jsonb_build_object('data', public.collect('res_checklist', v_ids));
end $$;

-- Same validation as the create form, but every field is optional
create or replace function public.api_checklist_update(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator');
  c public.preventive_maintenance_checklists;
  v_cols text[] := array[
    'vehicle_id', 'pmuv_no', 'inspection_date', 'inspector_mechanic', 'current_mileage', 'last_oil_change', 'last_air_filter_change',
    'last_cabin_filter_change', 'last_oil_filter_change', 'last_engine_tune_up',
    'belts_condition', 'hoses_condition', 'engine_condition', 'air_conditioning_condition', 'wipers_condition', 'headlights_condition',
    'driving_lights_condition', 'brake_lights_condition', 'hazard_lights_condition', 'door_locks_condition', 'windows_windshield_condition',
    'radio_condition', 'tires_condition', 'liquid_levels_condition', 'other_parts_condition', 'other_parts', 'remarks', 'supervisor_recommendation'
  ];
  b jsonb := public.body_patch(p_body, v_cols); v_errs jsonb := '{}'::jsonb; f text;
begin
  select * into c from public.preventive_maintenance_checklists where id = p_id for update;
  if c.id is null then perform public.fail(404, 'No query results for model [App\Models\PreventiveMaintenanceChecklist] ' || p_id); end if;

  if b ? 'vehicle_id' and not exists (select 1 from public.vehicles where id = public.try_int(b ->> 'vehicle_id')) then
    v_errs := public.err_add(v_errs, 'vehicle_id', 'The selected vehicle id is invalid.');
  end if;
  if b ? 'inspection_date' then
    v_errs := public.v_required(v_errs, b, 'inspection_date');
    v_errs := public.v_date(v_errs, b, 'inspection_date');
  end if;
  v_errs := public.v_max(v_errs, b, 'pmuv_no', 100);
  v_errs := public.v_max(v_errs, b, 'inspector_mechanic', 255);
  if coalesce(b ->> 'current_mileage', '') <> '' and coalesce(public.try_int(b ->> 'current_mileage') < 0, true) then
    v_errs := public.err_add(v_errs, 'current_mileage', 'The current mileage field must be at least 0.');
  end if;
  foreach f in array array['last_oil_change', 'last_air_filter_change', 'last_cabin_filter_change', 'last_oil_filter_change', 'last_engine_tune_up'] loop
    v_errs := public.v_date(v_errs, b, f);
  end loop;
  foreach f in array v_cols[11:25] loop
    if coalesce(b ->> f, '') <> '' and (b ->> f) not in ('excellent', 'good', 'poor') then
      v_errs := public.err_add(v_errs, f, 'The selected ' || public.v_label(f) || ' is invalid.');
    end if;
  end loop;
  perform public.throw_if_errors(v_errs);

  update public.preventive_maintenance_checklists set (
    vehicle_id, pmuv_no, inspection_date, inspector_mechanic, current_mileage, last_oil_change, last_air_filter_change,
    last_cabin_filter_change, last_oil_filter_change, last_engine_tune_up,
    belts_condition, hoses_condition, engine_condition, air_conditioning_condition, wipers_condition, headlights_condition,
    driving_lights_condition, brake_lights_condition, hazard_lights_condition, door_locks_condition, windows_windshield_condition,
    radio_condition, tires_condition, liquid_levels_condition, other_parts_condition, other_parts, remarks, supervisor_recommendation
  ) = (
    select x.vehicle_id, x.pmuv_no, x.inspection_date, x.inspector_mechanic, x.current_mileage, x.last_oil_change, x.last_air_filter_change,
      x.last_cabin_filter_change, x.last_oil_filter_change, x.last_engine_tune_up,
      x.belts_condition, x.hoses_condition, x.engine_condition, x.air_conditioning_condition, x.wipers_condition, x.headlights_condition,
      x.driving_lights_condition, x.brake_lights_condition, x.hazard_lights_condition, x.door_locks_condition, x.windows_windshield_condition,
      x.radio_condition, x.tires_condition, x.liquid_levels_condition, x.other_parts_condition, x.other_parts, x.remarks, x.supervisor_recommendation
    from jsonb_populate_record(c, b) x
  ) where id = p_id;

  perform public.log_action(v_me.id, 'UPDATE_PREVENTIVE_MAINTENANCE_CHECKLIST', 'preventive_maintenance_checklists', p_id::text);
  return jsonb_build_object('data', public.res_checklist(p_id));
end $$;

create or replace function public.api_checklist_print_data(p_id bigint) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); c public.preventive_maintenance_checklists; v public.vehicles; j jsonb;
begin
  select * into c from public.preventive_maintenance_checklists where id = p_id;
  if c.id is null then perform public.fail(404, 'No query results for model [App\Models\PreventiveMaintenanceChecklist] ' || p_id); end if;
  select * into v from public.vehicles where id = c.vehicle_id;
  j := to_jsonb(c);
  return jsonb_build_object(
    'pmuvNo', coalesce(c.pmuv_no, ''), 'date', coalesce(to_char(c.inspection_date, 'Mon FMDD, YYYY'), ''),
    'vehicleModel', coalesce(v.vehicle_model, ''), 'plateNumber', coalesce(v.plate_number, ''), 'inspector', coalesce(c.inspector_mechanic, ''),
    'mileage', case when c.current_mileage is null then '' else to_char(c.current_mileage, 'FM999,999,999') || ' km' end,
    'serviceDates', jsonb_build_array(
      jsonb_build_object('label', 'Oil change', 'value', coalesce(to_char(c.last_oil_change, 'Mon FMDD, YYYY'), '')),
      jsonb_build_object('label', 'Air filter', 'value', coalesce(to_char(c.last_air_filter_change, 'Mon FMDD, YYYY'), '')),
      jsonb_build_object('label', 'Cabin filter', 'value', coalesce(to_char(c.last_cabin_filter_change, 'Mon FMDD, YYYY'), '')),
      jsonb_build_object('label', 'Oil filter', 'value', coalesce(to_char(c.last_oil_filter_change, 'Mon FMDD, YYYY'), '')),
      jsonb_build_object('label', 'Engine tune-up', 'value', coalesce(to_char(c.last_engine_tune_up, 'Mon FMDD, YYYY'), ''))
    ),
    'items', jsonb_build_array(
      jsonb_build_object('label', 'Belts', 'rating', j ->> 'belts_condition'),
      jsonb_build_object('label', 'Hoses', 'rating', j ->> 'hoses_condition'),
      jsonb_build_object('label', 'Engine', 'rating', j ->> 'engine_condition'),
      jsonb_build_object('label', 'Heat / Air conditioning', 'rating', j ->> 'air_conditioning_condition'),
      jsonb_build_object('label', 'Wipers', 'rating', j ->> 'wipers_condition'),
      jsonb_build_object('label', 'Headlights', 'rating', j ->> 'headlights_condition'),
      jsonb_build_object('label', 'Driving lights', 'rating', j ->> 'driving_lights_condition'),
      jsonb_build_object('label', 'Brake lights', 'rating', j ->> 'brake_lights_condition'),
      jsonb_build_object('label', 'Hazard lights', 'rating', j ->> 'hazard_lights_condition'),
      jsonb_build_object('label', 'Door locks', 'rating', j ->> 'door_locks_condition'),
      jsonb_build_object('label', 'Windows / Windshield', 'rating', j ->> 'windows_windshield_condition'),
      jsonb_build_object('label', 'Radio', 'rating', j ->> 'radio_condition'),
      jsonb_build_object('label', 'Tires', 'rating', j ->> 'tires_condition'),
      jsonb_build_object('label', 'Liquid levels', 'rating', j ->> 'liquid_levels_condition')
    ),
    'otherParts', coalesce(c.other_parts, ''), 'remarks', coalesce(c.remarks, ''), 'recommendation', coalesce(c.supervisor_recommendation, '')
  );
end $$;

-- ================= post-travel reports =================

create or replace function public.validate_post_travel_report(b jsonb, p_old public.post_travel_reports) returns jsonb language plpgsql as $$
declare e jsonb := '{}'::jsonb; v_creating boolean := p_old.id is null; d1 date; d2 date;
begin
  if v_creating or b ? 'vehicle_id' then
    e := public.v_required(e, b, 'vehicle_id');
    if coalesce(b ->> 'vehicle_id', '') <> '' and not exists (select 1 from public.vehicles where id = public.try_int(b ->> 'vehicle_id')) then
      e := public.err_add(e, 'vehicle_id', 'The selected vehicle id is invalid.');
    end if;
  end if;
  if coalesce(b ->> 'trip_id', '') <> '' and not exists (select 1 from public.trips where id = public.try_int(b ->> 'trip_id')) then
    e := public.err_add(e, 'trip_id', 'The selected trip id is invalid.');
  end if;
  if v_creating or b ? 'travel_date_from' then
    e := public.v_required(e, b, 'travel_date_from');
  end if;
  e := public.v_date(e, b, 'travel_date_from');
  e := public.v_date(e, b, 'travel_date_to');
  d1 := case when b ? 'travel_date_from' then public.try_date(b ->> 'travel_date_from') else p_old.travel_date_from end;
  d2 := public.try_date(b ->> 'travel_date_to');
  if d1 is not null and d2 is not null and d2 < d1 then
    e := public.err_add(e, 'travel_date_to', 'The travel date to field must be a date after or equal to travel date from.');
  end if;
  if v_creating or b ? 'places_of_travel' then
    e := public.v_required(e, b, 'places_of_travel');
  end if;
  e := public.v_max(e, b, 'places_of_travel', 500);
  e := public.v_max(e, b, 'drivers', 500);
  if coalesce(b ->> 'arrival_at', '') <> '' and public.try_ts(b ->> 'arrival_at') is null then
    e := public.err_add(e, 'arrival_at', 'The arrival at field must be a valid date.');
  end if;
  return e;
end $$;

create or replace function public.api_post_travel_reports_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(p.id order by p.travel_date_from desc, p.id desc), '{}') into v_ids
  from public.post_travel_reports p
  where nullif(p_params ->> 'vehicle_id', '') is null or p.vehicle_id = public.try_int(p_params ->> 'vehicle_id');
  return jsonb_build_object('data', public.collect('res_post_travel_report', v_ids));
end $$;

create or replace function public.api_post_travel_report_create(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator');
  b jsonb := public.body_patch(p_body, array['vehicle_id', 'trip_id', 'travel_date_from', 'travel_date_to', 'places_of_travel',
    'defects_observed', 'defects_incurred', 'remarks', 'drivers', 'arrival_at']);
  v_id bigint;
begin
  perform public.throw_if_errors(public.validate_post_travel_report(b, null));

  insert into public.post_travel_reports (vehicle_id, trip_id, travel_date_from, travel_date_to, places_of_travel,
    defects_observed, defects_incurred, remarks, drivers, arrival_at)
  select x.vehicle_id, x.trip_id, x.travel_date_from, x.travel_date_to, x.places_of_travel,
    x.defects_observed, x.defects_incurred, x.remarks, x.drivers, public.try_ts(b ->> 'arrival_at')
  from jsonb_populate_record(null::public.post_travel_reports, b - 'arrival_at') x
  returning id into v_id;

  perform public.log_action(v_me.id, 'CREATE_POST_TRAVEL_REPORT', 'post_travel_reports', v_id::text);
  return jsonb_build_object('data', public.res_post_travel_report(v_id));
end $$;

create or replace function public.api_post_travel_report_update(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator');
  b jsonb := public.body_patch(p_body, array['vehicle_id', 'trip_id', 'travel_date_from', 'travel_date_to', 'places_of_travel',
    'defects_observed', 'defects_incurred', 'remarks', 'drivers', 'arrival_at']);
  p public.post_travel_reports;
begin
  select * into p from public.post_travel_reports where id = p_id for update;
  if p.id is null then perform public.fail(404, 'No query results for model [App\Models\PostTravelReport] ' || p_id); end if;
  perform public.throw_if_errors(public.validate_post_travel_report(b, p));

  update public.post_travel_reports set (vehicle_id, trip_id, travel_date_from, travel_date_to, places_of_travel,
    defects_observed, defects_incurred, remarks, drivers) = (
    select x.vehicle_id, x.trip_id, x.travel_date_from, x.travel_date_to, x.places_of_travel,
      x.defects_observed, x.defects_incurred, x.remarks, x.drivers
    from jsonb_populate_record(p, b - 'arrival_at') x
  ), arrival_at = case when b ? 'arrival_at' then public.try_ts(b ->> 'arrival_at') else arrival_at end
  where id = p_id;

  perform public.log_action(v_me.id, 'UPDATE_POST_TRAVEL_REPORT', 'post_travel_reports', p_id::text);
  return jsonb_build_object('data', public.res_post_travel_report(p_id));
end $$;

-- ================= fuel usage records =================

create or replace function public.validate_fuel_record(b jsonb, p_creating boolean) returns jsonb language plpgsql as $$
declare e jsonb := '{}'::jsonb; f text;
begin
  if p_creating or b ? 'vehicle_id' then
    e := public.v_required(e, b, 'vehicle_id');
    if coalesce(b ->> 'vehicle_id', '') <> '' and not exists (select 1 from public.vehicles where id = public.try_int(b ->> 'vehicle_id')) then
      e := public.err_add(e, 'vehicle_id', 'The selected vehicle id is invalid.');
    end if;
  end if;
  if coalesce(b ->> 'trip_id', '') <> '' and not exists (select 1 from public.trips where id = public.try_int(b ->> 'trip_id')) then
    e := public.err_add(e, 'trip_id', 'The selected trip id is invalid.');
  end if;
  if p_creating or b ? 'record_date' then
    e := public.v_required(e, b, 'record_date');
  end if;
  e := public.v_date(e, b, 'record_date');
  -- These amounts are required (the columns do not accept empty values)
  foreach f in array array['balance_in_tank', 'issuance_from_stock', 'fuel_purchased', 'fuel_used', 'end_trip_balance'] loop
    if p_creating or b ? f then
      e := public.v_required(e, b, f);
    end if;
  end loop;
  foreach f in array array['balance_in_tank', 'issuance_from_stock', 'fuel_purchased', 'fuel_used', 'end_trip_balance',
    'lubricating_oil', 'diesel_water', 'gear_oil', 'brake_fluid', 'flushing_oil', 'grease'] loop
    e := public.v_min0(e, b, f);
  end loop;
  e := public.v_max(e, b, 'riv_no', 100);
  e := public.v_max(e, b, 'or_no', 100);
  e := public.v_date(e, b, 'riv_date');
  e := public.v_date(e, b, 'or_date');
  e := public.v_max(e, b, 'drivers', 500);
  return e;
end $$;

create or replace function public.api_fuel_records_list(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[];
begin
  select coalesce(array_agg(f.id order by f.record_date desc, f.id desc), '{}') into v_ids
  from public.fuel_usage_records f
  where (nullif(p_params ->> 'vehicle_id', '') is null or f.vehicle_id = public.try_int(p_params ->> 'vehicle_id'))
    and (nullif(p_params ->> 'trip_id', '') is null or f.trip_id = public.try_int(p_params ->> 'trip_id'));
  return jsonb_build_object('data', public.collect('res_fuel_record', v_ids));
end $$;

create or replace function public.api_fuel_record_create(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator');
  b jsonb := public.body_patch(p_body, array['vehicle_id', 'trip_id', 'record_date', 'balance_in_tank', 'issuance_from_stock',
    'fuel_purchased', 'fuel_used', 'end_trip_balance', 'riv_no', 'riv_date', 'or_no', 'or_date', 'lubricating_oil',
    'diesel_water', 'gear_oil', 'brake_fluid', 'flushing_oil', 'grease', 'drivers']);
  v_id bigint;
begin
  perform public.throw_if_errors(public.validate_fuel_record(b, true));

  insert into public.fuel_usage_records (vehicle_id, trip_id, record_date, balance_in_tank, issuance_from_stock, fuel_purchased,
    fuel_used, end_trip_balance, riv_no, riv_date, or_no, or_date, lubricating_oil, diesel_water, gear_oil, brake_fluid,
    flushing_oil, grease, drivers)
  select x.vehicle_id, x.trip_id, x.record_date, x.balance_in_tank, x.issuance_from_stock, x.fuel_purchased,
    x.fuel_used, x.end_trip_balance, x.riv_no, x.riv_date, x.or_no, x.or_date, x.lubricating_oil, x.diesel_water, x.gear_oil,
    x.brake_fluid, x.flushing_oil, x.grease, x.drivers
  from jsonb_populate_record(null::public.fuel_usage_records, b) x
  returning id into v_id;

  perform public.log_action(v_me.id, 'CREATE_FUEL_USAGE_RECORD', 'fuel_usage_records', v_id::text);
  return jsonb_build_object('data', public.res_fuel_record(v_id));
end $$;

create or replace function public.api_fuel_record_update(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator');
  b jsonb := public.body_patch(p_body, array['vehicle_id', 'trip_id', 'record_date', 'balance_in_tank', 'issuance_from_stock',
    'fuel_purchased', 'fuel_used', 'end_trip_balance', 'riv_no', 'riv_date', 'or_no', 'or_date', 'lubricating_oil',
    'diesel_water', 'gear_oil', 'brake_fluid', 'flushing_oil', 'grease', 'drivers']);
  f public.fuel_usage_records;
begin
  select * into f from public.fuel_usage_records where id = p_id for update;
  if f.id is null then perform public.fail(404, 'No query results for model [App\Models\FuelUsageRecord] ' || p_id); end if;
  perform public.throw_if_errors(public.validate_fuel_record(b, false));

  update public.fuel_usage_records set (vehicle_id, trip_id, record_date, balance_in_tank, issuance_from_stock, fuel_purchased,
    fuel_used, end_trip_balance, riv_no, riv_date, or_no, or_date, lubricating_oil, diesel_water, gear_oil, brake_fluid,
    flushing_oil, grease, drivers) = (
    select x.vehicle_id, x.trip_id, x.record_date, x.balance_in_tank, x.issuance_from_stock, x.fuel_purchased,
      x.fuel_used, x.end_trip_balance, x.riv_no, x.riv_date, x.or_no, x.or_date, x.lubricating_oil, x.diesel_water, x.gear_oil,
      x.brake_fluid, x.flushing_oil, x.grease, x.drivers
    from jsonb_populate_record(f, b) x
  ) where id = p_id;

  perform public.log_action(v_me.id, 'UPDATE_FUEL_USAGE_RECORD', 'fuel_usage_records', p_id::text);
  return jsonb_build_object('data', public.res_fuel_record(p_id));
end $$;

-- ================= account deletion (Laravel: users:process-deletions) =================
-- Anonymizes accounts whose 30-day deletion period has passed. The row is kept so
-- historical requests, allocations, trips and audit entries stay intact.

create or replace function public.process_account_deletions() returns int language plpgsql security definer set search_path = public as $$
declare u record; n int := 0; v_email text;
begin
  for u in
    select id, auth_id from public.profiles
    where deletion_requested_at is not null and deletion_requested_at <= now() - interval '30 days' and role <> 'administrator'
    for update
  loop
    v_email := 'deleted-user-' || u.id || '@deleted.invalid';
    begin
      delete from auth.sessions where user_id = u.auth_id;
      update auth.users set email = v_email, banned_until = 'infinity' where id = u.auth_id;
    exception when others then
      null; -- the profile below is still made inactive, which blocks every api_* call
    end;
    update public.profiles set
      email = v_email, first_name = 'Deleted', last_name = 'User', "position" = null, phone_number = null,
      is_active = false, deletion_requested_at = null
    where id = u.id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ================= lock down =================
-- Same rule as before: only api_* functions are open to signed-in users, svc_* only to the service role.

do $$
declare r record;
begin
  for r in
    select p.oid::regprocedure as sig, p.proname
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname not like 'api\_%' and p.prokind = 'f'
      and p.prorettype <> 'pg_catalog.trigger'::regtype
  loop
    execute format('revoke execute on function %s from public, anon, authenticated', r.sig);
    if r.proname like 'svc\_%' then
      execute format('grant execute on function %s to service_role', r.sig);
    end if;
  end loop;
end $$;

-- Optional scheduled jobs (turn on "pg_cron" under Database > Extensions first):
-- select cron.schedule('complete-finished-trips', '* * * * *', 'select public.complete_finished_trips()');
-- select cron.schedule('process-account-deletions', '0 2 * * *', 'select public.process_account_deletions()');
