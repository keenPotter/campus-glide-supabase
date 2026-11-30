-- Second sync with the Laravel backend (codebase-backend).
--
--  1. Staff can do everything administrators do, except accounts and the audit log
--     (Laravel: the "role:administrator,staff" route group and the Form Request authorize() checks):
--     on-site booking, approve/disapprove requests, allocate/reassign, maintenance,
--     post-travel reports, fuel usage records and preventive maintenance checklists.
--  2. Maintenance and trips block each other (AllocationService):
--     * a vehicle with scheduled or in-progress maintenance on a trip day cannot be assigned
--     * maintenance cannot be scheduled on a day the vehicle has an active trip
--     * the allocation options show "Scheduled maintenance on this date" / "Maintenance in progress on this date"
--  3. The return time only has to be after the departure time when the trip starts and ends on the same day
--     (a multi-day trip may return earlier in the day than it left).
--  4. Field length limits that Laravel checks (on-site requester fields, disapproval remarks,
--     maintenance description, account names/email/position).
--  5. The printable form also gets the requester's contact number and the booking source.
--  6. Trips can no longer be cancelled through the API (Laravel has no such route).

set check_function_bodies = off;

-- ================= 1a. staff access to the functions that only change their role check =================
-- Each of these functions is exactly the same as before except for the role check,
-- so the current definition is read back and only that check is replaced.

do $$
declare f text; d text;
begin
  foreach f in array array[
    'api_allocation_store', 'api_allocation_update',
    'api_post_travel_report_create', 'api_post_travel_report_update',
    'api_fuel_record_create', 'api_fuel_record_update',
    'api_checklist_create', 'api_checklist_update'
  ] loop
    select pg_get_functiondef(p.oid) into d
    from pg_proc p join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = f;

    if d is null or position('require_role(''administrator'')' in d) = 0 then
      raise exception 'Cannot open % to staff: its administrator-only check was not found.', f;
    end if;

    execute replace(d, 'require_role(''administrator'')', 'require_role(''administrator'', ''staff'')');
  end loop;
end $$;

-- ================= 3. trip form checks =================

-- Same as before, except "return after departure" applies only to same-day trips
create or replace function public.validate_trip_fields(b jsonb, p_check_today boolean) returns jsonb language plpgsql as $$
declare e jsonb := '{}'::jsonb; f text; d1 date; d2 date; t1 time; t2 time; n int;
begin
  foreach f in array array['destination', 'purpose', 'trip_date', 'trip_end_date', 'trip_type', 'departure_time', 'estimated_return_time', 'passengers', 'number_of_passengers'] loop
    if coalesce(btrim(b ->> f), '') = '' then
      e := public.err_add(e, f, 'The ' || replace(f, '_', ' ') || ' field is required.');
    end if;
  end loop;

  foreach f in array array['destination', 'purpose', 'passengers'] loop
    if length(coalesce(b ->> f, '')) > 255 then
      e := public.err_add(e, f, 'The ' || replace(f, '_', ' ') || ' field must not be greater than 255 characters.');
    end if;
  end loop;

  d1 := public.try_date(b ->> 'trip_date');
  d2 := public.try_date(b ->> 'trip_end_date');
  if coalesce(b ->> 'trip_date', '') <> '' and d1 is null then e := public.err_add(e, 'trip_date', 'The trip date field must be a valid date.'); end if;
  if coalesce(b ->> 'trip_end_date', '') <> '' and d2 is null then e := public.err_add(e, 'trip_end_date', 'The trip end date field must be a valid date.'); end if;
  if p_check_today and d1 is not null and d1 < public.app_today() then
    e := public.err_add(e, 'trip_date', 'The trip date field must be a date after or equal to today.');
  end if;
  if d1 is not null and d2 is not null and d2 < d1 then
    e := public.err_add(e, 'trip_end_date', 'The trip end date field must be a date after or equal to trip date.');
  end if;

  if coalesce(b ->> 'trip_type', '') <> '' and (b ->> 'trip_type') not in ('inclusive', 'exclusive') then
    e := public.err_add(e, 'trip_type', 'The selected trip type is invalid.');
  end if;

  t1 := public.try_time(b ->> 'departure_time');
  t2 := public.try_time(b ->> 'estimated_return_time');
  if coalesce(b ->> 'departure_time', '') <> '' and t1 is null then e := public.err_add(e, 'departure_time', 'The departure time field must match the format H:i.'); end if;
  if coalesce(b ->> 'estimated_return_time', '') <> '' and t2 is null then e := public.err_add(e, 'estimated_return_time', 'The estimated return time field must match the format H:i.'); end if;
  if t1 is not null and t2 is not null and t2 <= t1
     and (b ->> 'trip_date') is not distinct from (b ->> 'trip_end_date') then
    e := public.err_add(e, 'estimated_return_time', 'The estimated return time field must be a time after departure time.');
  end if;

  n := public.try_int(b ->> 'number_of_passengers');
  if coalesce(b ->> 'number_of_passengers', '') <> '' and (n is null or n < 1) then
    e := public.err_add(e, 'number_of_passengers', 'The number of passengers field must be at least 1.');
  end if;

  return e;
end $$;

-- ================= 2. maintenance blocks trips =================

-- Same as before, plus: a vehicle with scheduled or in-progress maintenance inside the trip's dates
-- cannot be assigned. This is checked first and reported on vehicle_id.
create or replace function public.assert_no_conflicts(
  p_vehicle bigint, p_driver bigint, p_start date, p_end date, p_ignore bigint, p_st time, p_et time
) returns void language plpgsql as $$
declare c jsonb := '[]'::jsonb; errs jsonb := '{}'::jsonb; t record; item jsonb; m record;
begin
  select x.maintenance_date, x.status into m
  from public.vehicle_maintenance x
  where x.vehicle_id = p_vehicle
    and x.status in ('scheduled', 'in_progress')
    and x.maintenance_date between p_start and p_end
  order by x.maintenance_date, x.id
  limit 1;

  if found then
    perform public.fail_validation('vehicle_id',
      'This vehicle ' || case when m.status = 'in_progress' then 'has maintenance in progress' else 'has scheduled maintenance' end
      || ' on ' || m.maintenance_date::text || ' and cannot be assigned for a trip that day.');
  end if;

  for t in select b.id from public.busy_trips(p_start, p_end, p_ignore, p_st, p_et) b where b.vehicle_id = p_vehicle order by b.id loop
    c := c || jsonb_build_array(public.conflict_details('vehicle_id', p_vehicle, t.id));
  end loop;
  for t in select b.id from public.busy_trips(p_start, p_end, p_ignore, p_st, p_et) b where b.driver_id = p_driver order by b.id loop
    c := c || jsonb_build_array(public.conflict_details('driver_id', p_driver, t.id));
  end loop;

  if jsonb_array_length(c) = 0 then
    return;
  end if;

  for item in select e from jsonb_array_elements(c) e loop
    errs := public.err_add(errs, case when item ->> 'type' = 'vehicle' then 'vehicle_id' else 'driver_id' end, item ->> 'message');
  end loop;

  perform public.fail(
    422,
    (select string_agg(x ->> 'message', ' ') from jsonb_array_elements(c) x),
    errs,
    jsonb_build_object('conflict', c -> 0, 'conflicts', c)
  );
end $$;

-- Maintenance cannot be scheduled (or kept scheduled / in progress) on a day the vehicle has an active trip
create or replace function public.assert_maintenance_date_free(p_vehicle bigint, p_date date) returns void language plpgsql as $$
begin
  if exists (select 1 from public.busy_trips(p_date, p_date, null, null, null) b where b.vehicle_id = p_vehicle) then
    perform public.fail_validation('date_performed',
      'This vehicle already has an active trip on ' || p_date::text || ' and cannot be scheduled for maintenance that day.');
  end if;
end $$;

-- Same as before, plus the maintenance reasons, and "end time after start time" only for a single day
create or replace function public.api_allocation_options(p_params jsonb default '{}') returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator', 'staff');
  v_s date := coalesce(public.try_date(p_params ->> 'start_date'), public.app_today());
  v_e date; v_st time := public.try_time(p_params ->> 'start_time'); v_et time := public.try_time(p_params ->> 'end_time');
  v_ign bigint := public.try_int(p_params ->> 'ignore_trip_id'); v_veh jsonb; v_drv jsonb;
begin
  if coalesce(p_params ->> 'skip_completion', '0') not in ('1', 'true') then
    perform public.complete_finished_trips();
  end if;
  v_e := coalesce(public.try_date(p_params ->> 'end_date'), v_s);
  if v_e < v_s then perform public.fail_validation('end_date', 'The end date field must be a date after or equal to start date.'); end if;
  if v_e = v_s and v_st is not null and v_et is not null and v_et <= v_st then
    perform public.fail_validation('end_time', 'The end time field must be a time after start time.');
  end if;

  select coalesce(jsonb_agg(public.vehicle_option(v.id, coalesce(
    (select case when bool_or(b.trip_status = 'in_progress') then 'On a trip (in progress)' else 'Has a scheduled trip on this date' end
     from public.busy_trips(v_s, v_e, v_ign, v_st, v_et) b where b.vehicle_id = v.id having count(*) > 0),
    (select case when bool_or(m.status = 'in_progress') then 'Maintenance in progress on this date' else 'Scheduled maintenance on this date' end
     from public.vehicle_maintenance m
     where m.vehicle_id = v.id and m.status in ('scheduled', 'in_progress') and m.maintenance_date between v_s and v_e
     having count(*) > 0)
  )) order by v.plate_number), '[]'::jsonb) into v_veh
  from public.vehicles v where v.is_active and v.status in ('available', 'in_use');

  select coalesce(jsonb_agg(public.driver_option(d.id, coalesce(
    (select case when bool_or(b.trip_status = 'in_progress') then 'On a trip (in progress)' else 'Has a scheduled trip on this date' end
     from public.busy_trips(v_s, v_e, v_ign, v_st, v_et) b where b.driver_id = d.id having count(*) > 0),
    case when not d.is_available and not exists (select 1 from public.trips t where t.driver_id = d.id and t.trip_status in ('scheduled', 'in_progress')) then 'Marked unavailable' end,
    case when d.license_expiry_date < v_e then 'License expires before the trip date' end
  )) order by d.last_name, d.first_name), '[]'::jsonb) into v_drv
  from public.drivers d;

  return jsonb_build_object('vehicles', v_veh, 'drivers', v_drv);
end $$;

-- ================= vehicle requests =================

create or replace function public.api_vehicle_request_create_on_site(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_errs jsonb; v_id bigint; v_veh bigint; v_drv bigint; f text;
begin
  v_errs := public.validate_trip_fields(p_body, true);
  foreach f in array array['requester_name', 'requester_department', 'requester_contact'] loop
    if coalesce(btrim(p_body ->> f), '') = '' then
      v_errs := public.err_add(v_errs, f, 'The ' || replace(f, '_', ' ') || ' field is required.');
    end if;
  end loop;
  v_errs := public.v_max(v_errs, p_body, 'requester_name', 255);
  v_errs := public.v_max(v_errs, p_body, 'requester_department', 255);
  v_errs := public.v_max(v_errs, p_body, 'requester_contact', 50);
  v_veh := public.try_int(p_body ->> 'vehicle_id');
  v_drv := public.try_int(p_body ->> 'driver_id');
  if (v_veh is null) <> (v_drv is null) then
    v_errs := public.err_add(v_errs, case when v_veh is null then 'vehicle_id' else 'driver_id' end,
      'The ' || case when v_veh is null then 'vehicle' else 'driver' end || ' id field is required when ' || case when v_veh is null then 'driver' else 'vehicle' end || ' id is present.');
  end if;
  if v_veh is not null and not exists (select 1 from public.vehicles where id = v_veh) then v_errs := public.err_add(v_errs, 'vehicle_id', 'The selected vehicle id is invalid.'); end if;
  if v_drv is not null and not exists (select 1 from public.drivers where id = v_drv) then v_errs := public.err_add(v_errs, 'driver_id', 'The selected driver id is invalid.'); end if;
  perform public.throw_if_errors(v_errs);

  insert into public.vehicle_requests (requester_id, booking_source, requester_name, requester_department, requester_contact, request_date,
    destination, purpose, trip_date, trip_end_date, trip_type, departure_time, estimated_return_time, passengers, number_of_passengers, status)
  values (null, 'on_site', p_body ->> 'requester_name', p_body ->> 'requester_department', p_body ->> 'requester_contact', now(),
    p_body ->> 'destination', p_body ->> 'purpose', (p_body ->> 'trip_date')::date, (p_body ->> 'trip_end_date')::date,
    p_body ->> 'trip_type', (p_body ->> 'departure_time')::time, (p_body ->> 'estimated_return_time')::time,
    p_body ->> 'passengers', (p_body ->> 'number_of_passengers')::int, 'pending')
  returning id into v_id;

  if v_veh is not null and v_drv is not null then
    perform public.allocate_request(v_id, v_veh, v_drv, v_me.id, null, true);
  end if;

  perform public.log_action(v_me.id, 'CREATE_ON_SITE_BOOKING', 'vehicle_requests', v_id::text);
  return jsonb_build_object('data', public.res_vehicle_request(v_id));
end $$;

create or replace function public.api_vehicle_request_status(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); r public.vehicle_requests; v_ok boolean;
begin
  select * into r from public.vehicle_requests where id = p_id;
  if r.id is null then perform public.fail(404, 'No query results for model [App\Models\VehicleRequest] ' || p_id); end if;
  if r.status <> 'pending' then perform public.fail(403, 'This action is unauthorized.'); end if;
  if coalesce(p_body ->> 'status', '') not in ('approved', 'disapproved') then
    perform public.fail_validation('status', 'The selected status is invalid.');
  end if;
  v_ok := p_body ->> 'status' = 'approved';
  if not v_ok and coalesce(btrim(p_body ->> 'remarks'), '') = '' then
    perform public.fail_validation('remarks', 'Please provide a reason for disapproval.');
  end if;
  if length(coalesce(p_body ->> 'remarks', '')) > 500 then
    perform public.fail_validation('remarks', 'The remarks field must not be greater than 500 characters.');
  end if;
  update public.vehicle_requests
    set status = p_body ->> 'status',
        disapproval_reason = case when v_ok then null else p_body ->> 'remarks' end,
        approved_by = v_me.id,
        approved_date = case when v_ok then now() else null end
    where id = p_id;
  perform public.log_action(v_me.id, 'UPDATE_VEHICLE_REQUEST_STATUS', 'vehicle_requests', p_id::text);
  return jsonb_build_object('data', public.res_vehicle_request(p_id));
end $$;

-- Same as before, except that "return after departure" on an approved request applies only to a same-day trip.
-- The end date used for that rule is the one sent, else the request's current end date.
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
    if t1 is not null and t2 is not null and t2 <= t1
       and (b ->> 'trip_date') = coalesce(b ->> 'trip_end_date', r.trip_end_date::text, b ->> 'trip_date') then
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

-- ================= 6. no trip cancellation endpoint =================

drop function if exists public.api_allocation_cancel(bigint, jsonb);

-- ================= 5. printable Request for Use of Vehicle =================

create or replace function public.api_allocation_print_data(p_id bigint) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff');
  a public.allocations; t public.trips; r public.vehicle_requests; q public.profiles; v public.vehicles; d public.drivers; cb public.profiles;
begin
  select * into a from public.allocations where id = p_id;
  if a.id is null then perform public.fail(404, 'No query results for model [App\Models\Allocation] ' || p_id); end if;
  select * into t from public.trips where id = a.trip_id;
  select * into r from public.vehicle_requests where id = t.vehicle_request_id;
  select * into q from public.profiles where id = r.requester_id;
  select * into v from public.vehicles where id = a.vehicle_id;
  select * into d from public.drivers where id = a.driver_id;
  select * into cb from public.profiles where id = t.cancelled_by;

  if r.id is null or r.status <> 'approved' or v.id is null or d.id is null then
    perform public.fail(422, 'Only approved requests with a vehicle and driver assigned can be printed.');
  end if;

  return jsonb_build_object(
    'ruvNumber', public.ensure_ruv_number(p_id),
    'requestNo', r.id,
    'official', upper(coalesce(nullif(r.requester_name, ''), public.full_name(q.first_name, q.last_name))),
    'position', coalesce(r.requester_department, q."position", ''),
    'requesterContact', r.requester_contact,
    'bookingSource', coalesce(r.booking_source, 'online'),
    'destination', r.destination, 'purpose', r.purpose, 'passengers', r.passengers,
    'travelDate', case when r.trip_end_date = r.trip_date then to_char(r.trip_date, 'FMMonth FMDD, YYYY')
                       else to_char(r.trip_date, 'FMMonth FMDD, YYYY') || ' to ' || to_char(r.trip_end_date, 'FMMonth FMDD, YYYY') end,
    'days', (r.trip_end_date - r.trip_date) + 1, 'tripType', r.trip_type,
    'departure', to_char(r.departure_time, 'FMHH12:MI AM'),
    'dateRequested', to_char(r.request_date at time zone 'Asia/Manila', 'FMMonth FMDD, YYYY'),
    'timeRequested', to_char(r.request_date at time zone 'Asia/Manila', 'FMHH12:MI AM'),
    'plateNumber', v.plate_number, 'driverName', public.full_name(d.first_name, d.last_name),
    'isCancelled', t.trip_status = 'cancelled', 'cancellationReason', t.cancellation_reason,
    'cancelledBy', public.full_name(cb.first_name, cb.last_name),
    'cancelledAt', to_char(t.cancelled_at at time zone 'Asia/Manila', 'FMMonth FMDD, YYYY FMHH12:MI AM')
  );
end $$;

-- ================= 1b + 2. maintenance (staff access and the trip check) =================

create or replace function public.api_maintenance_create(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator', 'staff'); b jsonb := public.strip_empty(p_body); v_errs jsonb := '{}'::jsonb;
  v_veh bigint := public.try_int(b ->> 'vehicle_id');
  v_date date := public.try_date(b ->> 'date_performed'); v_next date := public.try_date(b ->> 'next_due_date');
  v_status text := coalesce(b ->> 'status', 'scheduled'); v_id bigint;
begin
  if v_veh is null or not exists (select 1 from public.vehicles where id = v_veh) then v_errs := public.err_add(v_errs, 'vehicle_id', 'The selected vehicle id is invalid.'); end if;
  if coalesce(b ->> 'type', '') not in ('oil_change', 'repair', 'refueling', 'inspection', 'tire_service', 'other') then v_errs := public.err_add(v_errs, 'type', 'The selected type is invalid.'); end if;
  if v_date is null then v_errs := public.err_add(v_errs, 'date_performed', 'The date performed field is required.'); end if;
  if b ? 'next_due_date' and (v_next is null or (v_date is not null and v_next < v_date)) then v_errs := public.err_add(v_errs, 'next_due_date', 'The next due date field must be a date after or equal to date performed.'); end if;
  if v_status not in ('scheduled', 'in_progress', 'completed', 'cancelled') then v_errs := public.err_add(v_errs, 'status', 'The selected status is invalid.'); end if;
  if coalesce(b ->> 'maintenance_category', 'preventive') not in ('preventive', 'corrective') then v_errs := public.err_add(v_errs, 'maintenance_category', 'The selected maintenance category is invalid.'); end if;
  if b ? 'cost' and (public.try_num(b ->> 'cost') is null or public.try_num(b ->> 'cost') < 0) then v_errs := public.err_add(v_errs, 'cost', 'The cost field must be at least 0.'); end if;
  if length(coalesce(b ->> 'description', '')) > 500 then v_errs := public.err_add(v_errs, 'description', 'The description field must not be greater than 500 characters.'); end if;
  perform public.throw_if_errors(v_errs);

  if v_status in ('scheduled', 'in_progress') then
    perform public.assert_maintenance_date_free(v_veh, v_date);
  end if;

  insert into public.vehicle_maintenance (vehicle_id, maintenance_type, maintenance_category, description, maintenance_date, completion_date, cost, next_due_date, status)
  values (v_veh, b ->> 'type', coalesce(b ->> 'maintenance_category', 'preventive'), b ->> 'description', v_date,
          case when v_status = 'completed' then public.app_today() end, public.try_num(b ->> 'cost'), v_next, v_status)
  returning id into v_id;

  perform public.sync_vehicle_dates(v_id);
  if v_status = 'completed' then perform public.restore_vehicle_availability(v_id); end if;
  perform public.log_action(v_me.id, 'CREATE_MAINTENANCE', 'vehicle_maintenance', v_id::text);
  return jsonb_build_object('data', public.res_maintenance(v_id));
end $$;

create or replace function public.api_maintenance_update(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare
  v_me public.profiles := public.require_role('administrator', 'staff'); b jsonb := public.strip_empty(p_body); m public.vehicle_maintenance; v_errs jsonb := '{}'::jsonb;
  v_veh bigint; v_type text; v_cat text; v_date date; v_next date; v_status text; v_completing boolean;
begin
  select * into m from public.vehicle_maintenance where id = p_id;
  if m.id is null then perform public.fail(404, 'No query results for model [App\Models\VehicleMaintenance] ' || p_id); end if;

  v_veh := coalesce(public.try_int(b ->> 'vehicle_id'), m.vehicle_id);
  v_type := coalesce(b ->> 'type', m.maintenance_type);
  v_cat := coalesce(b ->> 'maintenance_category', m.maintenance_category);
  v_date := case when b ? 'date_performed' then public.try_date(b ->> 'date_performed') else m.maintenance_date end;
  v_next := case when p_body ? 'next_due_date' then public.try_date(b ->> 'next_due_date') else m.next_due_date end;
  v_status := coalesce(b ->> 'status', m.status);

  if not exists (select 1 from public.vehicles where id = v_veh) then v_errs := public.err_add(v_errs, 'vehicle_id', 'The selected vehicle id is invalid.'); end if;
  if v_type not in ('oil_change', 'repair', 'refueling', 'inspection', 'tire_service', 'other') then v_errs := public.err_add(v_errs, 'type', 'The selected type is invalid.'); end if;
  if v_cat not in ('preventive', 'corrective') then v_errs := public.err_add(v_errs, 'maintenance_category', 'The selected maintenance category is invalid.'); end if;
  if v_date is null then v_errs := public.err_add(v_errs, 'date_performed', 'The date performed field must be a valid date.'); end if;
  if v_next is not null and v_date is not null and v_next < v_date then v_errs := public.err_add(v_errs, 'next_due_date', 'The next due date field must be a date after or equal to date performed.'); end if;
  if v_status not in ('scheduled', 'in_progress', 'completed', 'cancelled') then v_errs := public.err_add(v_errs, 'status', 'The selected status is invalid.'); end if;
  if b ? 'cost' and (public.try_num(b ->> 'cost') is null or public.try_num(b ->> 'cost') < 0) then v_errs := public.err_add(v_errs, 'cost', 'The cost field must be at least 0.'); end if;
  if length(coalesce(b ->> 'description', '')) > 500 then v_errs := public.err_add(v_errs, 'description', 'The description field must not be greater than 500 characters.'); end if;
  perform public.throw_if_errors(v_errs);

  if v_status in ('scheduled', 'in_progress') then
    perform public.assert_maintenance_date_free(v_veh, v_date);
  end if;

  v_completing := v_status = 'completed' and m.status <> 'completed';
  update public.vehicle_maintenance set
    vehicle_id = v_veh, maintenance_type = v_type, maintenance_category = v_cat, maintenance_date = v_date,
    next_due_date = v_next, status = v_status,
    description = case when p_body ? 'description' then nullif(p_body ->> 'description', '') else description end,
    cost = case when p_body ? 'cost' then public.try_num(b ->> 'cost') else cost end,
    completion_date = case when v_completing then public.app_today() else completion_date end
  where id = p_id;

  perform public.sync_vehicle_dates(p_id);
  if v_completing then perform public.restore_vehicle_availability(p_id); end if;
  perform public.log_action(v_me.id, case when p_body ->> 'status' = 'completed' then 'COMPLETE_MAINTENANCE' else 'UPDATE_MAINTENANCE' end, 'vehicle_maintenance', p_id::text);
  return jsonb_build_object('data', public.res_maintenance(p_id));
end $$;

-- ================= 4. account field limits (used by the admin-users Edge Function) =================

create or replace function public.svc_update_profile(p_id bigint, p_data jsonb, p_actor bigint, p_ip text default null) returns jsonb language plpgsql security definer set search_path = public as $$
declare u public.profiles; v_errs jsonb := '{}'::jsonb; v_n int; f text;
begin
  select * into u from public.profiles where id = p_id;
  if u.id is null then perform public.fail(404, 'No query results for model [App\Models\User] ' || p_id); end if;

  foreach f in array array['first_name', 'last_name', 'email', 'role'] loop
    if coalesce(btrim(p_data ->> f), '') = '' then v_errs := public.err_add(v_errs, f, 'The ' || replace(f, '_', ' ') || ' field is required.'); end if;
  end loop;
  v_errs := public.v_max(v_errs, p_data, 'first_name', 100);
  v_errs := public.v_max(v_errs, p_data, 'last_name', 100);
  if coalesce(p_data ->> 'email', '') <> '' then
    if (p_data ->> 'email') !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then v_errs := public.err_add(v_errs, 'email', 'The email field must be a valid email address.');
    elsif length(p_data ->> 'email') > 255 then v_errs := public.err_add(v_errs, 'email', 'The email field must not be greater than 255 characters.');
    elsif exists (select 1 from public.profiles where lower(email) = lower(p_data ->> 'email') and id <> p_id) then v_errs := public.err_add(v_errs, 'email', 'The email has already been taken.'); end if;
  end if;
  if coalesce(p_data ->> 'role', '') <> '' and (p_data ->> 'role') not in ('administrator', 'faculty', 'staff') then v_errs := public.err_add(v_errs, 'role', 'The selected role is invalid.'); end if;
  v_errs := public.v_max(v_errs, p_data, 'position', 255);
  v_errs := public.v_max(v_errs, p_data, 'phone_number', 20);
  perform public.throw_if_errors(v_errs);

  if u.role = 'administrator' and p_data ->> 'role' <> 'administrator' then
    perform public.fail(422, 'Administrator accounts must keep the Administrator role.');
  end if;

  if u.is_active and u.role <> 'administrator' and p_data ->> 'role' = 'administrator' then
    select count(*) into v_n from (select 1 from public.profiles where role = 'administrator' and is_active for update) s;
    if v_n >= 2 then perform public.fail(400, 'Maximum limit of 2 administrators reached.'); end if;
  end if;

  update public.profiles set
    first_name = p_data ->> 'first_name', last_name = p_data ->> 'last_name', email = lower(p_data ->> 'email'),
    "position" = nullif(p_data ->> 'position', ''), phone_number = nullif(p_data ->> 'phone_number', ''), role = p_data ->> 'role'
  where id = p_id;
  perform public.log_action(p_actor, 'UPDATE_USER', 'users', p_id::text, p_ip);
  return jsonb_build_object('data', public.res_user(p_id));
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
