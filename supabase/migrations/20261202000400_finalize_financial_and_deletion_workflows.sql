begin;

-- A2: bind the confirmed deletion preview to the exact correction chain.
-- The previous two-argument RPC is removed so no caller can bypass this check.
drop function if exists public.delete_financial_transaction(uuid, text);
create function public.delete_financial_transaction(
  p_transaction_id uuid,
  p_reason text,
  p_expected_transaction_ids uuid[]
)
returns integer
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  root_row public.financial_transactions%rowtype;
  v_transaction_id uuid;
  rows_removed integer := 0;
  protected_title text;
  ids uuid[];
  expected_sorted uuid[];
  current_sorted uuid[];
begin
  if auth.uid() is null or not public.is_finance_staff() then
    raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode = '42501';
  end if;
  if p_transaction_id is null or length(trim(coalesce(p_reason, ''))) < 10 then
    raise exception 'Le motif doit contenir au moins 10 caractères.' using errcode = '22023';
  end if;
  if coalesce(cardinality(p_expected_transaction_ids), 0) = 0
     or cardinality(p_expected_transaction_ids) > 500
     or array_position(p_expected_transaction_ids, null) is not null
     or cardinality(p_expected_transaction_ids) <> (select count(distinct x) from unnest(p_expected_transaction_ids) x)
     or not (p_transaction_id = any(p_expected_transaction_ids)) then
    raise exception 'L’aperçu de suppression est invalide. Rechargez la page et vérifiez à nouveau la chaîne.' using errcode = '22023';
  end if;

  lock table public.financial_reports in share mode;
  lock table public.financial_transactions in share row exclusive mode;

  -- FOR UPDATE conflicts with the FK key-share lock of a concurrent correction
  -- pointing to this root. Recompute after all visible chain rows are locked.
  select * into root_row from public.financial_transactions where id = p_transaction_id for update;
  if not found then raise exception 'Opération introuvable.' using errcode = 'P0002'; end if;
  if root_row.correction_of is not null then
    raise exception 'Une écriture rectificative ne se supprime pas seule. Ouvrez l’opération d’origine pour afficher et supprimer toute la chaîne.' using errcode = '55000';
  end if;
  if not root_row.is_published then raise exception 'La suppression des brouillons reste gérée par le parcours existant.' using errcode = '55000'; end if;

  with recursive chain(id, depth, path) as (
    select root_row.id, 0, array[root_row.id]::uuid[]
    union all
    select child.id, chain.depth + 1, chain.path || child.id
    from public.financial_transactions child
    join chain on child.correction_of = chain.id
    where chain.depth < 20 and not child.id = any(chain.path)
  )
  select array_agg(id order by depth desc, id) into ids from chain;
  if exists (
    with recursive chain(id, depth, path) as (
      select root_row.id, 0, array[root_row.id]::uuid[]
      union all
      select child.id, chain.depth + 1, chain.path || child.id
      from public.financial_transactions child join chain on child.correction_of = chain.id
      where chain.depth < 20 and not child.id = any(chain.path)
    )
    select 1 from chain join public.financial_transactions child on child.correction_of = chain.id where chain.depth = 20
  ) then raise exception 'La chaîne de corrections dépasse la profondeur autorisée.' using errcode = '54000'; end if;
  perform 1 from public.financial_transactions where id = any(ids) order by id for update;

  with recursive chain(id, depth, path) as (
    select p_transaction_id, 0, array[p_transaction_id]::uuid[]
    union all
    select child.id, chain.depth + 1, chain.path || child.id
    from public.financial_transactions child join chain on child.correction_of = chain.id
    where chain.depth < 20 and not child.id = any(chain.path)
  ) select array_agg(id order by depth desc, id) into ids from chain;

  select array_agg(x order by x) into expected_sorted from (select distinct unnest(p_expected_transaction_ids) x) expected;
  select array_agg(x order by x) into current_sorted from (select distinct unnest(ids) x) current_chain;
  if expected_sorted is distinct from current_sorted then
    raise exception 'La chaîne a changé depuis l’aperçu. Aucune suppression n’a été effectuée; rechargez la page pour afficher la chaîne actuelle.' using errcode = '40001';
  end if;
  if exists(select 1 from public.contribution_payments payment where payment.financial_transaction_id = any(ids)) then
    raise exception 'Cette chaîne contient une opération issue d’un paiement de cotisation. Supprimez le paiement depuis Cotisations.' using errcode = '55000';
  end if;
  select report.title into protected_title
  from public.financial_transactions linked
  join public.financial_reports report on report.status = 'published'
    and linked.occurred_on between report.period_start and report.period_end
  where linked.id = any(ids) order by report.version desc, report.created_at desc limit 1;
  if found then
    raise exception 'Cette opération appartient à la période du bilan %, publié. Retirez ou remplacez ce bilan, corrigez l’opération, puis republiez-le.', protected_title using errcode = '55000';
  end if;

  perform set_config('adeio.financial_transaction_action_name', 'delete', true);
  perform set_config('adeio.financial_transaction_action_reason', trim(p_reason), true);
  delete from public.financial_attachments attachment where attachment.transaction_id = any(ids);
  foreach v_transaction_id in array ids loop
    perform set_config('adeio.financial_transaction_action_context', 'delete:' || v_transaction_id::text, true);
    delete from public.financial_transactions transaction_row where transaction_row.id = v_transaction_id;
    rows_removed := rows_removed + 1;
  end loop;
  return rows_removed;
end;
$$;
revoke all on function public.delete_financial_transaction(uuid, text, uuid[]) from public, anon;
grant execute on function public.delete_financial_transaction(uuid, text, uuid[]) to authenticated;

-- C: deleting a past term may detach only an empty plan. Plans with due history
-- remain linked and block deletion, preserving their historical provenance.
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

  if old.executive_term_id is not null and new.executive_term_id is null
     and current_user = 'postgres'
     and current_setting('adeio.executive_term_delete_id', true) = old.executive_term_id::text
     and public.is_super_admin()
     and new.name is not distinct from old.name
     and new.amount_fcfa is not distinct from old.amount_fcfa
     and new.amount_inr is not distinct from old.amount_inr
     and new.periodicity is not distinct from old.periodicity
     and new.custom_period_days is not distinct from old.custom_period_days
     and new.starts_on is not distinct from old.starts_on
     and new.ends_on is not distinct from old.ends_on
     and new.currency_code is not distinct from old.currency_code
     and new.first_due_period_start is not distinct from old.first_due_period_start
     and new.status = 'finished'
     and not exists(select 1 from public.contribution_dues d where d.plan_id = old.id)
     and not exists(select 1 from public.contribution_plan_tariff_changes c where c.plan_id = old.id)
     and (select count(*) from public.contribution_plan_tariffs t where t.plan_id = old.id) <= 1
     and not exists(select 1 from public.contribution_plan_tariffs t where t.plan_id = old.id and t.effective_from <> old.starts_on) then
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

create or replace function public.delete_executive_term(p_term_id uuid, p_reason text)
returns boolean
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare term_row public.executive_terms%rowtype; plan_row public.contribution_plans%rowtype; term_snapshot jsonb;
  local_today date := (now() at time zone 'Asia/Kolkata')::date;
begin
  if auth.uid() is null or not public.is_super_admin() then raise exception 'Action réservée au Super Admin.' using errcode = '42501'; end if;
  if p_term_id is null or length(trim(coalesce(p_reason, ''))) < 10 then raise exception 'Un motif de 10 caractères minimum est obligatoire.' using errcode = '22023'; end if;
  perform pg_advisory_xact_lock(hashtext('adeio.executive_terms'));
  select * into term_row from public.executive_terms where id = p_term_id for update;
  if not found then raise exception 'Mandat introuvable.' using errcode = 'P0002'; end if;
  if term_row.is_current or coalesce(term_row.ends_on, (term_row.starts_on + interval '1 year' - interval '1 day')::date) >= local_today then
    raise exception 'Un mandat en cours ou à venir ne peut pas être supprimé.' using errcode = '55000';
  end if;
  select * into plan_row from public.contribution_plans where executive_term_id = p_term_id for update;
  if found then
    if exists(select 1 from public.contribution_dues d where d.plan_id = plan_row.id)
       or exists(select 1 from public.contribution_plan_tariff_changes c where c.plan_id = plan_row.id)
       or (select count(*) from public.contribution_plan_tariffs t where t.plan_id = plan_row.id) > 1
       or exists(select 1 from public.contribution_plan_tariffs t where t.plan_id = plan_row.id and t.effective_from <> plan_row.starts_on) then
      raise exception 'Le mandat possède un plan avec un historique financier. Il est conservé pour préserver les échéances et les paiements.' using errcode = '55000';
    end if;
    perform set_config('adeio.executive_term_delete_id', p_term_id::text, true);
    perform set_config('adeio.plan_lifecycle_change', 'on', true);
    update public.contribution_plans set executive_term_id = null, status = 'finished' where id = plan_row.id;
  end if;
  term_snapshot := to_jsonb(term_row);
  insert into public.audit_log(actor_id, action, target_table, target_id, before_value, after_value)
    values(auth.uid(), 'DELETE', 'executive_term_deletion', p_term_id::text,
      term_snapshot, jsonb_build_object('deleted', true, 'reason', trim(p_reason), 'actor_role', 'super_admin', 'deleted_at', now()));
  perform set_config('adeio.executive_term_delete_id', p_term_id::text, true);
  delete from public.executive_terms term where term.id = p_term_id;
  return true;
end;
$$;
revoke all on function public.delete_executive_term(uuid, text) from public, anon;
grant execute on function public.delete_executive_term(uuid, text) to authenticated;

-- Preserve administrative INSERT/UPDATE; no direct DELETE policy.
drop policy if exists executive_terms_admin_manage on public.executive_terms;
create policy executive_terms_admin_insert on public.executive_terms for insert to authenticated with check (public.is_admin_user());
create policy executive_terms_admin_update on public.executive_terms for update to authenticated using (public.is_admin_user()) with check (public.is_admin_user());
create policy executive_terms_admin_read on public.executive_terms for select to authenticated using (public.is_admin_user());
create or replace function public.guard_executive_term_deletion()
returns trigger language plpgsql set search_path = pg_catalog, public, auth, pg_temp as $$
begin
  if current_user <> 'postgres' or auth.uid() is null or not public.is_super_admin()
     or current_setting('adeio.executive_term_delete_id', true) is distinct from old.id::text then
    raise exception 'La suppression d’un mandat passe uniquement par l’action contrôlée du Super Admin.' using errcode = '42501';
  end if;
  return old;
end;
$$;
create trigger executive_term_deletion_guard before delete on public.executive_terms
for each row execute function public.guard_executive_term_deletion();
-- Missing transaction-local settings are NULL, never authorization.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  action_context text := current_setting('adeio.financial_transaction_action_context', true);
  action_name text := current_setting('adeio.financial_transaction_action_name', true);
  allowed boolean := false;
begin
  if old.is_published then
    if current_user='postgres' and auth.uid() is not null and public.is_finance_staff() then
      if tg_op='DELETE' then
        allowed := action_name='delete' and action_context='delete:'||old.id::text;
      elsif action_name in ('cancel','correct') and action_context=action_name||':'||old.id::text then
        allowed := (to_jsonb(old)-array['corrected_at','corrected_by','correction_reason','correction_action','updated_at'])
                = (to_jsonb(new)-array['corrected_at','corrected_by','correction_reason','correction_action','updated_at'])
          and new.corrected_at is not null and length(trim(coalesce(new.correction_reason,'')))>=10
          and new.correction_action=case when action_name='cancel' then 'cancelled' else 'corrected' end;
      end if;
    end if;
    if not coalesce(allowed,false) and not (tg_op='DELETE' and auth.uid() is not null and public.is_super_admin()
      and old.id::text=any(string_to_array(coalesce(current_setting('adeio.member_permanent_deletion_transaction_ids',true),''),','))) then
      raise exception 'Une opération publiée est immuable hors des fonctions financières autorisées.' using errcode='55000';
    end if;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;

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
      if not coalesce(allowed,false) then raise exception 'Un bilan brouillon doit être publié par la fonction financière autorisée.' using errcode = '55000'; end if;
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

  if not coalesce(allowed,false) then
    raise exception 'Un bilan publié ou historique est immuable hors des fonctions financières autorisées.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

create or replace function public.guard_financial_report_published_insert()
returns trigger language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if new.status = 'published'
     and not coalesce((current_user='postgres' and auth.uid() is not null and public.is_finance_staff()
       and current_setting('adeio.financial_report_action_name',true)='replace'
       and new.previous_version_id is not null
       and current_setting('adeio.financial_report_action_context',true)='replace:'||new.previous_version_id::text),false) then
    raise exception 'Un bilan doit être publié par la fonction financière autorisée.' using errcode = '55000';
  end if;
  return new;
end;
$$;

commit;
