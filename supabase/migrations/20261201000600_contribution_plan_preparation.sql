-- Safe setup and generation controls for contribution plans before dues exist.
-- This migration is additive; it does not alter existing dues or payments.

alter table public.contribution_plans
  add column if not exists first_due_period_start date;

alter table public.contribution_plans
  drop constraint if exists contribution_plans_first_due_period_check;
alter table public.contribution_plans
  add constraint contribution_plans_first_due_period_check
  check (first_due_period_start is null or
    (first_due_period_start >= starts_on and first_due_period_start <= ends_on));

create or replace function public.guard_contribution_plan_term()
returns trigger
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  term_row public.executive_terms%rowtype;
  rate_change text;
  lifecycle_change text;
  setup_change text;
  existing_activity boolean;
begin
  if tg_op = 'INSERT' then
    if not public.is_contribution_plan_manager() then
      raise exception 'La création d’un plan est réservée au Trésorier ou au Super Admin.' using errcode = '42501';
    end if;
    if new.executive_term_id is null then
      raise exception 'Un mandat du Bureau exécutif est obligatoire.' using errcode = '23502';
    end if;
    select * into term_row from public.executive_terms where id = new.executive_term_id;
    if not found or term_row.ends_on is null
      or term_row.ends_on <> (term_row.starts_on + interval '1 year' - interval '1 day')::date then
      raise exception 'Le mandat doit posséder des dates cohérentes sur douze mois.' using errcode = '23514';
    end if;
    if new.currency_code is distinct from 'INR' or new.amount_inr is null or new.amount_inr <= 0
      or new.periodicity <> 'monthly' then
      raise exception 'Un plan ADEIO utilise un montant mensuel positif en INR.' using errcode = '23514';
    end if;
    new.name := 'Cotisation – ' || term_row.title;
    new.starts_on := term_row.starts_on;
    new.ends_on := term_row.ends_on;
    new.status := 'draft';
    new.is_active := false;
    return new;
  end if;

  setup_change := current_setting('adeio.plan_setup_change', true);
  select exists (select 1 from public.contribution_dues d where d.plan_id = old.id)
      or exists (
        select 1 from public.contribution_allocations a
        join public.contribution_dues d on d.id = a.due_id
        where d.plan_id = old.id
      )
      or exists (
        select 1 from public.contribution_payments cp
        join public.contribution_allocations a on a.payment_id = cp.id
        join public.contribution_dues d on d.id = a.due_id
        where d.plan_id = old.id
      )
    into existing_activity;

  if setup_change = 'start_date'
    and public.is_contribution_plan_manager()
    and old.executive_term_id is null
    and not existing_activity
    and new.name is not distinct from old.name
    and new.amount_fcfa is not distinct from old.amount_fcfa
    and new.amount_inr is not distinct from old.amount_inr
    and new.periodicity is not distinct from old.periodicity
    and new.custom_period_days is not distinct from old.custom_period_days
    and new.ends_on is not distinct from old.ends_on
    and new.currency_code is not distinct from old.currency_code
    and new.is_active is not distinct from old.is_active
    and new.status is not distinct from old.status
    and new.executive_term_id is not distinct from old.executive_term_id
    and (new.first_due_period_start is not distinct from old.first_due_period_start
      or (new.first_due_period_start is null and not exists(select 1 from public.contribution_dues d where d.plan_id = old.id)))
    and new.starts_on is distinct from old.starts_on then
    return new;
  end if;

  if setup_change = 'link_term'
    and public.is_contribution_plan_manager()
    and old.executive_term_id is null
    and new.executive_term_id is not null
    and not existing_activity
    and new.name is not distinct from old.name
    and new.amount_fcfa is not distinct from old.amount_fcfa
    and new.amount_inr is not distinct from old.amount_inr
    and new.periodicity is not distinct from old.periodicity
    and new.custom_period_days is not distinct from old.custom_period_days
    and new.starts_on is not distinct from old.starts_on
    and new.ends_on is not distinct from old.ends_on
    and new.currency_code is not distinct from old.currency_code
    and new.is_active is not distinct from old.is_active
    and new.status is not distinct from old.status
    and new.first_due_period_start is not distinct from old.first_due_period_start then
    select * into term_row from public.executive_terms where id = new.executive_term_id;
    if found and term_row.ends_on is not null
      and term_row.starts_on = old.starts_on and term_row.ends_on = old.ends_on
      and term_row.ends_on = (term_row.starts_on + interval '1 year' - interval '1 day')::date
      and not exists (select 1 from public.contribution_plans p where p.executive_term_id = term_row.id and p.id <> old.id) then
      return new;
    end if;
    raise exception 'Le plan ne peut être rattaché qu’à un mandat de mêmes dates, sans échéances ni autre plan associé.' using errcode = '23514';
  end if;

  if setup_change = 'first_due_period'
    and public.is_contribution_plan_manager()
    and old.first_due_period_start is null
    and new.first_due_period_start is not null
    and new.name is not distinct from old.name
    and new.amount_fcfa is not distinct from old.amount_fcfa
    and new.amount_inr is not distinct from old.amount_inr
    and new.periodicity is not distinct from old.periodicity
    and new.custom_period_days is not distinct from old.custom_period_days
    and new.starts_on is not distinct from old.starts_on
    and new.ends_on is not distinct from old.ends_on
    and new.currency_code is not distinct from old.currency_code
    and new.is_active is not distinct from old.is_active
    and new.status is not distinct from old.status
    and new.executive_term_id is not distinct from old.executive_term_id then
    if new.first_due_period_start between old.starts_on and old.ends_on
      and exists (select 1 from generate_series(0, 11) g(month_index)
        where (old.starts_on + make_interval(months => g.month_index))::date = new.first_due_period_start) then
      return new;
    end if;
    raise exception 'Le premier mois à suivre doit être un début de mois du mandat.' using errcode = '23514';
  end if;

  if new.executive_term_id is distinct from old.executive_term_id
    or new.name is distinct from old.name
    or new.starts_on is distinct from old.starts_on
    or new.ends_on is distinct from old.ends_on
    or new.periodicity is distinct from old.periodicity
    or new.custom_period_days is distinct from old.custom_period_days
    or new.currency_code is distinct from old.currency_code
    or new.first_due_period_start is distinct from old.first_due_period_start then
    raise exception 'Le mandat, le nom, les dates et la périodicité d’un plan lié sont immuables.' using errcode = '23514';
  end if;
  if new.amount_fcfa is distinct from old.amount_fcfa then
    raise exception 'Un plan ADEIO lié à un mandat ne peut contenir de montant en FCFA.' using errcode = '23514';
  end if;

  rate_change := current_setting('adeio.approved_plan_tariff_change', true);
  lifecycle_change := current_setting('adeio.plan_lifecycle_change', true);
  if new.amount_inr is distinct from old.amount_inr then
    if rate_change is distinct from 'on' or not public.is_super_admin() then
      raise exception 'Le tarif d’un plan actif ne peut changer que par une demande approuvée par le Super Admin.' using errcode = '42501';
    end if;
    new.amount_fcfa := null;
  end if;
  if new.status is distinct from old.status then
    if lifecycle_change is distinct from 'on'
      or (not public.is_contribution_plan_manager() and coalesce(auth.jwt() ->> 'role', '') <> 'service_role') then
      raise exception 'Le statut du plan doit être modifié par l’action autorisée.' using errcode = '42501';
    end if;
  end if;
  new.is_active := new.status = 'active';
  return new;
end;
$$;

create or replace function public.get_contribution_plan_controls(p_plan_id uuid)
returns table(has_dues boolean, has_payments boolean, has_allocations boolean, can_edit_start boolean, can_delete boolean)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if not public.is_contribution_plan_manager() then
    raise exception 'Action réservée au Trésorier ou au Super Admin.' using errcode = '42501';
  end if;
  return query
  select
    exists(select 1 from public.contribution_dues d where d.plan_id = p.id),
    exists(select 1 from public.contribution_payments cp
      join public.contribution_allocations a on a.payment_id = cp.id
      join public.contribution_dues d on d.id = a.due_id where d.plan_id = p.id),
    exists(select 1 from public.contribution_allocations a
      join public.contribution_dues d on d.id = a.due_id where d.plan_id = p.id),
    p.executive_term_id is null
      and not exists(select 1 from public.contribution_dues d where d.plan_id = p.id)
      and not exists(select 1 from public.contribution_allocations a
        join public.contribution_dues d on d.id = a.due_id where d.plan_id = p.id)
      and not exists(select 1 from public.contribution_payments cp
        join public.contribution_allocations a on a.payment_id = cp.id
        join public.contribution_dues d on d.id = a.due_id where d.plan_id = p.id)
      and not exists(select 1 from public.contribution_plan_tariff_changes c where c.plan_id = p.id)
      and (select count(*) from public.contribution_plan_tariffs t where t.plan_id = p.id) <= 1
      and not exists(select 1 from public.contribution_plan_tariffs t where t.plan_id = p.id and t.effective_from <> p.starts_on),
    not exists(select 1 from public.contribution_dues d where d.plan_id = p.id)
      and not exists(select 1 from public.contribution_allocations a
        join public.contribution_dues d on d.id = a.due_id where d.plan_id = p.id)
      and not exists(select 1 from public.contribution_payments cp
        join public.contribution_allocations a on a.payment_id = cp.id
        join public.contribution_dues d on d.id = a.due_id where d.plan_id = p.id)
      and not exists(select 1 from public.contribution_plan_tariff_changes c where c.plan_id = p.id)
      and (select count(*) from public.contribution_plan_tariffs t where t.plan_id = p.id) <= 1
      and not exists(select 1 from public.contribution_plan_tariffs t where t.plan_id = p.id and t.effective_from <> p.starts_on)
  from public.contribution_plans p where p.id = p_plan_id;
  if not found then raise exception 'Plan de cotisation introuvable.' using errcode = 'P0002'; end if;
end;
$$;
revoke all on function public.get_contribution_plan_controls(uuid) from public, anon;
grant execute on function public.get_contribution_plan_controls(uuid) to authenticated;

create or replace function public.update_unstarted_contribution_plan_start(p_plan_id uuid, p_starts_on date)
returns boolean
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare plan_row public.contribution_plans%rowtype;
begin
  if not public.is_contribution_plan_manager() then
    raise exception 'Action réservée au Trésorier ou au Super Admin.' using errcode = '42501';
  end if;
  if p_starts_on is null then raise exception 'La date de début est obligatoire.' using errcode = '22023'; end if;
  select * into plan_row from public.contribution_plans where id = p_plan_id for update;
  if not found then raise exception 'Plan de cotisation introuvable.' using errcode = 'P0002'; end if;
  if p_starts_on = plan_row.starts_on then return true; end if;
  if plan_row.executive_term_id is not null or p_starts_on > plan_row.ends_on
    or exists(select 1 from public.contribution_dues d where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_allocations a join public.contribution_dues d on d.id = a.due_id where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_payments cp join public.contribution_allocations a on a.payment_id = cp.id
      join public.contribution_dues d on d.id = a.due_id where d.plan_id = p_plan_id) then
    raise exception 'La date de début ne peut être modifiée que pour un plan sans mandat, échéance, paiement ni allocation, et antérieure à sa fin.' using errcode = '23514';
  end if;
  if exists(select 1 from public.contribution_plan_tariff_changes c where c.plan_id = p_plan_id)
    or (select count(*) from public.contribution_plan_tariffs t where t.plan_id = p_plan_id) > 1
    or exists(select 1 from public.contribution_plan_tariffs t where t.plan_id = p_plan_id and t.effective_from <> plan_row.starts_on) then
    raise exception 'La date ne peut pas être modifiée car le plan possède déjà un historique tarifaire.' using errcode = '23514';
  end if;
  insert into public.audit_log(actor_id, action, target_table, target_id, before_value, after_value)
  values(auth.uid(), 'UPDATE', 'contribution_plans', p_plan_id::text,
    jsonb_build_object('starts_on', plan_row.starts_on), jsonb_build_object('starts_on', p_starts_on));
  update public.contribution_plan_tariffs
  set effective_from = p_starts_on
  where plan_id = p_plan_id and effective_from = plan_row.starts_on;
  perform set_config('adeio.plan_setup_change', 'start_date', true);
  update public.contribution_plans set starts_on = p_starts_on, first_due_period_start = null where id = p_plan_id;
  return true;
end;
$$;
revoke all on function public.update_unstarted_contribution_plan_start(uuid, date) from public, anon;
grant execute on function public.update_unstarted_contribution_plan_start(uuid, date) to authenticated;

create or replace function public.attach_unstarted_contribution_plan_to_term(p_plan_id uuid, p_term_id uuid)
returns boolean
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare plan_row public.contribution_plans%rowtype; term_row public.executive_terms%rowtype;
begin
  if not public.is_contribution_plan_manager() then
    raise exception 'Action réservée au Trésorier ou au Super Admin.' using errcode = '42501';
  end if;
  select * into plan_row from public.contribution_plans where id = p_plan_id for update;
  if not found then raise exception 'Plan de cotisation introuvable.' using errcode = 'P0002'; end if;
  select * into term_row from public.executive_terms where id = p_term_id for update;
  if not found or term_row.ends_on is null
    or term_row.ends_on <> (term_row.starts_on + interval '1 year' - interval '1 day')::date then
    raise exception 'Le mandat sélectionné est introuvable ou ne couvre pas douze mois.' using errcode = '23514';
  end if;
  if plan_row.executive_term_id is not null or plan_row.starts_on <> term_row.starts_on or plan_row.ends_on <> term_row.ends_on
    or exists(select 1 from public.contribution_dues d where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_allocations a join public.contribution_dues d on d.id = a.due_id where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_payments cp join public.contribution_allocations a on a.payment_id = cp.id
      join public.contribution_dues d on d.id = a.due_id where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_plans other where other.executive_term_id = p_term_id and other.id <> p_plan_id) then
    raise exception 'Rattachement impossible : dates différentes, plan déjà lié, activité financière existante ou mandat déjà doté d’un plan.' using errcode = '23514';
  end if;
  perform set_config('adeio.plan_setup_change', 'link_term', true);
  update public.contribution_plans set executive_term_id = p_term_id where id = p_plan_id;
  return true;
end;
$$;
revoke all on function public.attach_unstarted_contribution_plan_to_term(uuid, uuid) from public, anon;
grant execute on function public.attach_unstarted_contribution_plan_to_term(uuid, uuid) to authenticated;

create or replace function public.delete_unstarted_contribution_plan(p_plan_id uuid)
returns boolean
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  deleted_count integer;
  plan_snapshot jsonb;
begin
  if not public.is_contribution_plan_manager() then
    raise exception 'Action réservée au Trésorier ou au Super Admin.' using errcode = '42501';
  end if;
  perform 1 from public.contribution_plans where id = p_plan_id for update;
  if not found then raise exception 'Plan de cotisation introuvable.' using errcode = 'P0002'; end if;
  if exists(select 1 from public.contribution_dues d where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_allocations a join public.contribution_dues d on d.id = a.due_id where d.plan_id = p_plan_id)
    or exists(select 1 from public.contribution_payments cp join public.contribution_allocations a on a.payment_id = cp.id
      join public.contribution_dues d on d.id = a.due_id where d.plan_id = p_plan_id) then
    raise exception 'Le plan ne peut être supprimé : des échéances, paiements ou allocations y sont rattachés.' using errcode = '23514';
  end if;
  if exists(select 1 from public.contribution_plan_tariff_changes c where c.plan_id = p_plan_id) then
    raise exception 'Le plan ne peut être supprimé car il possède un historique de demandes tarifaires.' using errcode = '23514';
  end if;
  if (select count(*) from public.contribution_plan_tariffs t where t.plan_id = p_plan_id) > 1
    or exists(select 1 from public.contribution_plan_tariffs t where t.plan_id = p_plan_id
      and t.effective_from <> (select p.starts_on from public.contribution_plans p where p.id = p_plan_id)) then
    raise exception 'Le plan ne peut pas être supprimé car il possède un historique tarifaire distinct de son tarif initial.' using errcode = '23514';
  end if;
  select to_jsonb(p) into plan_snapshot from public.contribution_plans p where p.id = p_plan_id;
  insert into public.audit_log(actor_id, action, target_table, target_id, before_value)
  values(auth.uid(), 'DELETE', 'contribution_plans', p_plan_id::text, plan_snapshot);
  insert into public.audit_log(actor_id, action, target_table, target_id, before_value)
  select auth.uid(), 'DELETE', 'contribution_plan_tariffs', t.id::text, to_jsonb(t)
  from public.contribution_plan_tariffs t where t.plan_id = p_plan_id;
  delete from public.contribution_plan_tariffs where plan_id = p_plan_id;
  delete from public.contribution_plans where id = p_plan_id;
  get diagnostics deleted_count = row_count;
  return deleted_count = 1;
end;
$$;
revoke all on function public.delete_unstarted_contribution_plan(uuid) from public, anon;
grant execute on function public.delete_unstarted_contribution_plan(uuid) to authenticated;

drop function if exists public.preview_contribution_dues_for_plan(uuid);
create function public.preview_contribution_dues_for_plan(p_plan_id uuid, p_first_period_start date default null)
returns table(
  plan_name text,
  first_period_start date,
  members_to_charge integer,
  dues_to_create integer,
  total_due_inr bigint,
  members_with_pre_membership_periods integer,
  members_missing_membership_start integer,
  before_service_date boolean
)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare plan_row public.contribution_plans%rowtype; term_row public.executive_terms%rowtype; selected_start date; existing_first_due date;
  service_date date := (now() at time zone 'Asia/Kolkata')::date;
begin
  if not public.is_contribution_plan_manager() then
    raise exception 'Action réservée au Trésorier ou au Super Admin.' using errcode = '42501';
  end if;
  select * into plan_row from public.contribution_plans p where p.id = p_plan_id and p.status = 'active' and p.currency_code = 'INR';
  if not found then raise exception 'Le plan INR est introuvable ou inactif.' using errcode = 'P0002'; end if;
  select * into term_row from public.executive_terms t where t.id = plan_row.executive_term_id;
  if not found or term_row.starts_on <> plan_row.starts_on or term_row.ends_on <> plan_row.ends_on
    or term_row.ends_on is null or service_date not between term_row.starts_on and term_row.ends_on then
    raise exception 'Rattachez explicitement le plan à un mandat en cours dont les dates correspondent avant de générer des échéances.' using errcode = '23514';
  end if;
  selected_start := coalesce(p_first_period_start, plan_row.first_due_period_start, term_row.starts_on);
  if plan_row.first_due_period_start is not null and selected_start <> plan_row.first_due_period_start then
    raise exception 'Le premier mois a déjà été fixé par une génération antérieure.' using errcode = '23514';
  end if;
  select min(d.period_start) into existing_first_due from public.contribution_dues d where d.plan_id = p_plan_id;
  if plan_row.first_due_period_start is null and existing_first_due is not null and selected_start <> existing_first_due then
    raise exception 'Ce plan possède déjà des échéances ; le premier mois ne peut pas être décalé.' using errcode = '23514';
  end if;
  if not exists(select 1 from generate_series(0, 11) g(month_index)
    where (term_row.starts_on + make_interval(months => g.month_index))::date = selected_start) then
    raise exception 'Choisissez le premier jour d’un mois compris dans le mandat.' using errcode = '22023';
  end if;
  return query
  with eligible as (
    select m.id,
      (select max(mp.starts_on) from public.membership_periods mp
       where mp.member_id = m.id and mp.starts_on <= term_row.ends_on
         and (mp.ends_on is null or mp.ends_on >= term_row.starts_on)) as membership_start
    from public.members m
    where m.status = 'active' and m.profile_completed_at is not null
      and m.joined_year <= extract(year from term_row.ends_on)::integer
      and m.exit_year >= extract(year from term_row.starts_on)::integer
  ), periods as (
    select e.id as member_id, e.membership_start,
      (term_row.starts_on + make_interval(months => g.month_index))::date as period_start,
      least(term_row.ends_on, (term_row.starts_on + make_interval(months => g.month_index + 1) - interval '1 day')::date) as period_end
    from eligible e cross join generate_series(0, 11) g(month_index)
    where (term_row.starts_on + make_interval(months => g.month_index))::date >= selected_start
      and e.membership_start is not null
      and (term_row.starts_on + make_interval(months => g.month_index))::date >= e.membership_start
  ), rates as (
    select p.member_id, p.period_start,
      coalesce((select tariff.amount_inr from public.contribution_plan_tariffs tariff
        where tariff.plan_id = plan_row.id and tariff.effective_from <= p.period_start
        order by tariff.effective_from desc limit 1), plan_row.amount_inr) as amount_inr
    from periods p
  ), absent as (
    select r.* from rates r where not exists (
      select 1 from public.contribution_dues d
      where d.member_id = r.member_id and d.plan_id = plan_row.id and d.period_start = r.period_start
    )
  )
  select plan_row.name, selected_start,
    (select count(distinct a.member_id)::integer from absent a),
    (select count(*)::integer from absent),
    coalesce((select sum(a.amount_inr)::bigint from absent a), 0),
    (select count(*)::integer from eligible e where e.membership_start is not null and selected_start < e.membership_start),
    (select count(*)::integer from eligible e where e.membership_start is null),
    selected_start < service_date;
end;
$$;
revoke all on function public.preview_contribution_dues_for_plan(uuid, date) from public, anon;
grant execute on function public.preview_contribution_dues_for_plan(uuid, date) to authenticated;

drop function if exists public.generate_contribution_dues_inr(uuid, integer);
create function public.generate_contribution_dues_inr(
  p_plan_id uuid, p_year integer, p_first_period_start date, p_confirm_warnings boolean default false
)
returns integer
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  plan_row public.contribution_plans%rowtype;
  term_row public.executive_terms%rowtype;
  member_row record;
  month_index integer;
  period_start date;
  period_end date;
  rate_inr bigint;
  due_count integer := 0;
  preview_row record;
  existing_first_due date;
  local_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  if not public.is_contribution_plan_manager() then raise exception 'Accès réservé au Trésorier et au Super Admin.' using errcode = '42501'; end if;
  select * into plan_row from public.contribution_plans
  where id = p_plan_id and status = 'active' and currency_code = 'INR' for update;
  if not found then raise exception 'Le plan INR est introuvable ou inactif.' using errcode = 'P0002'; end if;
  select * into term_row from public.executive_terms where id = plan_row.executive_term_id;
  if not found or p_year <> extract(year from term_row.starts_on)::integer
    or term_row.starts_on <> plan_row.starts_on or term_row.ends_on <> plan_row.ends_on
    or local_today not between term_row.starts_on and term_row.ends_on then
    raise exception 'Le mandat doit être en cours, cohérent avec le plan et l’année sélectionnée.' using errcode = '23514';
  end if;
  select min(d.period_start) into existing_first_due from public.contribution_dues d where d.plan_id = p_plan_id;
  if plan_row.first_due_period_start is null and existing_first_due is not null
    and p_first_period_start <> existing_first_due then
    raise exception 'Ce plan possède déjà des échéances ; le premier mois ne peut pas être décalé.' using errcode = '23514';
  end if;
  select * into preview_row from public.preview_contribution_dues_for_plan(p_plan_id, p_first_period_start);
  if preview_row.before_service_date or preview_row.members_with_pre_membership_periods > 0
    or preview_row.members_missing_membership_start > 0 then
    if not coalesce(p_confirm_warnings, false) then
      raise exception 'Confirmez les avertissements de période avant la génération.' using errcode = '23514';
    end if;
  end if;
  if preview_row.first_period_start is null then raise exception 'La première période n’a pas été déterminée.' using errcode = '22023'; end if;
  if plan_row.first_due_period_start is null then
    perform set_config('adeio.plan_setup_change', 'first_due_period', true);
    update public.contribution_plans set first_due_period_start = preview_row.first_period_start where id = p_plan_id;
  end if;

  for member_row in
    select m.id,
      (select max(mp.starts_on) from public.membership_periods mp
       where mp.member_id = m.id and mp.starts_on <= term_row.ends_on
         and (mp.ends_on is null or mp.ends_on >= term_row.starts_on)) as membership_start
    from public.members m
    where m.status = 'active' and m.profile_completed_at is not null
      and m.joined_year <= extract(year from term_row.ends_on)::integer
      and m.exit_year >= extract(year from term_row.starts_on)::integer
    order by m.id
  loop
    if member_row.membership_start is null then continue; end if;
    for month_index in 0..11 loop
      period_start := (term_row.starts_on + make_interval(months => month_index))::date;
      if period_start < preview_row.first_period_start or period_start < member_row.membership_start then continue; end if;
      period_end := least(term_row.ends_on, (period_start + interval '1 month - 1 day')::date);
      select tariff.amount_inr into rate_inr from public.contribution_plan_tariffs tariff
        where tariff.plan_id = plan_row.id and tariff.effective_from <= period_start
        order by tariff.effective_from desc limit 1;
      rate_inr := coalesce(rate_inr, plan_row.amount_inr);
      insert into public.contribution_dues(member_id, plan_id, period_start, period_end, due_on,
        amount_due_fcfa, amount_due_inr, currency_code, created_by)
      values (member_row.id, plan_row.id, period_start, period_end, period_end, null, rate_inr, 'INR', auth.uid())
      on conflict (member_id, plan_id, period_start) do nothing;
      if found then due_count := due_count + 1; end if;
    end loop;
  end loop;

  return due_count;
end;
$$;
revoke all on function public.generate_contribution_dues_inr(uuid, integer, date, boolean) from public, anon;
grant execute on function public.generate_contribution_dues_inr(uuid, integer, date, boolean) to authenticated;

-- Keep automatic onboarding aligned with the explicitly selected first period
-- and an actual membership period; never backfill months before either date.
create or replace function public.generate_active_member_term_dues()
returns trigger
language plpgsql
security definer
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
  for plan_row in
    select p.id, p.amount_inr, p.starts_on, p.ends_on, p.first_due_period_start, t.starts_on as term_starts_on, t.ends_on as term_ends_on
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
      if period_start < coalesce(plan_row.first_due_period_start, plan_row.term_starts_on)
        or period_start < membership_start then continue; end if;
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
  return new;
end;
$$;
