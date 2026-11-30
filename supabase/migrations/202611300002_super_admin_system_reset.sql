-- Controlled ADEIO reset: additive job tracking plus narrowly-scoped trigger
-- exceptions used only by the service-role RPC during an active reset run.

create table public.system_reset_runs (
  id uuid primary key default extensions.gen_random_uuid(),
  initiated_by uuid references auth.users(id) on delete set null,
  preserved_super_admin_id uuid not null references auth.users(id) on delete restrict,
  status text not null check (status in ('running', 'failed', 'completed')),
  phase text not null check (phase in ('database_pending', 'storage_pending', 'auth_pending', 'verifying', 'completed')),
  inventory jsonb not null check (jsonb_typeof(inventory) = 'object'),
  deletion_counts jsonb not null default '{}'::jsonb check (jsonb_typeof(deletion_counts) = 'object'),
  error_code text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  completed_at timestamptz,
  check ((status = 'completed') = (completed_at is not null))
);

create unique index system_reset_one_incomplete_run_idx
  on public.system_reset_runs ((true)) where status in ('running', 'failed');
create index system_reset_runs_actor_created_idx
  on public.system_reset_runs (initiated_by, created_at desc);

create table public.system_reset_targets (
  id bigint generated always as identity primary key,
  run_id uuid not null references public.system_reset_runs(id),
  target_type text not null check (target_type in ('auth_user', 'storage_object')),
  auth_user_id uuid,
  bucket_id text,
  object_name text,
  status text not null default 'pending' check (status in ('pending', 'deleted', 'failed')),
  error_code text,
  updated_at timestamptz not null default now(),
  check (
    (target_type = 'auth_user' and auth_user_id is not null and bucket_id is null and object_name is null)
    or
    (target_type = 'storage_object' and auth_user_id is null and bucket_id is not null and object_name is not null)
  )
);

create unique index system_reset_target_auth_unique_idx
  on public.system_reset_targets (run_id, auth_user_id) where target_type = 'auth_user';
create unique index system_reset_target_storage_unique_idx
  on public.system_reset_targets (run_id, bucket_id, object_name) where target_type = 'storage_object';
create index system_reset_targets_pending_idx
  on public.system_reset_targets (run_id, target_type, status, id);
alter table public.system_reset_targets
  add constraint system_reset_target_personal_bucket_only
  check (target_type <> 'storage_object' or bucket_id in ('member-photos', 'financial-attachments', 'financial-reports'));

create table public.system_reset_locks (
  lock_id smallint primary key default 1 check (lock_id = 1),
  run_id uuid not null references public.system_reset_runs(id),
  lease_token uuid not null,
  lease_expires_at timestamptz not null,
  updated_at timestamptz not null default now()
);

alter table public.system_reset_runs enable row level security;
alter table public.system_reset_targets enable row level security;
alter table public.system_reset_locks enable row level security;
revoke all on public.system_reset_runs, public.system_reset_targets, public.system_reset_locks from public, anon, authenticated;
grant select, insert, update, delete on public.system_reset_runs, public.system_reset_targets, public.system_reset_locks to service_role;
grant usage, select on sequence public.system_reset_targets_id_seq to service_role;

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
    'system_reset_runs','system_reset_targets','system_reset_locks'
  ];
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  for table_row in
    select c.relname
    from pg_catalog.pg_class c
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

create or replace function public.acquire_adeio_system_reset_lock(p_run_id uuid, p_actor_id uuid, p_lease_token uuid)
returns boolean
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare lock_row public.system_reset_locks%rowtype;
begin
  if auth.role() <> 'service_role' or p_lease_token is null then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  if not exists (
    select 1 from public.system_reset_runs r
    where r.id = p_run_id and r.initiated_by = p_actor_id and r.status in ('running','failed')
      and r.preserved_super_admin_id = p_actor_id
  ) then raise exception 'RESET_RUN_NOT_AUTHORIZED' using errcode = '42501'; end if;

  insert into public.system_reset_locks(lock_id, run_id, lease_token, lease_expires_at)
  values (1, p_run_id, p_lease_token, now() + interval '3 minutes')
  on conflict (lock_id) do nothing;
  select * into lock_row from public.system_reset_locks where lock_id = 1 for update;
  if lock_row.lease_expires_at > now() and lock_row.lease_token <> p_lease_token then
    return false;
  end if;
  update public.system_reset_locks
  set run_id = p_run_id, lease_token = p_lease_token,
      lease_expires_at = now() + interval '3 minutes', updated_at = now()
  where lock_id = 1;
  return true;
end;
$$;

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

create or replace function public.release_adeio_system_reset_lock(p_run_id uuid, p_lease_token uuid)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  delete from public.system_reset_locks
  where lock_id = 1 and run_id = p_run_id and lease_token = p_lease_token;
end;
$$;

create or replace function public.adeio_system_reset_context_active()
returns boolean
language sql stable security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
  select auth.role() = 'service_role'
    and nullif(current_setting('adeio.system_reset_run_id', true), '') is not null
    and exists (
      select 1 from public.system_reset_runs r
      where r.id = nullif(current_setting('adeio.system_reset_run_id', true), '')::uuid
        and r.status = 'running'
    );
$$;

revoke all on function public.adeio_system_reset_context_active() from public, anon, authenticated;
grant execute on function public.adeio_system_reset_context_active() to service_role;

-- Preserve ordinary immutability. Only an active reset RPC running with the
-- service-role JWT may remove immutable financial records as part of a reset.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger language plpgsql set search_path = public
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if tg_op = 'DELETE' and old.is_published then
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
returns trigger language plpgsql set search_path = public
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  raise exception 'Un paiement de cotisation ne peut pas être modifié ou supprimé ; enregistrez une opération rectificative.' using errcode = '55000';
end;
$$;

create or replace function public.prevent_published_financial_report_rewrite()
returns trigger language plpgsql set search_path = public
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then return old; end if;
  if old.published_at is not null then
    raise exception 'Un bilan publié est immuable ; publiez une nouvelle version.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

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
