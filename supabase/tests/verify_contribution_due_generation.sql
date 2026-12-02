-- Independent disposable database only, after applying the fix.
-- Prepare an active INR plan linked to the current 12-month mandate and
-- at least one eligible member with a completed profile and membership period.
-- Use a plan with no dues and supply fixture values via psql -v:
-- manager_id, plan_id, financial_year, first_period_start, expected_count (>0).
\set ON_ERROR_STOP on
begin;
select set_config('request.jwt.claims',
  jsonb_build_object('sub', :'manager_id'::uuid, 'role', 'authenticated', 'aal', 'aal2')::text, true),
  set_config('adeio.test_plan', :'plan_id'::uuid::text, true),
  set_config('adeio.test_year', :'financial_year'::integer::text, true),
  set_config('adeio.test_first_period', :'first_period_start'::date::text, true),
  set_config('adeio.test_expected_count', :'expected_count'::integer::text, true);
set local role authenticated;

do $$
declare
  v_plan uuid := current_setting('adeio.test_plan')::uuid;
  v_year integer := current_setting('adeio.test_year')::integer;
  v_start date := current_setting('adeio.test_first_period')::date;
  v_expected integer := current_setting('adeio.test_expected_count')::integer;
  v_created integer;
  v_snapshot jsonb;
begin
  if v_expected <= 0 or exists (select 1 from public.contribution_dues d where d.plan_id = v_plan) then
    raise exception 'Expected a positive count and a fixture plan without dues';
  end if;
  v_created := public.generate_contribution_dues_inr(v_plan, v_year, v_start, true);
  if v_created is distinct from v_expected or
    (select count(*) from public.contribution_dues d where d.plan_id = v_plan) <> v_expected then
    raise exception 'First generation returned %, expected %', v_created, v_expected;
  end if;
  select jsonb_agg(to_jsonb(d) order by d.id) into v_snapshot
    from public.contribution_dues d where d.plan_id = v_plan;
  v_created := public.generate_contribution_dues_inr(v_plan, v_year, v_start, true);
  if v_created is distinct from 0 or v_snapshot is distinct from
    (select jsonb_agg(to_jsonb(d) order by d.id) from public.contribution_dues d where d.plan_id = v_plan) then
    raise exception 'Repeated generation changed existing dues or returned a nonzero count';
  end if;
end
$$;
rollback;
