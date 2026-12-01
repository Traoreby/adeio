-- Remove only the retired system-reset database objects.
-- Business tables/data and existing business triggers are preserved.

begin;

-- Snapshot the public business tables so the final check can prove this
-- migration did not remove or reshape any of them.
create temporary table _adeio_reset_business_table_snapshot
on commit drop
as
select c.oid as relation_oid,
       n.nspname as schema_name,
       c.relname as table_name,
       count(a.attnum)::integer as column_count,
       string_agg(
         format('%s:%s:%s:%s:%s', a.attnum, a.attname, a.atttypid, a.atttypmod, a.attnotnull),
         '|' order by a.attnum
       ) as column_signature
from pg_catalog.pg_class c
join pg_catalog.pg_namespace n on n.oid = c.relnamespace
left join pg_catalog.pg_attribute a on a.attrelid = c.oid and a.attnum > 0 and not a.attisdropped
where n.nspname = 'public'
  and c.relkind in ('r', 'p')
  and c.relname not in (
    'system_reset_control', 'system_reset_runs', 'system_reset_targets', 'system_reset_locks'
  )
group by c.oid, n.nspname, c.relname;

-- Restore the strict published-transaction guard while preserving the
-- separately authorized Super Admin member-deletion path.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' and old.is_published then
    if auth.uid() is not null
       and public.is_super_admin()
       and old.id::text = any(string_to_array(coalesce(current_setting('adeio.member_permanent_deletion_transaction_ids', true), ''), ',')) then
      return old;
    end if;
    raise exception 'Une opération publiée ne peut pas être supprimée.' using errcode = '55000';
  end if;
  if tg_op = 'UPDATE' and old.is_published then
    raise exception 'Une opération publiée est immuable ; créez une écriture rectificative.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

-- Restore the strict payment guard while preserving the member deletion path.
create or replace function public.prevent_contribution_payment_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE'
     and auth.uid() is not null
     and public.is_super_admin()
     and current_setting('adeio.member_permanent_deletion_member_id', true) = old.member_id::text then
    return old;
  end if;
  raise exception 'Un paiement de cotisation ne peut pas être modifié ou supprimé hors de la suppression complète autorisée du membre.'
    using errcode = '55000';
end;
$$;

-- Restore the original strict immutability rule for published reports.
create or replace function public.prevent_published_financial_report_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if old.published_at is not null then
    raise exception 'Un bilan publié est immuable ; publiez une nouvelle version.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

-- Restore membership history protection, preserving the existing anonymization
-- and validated cycle-period synchronization paths. Neither uses reset state.
create or replace function public.protect_member_history()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare member_key uuid;
begin
  member_key := old.member_id;
  if current_setting('adeio.anonymize_member_id', true) = member_key::text then
    if tg_op = 'DELETE' then return old; else return new; end if;
  end if;
  if tg_table_name = 'membership_periods'
    and current_setting('adeio.sync_cycle_period', true) = member_key::text
    and (public.is_admin_user() or coalesce(auth.jwt() ->> 'role', '') = 'service_role')
    and new.member_id = old.member_id
    and new.starts_on = old.starts_on
    and new.note is not distinct from old.note
    and new.created_by is not distinct from old.created_by
    and new.created_at = old.created_at
    and new.ends_on is not null
    and old.id = (select p.id from public.membership_periods p where p.member_id = member_key order by p.starts_on desc, p.created_at desc limit 1) then
    return new;
  end if;
  if tg_table_name = 'member_education_periods' then
    if tg_op = 'DELETE' then
      raise exception 'L’historique des formations est conservé.' using errcode = '55000';
    end if;
    if old.member_id is distinct from new.member_id
      or old.study_program is distinct from new.study_program
      or old.institution is distinct from new.institution
      or old.starts_on is distinct from new.starts_on
      or old.created_by is distinct from new.created_by
      or old.created_at is distinct from new.created_at
      or old.is_current is false or new.is_current is true
      or new.ends_on is null
      or (old.ends_on is not null and new.ends_on >= old.ends_on) then
      raise exception 'Une formation historique est immuable ; clôturez la formation courante puis ajoutez-en une nouvelle.' using errcode = '55000';
    end if;
    return new;
  end if;
  if tg_op = 'DELETE' then
    raise exception 'L’historique des adhésions est conservé.' using errcode = '55000';
  end if;
  if old.member_id is distinct from new.member_id
    or old.starts_on is distinct from new.starts_on
    or old.note is distinct from new.note
    or old.created_by is distinct from new.created_by
    or old.created_at is distinct from new.created_at
    or new.ends_on is null
    or (old.ends_on is not null and new.ends_on >= old.ends_on) then
    raise exception 'Une période d’adhésion ne peut être supprimée ou réécrite ; seule sa clôture ou sa synchronisation de cycle validée est autorisée.' using errcode = '55000';
  end if;
  return new;
end;
$$;

-- Restore the strict education-history guard, retaining the exact one-time
-- reference-ID backfill exception introduced by the education-reference work.
create or replace function public.protect_member_education_reference_backfill()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'L’historique des formations est conservé.' using errcode = '55000';
  end if;

  if old.study_program_id is null
    and old.institution_id is null
    and new.study_program_id is not null
    and new.institution_id is not null
    and old.member_id is not distinct from new.member_id
    and old.study_program is not distinct from new.study_program
    and old.institution is not distinct from new.institution
    and old.starts_on is not distinct from new.starts_on
    and old.ends_on is not distinct from new.ends_on
    and old.is_current is not distinct from new.is_current
    and old.created_by is not distinct from new.created_by
    and old.created_at is not distinct from new.created_at then
    return new;
  end if;

  if old.member_id is distinct from new.member_id
    or old.study_program is distinct from new.study_program
    or old.institution is distinct from new.institution
    or old.starts_on is distinct from new.starts_on
    or old.created_by is distinct from new.created_by
    or old.created_at is distinct from new.created_at
    or old.is_current is false or new.is_current is true
    or new.ends_on is null
    or (old.ends_on is not null and new.ends_on >= old.ends_on) then
    raise exception 'Une formation historique est immuable ; clôturez la formation courante puis ajoutez-en une nouvelle.' using errcode = '55000';
  end if;
  return new;
end;
$$;

-- Remove reset RPCs and helpers by exact signatures. The trigger guards above
-- no longer depend on the reset-context helper.
drop function if exists public.purge_adeio_operational_data(uuid, uuid, uuid);
drop function if exists public.complete_adeio_system_reset(uuid, uuid, uuid, jsonb);
drop function if exists public.create_adeio_system_reset_run(uuid, jsonb, uuid[], jsonb);
drop function if exists public.get_adeio_system_reset_inventory_counts(uuid);
drop function if exists public.inspect_adeio_system_reset_inventory();
drop function if exists public.lock_adeio_system_reset_permanently();
drop function if exists public.release_adeio_system_reset_lock(uuid, uuid);
drop function if exists public.assert_adeio_system_reset_lock(uuid, uuid, uuid);
drop function if exists public.renew_adeio_system_reset_lock(uuid, uuid, uuid);
drop function if exists public.acquire_adeio_system_reset_lock(uuid, uuid, uuid);
drop function if exists public.adeio_system_reset_context_active();

-- Verify there are no dependent objects outside the four retired reset tables.
do $$
declare
  reset_relations oid[] := array_remove(array[
    to_regclass('public.system_reset_control')::oid,
    to_regclass('public.system_reset_runs')::oid,
    to_regclass('public.system_reset_targets')::oid,
    to_regclass('public.system_reset_locks')::oid
  ], null);
  dependent_object text;
begin
  select string_agg(pg_catalog.pg_describe_object(d.classid, d.objid, d.objsubid), E'\n')
    into dependent_object
  from pg_catalog.pg_depend d
  where d.refclassid = 'pg_catalog.pg_class'::regclass
    and d.refobjid = any(reset_relations)
    and d.deptype not in ('i', 'a')
    and not (d.classid = 'pg_catalog.pg_class'::regclass and d.objid = any(reset_relations))
    and not (
      d.classid = 'pg_catalog.pg_class'::regclass
      and exists (select 1 from pg_catalog.pg_index i where i.indexrelid = d.objid and i.indrelid = d.refobjid)
    )
    and not (
      d.classid = 'pg_catalog.pg_constraint'::regclass
      and exists (select 1 from pg_catalog.pg_constraint c where c.oid = d.objid and c.conrelid = any(reset_relations))
    );
  if dependent_object is not null then
    raise exception 'Dépendances externes aux tables system_reset à examiner avant retrait : %', dependent_object;
  end if;
end;
$$;

-- Drop explicit secondary indexes and named constraints. Primary-key and
-- check constraints not named here are removed with their owning tables below.
drop index if exists public.system_reset_one_incomplete_run_idx;
drop index if exists public.system_reset_runs_actor_created_idx;
drop index if exists public.system_reset_target_auth_unique_idx;
drop index if exists public.system_reset_target_storage_unique_idx;
drop index if exists public.system_reset_targets_pending_idx;

alter table if exists public.system_reset_targets
  drop constraint if exists system_reset_target_personal_bucket_only;
alter table if exists public.system_reset_runs
  drop constraint if exists system_reset_runs_database_step_check;

-- Child tables first. No CASCADE is used; an unexpected dependency aborts the
-- migration rather than being silently removed.
drop table if exists public.system_reset_targets;
drop table if exists public.system_reset_locks;
drop table if exists public.system_reset_runs;
drop table if exists public.system_reset_control;

-- Final assertions: no reset definitions remain, all five business triggers
-- are still enabled, and every snapshotted business table retains its shape.
do $$
declare
  residual_object text;
  missing_trigger text;
  changed_table text;
begin
  select string_agg(object_description, E'\n') into residual_object
  from (
    select format('function %I.%I', n.nspname, p.proname) as object_description
    from pg_catalog.pg_proc p
    join pg_catalog.pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.prokind <> 'a'
      and (lower(pg_catalog.pg_get_functiondef(p.oid)) like '%system_reset%'
        or lower(pg_catalog.pg_get_functiondef(p.oid)) like '%reset_mode%')
    union all
    select format('trigger %I on %I.%I', t.tgname, n.nspname, c.relname)
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and not t.tgisinternal
      and (lower(pg_catalog.pg_get_triggerdef(t.oid)) like '%system_reset%'
        or lower(pg_catalog.pg_get_triggerdef(t.oid)) like '%reset_mode%'
        or lower(pg_catalog.pg_get_functiondef(t.tgfoid)) like '%system_reset%'
        or lower(pg_catalog.pg_get_functiondef(t.tgfoid)) like '%reset_mode%')
    union all
    select format('policy %I on %I.%I', pol.polname, n.nspname, c.relname)
    from pg_catalog.pg_policy pol
    join pg_catalog.pg_class c on c.oid = pol.polrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public'
      and (lower(pol.polname) like '%system_reset%' or lower(pol.polname) like '%reset_mode%'
        or lower(coalesce(pg_catalog.pg_get_expr(pol.polqual, pol.polrelid), '')) like '%system_reset%'
        or lower(coalesce(pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid), '')) like '%system_reset%'
        or lower(coalesce(pg_catalog.pg_get_expr(pol.polqual, pol.polrelid), '')) like '%reset_mode%'
        or lower(coalesce(pg_catalog.pg_get_expr(pol.polwithcheck, pol.polrelid), '')) like '%reset_mode%')
  ) residuals;
  if residual_object is not null then
    raise exception 'Des références system_reset/reset_mode subsistent dans le schéma public : %', residual_object;
  end if;

  select string_agg(expected.trigger_name, ', ')
    into missing_trigger
  from (values
    ('protect_financial_transactions', 'financial_transactions', 'prevent_published_transaction_rewrite'),
    ('protect_contribution_payments', 'contribution_payments', 'prevent_contribution_payment_rewrite'),
    ('protect_published_financial_reports', 'financial_reports', 'prevent_published_financial_report_rewrite'),
    ('protect_membership_history', 'membership_periods', 'protect_member_history'),
    ('protect_member_education_history', 'member_education_periods', 'protect_member_education_reference_backfill')
  ) as expected(trigger_name, table_name, function_name)
  where not exists (
    select 1
    from pg_catalog.pg_trigger t
    join pg_catalog.pg_class c on c.oid = t.tgrelid
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relname = expected.table_name
      and t.tgname = expected.trigger_name and not t.tgisinternal and t.tgenabled in ('O', 'A')
      and t.tgfoid = to_regprocedure(format('public.%I()', expected.function_name))
  );
  if missing_trigger is not null then
    raise exception 'Déclencheurs métier manquants, désactivés ou mal attachés : %', missing_trigger;
  end if;

  select string_agg(format('%I.%I', s.schema_name, s.table_name), ', ')
    into changed_table
  from _adeio_reset_business_table_snapshot s
  left join pg_catalog.pg_class c on c.oid = s.relation_oid
  left join lateral (
    select count(a.attnum)::integer as column_count,
           string_agg(
             format('%s:%s:%s:%s:%s', a.attnum, a.attname, a.atttypid, a.atttypmod, a.attnotnull),
             '|' order by a.attnum
           ) as column_signature
    from pg_catalog.pg_attribute a
    where a.attrelid = s.relation_oid and a.attnum > 0 and not a.attisdropped
  ) cols on true
  where c.oid is null
    or cols.column_count <> s.column_count
    or cols.column_signature is distinct from s.column_signature;
  if changed_table is not null then
    raise exception 'Tables métier supprimées ou modifiées pendant la migration : %', changed_table;
  end if;
end;
$$;

commit;
