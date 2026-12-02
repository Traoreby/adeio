-- Independent database only. Supply manager_id and term_id with psql -v.
-- Fixture: three members, twelve INR dues per member at 70 each, across
-- 2026–2027. Existing fixture allocations may include advance or partial
-- payments. This test reads them and creates no payments or dues.
\set ON_ERROR_STOP on
begin read only;
select set_config('request.jwt.claims',
  jsonb_build_object('sub', :'manager_id'::uuid, 'role', 'authenticated', 'aal', 'aal2')::text, true),
  set_config('adeio.test_term_id', :'term_id'::uuid::text, true);
set local role authenticated;
do $$
declare
  v_term uuid := current_setting('adeio.test_term_id')::uuid;
  v_expected record;
  v_before record;
  v_after record;
  v_year integer;
begin
  with dues as (
    select d.member_id, d.amount_due_inr as due,
      coalesce((select sum(a.amount_inr) from public.contribution_allocations a
        join public.contribution_payments pay on pay.id = a.payment_id and pay.currency_code = 'INR'
        where a.due_id = d.id), 0) as paid
    from public.contribution_dues d join public.contribution_plans p on p.id = d.plan_id
    where p.executive_term_id = v_term and p.currency_code = 'INR'
      and d.currency_code = 'INR' and not d.is_not_concerned
  ), members as (
    select member_id, bool_and(paid >= due) as settled from dues group by member_id
  )
  select count(*) as dues_count, sum(due) as expected_inr, sum(paid) as collected_inr,
    sum(due - paid) as remaining_inr,
    (select count(*) from members where settled) as members_paid,
    (select count(*) from members where not settled) as members_with_balance,
    count(*) filter (where paid < due) as unpaid_months
  into v_expected from dues;
  if v_expected.dues_count <> 36 or v_expected.expected_inr is distinct from 2520::numeric
    or v_expected.members_paid + v_expected.members_with_balance <> 3 then
    raise exception 'Expected three members and 36 dues totaling 2520 INR';
  end if;
  select * into strict v_before from public.get_finance_contribution_term_overview(v_term);
  if to_jsonb(v_before) is distinct from (to_jsonb(v_expected) - 'dues_count') then
    raise exception 'Mandate overview does not match the allocations';
  end if;
  foreach v_year in array array[2026, 2027] loop
    perform public.get_contribution_year_summary(v_year, null, null, 50, 0);
    select * into strict v_after from public.get_finance_contribution_term_overview(v_term);
    if to_jsonb(v_after) is distinct from to_jsonb(v_before) then
      raise exception 'Annual ledger changed the mandate overview';
    end if;
  end loop;
  raise notice 'Mandate overview verified: %', to_jsonb(v_before);
end
$$;
rollback;
