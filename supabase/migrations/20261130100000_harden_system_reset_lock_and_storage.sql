-- Hardening for system reset: official Storage protection and renewable lease enforcement.
-- This migration updates reset routines only; it does not execute a reset.

do $$
begin
  if exists (select 1 from public.system_reset_targets where target_type = 'storage_object' and bucket_id not in ('member-photos', 'financial-attachments', 'financial-reports')) then
    raise exception 'RESET_UNSAFE_STORAGE_TARGETS_EXIST' using errcode = '23514';
  end if;
  if not exists (select 1 from pg_catalog.pg_constraint where conrelid = 'public.system_reset_targets'::regclass and conname = 'system_reset_target_personal_bucket_only') then
    alter table public.system_reset_targets add constraint system_reset_target_personal_bucket_only check (target_type <> 'storage_object' or bucket_id in ('member-photos', 'financial-attachments', 'financial-reports'));
  end if;
end;
$$;

drop function if exists public.purge_adeio_operational_data(uuid, uuid);
drop function if exists public.complete_adeio_system_reset(uuid, uuid, jsonb);

create or replace function public.renew_adeio_system_reset_lock(p_run_id uuid, p_actor_id uuid, p_lease_token uuid)
returns boolean
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare lock_row public.system_reset_locks%rowtype;
begin
  if auth.role() <> 'service_role' or p_lease_token is null then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  select * into lock_row from public.system_reset_locks where lock_id = 1 for update;
  if not found or lock_row.run_id <> p_run_id or lock_row.lease_token <> p_lease_token
     or lock_row.lease_expires_at <= clock_timestamp()
     or not exists (
       select 1 from public.system_reset_runs r
       where r.id = p_run_id and r.initiated_by = p_actor_id
         and r.preserved_super_admin_id = p_actor_id and r.status = 'running'
     ) then
    return false;
  end if;
  update public.system_reset_locks
  set lease_expires_at = clock_timestamp() + interval '3 minutes', updated_at = now()
  where lock_id = 1;
  return true;
end;
$$;

create or replace function public.assert_adeio_system_reset_lock(p_run_id uuid, p_actor_id uuid, p_lease_token uuid)
returns boolean
language sql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
  select auth.role() = 'service_role'
    and exists (
      select 1 from public.system_reset_locks l
      join public.system_reset_runs r on r.id = l.run_id
      where l.lock_id = 1 and l.run_id = p_run_id and l.lease_token = p_lease_token
        and l.lease_expires_at > clock_timestamp()
        and r.initiated_by = p_actor_id and r.preserved_super_admin_id = p_actor_id
        and r.status = 'running'
    );
$$;

revoke all on function public.renew_adeio_system_reset_lock(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.assert_adeio_system_reset_lock(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.renew_adeio_system_reset_lock(uuid, uuid, uuid) to service_role;
grant execute on function public.assert_adeio_system_reset_lock(uuid, uuid, uuid) to service_role;

create or replace function public.create_adeio_system_reset_run(
  p_actor_id uuid,
  p_inventory jsonb,
  p_auth_user_ids uuid[],
  p_storage_targets jsonb
)
returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare run_id uuid;
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  if p_actor_id is null or p_inventory is null or jsonb_typeof(p_inventory) <> 'object'
     or p_storage_targets is null or jsonb_typeof(p_storage_targets) <> 'array' then
    raise exception 'RESET_INPUT_INVALID' using errcode = '22023';
  end if;
  if (select count(*) from public.user_roles where role = 'super_admin'::public.app_role) <> 1
     or not exists (
       select 1 from public.user_roles where user_id = p_actor_id and role = 'super_admin'::public.app_role
     ) then
    raise exception 'SOLE_SUPER_ADMIN_MISMATCH' using errcode = '42501';
  end if;

  insert into public.system_reset_runs (
    initiated_by, preserved_super_admin_id, status, phase, inventory
  ) values (
    p_actor_id, p_actor_id, 'running', 'database_pending', p_inventory
  ) returning id into run_id;

  insert into public.system_reset_targets (run_id, target_type, auth_user_id)
  select run_id, 'auth_user', target_id
  from unnest(coalesce(p_auth_user_ids, array[]::uuid[])) as target_id
  where target_id <> p_actor_id
  on conflict do nothing;

  insert into public.system_reset_targets (run_id, target_type, bucket_id, object_name)
  select run_id, 'storage_object', target.bucket_id, target.object_name
  from jsonb_to_recordset(p_storage_targets) as target(bucket_id text, object_name text)
  where target.bucket_id in ('member-photos', 'financial-attachments', 'financial-reports')
    and target.bucket_id <> 'official-documents'
    and target.object_name is not null
    and target.object_name <> ''
    and left(target.object_name, 1) <> '/'
    and not (target.object_name ~ '(^|/)\.\.(/|$)')
  on conflict do nothing;

  if (select count(*) from public.system_reset_targets where system_reset_targets.run_id = run_id and target_type = 'storage_object')
     <> jsonb_array_length(p_storage_targets) then
    raise exception 'RESET_STORAGE_MANIFEST_INVALID' using errcode = '22023';
  end if;
  return run_id;
end;
$$;

create or replace function public.purge_adeio_operational_data(p_run_id uuid, p_actor_id uuid, p_lease_token uuid)
returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  run_row public.system_reset_runs%rowtype;
  rows_deleted bigint;
  report jsonb := '{}'::jsonb;
  financial_report_deleted bigint := 0;
  financial_transaction_deleted bigint := 0;
  loop_count integer;
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  select * into run_row from public.system_reset_runs where id = p_run_id for update;
  if not found or run_row.status <> 'running' or run_row.initiated_by <> p_actor_id
     or run_row.preserved_super_admin_id <> p_actor_id then
    raise exception 'RESET_RUN_NOT_AUTHORIZED' using errcode = '42501';
  end if;
  if (select count(*) from public.user_roles where role = 'super_admin'::public.app_role) <> 1
     or not exists (
       select 1 from public.user_roles where user_id = p_actor_id and role = 'super_admin'::public.app_role
     ) then
    raise exception 'SOLE_SUPER_ADMIN_MISMATCH' using errcode = '42501';
  end if;
  if run_row.phase <> 'database_pending' then return run_row.deletion_counts; end if;
  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then
    raise exception 'RESET_LOCK_LOST' using errcode = '55000';
  end if;

  perform set_config('adeio.system_reset_run_id', p_run_id::text, true);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.contribution_allocations;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('contribution_allocations', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.contribution_payments;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('contribution_payments', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.contribution_dues;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('contribution_dues', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.contribution_plan_tariff_changes;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('contribution_plan_tariff_changes', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.contribution_plan_tariffs;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('contribution_plan_tariffs', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.contribution_plans;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('contribution_plans', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.financial_attachments;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('financial_attachments', rows_deleted);

  loop_count := 0;
  loop
    if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
    delete from public.financial_reports report_row
    where not exists (
      select 1 from public.financial_reports child
      where child.previous_version_id = report_row.id
    );
    get diagnostics rows_deleted = row_count;
    financial_report_deleted := financial_report_deleted + rows_deleted;
    exit when rows_deleted = 0;
    loop_count := loop_count + 1;
    if loop_count > 1000 then raise exception 'FINANCIAL_REPORT_VERSION_CYCLE' using errcode = '23514'; end if;
  end loop;
  if exists (select 1 from public.financial_reports) then
    raise exception 'FINANCIAL_REPORT_VERSION_CYCLE' using errcode = '23514';
  end if;
  report := report || jsonb_build_object('financial_reports', financial_report_deleted);

  loop_count := 0;
  loop
    if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
    delete from public.financial_transactions transaction_row
    where not exists (
      select 1 from public.financial_transactions correction
      where correction.correction_of = transaction_row.id
    );
    get diagnostics rows_deleted = row_count;
    financial_transaction_deleted := financial_transaction_deleted + rows_deleted;
    exit when rows_deleted = 0;
    loop_count := loop_count + 1;
    if loop_count > 1000 then raise exception 'FINANCIAL_TRANSACTION_CORRECTION_CYCLE' using errcode = '23514'; end if;
  end loop;
  if exists (select 1 from public.financial_transactions) then
    raise exception 'FINANCIAL_TRANSACTION_CORRECTION_CYCLE' using errcode = '23514';
  end if;
  report := report || jsonb_build_object('financial_transactions', financial_transaction_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.executive_members;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('executive_members', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.executive_terms;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('executive_terms', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_card_issuances;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_card_issuances', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_card_reviews;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_card_reviews', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_qr_tokens;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_qr_tokens', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.membership_periods;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('membership_periods', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_education_periods;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_education_periods', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_lifecycle_events;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_lifecycle_events', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_onboarding;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_onboarding', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.member_private_details;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('member_private_details', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.members;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('members', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.announcements;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('announcements', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.profiles where user_id <> run_row.preserved_super_admin_id;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('profiles', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.user_roles where user_id <> run_row.preserved_super_admin_id;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('user_roles', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  delete from public.audit_log;
  get diagnostics rows_deleted = row_count;
  report := report || jsonb_build_object('audit_log', rows_deleted);

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  update public.system_reset_runs
  set deletion_counts = report, phase = 'storage_pending', updated_at = now(), error_code = null
  where id = p_run_id;
  return report;
end;
$$;

create or replace function public.complete_adeio_system_reset(p_run_id uuid, p_actor_id uuid, p_lease_token uuid, p_final_report jsonb)
returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare run_row public.system_reset_runs%rowtype;
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  select * into run_row from public.system_reset_runs where id = p_run_id for update;
  if not found or run_row.status <> 'running' or run_row.initiated_by <> p_actor_id
     or run_row.preserved_super_admin_id <> p_actor_id or jsonb_typeof(p_final_report) <> 'object' then
    raise exception 'RESET_RUN_NOT_AUTHORIZED' using errcode = '42501';
  end if;
  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then
    raise exception 'RESET_LOCK_LOST' using errcode = '55000';
  end if;
  if exists (
    select 1 from public.system_reset_targets
    where run_id = p_run_id and status <> 'deleted'
  ) then raise exception 'RESET_TARGETS_INCOMPLETE' using errcode = '55000'; end if;
  if (select count(*) from auth.users) <> 1
     or not exists (select 1 from auth.users where id = p_actor_id)
     or (select count(*) from public.user_roles where role = 'super_admin'::public.app_role and user_id = p_actor_id) <> 1
     or exists (select 1 from public.user_roles where user_id <> p_actor_id)
     or (select count(*) from public.profiles) <> 1
     or not exists (select 1 from public.profiles where user_id = p_actor_id) then
    raise exception 'RESET_AUTH_VERIFICATION_FAILED' using errcode = '55000';
  end if;
  if exists (select 1 from public.members)
     or exists (select 1 from public.announcements)
     or exists (select 1 from public.member_private_details)
     or exists (select 1 from public.membership_periods)
     or exists (select 1 from public.member_qr_tokens)
     or exists (select 1 from public.member_onboarding)
     or exists (select 1 from public.member_education_periods)
     or exists (select 1 from public.member_lifecycle_events)
     or exists (select 1 from public.member_card_reviews)
     or exists (select 1 from public.member_card_issuances)
     or exists (select 1 from public.executive_terms)
     or exists (select 1 from public.executive_members)
     or exists (select 1 from public.contribution_plans)
     or exists (select 1 from public.contribution_plan_tariffs)
     or exists (select 1 from public.contribution_plan_tariff_changes)
     or exists (select 1 from public.contribution_dues)
     or exists (select 1 from public.contribution_payments)
     or exists (select 1 from public.contribution_allocations)
     or exists (select 1 from public.financial_attachments)
     or exists (select 1 from public.financial_reports)
     or exists (select 1 from public.financial_transactions)
     or exists (select 1 from public.announcements)
     or exists (select 1 from public.audit_log) then
    raise exception 'RESET_DATABASE_VERIFICATION_FAILED' using errcode = '55000';
  end if;
  if jsonb_array_length(public.inspect_adeio_system_reset_inventory() -> 'unclassified_tables_with_data') > 0 then
    raise exception 'RESET_UNCLASSIFIED_DATA_TABLES' using errcode = '55000';
  end if;
  if to_regprocedure('public.is_admin_user()') is null
     or to_regprocedure('public.is_super_admin()') is null
     or to_regprocedure('public.is_finance_staff()') is null
     or not (select relrowsecurity from pg_class where oid = 'public.user_roles'::regclass)
     or not (select relrowsecurity from pg_class where oid = 'public.members'::regclass)
     or not (select relrowsecurity from pg_class where oid = 'public.financial_transactions'::regclass) then
    raise exception 'RESET_SECURITY_STRUCTURE_VERIFICATION_FAILED' using errcode = '55000';
  end if;
  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then
    raise exception 'RESET_LOCK_LOST' using errcode = '55000';
  end if;
  update public.system_reset_runs
  set status = 'completed', phase = 'completed', deletion_counts = p_final_report,
      error_code = null, updated_at = now(), completed_at = now()
  where id = p_run_id;
  return p_final_report;
end;
$$;

revoke all on function public.create_adeio_system_reset_run(uuid, jsonb, uuid[], jsonb) from public, anon, authenticated;
revoke all on function public.inspect_adeio_system_reset_inventory() from public, anon, authenticated;
revoke all on function public.purge_adeio_operational_data(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.complete_adeio_system_reset(uuid, uuid, uuid, jsonb) from public, anon, authenticated;
revoke all on function public.acquire_adeio_system_reset_lock(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.renew_adeio_system_reset_lock(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.assert_adeio_system_reset_lock(uuid, uuid, uuid) from public, anon, authenticated;
revoke all on function public.release_adeio_system_reset_lock(uuid, uuid) from public, anon, authenticated;
grant execute on function public.create_adeio_system_reset_run(uuid, jsonb, uuid[], jsonb) to service_role;
grant execute on function public.inspect_adeio_system_reset_inventory() to service_role;
grant execute on function public.purge_adeio_operational_data(uuid, uuid, uuid) to service_role;
grant execute on function public.complete_adeio_system_reset(uuid, uuid, uuid, jsonb) to service_role;
grant execute on function public.acquire_adeio_system_reset_lock(uuid, uuid, uuid) to service_role;
grant execute on function public.renew_adeio_system_reset_lock(uuid, uuid, uuid) to service_role;
grant execute on function public.assert_adeio_system_reset_lock(uuid, uuid, uuid) to service_role;
grant execute on function public.release_adeio_system_reset_lock(uuid, uuid) to service_role;
