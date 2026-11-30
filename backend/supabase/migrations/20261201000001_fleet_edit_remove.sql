-- Edit and remove vehicles and drivers from the allocation page (administrators and staff).
-- A vehicle or driver with history (trips, maintenance, forms) is archived instead of deleted,
-- so old records keep their vehicle and driver. One with a scheduled or ongoing trip cannot be removed.

alter table public.drivers add column if not exists is_active boolean not null default true;

-- "On a trip now" / "On a scheduled trip" / null. Used by the remove window.
create or replace function public.active_trip_reason(p_vehicle bigint, p_driver bigint) returns text language sql stable as $$
  select case
    when bool_or(t.trip_status = 'in_progress') then 'On a trip now'
    when count(*) > 0 then 'On a scheduled trip'
  end
  from public.trips t
  where t.trip_status in ('scheduled', 'in_progress')
    and ((p_vehicle is not null and t.vehicle_id = p_vehicle) or (p_driver is not null and t.driver_id = p_driver)) $$;

-- Same as before, plus the license number and the remove blocker.
create or replace function public.vehicle_option(p_id bigint, p_reason text default null) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', v.id,
    'label', v.plate_number || ' — ' || v.vehicle_model || case when coalesce(v.capacity, 0) > 0 then ' (' || v.capacity || ' seats)' else '' end,
    'vehicle_model', v.vehicle_model, 'plate_number', v.plate_number, 'capacity', v.capacity,
    'available', p_reason is null, 'unavailable_reason', p_reason,
    'remove_blocker', public.active_trip_reason(v.id, null)
  ) from public.vehicles v where v.id = p_id $$;

create or replace function public.driver_option(p_id bigint, p_reason text default null) returns jsonb language sql stable as $$
  select jsonb_build_object(
    'id', d.id,
    'label', n.name
      || case when nullif(d.contact_number, '') is not null then ' · ' || d.contact_number else '' end
      || case when d.license_expiry_date is not null then ' (Lic. exp. ' || to_char(d.license_expiry_date, 'Mon YYYY') || ')' else '' end,
    'name', n.name, 'contact_number', d.contact_number, 'license_number', d.license_number,
    'license_expiry_date', d.license_expiry_date::text,
    'available', p_reason is null, 'unavailable_reason', p_reason,
    'remove_blocker', public.active_trip_reason(null, d.id)
  ) from public.drivers d
  cross join lateral (select coalesce(nullif(public.full_name(d.first_name, d.last_name), ''), 'Driver #' || d.id) as name) n
  where d.id = p_id $$;

-- Same as 20261130000001, but removed (archived) drivers are left out.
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
  from public.drivers d where d.is_active;

  return jsonb_build_object('vehicles', v_veh, 'drivers', v_drv);
end $$;

-- ================= edit =================

create or replace function public.api_update_vehicle(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_errs jsonb := '{}'::jsonb;
  v_cap int := public.try_int(p_body ->> 'capacity'); v_plate text := btrim(coalesce(p_body ->> 'plate_number', ''));
  v_model text := btrim(coalesce(p_body ->> 'vehicle_model', ''));
begin
  if not exists (select 1 from public.vehicles where id = p_id and is_active) then
    perform public.fail(404, 'No query results for model [App\Models\Vehicle] ' || p_id);
  end if;
  if v_plate = '' then v_errs := public.err_add(v_errs, 'plate_number', 'The plate number field is required.');
  elsif length(v_plate) > 20 then v_errs := public.err_add(v_errs, 'plate_number', 'The plate number field must not be greater than 20 characters.');
  elsif exists (select 1 from public.vehicles where plate_number = v_plate and id <> p_id) then v_errs := public.err_add(v_errs, 'plate_number', 'The plate number has already been taken.'); end if;
  if v_model = '' then v_errs := public.err_add(v_errs, 'vehicle_model', 'The vehicle model field is required.');
  elsif length(v_model) > 100 then v_errs := public.err_add(v_errs, 'vehicle_model', 'The vehicle model field must not be greater than 100 characters.'); end if;
  if v_cap is null then v_errs := public.err_add(v_errs, 'capacity', 'The capacity field is required.');
  elsif v_cap < 1 or v_cap > 100 then v_errs := public.err_add(v_errs, 'capacity', 'The capacity field must be between 1 and 100.'); end if;
  perform public.throw_if_errors(v_errs);

  update public.vehicles set plate_number = v_plate, vehicle_model = v_model, capacity = v_cap, updated_at = now() where id = p_id;
  perform public.log_action(v_me.id, 'UPDATE_VEHICLE', 'vehicles', p_id::text);
  return jsonb_build_object('data', public.vehicle_option(p_id));
end $$;

create or replace function public.api_update_driver(p_id bigint, p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_errs jsonb := '{}'::jsonb;
  v_name text := btrim(coalesce(p_body ->> 'name', '')); v_license text := btrim(coalesce(p_body ->> 'license_number', ''));
  v_parts text[]; v_last text; v_first text;
begin
  if not exists (select 1 from public.drivers where id = p_id and is_active) then
    perform public.fail(404, 'No query results for model [App\Models\Driver] ' || p_id);
  end if;
  if v_name = '' then v_errs := public.err_add(v_errs, 'name', 'The name field is required.');
  elsif length(v_name) > 120 then v_errs := public.err_add(v_errs, 'name', 'The name field must not be greater than 120 characters.'); end if;
  if coalesce(p_body ->> 'contact_number', '') = '' then v_errs := public.err_add(v_errs, 'contact_number', 'The contact number field is required.');
  elsif (p_body ->> 'contact_number') !~ '^09[0-9]{9}$' then v_errs := public.err_add(v_errs, 'contact_number', 'The contact number field format is invalid.'); end if;
  if v_license = '' then v_errs := public.err_add(v_errs, 'license_number', 'The license number field is required.');
  elsif length(v_license) > 50 then v_errs := public.err_add(v_errs, 'license_number', 'The license number field must not be greater than 50 characters.');
  elsif exists (select 1 from public.drivers where license_number = v_license and id <> p_id) then v_errs := public.err_add(v_errs, 'license_number', 'The license number has already been taken.'); end if;
  if public.try_date(p_body ->> 'license_expiry_date') is null then v_errs := public.err_add(v_errs, 'license_expiry_date', 'The license expiry date field must match the format Y-m-d.'); end if;
  perform public.throw_if_errors(v_errs);

  v_parts := regexp_split_to_array(v_name, '\s+');
  v_last := v_parts[array_length(v_parts, 1)];
  v_first := case when array_length(v_parts, 1) > 1 then array_to_string(v_parts[1 : array_length(v_parts, 1) - 1], ' ') else v_parts[1] end;

  update public.drivers set first_name = v_first, last_name = v_last, contact_number = p_body ->> 'contact_number',
    license_number = v_license, license_expiry_date = (p_body ->> 'license_expiry_date')::date, updated_at = now()
  where id = p_id;
  perform public.log_action(v_me.id, 'UPDATE_DRIVER', 'drivers', p_id::text);
  return jsonb_build_object('data', public.driver_option(p_id));
end $$;

-- ================= remove (several at once, all or nothing) =================

-- Reads the id list from {"ids": [1, 2, ...]}.
create or replace function public.fleet_ids(p_body jsonb) returns bigint[] language plpgsql as $$
declare v_ids bigint[];
begin
  if coalesce(jsonb_typeof(p_body -> 'ids'), '') <> 'array' or jsonb_array_length(p_body -> 'ids') = 0 then
    perform public.fail_validation('ids', 'Select at least one item to remove.');
  end if;
  select array_agg(distinct public.try_int(e.v)) into v_ids from jsonb_array_elements_text(p_body -> 'ids') as e(v);
  if array_position(v_ids, null) is not null then
    perform public.fail_validation('ids', 'The selected items are invalid.');
  end if;
  return v_ids;
end $$;

create or replace function public.api_remove_vehicles(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[] := public.fleet_ids(p_body);
  v_busy text; v_id bigint; v_deleted int := 0; v_archived int := 0;
begin
  perform public.complete_finished_trips();

  if (select count(*) from public.vehicles where id = any (v_ids) and is_active) <> cardinality(v_ids) then
    perform public.fail_validation('ids', 'Some of the selected vehicles no longer exist. Refresh the page and try again.');
  end if;

  select string_agg(v.vehicle_model || ' · ' || v.plate_number, ', ' order by v.plate_number) into v_busy
  from public.vehicles v where v.id = any (v_ids) and public.active_trip_reason(v.id, null) is not null;
  if v_busy is not null then
    perform public.fail_validation('ids', 'These vehicles have a scheduled or ongoing trip and cannot be removed: ' || v_busy || '.');
  end if;

  foreach v_id in array v_ids loop
    -- Maintenance logs would be deleted with the vehicle, so a vehicle with any keeps its row.
    if exists (select 1 from public.vehicle_maintenance where vehicle_id = v_id) then
      update public.vehicles set is_active = false, status = 'retired', updated_at = now() where id = v_id;
      v_archived := v_archived + 1;
    else
      begin
        update public.drivers set assigned_vehicle_id = null where assigned_vehicle_id = v_id;
        delete from public.vehicles where id = v_id;
        v_deleted := v_deleted + 1;
      exception when foreign_key_violation then
        update public.vehicles set is_active = false, status = 'retired', updated_at = now() where id = v_id;
        v_archived := v_archived + 1;
      end;
    end if;
    perform public.log_action(v_me.id, 'REMOVE_VEHICLE', 'vehicles', v_id::text);
  end loop;

  return jsonb_build_object('data', jsonb_build_object('deleted', v_deleted, 'archived', v_archived));
end $$;

create or replace function public.api_remove_drivers(p_body jsonb) returns jsonb language plpgsql security definer set search_path = public as $$
declare v_me public.profiles := public.require_role('administrator', 'staff'); v_ids bigint[] := public.fleet_ids(p_body);
  v_busy text; v_id bigint; v_deleted int := 0; v_archived int := 0;
begin
  perform public.complete_finished_trips();

  if (select count(*) from public.drivers where id = any (v_ids) and is_active) <> cardinality(v_ids) then
    perform public.fail_validation('ids', 'Some of the selected drivers no longer exist. Refresh the page and try again.');
  end if;

  select string_agg(public.full_name(d.first_name, d.last_name), ', ' order by d.last_name, d.first_name) into v_busy
  from public.drivers d where d.id = any (v_ids) and public.active_trip_reason(null, d.id) is not null;
  if v_busy is not null then
    perform public.fail_validation('ids', 'These drivers have a scheduled or ongoing trip and cannot be removed: ' || v_busy || '.');
  end if;

  foreach v_id in array v_ids loop
    begin
      delete from public.drivers where id = v_id;
      v_deleted := v_deleted + 1;
    exception when foreign_key_violation then
      update public.drivers set is_active = false, is_available = false, updated_at = now() where id = v_id;
      v_archived := v_archived + 1;
    end;
    perform public.log_action(v_me.id, 'REMOVE_DRIVER', 'drivers', v_id::text);
  end loop;

  return jsonb_build_object('data', jsonb_build_object('deleted', v_deleted, 'archived', v_archived));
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
