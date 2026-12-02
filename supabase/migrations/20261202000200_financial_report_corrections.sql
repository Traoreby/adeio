-- A3: audited correction workflow for immutable published financial reports.
-- This migration is additive: it preserves existing snapshots and the A1 payment RPCs.

alter table public.financial_reports
  add column if not exists status text default 'published',
  add column if not exists withdrawn_at timestamptz,
  add column if not exists withdrawn_by uuid references auth.users(id) on delete set null,
  add column if not exists withdrawal_reason text,
  add column if not exists republished_at timestamptz,
  add column if not exists republished_by uuid references auth.users(id) on delete set null,
  add column if not exists republication_reason text,
  add column if not exists replaced_at timestamptz,
  add column if not exists replaced_by uuid references auth.users(id) on delete set null,
  add column if not exists replacement_reason text,
  add column if not exists replaced_by_report_id uuid references public.financial_reports(id) on delete restrict,
  add column if not exists snapshot_hash text;

update public.financial_reports
set status = 'draft'
where published_at is null and status = 'published';

alter table public.financial_reports
  alter column status set default 'draft',
  alter column status set not null;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid = 'public.financial_reports'::regclass and conname = 'financial_reports_status_check') then
    alter table public.financial_reports add constraint financial_reports_status_check
      check (status in ('draft', 'published', 'withdrawn', 'replaced'));
  end if;
  if not exists (select 1 from pg_constraint where conrelid = 'public.financial_reports'::regclass and conname = 'financial_reports_replacement_metadata_check') then
    alter table public.financial_reports add constraint financial_reports_replacement_metadata_check
      check (
        (status <> 'replaced' or (replaced_at is not null and replacement_reason is not null and replaced_by_report_id is not null))
        and (status <> 'withdrawn' or (withdrawn_at is not null and withdrawal_reason is not null))
      );
  end if;
end;
$$;

create unique index if not exists financial_reports_replaced_by_unique
  on public.financial_reports(replaced_by_report_id) where replaced_by_report_id is not null;
create index if not exists financial_reports_status_period_idx
  on public.financial_reports(status, period_start, period_end, version desc);

create or replace function public.set_financial_report_snapshot_hash()
returns trigger language plpgsql
set search_path = pg_catalog, public, extensions, pg_temp
as $$
begin
  if new.status = 'published' and new.report_data is not null and new.snapshot_hash is null then
    new.snapshot_hash := encode(extensions.digest(convert_to(new.report_data::text, 'UTF8'), 'sha256'), 'hex');
  end if;
  return new;
end;
$$;
revoke all on function public.set_financial_report_snapshot_hash() from public, anon, authenticated;
drop trigger if exists financial_reports_snapshot_hash on public.financial_reports;
create trigger financial_reports_snapshot_hash before insert or update on public.financial_reports
for each row execute function public.set_financial_report_snapshot_hash();

-- Members may see published reports and replaced ancestors in the version chain
-- of a currently published report. Withdrawn reports remain private.
create or replace function public.member_can_view_financial_report(p_report_id uuid)
returns boolean
language sql stable security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
  with recursive versions as (
    select r.id, r.status, r.period_start, r.period_end, r.replaced_by_report_id
    from public.financial_reports r where r.id = p_report_id
    union all
    select next_report.id, next_report.status, next_report.period_start, next_report.period_end, next_report.replaced_by_report_id
    from versions prior
    join public.financial_reports next_report on next_report.id = prior.replaced_by_report_id
    where prior.status = 'replaced' and next_report.period_start = prior.period_start and next_report.period_end = prior.period_end
  )
  select public.is_current_member() and exists (
    select 1 from versions
    where status = 'published'
       or (id = p_report_id and status = 'replaced'
         and exists (select 1 from versions current_version where current_version.status = 'published'
           and current_version.period_start = versions.period_start and current_version.period_end = versions.period_end))
  );
$$;
revoke all on function public.member_can_view_financial_report(uuid) from public, anon;
grant execute on function public.member_can_view_financial_report(uuid) to authenticated;

drop policy if exists financial_reports_read on public.financial_reports;
create policy financial_reports_read on public.financial_reports for select to authenticated
using (
  public.is_finance_staff()
  or public.member_can_view_financial_report(id)
);

drop policy if exists financial_reports_treasurer_insert on public.financial_reports;
drop policy if exists financial_reports_treasurer_update_draft on public.financial_reports;
create policy financial_reports_treasurer_insert on public.financial_reports
  for insert to authenticated
  with check (
    public.current_user_has_role('treasurer'::public.app_role)
    and not public.current_user_has_role('super_admin'::public.app_role)
    and public.mfa_requirement_passed()
    and status = 'draft' and published_at is null
  );
create policy financial_reports_treasurer_update_draft on public.financial_reports
  for update to authenticated
  using (
    public.current_user_has_role('treasurer'::public.app_role)
    and not public.current_user_has_role('super_admin'::public.app_role)
    and public.mfa_requirement_passed()
    and status = 'draft' and published_at is null
  )
  with check (
    public.current_user_has_role('treasurer'::public.app_role)
    and not public.current_user_has_role('super_admin'::public.app_role)
    and public.mfa_requirement_passed()
    and status = 'draft' and published_at is null
  );

drop policy if exists financial_reports_storage_read on storage.objects;
create policy financial_reports_storage_read on storage.objects for select to authenticated
using (
  bucket_id = 'financial-reports'
  and (
    public.is_finance_staff()
    or (
      public.is_current_member()
      and exists (
        select 1 from public.financial_reports report
        where report.storage_path = storage.objects.name and public.member_can_view_financial_report(report.id)
      )
    )
  )
);

-- The existing Treasurer-only draft policies remain unchanged. Correction of
-- published reports is authorized only by the SECURITY DEFINER RPCs below.
revoke delete on public.financial_reports from authenticated;
grant select, insert, update on public.financial_reports to authenticated;

-- Published, withdrawn and replaced snapshots stay immutable for every direct
-- caller, including SQL Editor and service_role. Only an exact authorized RPC
-- context for the exact report id may perform the named state transition.
create or replace function public.prevent_published_financial_report_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  action_context text := current_setting('adeio.financial_report_action_context', true);
  action_name text := current_setting('adeio.financial_report_action_name', true);
  allowed boolean := false;
begin
  if old.status = 'draft' then
    if new.status = 'published' then
      allowed := current_user='postgres' and auth.uid() is not null and public.is_finance_staff()
        and ((action_name='publish' and action_context='publish:'||old.id::text)
          or (action_name='replace' and action_context='replace:'||old.previous_version_id::text and old.previous_version_id is not null));
      if not allowed then raise exception 'Un bilan brouillon doit être publié par la fonction financière autorisée.' using errcode = '55000'; end if;
      return new;
    end if;
    if new.status <> 'draft' then raise exception 'Transition de statut de bilan non autorisée.' using errcode = '55000'; end if;
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;

  if current_user = 'postgres' and auth.uid() is not null and public.is_finance_staff() then
    if tg_op = 'DELETE' then
      allowed := action_context = 'delete:' || old.id::text;
    elsif action_name = 'withdraw' and action_context = 'withdraw:' || old.id::text then
      allowed := old.status = 'published' and new.status = 'withdrawn'
        and (to_jsonb(old) - array['status','withdrawn_at','withdrawn_by','withdrawal_reason','updated_at'])
            = (to_jsonb(new) - array['status','withdrawn_at','withdrawn_by','withdrawal_reason','updated_at']);
    elsif action_name = 'replace' and action_context = 'replace:' || old.id::text then
      allowed := old.status = 'published' and new.status = 'replaced'
        and (to_jsonb(old) - array['status','replaced_at','replaced_by','replacement_reason','replaced_by_report_id','updated_at'])
            = (to_jsonb(new) - array['status','replaced_at','replaced_by','replacement_reason','replaced_by_report_id','updated_at']);
    elsif action_name = 'republish' and action_context = 'republish:' || old.id::text then
      allowed := old.status = 'withdrawn' and new.status = 'published'
        and (to_jsonb(old) - array['status','published_at','published_by','republished_at','republished_by','republication_reason','snapshot_hash','updated_at'])
            = (to_jsonb(new) - array['status','published_at','published_by','republished_at','republished_by','republication_reason','snapshot_hash','updated_at']);
    end if;
  end if;

  if not allowed then
    raise exception 'Un bilan publié ou historique est immuable hors des fonctions financières autorisées.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.prevent_published_financial_report_rewrite() from public, anon, authenticated;

create or replace function public.guard_financial_report_published_insert()
returns trigger language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if new.status = 'published'
     and not (current_user='postgres' and auth.uid() is not null and public.is_finance_staff()
       and current_setting('adeio.financial_report_action_name',true)='replace'
       and new.previous_version_id is not null
       and current_setting('adeio.financial_report_action_context',true)='replace:'||new.previous_version_id::text) then
    raise exception 'Un bilan doit être publié par la fonction financière autorisée.' using errcode = '55000';
  end if;
  return new;
end;
$$;
revoke all on function public.guard_financial_report_published_insert() from public, anon, authenticated;
drop trigger if exists financial_reports_guard_published_insert on public.financial_reports;
create trigger financial_reports_guard_published_insert before insert on public.financial_reports
for each row execute function public.guard_financial_report_published_insert();

-- Extend the A1 audit metadata on the existing row-level audit record; no
-- duplicate audit entry is inserted for report actions.
create or replace function public.write_audit_log()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  before_row jsonb;
  after_row jsonb;
  row_data jsonb;
  row_id text;
  reason text := coalesce(
    nullif(current_setting('adeio.financial_report_action_reason', true), ''),
    nullif(current_setting('adeio.contribution_payment_correction_reason', true), '')
  );
  action_name text := nullif(current_setting('adeio.financial_report_action_name', true), '');
  actor_role text;
begin
  if tg_op = 'INSERT' then
    after_row := to_jsonb(new); row_data := after_row;
  elsif tg_op = 'UPDATE' then
    before_row := to_jsonb(old); after_row := to_jsonb(new); row_data := after_row;
  else
    before_row := to_jsonb(old); row_data := before_row;
  end if;

  if reason is not null then
    actor_role := case
      when public.current_user_has_role('super_admin'::public.app_role) then 'super_admin'
      when public.current_user_has_role('treasurer'::public.app_role) then 'treasurer'
      when public.current_user_has_role('auditor'::public.app_role) then 'auditor'
      else 'unknown'
    end;
    if before_row is not null then before_row := before_row || jsonb_build_object('__correction_reason', reason, '__correction_actor_role', actor_role); end if;
    if after_row is not null then after_row := after_row || jsonb_build_object('__correction_reason', reason, '__correction_actor_role', actor_role); end if;
    if tg_op = 'DELETE' then row_data := before_row; else row_data := after_row; end if;
    if action_name is not null then
      if before_row is not null then before_row := before_row || jsonb_build_object('__financial_report_action', action_name); end if;
      if after_row is not null then after_row := after_row || jsonb_build_object('__financial_report_action', action_name); end if;
      if tg_op = 'DELETE' and tg_table_name = 'financial_reports' and action_name = 'delete' then
        after_row := jsonb_build_object('__deleted', true, '__deleted_at', now(), '__correction_reason', reason,
          '__correction_actor_role', actor_role, '__financial_report_action', action_name);
      end if;
      if tg_op = 'DELETE' then row_data := before_row; else row_data := after_row; end if;
    end if;
  end if;

  row_id := coalesce(row_data ->> 'id', row_data ->> 'key', row_data ->> 'member_id', row_data ->> 'transaction_id', row_data ->> 'user_id', 'unknown');
  if row_data ? 'payment_id' and row_data ? 'due_id' then row_id := (row_data ->> 'payment_id') || ':' || (row_data ->> 'due_id'); end if;
  if row_data ? 'role' then row_id := row_id || ':' || (row_data ->> 'role'); end if;
  insert into public.audit_log(actor_id, action, target_table, target_id, before_value, after_value)
  values (auth.uid(), tg_op, tg_table_name, row_id, before_row, after_row);
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.write_audit_log() from public, anon, authenticated;

create or replace function public.withdraw_financial_report(p_report_id uuid, p_reason text)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare report_row public.financial_reports%rowtype;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501'; end if;
  if p_report_id is null or length(trim(coalesce(p_reason,''))) < 10 then raise exception 'Indiquez un motif d’au moins 10 caractères.' using errcode = '22023'; end if;
  select * into report_row from public.financial_reports where id=p_report_id for update;
  if not found then raise exception 'Bilan introuvable.' using errcode = 'P0002'; end if;
  if report_row.status <> 'published' then raise exception 'Seul un bilan publié peut être retiré.' using errcode = '55000'; end if;
  perform set_config('adeio.financial_report_action_context','withdraw:'||p_report_id::text,true);
  perform set_config('adeio.financial_report_action_reason',trim(p_reason),true);
  perform set_config('adeio.financial_report_action_name','withdraw',true);
  update public.financial_reports set status='withdrawn',
    withdrawn_at=now(), withdrawn_by=auth.uid(), withdrawal_reason=trim(p_reason), updated_at=now()
  where id=p_report_id;
end;
$$;
revoke all on function public.withdraw_financial_report(uuid,text) from public, anon;
grant execute on function public.withdraw_financial_report(uuid,text) to authenticated;

create or replace function public.republish_financial_report(p_report_id uuid, p_reason text)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare report_row public.financial_reports%rowtype;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501'; end if;
  if p_report_id is null or length(trim(coalesce(p_reason,''))) < 10 then raise exception 'Indiquez un motif d’au moins 10 caractères.' using errcode = '22023'; end if;
  select * into report_row from public.financial_reports where id=p_report_id for update;
  if not found then raise exception 'Bilan introuvable.' using errcode = 'P0002'; end if;
  if report_row.status <> 'withdrawn' then raise exception 'Seul un bilan retiré peut être republié.' using errcode = '55000'; end if;
  if exists(select 1 from public.financial_reports r where r.id<>p_report_id and r.status='published' and r.period_start=report_row.period_start and r.period_end=report_row.period_end) then
    raise exception 'Un autre bilan est déjà publié pour cette période.' using errcode = '23505';
  end if;
  perform set_config('adeio.financial_report_action_context','republish:'||p_report_id::text,true);
  perform set_config('adeio.financial_report_action_reason',trim(p_reason),true);
  perform set_config('adeio.financial_report_action_name','republish',true);
  update public.financial_reports set status='published', published_at=now(), published_by=auth.uid(),
    republished_at=now(), republished_by=auth.uid(), republication_reason=trim(p_reason),
    snapshot_hash=coalesce(snapshot_hash, case when report_data is not null then encode(extensions.digest(convert_to(report_data::text,'UTF8'),'sha256'),'hex') end),
    updated_at=now()
  where id=p_report_id;
end;
$$;
revoke all on function public.republish_financial_report(uuid,text) from public, anon;
grant execute on function public.republish_financial_report(uuid,text) to authenticated;

create or replace function public.publish_financial_report(
  p_report_id uuid, p_period_start date, p_period_end date, p_report_data jsonb
)
returns void
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare report_row public.financial_reports%rowtype;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'La publication est réservée au personnel financier autorisé.' using errcode = '42501'; end if;
  if p_report_id is null or p_period_start is null or p_period_end is null or p_period_end < p_period_start or p_report_data is null or jsonb_typeof(p_report_data)<>'object' then
    raise exception 'Période ou contenu du bilan invalide.' using errcode = '22023';
  end if;
  select * into report_row from public.financial_reports where id=p_report_id for update;
  if not found or report_row.status <> 'draft' then raise exception 'Seul un brouillon peut être publié.' using errcode = '55000'; end if;
  if exists(select 1 from public.financial_reports r where r.status='published' and r.id<>p_report_id and r.period_start=p_period_start and r.period_end=p_period_end) then
    raise exception 'Un bilan est déjà publié pour cette période.' using errcode = '23505';
  end if;
  perform set_config('adeio.financial_report_action_context','publish:'||p_report_id::text,true);
  perform set_config('adeio.financial_report_action_name','publish',true);
  update public.financial_reports set title='RAPPORT FINANCIER '||to_char(p_period_start,'DD/MM/YYYY')||' AU '||to_char(p_period_end,'DD/MM/YYYY'),
    period_start=p_period_start, period_end=p_period_end, report_data=p_report_data,
    published_at=now(), published_by=auth.uid(), status='published', updated_at=now(),
    snapshot_hash=encode(extensions.digest(convert_to(p_report_data::text,'UTF8'),'sha256'),'hex')
  where id=p_report_id;
end;
$$;
revoke all on function public.publish_financial_report(uuid,date,date,jsonb) from public, anon;
grant execute on function public.publish_financial_report(uuid,date,date,jsonb) to authenticated;

create or replace function public.replace_financial_report(p_report_id uuid, p_report_data jsonb, p_reason text)
returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  old_row public.financial_reports%rowtype;
  child_row public.financial_reports%rowtype;
  new_id uuid := extensions.gen_random_uuid();
  author_label text;
  hash_value text;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501'; end if;
  if p_report_id is null or length(trim(coalesce(p_reason,''))) < 10 or p_report_data is null or jsonb_typeof(p_report_data)<>'object' then
    raise exception 'Rapport invalide ou motif inférieur à 10 caractères.' using errcode = '22023';
  end if;
  select * into old_row from public.financial_reports where id=p_report_id for update;
  if not found then raise exception 'Bilan introuvable.' using errcode = 'P0002'; end if;
  if old_row.status <> 'published' then raise exception 'Seul un bilan publié peut être remplacé.' using errcode = '55000'; end if;
  if exists(select 1 from public.financial_reports r where r.id<>old_row.id and r.status='published' and r.period_start=old_row.period_start and r.period_end=old_row.period_end) then
    raise exception 'Un autre bilan est déjà publié pour cette période.' using errcode = '23505';
  end if;
  select p.display_name into author_label from public.profiles p where p.user_id=auth.uid();
  hash_value := encode(extensions.digest(convert_to(p_report_data::text,'UTF8'),'sha256'),'hex');
  perform set_config('adeio.financial_report_action_context','replace:'||old_row.id::text,true);
  perform set_config('adeio.financial_report_action_reason',trim(p_reason),true);
  perform set_config('adeio.financial_report_action_name','replace',true);
  select * into child_row from public.financial_reports where previous_version_id=old_row.id for update;
  if found then
    if child_row.status <> 'draft' or child_row.period_start <> old_row.period_start or child_row.period_end <> old_row.period_end or child_row.version <> old_row.version+1 then
      raise exception 'Une version suivante existe déjà. Ouvrez la version la plus récente.' using errcode = '23505';
    end if;
    new_id := child_row.id;
    update public.financial_reports set title=old_row.title, period_start=old_row.period_start, period_end=old_row.period_end,
      summary=old_row.summary, report_data=p_report_data, published_at=now(), published_by=auth.uid(), status='published',
      author_name=coalesce(nullif(trim(author_label),''),'ADEIO'), updated_at=now(), snapshot_hash=hash_value
    where id=new_id;
  else
    insert into public.financial_reports(
      id,title,period_start,period_end,summary,storage_path,file_name,mime_type,published_at,created_by,
      report_data,version,previous_version_id,author_name,published_by,updated_at,status,snapshot_hash
    ) values (
      new_id,old_row.title,old_row.period_start,old_row.period_end,old_row.summary,null,null,null,now(),auth.uid(),
      p_report_data,old_row.version+1,old_row.id,coalesce(nullif(trim(author_label),''),'ADEIO'),auth.uid(),now(),'published',hash_value
    );
  end if;
  perform set_config('adeio.financial_report_action_context','replace:'||old_row.id::text,true);
  update public.financial_reports set status='replaced', replaced_at=now(), replaced_by=auth.uid(),
    replacement_reason=trim(p_reason), replaced_by_report_id=new_id, updated_at=now()
  where id=old_row.id;
  return new_id;
end;
$$;
revoke all on function public.replace_financial_report(uuid,jsonb,text) from public, anon;
grant execute on function public.replace_financial_report(uuid,jsonb,text) to authenticated;

create or replace function public.delete_financial_report(p_report_id uuid, p_reason text)
returns text
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare report_row public.financial_reports%rowtype;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501'; end if;
  if p_report_id is null or length(trim(coalesce(p_reason,''))) < 10 then raise exception 'Indiquez un motif d’au moins 10 caractères.' using errcode = '22023'; end if;
  select * into report_row from public.financial_reports where id=p_report_id for update;
  if not found then raise exception 'Bilan introuvable.' using errcode = 'P0002'; end if;
  if exists(select 1 from public.financial_reports c where c.previous_version_id=report_row.id) then
    raise exception 'Cette version possède une version suivante. Supprimez d’abord la version la plus récente.' using errcode = '23503';
  end if;
  perform set_config('adeio.financial_report_action_context','delete:'||p_report_id::text,true);
  perform set_config('adeio.financial_report_action_reason',trim(p_reason),true);
  perform set_config('adeio.financial_report_action_name','delete',true);
  delete from public.financial_reports where id=p_report_id;
  return report_row.storage_path;
end;
$$;
revoke all on function public.delete_financial_report(uuid,text) from public, anon;
grant execute on function public.delete_financial_report(uuid,text) to authenticated;

-- A1 payment RPCs are replaced below with the same behavior, except the period
-- guard now checks status='published' and emits the exact report title.


-- Updated A1 payment corrections: only currently published reports block edits.
create or replace function public.correct_contribution_payment(
  p_payment_id uuid,
  p_paid_on date,
  p_amount_inr bigint,
  p_payment_method public.payment_method,
  p_note text,
  p_reason text
)
returns table(payment_id uuid, payment_reference text)
language plpgsql
security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  published_report_title text;
  payment_row public.contribution_payments%rowtype;
  original_tx public.financial_transactions%rowtype;
  member_row public.members%rowtype;
  category_id uuid;
  reversal_category_id uuid;
  reversal_tx_id uuid;
  replacement_tx_id uuid;
  new_reference text := 'ADEIO-INR-' || upper(substr(extensions.gen_random_uuid()::text, 1, 12));
  due_row public.contribution_dues%rowtype;
  paid_on_due bigint;
  remaining_to_allocate bigint;
  allocation_amount bigint;
  allocated_total bigint := 0;
begin
  if auth.uid() is null or not public.is_finance_staff() then
    raise exception 'La correction d’un paiement est réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501';
  end if;
  if p_payment_id is null or p_paid_on is null or p_amount_inr is null or p_amount_inr <= 0
     or p_amount_inr > 1000000000000 or p_payment_method not in ('cash', 'online')
     or p_paid_on > (now() at time zone 'Asia/Kolkata')::date
     or length(trim(coalesce(p_reason, ''))) < 10
     or length(coalesce(p_note, '')) > 500 then
    raise exception 'Données de correction invalides. Le motif doit contenir au moins 10 caractères.' using errcode = '22023';
  end if;

  select * into payment_row from public.contribution_payments where id = p_payment_id for update;
  if not found then raise exception 'Paiement introuvable.' using errcode = 'P0002'; end if;
  if payment_row.currency_code <> 'INR' then
    raise exception 'Cette correction est disponible uniquement pour les paiements INR.' using errcode = '22023';
  end if;
  select * into member_row from public.members where id = payment_row.member_id for update;
  if not found then raise exception 'Membre du paiement introuvable.' using errcode = 'P0002'; end if;
  select * into original_tx from public.financial_transactions where id = payment_row.financial_transaction_id for update;
  if not found or not original_tx.is_published or original_tx.direction <> 'income'
     or original_tx.currency_code <> 'INR' or original_tx.amount_inr is distinct from payment_row.amount_inr then
    raise exception 'L’écriture comptable liée au paiement est absente ou incohérente ; aucune donnée n’a été modifiée.' using errcode = 'P0001';
  end if;

  -- Reports are manually entered snapshots with no payment-to-report key. To
  -- avoid changing a published snapshot, conservatively block when its period
  -- covers the actual receipt date and require a new report version first.
  select report.title into published_report_title
  from public.financial_reports report
  where report.status = 'published'
    and (payment_row.paid_on between report.period_start and report.period_end
      or p_paid_on between report.period_start and report.period_end)
  order by report.version desc, report.created_at desc limit 1;
  if found then
    raise exception 'Ce paiement appartient à la période du bilan %, publié. Retirez ou remplacez ce bilan, corrigez le paiement, puis republiez-le.', published_report_title using errcode = '55000';
  end if;

  select id into category_id from public.transaction_categories
  where name = 'Cotisations' and direction = 'income' and is_active limit 1;
  category_id := coalesce(category_id, original_tx.category_id);
  select id into reversal_category_id from public.transaction_categories
  where name = 'Autres dépenses' and direction = 'expense' and is_active limit 1;
  if reversal_category_id is null then
    select id into reversal_category_id from public.transaction_categories
    where direction = 'expense' and is_active order by name limit 1;
  end if;

  perform set_config('adeio.contribution_payment_correction_reason', trim(p_reason), true);
  perform set_config('adeio.contribution_payment_correction_context', 'update:' || payment_row.id::text, true);

  -- Reverse the original published receipt, then create its replacement linked
  -- to that reversal. The original ledger line is never rewritten or removed.
  insert into public.financial_transactions(
    occurred_on, direction, category_id, label, amount_fcfa, amount_inr, currency_code,
    payment_method, is_published, published_at, correction_of, created_by
  ) values (
    payment_row.paid_on, 'expense', reversal_category_id,
    'Rectification cotisation · ' || payment_row.reference || ' · ' || trim(p_reason),
    null, payment_row.amount_inr, 'INR', payment_row.payment_method, true, now(), original_tx.id, auth.uid()
  ) returning id into reversal_tx_id;

  insert into public.financial_transactions(
    occurred_on, direction, category_id, label, amount_fcfa, amount_inr, currency_code,
    payment_method, is_published, published_at, correction_of, created_by
  ) values (
    p_paid_on, 'income', category_id,
    'Cotisation corrigée · ' || member_row.member_number || ' · ' || new_reference,
    null, p_amount_inr, 'INR', p_payment_method, true, now(), reversal_tx_id, auth.uid()
  ) returning id into replacement_tx_id;

  delete from public.contribution_allocations where contribution_allocations.payment_id = payment_row.id;
  update public.contribution_payments set
    paid_on = p_paid_on,
    amount_fcfa = null,
    amount_inr = p_amount_inr,
    currency_code = 'INR',
    payment_method = p_payment_method,
    financial_transaction_id = replacement_tx_id,
    note = nullif(trim(p_note), ''),
    reference = new_reference,
    recorded_by_label = nullif(auth.jwt() ->> 'email', ''),
    created_by = auth.uid(),
    corrected_at = now(),
    corrected_by = auth.uid(),
    correction_reason = trim(p_reason)
  where id = payment_row.id;

  remaining_to_allocate := p_amount_inr;
  for due_row in
    select d.* from public.contribution_dues d
    where d.member_id = payment_row.member_id and d.currency_code = 'INR'
      and not d.is_not_concerned
    order by d.due_on, d.period_start, d.id
    for update
  loop
    exit when remaining_to_allocate = 0;
    select coalesce(sum(a.amount_inr), 0)::bigint into paid_on_due
    from public.contribution_allocations a where a.due_id = due_row.id;
    allocation_amount := least(remaining_to_allocate, greatest(0, due_row.amount_due_inr - paid_on_due));
    if allocation_amount > 0 then
      insert into public.contribution_allocations(payment_id, due_id, member_id, amount_fcfa, amount_inr)
      values (payment_row.id, due_row.id, payment_row.member_id, null, allocation_amount);
      remaining_to_allocate := remaining_to_allocate - allocation_amount;
      allocated_total := allocated_total + allocation_amount;
    end if;
  end loop;
  if remaining_to_allocate <> 0 or allocated_total <> p_amount_inr then
    raise exception 'Le nouveau montant dépasse le solde disponible des échéances échues ; correction annulée.' using errcode = '23514';
  end if;

  return query select payment_row.id, new_reference;
end;
$$;
revoke all on function public.correct_contribution_payment(uuid, date, bigint, public.payment_method, text, text) from public, anon;
grant execute on function public.correct_contribution_payment(uuid, date, bigint, public.payment_method, text, text) to authenticated;

create or replace function public.delete_contribution_payment(p_payment_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  published_report_title text;
  payment_row public.contribution_payments%rowtype;
  original_tx public.financial_transactions%rowtype;
  reversal_category_id uuid;
  reversal_label text;
begin
  if auth.uid() is null or not public.is_finance_staff() then
    raise exception 'La suppression d’un paiement est réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501';
  end if;
  if p_payment_id is null or length(trim(coalesce(p_reason, ''))) < 10 then
    raise exception 'Le motif de suppression doit contenir au moins 10 caractères.' using errcode = '22023';
  end if;
  select * into payment_row from public.contribution_payments where id = p_payment_id for update;
  if not found then raise exception 'Paiement introuvable.' using errcode = 'P0002'; end if;
  if payment_row.currency_code <> 'INR' then raise exception 'Cette suppression est disponible uniquement pour les paiements INR.' using errcode = '22023'; end if;
  select * into original_tx from public.financial_transactions where id = payment_row.financial_transaction_id for update;
  if not found or not original_tx.is_published or original_tx.direction <> 'income'
     or original_tx.currency_code <> 'INR' or original_tx.amount_inr is distinct from payment_row.amount_inr then
    raise exception 'L’écriture comptable liée au paiement est absente ou incohérente ; aucune donnée n’a été modifiée.' using errcode = 'P0001';
  end if;
  select report.title into published_report_title
  from public.financial_reports report
  where report.status = 'published'
    and payment_row.paid_on between report.period_start and report.period_end
  order by report.version desc, report.created_at desc limit 1;
  if found then
    raise exception 'Ce paiement appartient à la période du bilan %, publié. Retirez ou remplacez ce bilan, corrigez le paiement, puis republiez-le.', published_report_title using errcode = '55000';
  end if;

  select id into reversal_category_id from public.transaction_categories
  where name = 'Autres dépenses' and direction = 'expense' and is_active limit 1;
  if reversal_category_id is null then
    select id into reversal_category_id from public.transaction_categories
    where direction = 'expense' and is_active order by name limit 1;
  end if;

  perform set_config('adeio.contribution_payment_correction_reason', trim(p_reason), true);
  perform set_config('adeio.contribution_payment_correction_context', 'delete:' || payment_row.id::text, true);
  delete from public.contribution_allocations where contribution_allocations.payment_id = payment_row.id;
  delete from public.contribution_payments where id = payment_row.id;

  reversal_label := 'Annulation cotisation · ' || payment_row.reference || ' · ' || trim(p_reason);
  insert into public.financial_transactions(
    occurred_on, direction, category_id, label, amount_fcfa, amount_inr, currency_code,
    payment_method, is_published, published_at, correction_of, created_by
  ) values (
    payment_row.paid_on, 'expense', reversal_category_id, reversal_label,
    null, payment_row.amount_inr, 'INR', payment_row.payment_method, true, now(), original_tx.id, auth.uid()
  );
end;
$$;
revoke all on function public.delete_contribution_payment(uuid, text) from public, anon;
grant execute on function public.delete_contribution_payment(uuid, text) to authenticated;

