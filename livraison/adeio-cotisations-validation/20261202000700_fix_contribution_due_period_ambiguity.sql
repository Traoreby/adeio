-- Preserve the existing RPC signature, grants and conflict target.
create or replace function public.generate_contribution_dues_inr(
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
  v_period_start date;
  v_period_end date;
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
      v_period_start := (term_row.starts_on + make_interval(months => month_index))::date;
      if v_period_start < preview_row.first_period_start or v_period_start < member_row.membership_start then continue; end if;
      v_period_end := least(term_row.ends_on, (v_period_start + interval '1 month - 1 day')::date);
      select tariff.amount_inr into rate_inr from public.contribution_plan_tariffs tariff
        where tariff.plan_id = plan_row.id and tariff.effective_from <= v_period_start
        order by tariff.effective_from desc limit 1;
      rate_inr := coalesce(rate_inr, plan_row.amount_inr);
      insert into public.contribution_dues(member_id, plan_id, period_start, period_end, due_on,
        amount_due_fcfa, amount_due_inr, currency_code, created_by)
      values (member_row.id, plan_row.id, v_period_start, v_period_end, v_period_end, null, rate_inr, 'INR', auth.uid())
      on conflict (member_id, plan_id, period_start) do nothing;
      if found then due_count := due_count + 1; end if;
    end loop;
  end loop;

  return due_count;
end;
$$;
