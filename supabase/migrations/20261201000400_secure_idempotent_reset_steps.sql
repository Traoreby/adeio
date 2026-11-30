-- Controlled reset: a dedicated control record, a permanent UI lock, a
-- transaction-local reset context, and resumable database transactions.

create table if not exists public.system_reset_control (
  singleton boolean primary key default true check (singleton),
  reset_authorized boolean not null default false,
  permanently_locked boolean not null default false,
  locked_at timestamptz,
  locked_by uuid references auth.users(id) on delete set null,
  check (not permanently_locked or not reset_authorized)
);

insert into public.system_reset_control(singleton, reset_authorized, permanently_locked)
values (true, false, false)
on conflict (singleton) do nothing;

alter table public.system_reset_control enable row level security;
revoke all on public.system_reset_control from public, anon, authenticated;
grant select on public.system_reset_control to service_role;

alter table public.system_reset_runs
  add column if not exists database_step text not null default 'payments_allocations';

alter table public.system_reset_runs
  drop constraint if exists system_reset_runs_database_step_check;
alter table public.system_reset_runs
  add constraint system_reset_runs_database_step_check check (database_step in (
    'payments_allocations', 'dues_plans', 'operations', 'reports',
    'executive_cards', 'member_records', 'access_records', 'audit_log', 'done'
  ));

-- Keep the control table classified as preserved in both reset inventory RPCs.
create or replace function public.inspect_adeio_system_reset_inventory()
returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  table_row record;
  row_count bigint;
  unclassified jsonb := '[]'::jsonb;
  known_tables text[] := array[
    'profiles','user_roles','settings','members','member_private_details','membership_periods',
    'member_qr_tokens','executive_terms','executive_positions','executive_members','announcements',
    'documents','transaction_categories','financial_transactions','financial_attachments',
    'contribution_plans','contribution_dues','contribution_payments','contribution_allocations','audit_log',
    'member_onboarding','member_education_periods','member_lifecycle_events','member_card_reviews',
    'member_card_official_assets','member_card_issuances','study_programs','member_institutions',
    'contribution_plan_tariff_changes','contribution_plan_tariffs','financial_years',
    'system_reset_runs','system_reset_targets','system_reset_locks','system_reset_control'
  ];
begin
  if auth.role() <> 'service_role' then raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501'; end if;
  for table_row in
    select c.relname from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r','p') and not (c.relname = any(known_tables))
    order by c.relname
  loop
    execute format('select count(*) from public.%I', table_row.relname) into row_count;
    if row_count > 0 then
      unclassified := unclassified || jsonb_build_array(jsonb_build_object('table', table_row.relname, 'rows', row_count));
    end if;
  end loop;
  return jsonb_build_object('unclassified_tables_with_data', unclassified);
end;
$$;

create or replace function public.get_adeio_system_reset_inventory_counts(p_actor_id uuid)
returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  table_name text;
  row_count bigint;
  original_state text;
  original_message text;
  table_counts jsonb := '{}'::jsonb;
  super_admin_ids jsonb;
  actor_roles jsonb;
  actor_profile_count bigint;
  unclassified_tables jsonb;
  known_tables text[] := array[
    'announcements','audit_log','contribution_allocations','contribution_dues',
    'contribution_payments','contribution_plan_tariff_changes','contribution_plan_tariffs',
    'contribution_plans','documents','executive_members','executive_positions','executive_terms',
    'financial_attachments','financial_reports','financial_transactions','financial_years',
    'member_card_issuances','member_card_official_assets','member_card_reviews',
    'member_education_periods','member_institutions','member_lifecycle_events','member_onboarding',
    'member_private_details','member_qr_tokens','members','membership_periods','profiles','settings',
    'study_programs','system_reset_control','system_reset_locks','system_reset_runs','system_reset_targets',
    'transaction_categories','user_roles'
  ];
begin
  if auth.role() <> 'service_role' then raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501'; end if;
  if p_actor_id is null then raise exception 'RESET_ACTOR_REQUIRED' using errcode = '22023'; end if;
  select coalesce(jsonb_agg(ur.user_id order by ur.user_id), '[]'::jsonb) into super_admin_ids
  from public.user_roles ur where ur.role = 'super_admin'::public.app_role;
  select coalesce(jsonb_agg(ur.role::text order by ur.role::text), '[]'::jsonb) into actor_roles
  from public.user_roles ur where ur.user_id = p_actor_id;
  select count(*) into actor_profile_count from public.profiles p where p.user_id = p_actor_id;
  foreach table_name in array known_tables loop
    if to_regclass(format('public.%I', table_name)) is null then
      raise exception using errcode = 'P0001', message = format('RESET_COUNT_UNAVAILABLE:%s:42P01', table_name), detail = 'The classified relation does not exist in schema public.';
    end if;
    begin
      execute format('select count(*) from public.%I', table_name) into row_count;
    exception when others then
      get stacked diagnostics original_state = returned_sqlstate, original_message = message_text;
      raise exception using errcode = 'P0001', message = format('RESET_COUNT_UNAVAILABLE:%s:%s', table_name, original_state), detail = original_message;
    end;
    table_counts := table_counts || jsonb_build_object(table_name, row_count);
  end loop;
  unclassified_tables := public.inspect_adeio_system_reset_inventory() -> 'unclassified_tables_with_data';
  return jsonb_build_object('table_counts', table_counts, 'super_admin_ids', super_admin_ids,
    'actor_roles', actor_roles, 'actor_profile_count', actor_profile_count,
    'unclassified_tables_with_data', coalesce(unclassified_tables, '[]'::jsonb));
end;
$$;
revoke all on function public.inspect_adeio_system_reset_inventory() from public, anon, authenticated;
grant execute on function public.inspect_adeio_system_reset_inventory() to service_role;
revoke all on function public.get_adeio_system_reset_inventory_counts(uuid) from public, anon, authenticated;
grant execute on function public.get_adeio_system_reset_inventory_counts(uuid) to service_role;

create or replace function public.lock_adeio_system_reset_permanently()
returns boolean
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare actor_id uuid := auth.uid();
begin
  if actor_id is null or not public.is_super_admin() then
    raise exception 'SUPER_ADMIN_REQUIRED' using errcode = '42501';
  end if;
  if exists (
    select 1 from public.system_reset_locks
    where lock_id = 1 and lease_expires_at > clock_timestamp()
  ) or exists (
    select 1 from public.system_reset_runs where status in ('running', 'failed')
  ) then
    raise exception 'RESET_OPERATION_ACTIVE' using errcode = '55000';
  end if;
  update public.system_reset_control
  set reset_authorized = false, permanently_locked = true, locked_at = clock_timestamp(), locked_by = actor_id
  where singleton = true and not permanently_locked;
  return found;
end;
$$;
revoke all on function public.lock_adeio_system_reset_permanently() from public, anon;
grant execute on function public.lock_adeio_system_reset_permanently() to authenticated;

create or replace function public.adeio_system_reset_context_active()
returns boolean
language sql stable security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
  select auth.role() = 'service_role'
    and current_setting('app.reset_mode', true) = 'on'
    and nullif(current_setting('adeio.system_reset_run_id', true), '') is not null
    and exists (
      select 1
      from public.system_reset_runs r
      join public.system_reset_locks l on l.run_id = r.id and l.lock_id = 1
      cross join public.system_reset_control c
      where r.id = nullif(current_setting('adeio.system_reset_run_id', true), '')::uuid
        and r.status = 'running'
        and l.lease_expires_at > clock_timestamp()
        and c.singleton = true and c.reset_authorized and not c.permanently_locked
    );
$$;
revoke all on function public.adeio_system_reset_context_active() from public, anon, authenticated;
grant execute on function public.adeio_system_reset_context_active() to service_role;

-- Trigger exceptions are DELETE-only and require the server-role, active run,
-- current lease, enabled global control and transaction-local app.reset_mode.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if tg_op = 'DELETE' and old.is_published then
    if auth.uid() is not null and public.is_super_admin()
       and old.id::text = any(string_to_array(coalesce(current_setting('adeio.member_permanent_deletion_transaction_ids', true), ''), ',')) then return old; end if;
    raise exception 'Une opération publiée ne peut pas être supprimée.' using errcode = '55000';
  end if;
  if tg_op = 'UPDATE' and old.is_published then
    raise exception 'Une opération publiée est immuable ; créez une écriture rectificative.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

create or replace function public.prevent_contribution_payment_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if tg_op = 'DELETE' and auth.uid() is not null and public.is_super_admin()
     and current_setting('adeio.member_permanent_deletion_member_id', true) = old.member_id::text then return old; end if;
  raise exception 'Un paiement de cotisation ne peut pas être modifié ou supprimé hors de la suppression complète autorisée du membre.' using errcode = '55000';
end;
$$;

create or replace function public.prevent_published_financial_report_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if old.published_at is not null then raise exception 'Un bilan publié est immuable ; publiez une nouvelle version.' using errcode = '55000'; end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

create or replace function public.protect_member_history()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare member_key uuid;
begin
  member_key := old.member_id;
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if current_setting('adeio.anonymize_member_id', true) = member_key::text then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if tg_table_name = 'member_education_periods' then
    if tg_op = 'DELETE' then raise exception 'L’historique des formations est conservé.' using errcode = '55000'; end if;
    if old.member_id is distinct from new.member_id or old.study_program is distinct from new.study_program
      or old.institution is distinct from new.institution or old.starts_on is distinct from new.starts_on
      or old.created_by is distinct from new.created_by or old.created_at is distinct from new.created_at
      or old.is_current is false or new.is_current is true or new.ends_on is null
      or (old.ends_on is not null and new.ends_on >= old.ends_on) then
      raise exception 'Une formation historique est immuable ; clôturez la formation courante puis ajoutez-en une nouvelle.' using errcode = '55000';
    end if;
    return new;
  end if;
  if tg_op = 'DELETE' then raise exception 'L’historique des adhésions est conservé.' using errcode = '55000'; end if;
  if tg_table_name = 'membership_periods'
    and current_setting('adeio.sync_cycle_period', true) = member_key::text
    and (public.is_admin_user() or coalesce(auth.jwt() ->> 'role', '') = 'service_role')
    and new.member_id = old.member_id and new.starts_on = old.starts_on
    and new.note is not distinct from old.note and new.created_by is not distinct from old.created_by
    and new.created_at = old.created_at and new.ends_on is not null
    and old.id = (select p.id from public.membership_periods p where p.member_id = member_key order by p.starts_on desc, p.created_at desc limit 1) then
    return new;
  end if;
  if old.member_id is distinct from new.member_id or old.starts_on is distinct from new.starts_on
    or old.note is distinct from new.note or old.created_by is distinct from new.created_by
    or old.created_at is distinct from new.created_at or new.ends_on is null
    or (old.ends_on is not null and new.ends_on >= old.ends_on) then
    raise exception 'Une période d’adhésion ne peut être supprimée ou réécrite ; seule sa clôture ou sa synchronisation de cycle validée est autorisée.' using errcode = '55000';
  end if;
  return new;
end;
$$;

create or replace function public.protect_member_education_reference_backfill()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if tg_op = 'DELETE' then raise exception 'L’historique des formations est conservé.' using errcode = '55000'; end if;
  if old.study_program_id is null and old.institution_id is null
    and new.study_program_id is not null and new.institution_id is not null
    and old.member_id is not distinct from new.member_id
    and old.study_program is not distinct from new.study_program
    and old.institution is not distinct from new.institution
    and old.starts_on is not distinct from new.starts_on and old.ends_on is not distinct from new.ends_on
    and old.is_current is not distinct from new.is_current and old.created_by is not distinct from new.created_by
    and old.created_at is not distinct from new.created_at then return new; end if;
  if old.member_id is distinct from new.member_id or old.study_program is distinct from new.study_program
    or old.institution is distinct from new.institution or old.starts_on is distinct from new.starts_on
    or old.created_by is distinct from new.created_by or old.created_at is distinct from new.created_at
    or old.is_current is false or new.is_current is true or new.ends_on is null
    or (old.ends_on is not null and new.ends_on >= old.ends_on) then
    raise exception 'Une formation historique est immuable ; clôturez la formation courante puis ajoutez-en une nouvelle.' using errcode = '55000';
  end if;
  return new;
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
  report jsonb;
  step_next text;
  deleted_reports bigint := 0;
  deleted_transactions bigint := 0;
  loop_count integer := 0;
begin
  if auth.role() <> 'service_role' then raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501'; end if;
  select * into run_row from public.system_reset_runs where id = p_run_id for update;
  if not found or run_row.status <> 'running' or run_row.initiated_by <> p_actor_id
    or run_row.preserved_super_admin_id <> p_actor_id then raise exception 'RESET_RUN_NOT_AUTHORIZED' using errcode = '42501'; end if;
  if (select count(*) from public.user_roles where role = 'super_admin'::public.app_role) <> 1
    or not exists (select 1 from public.user_roles where user_id = p_actor_id and role = 'super_admin'::public.app_role)
    or not exists (select 1 from auth.users where id = p_actor_id) then raise exception 'SOLE_SUPER_ADMIN_MISMATCH' using errcode = '42501'; end if;
  if not exists (select 1 from public.system_reset_control where singleton and reset_authorized and not permanently_locked) then
    raise exception 'RESET_PERMANENTLY_LOCKED' using errcode = '55000';
  end if;
  if run_row.phase <> 'database_pending' then return run_row.deletion_counts; end if;
  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  perform set_config('adeio.system_reset_run_id', p_run_id::text, true);
  perform set_config('app.reset_mode', 'on', true);
  report := coalesce(run_row.deletion_counts, '{}'::jsonb);
  step_next := run_row.database_step;

  if run_row.database_step = 'payments_allocations' then
    if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
    delete from public.contribution_allocations where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('contribution_allocations', rows_deleted);
    if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
    delete from public.contribution_payments where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('contribution_payments', rows_deleted);
    step_next := 'dues_plans';
  elsif run_row.database_step = 'dues_plans' then
    delete from public.contribution_dues where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('contribution_dues', rows_deleted);
    delete from public.contribution_plan_tariff_changes where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('contribution_plan_tariff_changes', rows_deleted);
    delete from public.contribution_plan_tariffs where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('contribution_plan_tariffs', rows_deleted);
    delete from public.contribution_plans where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('contribution_plans', rows_deleted);
    step_next := 'operations';
  elsif run_row.database_step = 'operations' then
    delete from public.financial_attachments where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('financial_attachments', rows_deleted);
    loop
      delete from public.financial_transactions tx
      where public.adeio_system_reset_context_active()
        and not exists (select 1 from public.financial_transactions child where child.correction_of = tx.id);
      get diagnostics rows_deleted = row_count; deleted_transactions := deleted_transactions + rows_deleted;
      exit when rows_deleted = 0;
      loop_count := loop_count + 1;
      if loop_count > 1000 then raise exception 'FINANCIAL_TRANSACTION_CORRECTION_CYCLE' using errcode = '23514'; end if;
    end loop;
    if exists(select 1 from public.financial_transactions) then raise exception 'FINANCIAL_TRANSACTION_CORRECTION_CYCLE' using errcode = '23514'; end if;
    report := report || jsonb_build_object('financial_transactions', deleted_transactions);
    step_next := 'reports';
  elsif run_row.database_step = 'reports' then
    loop
      delete from public.financial_reports report_row
      where public.adeio_system_reset_context_active()
        and not exists(select 1 from public.financial_reports child where child.previous_version_id = report_row.id);
      get diagnostics rows_deleted = row_count; deleted_reports := deleted_reports + rows_deleted;
      exit when rows_deleted = 0;
      loop_count := loop_count + 1;
      if loop_count > 1000 then raise exception 'FINANCIAL_REPORT_VERSION_CYCLE' using errcode = '23514'; end if;
    end loop;
    if exists(select 1 from public.financial_reports) then raise exception 'FINANCIAL_REPORT_VERSION_CYCLE' using errcode = '23514'; end if;
    report := report || jsonb_build_object('financial_reports', deleted_reports);
    step_next := 'executive_cards';
  elsif run_row.database_step = 'executive_cards' then
    delete from public.executive_members where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('executive_members', rows_deleted);
    delete from public.executive_terms where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('executive_terms', rows_deleted);
    delete from public.member_card_issuances where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_card_issuances', rows_deleted);
    delete from public.member_card_reviews where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_card_reviews', rows_deleted);
    delete from public.member_qr_tokens where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_qr_tokens', rows_deleted);
    step_next := 'member_records';
  elsif run_row.database_step = 'member_records' then
    delete from public.membership_periods where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('membership_periods', rows_deleted);
    delete from public.member_education_periods where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_education_periods', rows_deleted);
    delete from public.member_lifecycle_events where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_lifecycle_events', rows_deleted);
    delete from public.member_onboarding where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_onboarding', rows_deleted);
    delete from public.member_private_details where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('member_private_details', rows_deleted);
    delete from public.members where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('members', rows_deleted);
    delete from public.announcements where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('announcements', rows_deleted);
    step_next := 'access_records';
  elsif run_row.database_step = 'access_records' then
    delete from public.profiles where public.adeio_system_reset_context_active() and user_id <> p_actor_id;
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('profiles', rows_deleted);
    delete from public.user_roles where public.adeio_system_reset_context_active() and user_id <> p_actor_id;
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('user_roles', rows_deleted);
    step_next := 'audit_log';
  elsif run_row.database_step = 'audit_log' then
    delete from public.audit_log where public.adeio_system_reset_context_active();
    get diagnostics rows_deleted = row_count; report := report || jsonb_build_object('audit_log', rows_deleted);
    step_next := 'done';
  elsif run_row.database_step <> 'done' then
    raise exception 'RESET_DATABASE_STEP_INVALID:%', run_row.database_step using errcode = '55000';
  end if;

  if not public.assert_adeio_system_reset_lock(p_run_id, p_actor_id, p_lease_token) then raise exception 'RESET_LOCK_LOST' using errcode = '55000'; end if;
  update public.system_reset_runs
  set deletion_counts = report,
      database_step = step_next,
      phase = case when step_next = 'done' then 'storage_pending' else 'database_pending' end,
      updated_at = clock_timestamp(), error_code = null, error_detail = null
  where id = p_run_id;
  return report;
end;
$$;
revoke all on function public.purge_adeio_operational_data(uuid, uuid, uuid) from public, anon, authenticated;
grant execute on function public.purge_adeio_operational_data(uuid, uuid, uuid) to service_role;

-- Guard run creation and lock acquisition against a disabled or permanently
-- locked control. The destructive purge also checks it immediately before work.
create or replace function public.create_adeio_system_reset_run(p_actor_id uuid, p_inventory jsonb, p_auth_user_ids uuid[], p_storage_targets jsonb)
returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare run_id uuid;
begin
  if auth.role() <> 'service_role' then raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501'; end if;
  if not exists(select 1 from public.system_reset_control where singleton and reset_authorized and not permanently_locked) then raise exception 'RESET_PERMANENTLY_LOCKED' using errcode = '55000'; end if;
  if p_actor_id is null or p_inventory is null or jsonb_typeof(p_inventory) <> 'object'
    or p_storage_targets is null or jsonb_typeof(p_storage_targets) <> 'array' then raise exception 'RESET_INPUT_INVALID' using errcode = '22023'; end if;
  if (select count(*) from public.user_roles where role = 'super_admin'::public.app_role) <> 1
    or not exists(select 1 from public.user_roles where user_id = p_actor_id and role = 'super_admin'::public.app_role)
    or not exists(select 1 from auth.users where id = p_actor_id) then raise exception 'SOLE_SUPER_ADMIN_MISMATCH' using errcode = '42501'; end if;
  insert into public.system_reset_runs(initiated_by,preserved_super_admin_id,status,phase,inventory)
  values(p_actor_id,p_actor_id,'running','database_pending',p_inventory) returning id into run_id;
  insert into public.system_reset_targets(run_id,target_type,auth_user_id)
  select run_id,'auth_user',target_id from unnest(coalesce(p_auth_user_ids,array[]::uuid[])) as target_id where target_id <> p_actor_id on conflict do nothing;
  insert into public.system_reset_targets(run_id,target_type,bucket_id,object_name)
  select run_id,'storage_object',target.bucket_id,target.object_name
  from jsonb_to_recordset(p_storage_targets) as target(bucket_id text,object_name text)
  where target.bucket_id in ('member-photos','financial-attachments','financial-reports')
    and target.object_name is not null and target.object_name <> '' and left(target.object_name,1) <> '/'
    and not (target.object_name ~ '(^|/)\.\.(/|$)') on conflict do nothing;
  if (select count(*) from public.system_reset_targets t where t.run_id=run_id and t.target_type='storage_object') <> jsonb_array_length(p_storage_targets) then raise exception 'RESET_STORAGE_MANIFEST_INVALID' using errcode = '22023'; end if;
  return run_id;
end;
$$;
revoke all on function public.create_adeio_system_reset_run(uuid,jsonb,uuid[],jsonb) from public,anon,authenticated;
grant execute on function public.create_adeio_system_reset_run(uuid,jsonb,uuid[],jsonb) to service_role;

create or replace function public.acquire_adeio_system_reset_lock(p_run_id uuid,p_actor_id uuid,p_lease_token uuid)
returns boolean
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare lock_row public.system_reset_locks%rowtype;
begin
  if auth.role() <> 'service_role' or p_lease_token is null then raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501'; end if;
  if not exists(select 1 from public.system_reset_control where singleton and reset_authorized and not permanently_locked)
    or not exists(select 1 from public.system_reset_runs r where r.id=p_run_id and r.initiated_by=p_actor_id and r.status in ('running','failed') and r.preserved_super_admin_id=p_actor_id)
    or (select count(*) from public.user_roles where role='super_admin'::public.app_role) <> 1
    or not exists(select 1 from public.user_roles where user_id=p_actor_id and role='super_admin'::public.app_role)
    or not exists(select 1 from auth.users where id=p_actor_id) then raise exception 'RESET_RUN_NOT_AUTHORIZED' using errcode = '42501'; end if;
  insert into public.system_reset_locks(lock_id,run_id,lease_token,lease_expires_at) values(1,p_run_id,p_lease_token,now()+interval '3 minutes') on conflict(lock_id) do nothing;
  select * into lock_row from public.system_reset_locks where lock_id=1 for update;
  if lock_row.lease_expires_at > now() and lock_row.lease_token <> p_lease_token then return false; end if;
  update public.system_reset_locks set run_id=p_run_id,lease_token=p_lease_token,lease_expires_at=now()+interval '3 minutes',updated_at=now() where lock_id=1;
  return true;
end;
$$;
revoke all on function public.acquire_adeio_system_reset_lock(uuid,uuid,uuid) from public,anon,authenticated;
grant execute on function public.acquire_adeio_system_reset_lock(uuid,uuid,uuid) to service_role;

-- Fail closed on every environment. On an isolated test project only, an
-- operator explicitly enables reset_authorized in SQL before testing. The UI
-- exposes only a one-way permanent lock; unlocking requires a direct DB change.

