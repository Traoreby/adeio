-- Preserve existing trigger bindings, privileges and duplicate protection.
create or replace function public.generate_active_member_term_dues()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  plan_row record;
  month_index integer;
  v_period_start date;
  v_period_end date;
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
      v_period_start := (plan_row.term_starts_on + make_interval(months => month_index))::date;
      if v_period_start < plan_row.first_due_period_start or v_period_start < membership_start then continue; end if;
      v_period_end := least(plan_row.term_ends_on, (v_period_start + interval '1 month - 1 day')::date);
      select tariff.amount_inr into rate_inr from public.contribution_plan_tariffs tariff
        where tariff.plan_id = plan_row.id and tariff.effective_from <= v_period_start
        order by tariff.effective_from desc limit 1;
      rate_inr := coalesce(rate_inr, plan_row.amount_inr);
      insert into public.contribution_dues(member_id, plan_id, period_start, period_end, due_on,
        amount_due_fcfa, amount_due_inr, currency_code, created_by)
      values (new.id, plan_row.id, v_period_start, v_period_end, v_period_end, null, rate_inr, 'INR', auth.uid())
      on conflict (member_id, plan_id, period_start) do nothing;
    end loop;
  end loop;
  perform set_config('adeio.contribution_due_generation_member_id', '', true);
  return new;
end;
$$;
