-- A1: secure contribution writes and support audited INR payment correction.
-- Additive migration: existing financial rows and older migrations are untouched.

alter table public.contribution_payments
  add column if not exists corrected_at timestamptz,
  add column if not exists corrected_by uuid references auth.users(id) on delete set null,
  add column if not exists correction_reason text;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.contribution_payments'::regclass
      and conname = 'contribution_payments_correction_metadata_check'
  ) then
    alter table public.contribution_payments
      add constraint contribution_payments_correction_metadata_check
      check (
        (corrected_at is null and correction_reason is null)
        or (corrected_at is not null and correction_reason is not null
          and length(trim(correction_reason)) >= 10)
      );
  end if;
end;
$$;

-- Remove table-level write policies. The existing SECURITY DEFINER business
-- functions remain the only supported write path for dues and allocations.
drop policy if exists contribution_dues_finance_manage on public.contribution_dues;
drop policy if exists contribution_allocations_finance_manage on public.contribution_allocations;
revoke insert, update, delete, truncate on public.contribution_dues, public.contribution_allocations
  from public, anon, authenticated, service_role;

-- RLS alone does not constrain service_role (BYPASSRLS). These triggers reject
-- direct authenticated/service_role DML while allowing the existing trusted
-- SECURITY DEFINER business RPCs, owned by postgres, to keep operating.
create or replace function public.guard_contribution_dues_business_writes()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare target_member_id uuid;
begin
  if tg_op = 'DELETE' then target_member_id := old.member_id; else target_member_id := new.member_id; end if;
  if current_user <> 'postgres' or not (
    (auth.uid() is not null and public.is_finance_staff())
    or coalesce(current_setting('adeio.contribution_due_generation_member_id', true), '') = target_member_id::text
  ) then
    raise exception 'Les échéances se modifient uniquement par les fonctions financières autorisées.' using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.guard_contribution_dues_business_writes() from public, anon, authenticated;

create or replace function public.guard_contribution_allocations_business_writes()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if current_user <> 'postgres' or auth.uid() is null or not public.is_finance_staff() then
    raise exception 'Les allocations se modifient uniquement par les fonctions financières autorisées.' using errcode = '42501';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.guard_contribution_allocations_business_writes() from public, anon, authenticated;

-- Member activation can generate term dues from an AFTER trigger. Keep that
-- existing path working with a transaction-local, member-scoped context.
create or replace function public.generate_active_member_term_dues()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  plan_row record;
  month_index integer;
  period_start date;
  period_end date;
  rate_inr bigint;
  membership_start date;
begin
  if new.status <> 'active' or new.profile_completed_at is null or new.exit_year is null then return new; end if;
  perform set_config('adeio.contribution_due_generation_member_id', new.id::text, true);
  for plan_row in
    select p.id, p.amount_inr, p.starts_on, p.ends_on, p.first_due_period_start,
      t.starts_on as term_starts_on, t.ends_on as term_ends_on
    from public.contribution_plans p join public.executive_terms t on t.id = p.executive_term_id
    where p.status = 'active' and p.currency_code = 'INR' and p.first_due_period_start is not null
      and (now() at time zone 'Asia/Kolkata')::date between t.starts_on and t.ends_on
      and new.joined_year <= extract(year from t.ends_on)::integer
      and new.exit_year >= extract(year from t.starts_on)::integer
  loop
    select max(mp.starts_on) into membership_start
    from public.membership_periods mp
    where mp.member_id = new.id and mp.starts_on <= plan_row.term_ends_on
      and (mp.ends_on is null or mp.ends_on >= plan_row.term_starts_on);
    if membership_start is null then continue; end if;
    for month_index in 0..11 loop
      period_start := (plan_row.term_starts_on + make_interval(months => month_index))::date;
      if period_start < plan_row.first_due_period_start or period_start < membership_start then continue; end if;
      period_end := least(plan_row.term_ends_on, (period_start + interval '1 month - 1 day')::date);
      select tariff.amount_inr into rate_inr from public.contribution_plan_tariffs tariff
        where tariff.plan_id = plan_row.id and tariff.effective_from <= period_start
        order by tariff.effective_from desc limit 1;
      rate_inr := coalesce(rate_inr, plan_row.amount_inr);
      insert into public.contribution_dues(member_id, plan_id, period_start, period_end, due_on,
        amount_due_fcfa, amount_due_inr, currency_code, created_by)
      values (new.id, plan_row.id, period_start, period_end, period_end, null, rate_inr, 'INR', auth.uid())
      on conflict (member_id, plan_id, period_start) do nothing;
    end loop;
  end loop;
  perform set_config('adeio.contribution_due_generation_member_id', '', true);
  return new;
end;
$$;
revoke all on function public.generate_active_member_term_dues() from public, anon, authenticated;

drop trigger if exists contribution_dues_business_write_guard on public.contribution_dues;
create trigger contribution_dues_business_write_guard
before insert or update or delete on public.contribution_dues
for each row execute function public.guard_contribution_dues_business_writes();

drop trigger if exists contribution_allocations_business_write_guard on public.contribution_allocations;
create trigger contribution_allocations_business_write_guard
before insert or update or delete on public.contribution_allocations
for each row execute function public.guard_contribution_allocations_business_writes();

-- Keep write_audit_log as the single source of row-level audit entries. A
-- correction's reason and actor role are embedded in the before/after JSON for
-- each row changed by the same database transaction; no duplicate summary row.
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
  correction_reason text := nullif(current_setting('adeio.contribution_payment_correction_reason', true), '');
  actor_role text;
begin
  if tg_op = 'INSERT' then
    after_row := to_jsonb(new);
    row_data := after_row;
  elsif tg_op = 'UPDATE' then
    before_row := to_jsonb(old);
    after_row := to_jsonb(new);
    row_data := after_row;
  else
    before_row := to_jsonb(old);
    row_data := before_row;
  end if;

  if correction_reason is not null then
    actor_role := case
      when public.current_user_has_role('super_admin'::public.app_role) then 'super_admin'
      when public.current_user_has_role('treasurer'::public.app_role) then 'treasurer'
      when public.current_user_has_role('auditor'::public.app_role) then 'auditor'
      else 'unknown'
    end;
    if before_row is not null then
      before_row := before_row || jsonb_build_object('__correction_reason', correction_reason, '__correction_actor_role', actor_role);
    end if;
    if after_row is not null then
      after_row := after_row || jsonb_build_object('__correction_reason', correction_reason, '__correction_actor_role', actor_role);
    end if;
    if tg_op = 'DELETE' then row_data := before_row; else row_data := after_row; end if;
  end if;

  row_id := coalesce(row_data ->> 'id', row_data ->> 'key', row_data ->> 'member_id', row_data ->> 'transaction_id', row_data ->> 'user_id', 'unknown');
  if row_data ? 'payment_id' and row_data ? 'due_id' then
    row_id := (row_data ->> 'payment_id') || ':' || (row_data ->> 'due_id');
  end if;
  if row_data ? 'role' then row_id := row_id || ':' || (row_data ->> 'role'); end if;
  insert into public.audit_log(actor_id, action, target_table, target_id, before_value, after_value)
  values (auth.uid(), tg_op, tg_table_name, row_id, before_row, after_row);
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.write_audit_log() from public, anon, authenticated;

-- The payment trigger remains active for all direct calls, including service_role.
-- Only these two SECURITY DEFINER actions, for the exact payment id, may pass it.
create or replace function public.prevent_contribution_payment_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  correction_context text := current_setting('adeio.contribution_payment_correction_context', true);
begin
  if current_user = 'postgres'
     and auth.uid() is not null
     and public.is_finance_staff()
     and correction_context = lower(tg_op) || ':' || old.id::text then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;

  -- Preserve the existing, narrowly scoped Super Admin member-deletion path.
  if tg_op = 'DELETE'
     and auth.uid() is not null
     and public.is_super_admin()
     and current_setting('adeio.member_permanent_deletion_member_id', true) = old.member_id::text then
    return old;
  end if;

  raise exception 'Un paiement de cotisation est immuable hors des fonctions autorisées de correction, suppression ou suppression complète du membre.'
    using errcode = '55000';
end;
$$;
revoke all on function public.prevent_contribution_payment_rewrite() from public, anon, authenticated;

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
  if exists (
    select 1 from public.financial_reports report
    where report.published_at is not null
      and (
        payment_row.paid_on between report.period_start and report.period_end
        or p_paid_on between report.period_start and report.period_end
      )
  ) then
    raise exception 'Un bilan publié couvre la date actuelle ou la nouvelle date de ce paiement. Créez et publiez une nouvelle version du bilan avant de corriger le paiement.' using errcode = '55000';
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
  if exists (
    select 1 from public.financial_reports report
    where report.published_at is not null
      and payment_row.paid_on between report.period_start and report.period_end
  ) then
    raise exception 'Un bilan publié couvre la date de ce paiement. Créez et publiez une nouvelle version du bilan avant de supprimer le paiement.' using errcode = '55000';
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

-- Restore the prior non-member-role guard in the existing preparation RPC. Its
-- body is unchanged otherwise; this check runs before the member/Auth link is
-- unlinked by the deletion workflow.
create or replace function public.prepare_member_permanent_deletion(
  p_member_id uuid,
  p_expected_member_number text
)
returns table(auth_user_id uuid, member_photo_path text, restore_member_link boolean)
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  member_row public.members%rowtype;
  onboarding_user_id uuid;
  historical_user_ids uuid[];
  target_user_id uuid;
begin
  if auth.uid() is null or not public.is_super_admin() then
    raise exception 'SUPER_ADMIN_REQUIRED' using errcode = '42501';
  end if;

  select * into member_row from public.members where id = p_member_id for update;
  if not found then raise exception 'MEMBER_NOT_FOUND' using errcode = 'P0002'; end if;
  if p_expected_member_number is null or p_expected_member_number <> member_row.member_number then
    raise exception 'MEMBER_CONFIRMATION_MISMATCH' using errcode = '22023';
  end if;
  if member_row.photo_path is not null and left(member_row.photo_path, length(p_member_id::text) + 1) <> (p_member_id::text || '/') then
    raise exception 'MEMBER_PHOTO_PATH_CONFLICT' using errcode = '23514';
  end if;

  select o.user_id into onboarding_user_id from public.member_onboarding o where o.member_id = p_member_id;
  select coalesce(array_agg(distinct case when v.user_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then v.user_id::uuid end), array[]::uuid[])
    into historical_user_ids
  from public.audit_log a
  cross join lateral (values (a.before_value ->> 'user_id'), (a.after_value ->> 'user_id')) as v(user_id)
  where a.target_table = 'members' and a.target_id = p_member_id::text
    and v.user_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';

  if cardinality(historical_user_ids) > 1 then raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514'; end if;
  if member_row.user_id is not null and onboarding_user_id is not null and member_row.user_id <> onboarding_user_id then
    raise exception 'MEMBER_AUTH_LINK_CONFLICT' using errcode = '23514';
  end if;
  if member_row.user_id is not null and cardinality(historical_user_ids) = 1 and member_row.user_id <> historical_user_ids[1] then
    raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514';
  end if;
  if onboarding_user_id is not null and cardinality(historical_user_ids) = 1 and onboarding_user_id <> historical_user_ids[1] then
    raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514';
  end if;

  target_user_id := coalesce(member_row.user_id, onboarding_user_id, historical_user_ids[1]);
  if target_user_id is not null and exists (
    select 1 from public.members other_member where other_member.user_id = target_user_id and other_member.id <> p_member_id
  ) then raise exception 'MEMBER_AUTH_LINK_CONFLICT' using errcode = '23514'; end if;
  if target_user_id = auth.uid() then raise exception 'CANNOT_DELETE_CURRENT_SUPER_ADMIN' using errcode = '42501'; end if;

  if target_user_id is not null and exists (
    select 1 from public.user_roles r
    where r.user_id = target_user_id and r.role in (
      'admin'::public.app_role, 'super_admin'::public.app_role,
      'treasurer'::public.app_role, 'auditor'::public.app_role
    )
  ) then
    raise exception 'Le compte lié porte un rôle administratif ou financier et ne peut pas être supprimé depuis cette fiche membre.' using errcode = '23514';
  end if;

  perform set_config('adeio.anonymize_member_id', p_member_id::text, true);
  if member_row.user_id is not null then update public.members set user_id = null where id = p_member_id; end if;
  return query select target_user_id, member_row.photo_path, member_row.user_id is not null;
end;
$$;
revoke all on function public.prepare_member_permanent_deletion(uuid, text) from public, anon;
grant execute on function public.prepare_member_permanent_deletion(uuid, text) to authenticated;

-- Guard migration assumptions so it fails atomically if the required policies
-- or triggers are not present in the target schema.
do $$
begin
  if not exists (select 1 from pg_trigger where tgname = 'protect_contribution_payments' and not tgisinternal) then
    raise exception 'A1 prerequisite missing: protect_contribution_payments trigger';
  end if;
  if exists (select 1 from pg_policy where polname in ('contribution_dues_finance_manage', 'contribution_allocations_finance_manage')) then
    raise exception 'A1 write policies remain on contribution dues or allocations';
  end if;
  if not exists (select 1 from pg_policy where polname = 'contribution_dues_owner_finance_read')
     or not exists (select 1 from pg_policy where polname = 'contribution_allocations_owner_finance_read') then
    raise exception 'A1 read policies on dues or allocations were not preserved';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'contribution_dues_business_write_guard' and not tgisinternal)
     or not exists (select 1 from pg_trigger where tgname = 'contribution_allocations_business_write_guard' and not tgisinternal) then
    raise exception 'A1 direct-write guards were not installed';
  end if;
  if not exists (select 1 from pg_trigger where tgname = 'members_generate_active_term_dues' and not tgisinternal and tgenabled <> 'D') then
    raise exception 'A1 automatic contribution generation trigger was not preserved';
  end if;
end;
$$;
