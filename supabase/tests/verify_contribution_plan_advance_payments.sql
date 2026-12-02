-- Independent fixtures only. Provide manager_id, plan_id and member_id with psql -v.
-- Fixtures: three active members, twelve unpaid INR dues each, 70 per due.
-- The selected member must have future dues in two active financial years.
\set ON_ERROR_STOP on
begin;
select set_config('request.jwt.claims',
  jsonb_build_object('sub', :'manager_id'::uuid, 'role', 'authenticated', 'aal', 'aal2')::text, true),
  set_config('adeio.test_plan_id', :'plan_id'::uuid::text, true),
  set_config('adeio.test_member_id', :'member_id'::uuid::text, true);
set local role authenticated;
do $$
declare
  v_plan uuid := current_setting('adeio.test_plan_id')::uuid;
  v_member uuid := current_setting('adeio.test_member_id')::uuid;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_allocations jsonb;
  v_payment uuid;
  v_count bigint;
begin
  if not exists (select 1 from public.get_finance_contribution_plan_totals() t where t.plan_id = v_plan
    and t.expected_inr = 2520 and t.remaining_inr = 2520 and t.members_with_balance = 3) then
    raise exception 'Invalid fixture or plan totals';
  end if;
  if not exists (select 1 from public.get_finance_plan_payment_members(v_plan,v_member)) then
    raise exception 'Member with future balances was omitted';
  end if;
  select jsonb_agg(jsonb_build_object('due_id', q.due_id, 'amount_inr',70)), count(*)
    into v_allocations, v_count
    from (select distinct on (extract(year from d.period_start)) d.due_id
      from public.get_finance_plan_due_details(v_plan,v_member) d where d.due_on > v_today
      order by extract(year from d.period_start), d.period_start limit 2) q;
  if v_count <> 2 then raise exception 'Two fixture years are required'; end if;
  select r.payment_id into strict v_payment
    from public.record_contribution_plan_payment_manual(v_member,v_today,140,'cash',v_plan,v_allocations,null) r;
  if (select count(*) from public.contribution_allocations a where a.payment_id=v_payment) <> 2
    or (select count(*) from public.get_finance_plan_due_details(v_plan,v_member) d
      where d.payment_status='paid_early' and d.month_remaining_inr=0) <> 2
    or not exists (select 1 from public.get_finance_contribution_plan_totals() t where t.plan_id=v_plan
      and t.expected_inr=2520 and t.collected_inr=140 and t.remaining_inr=2380 and t.paid_early_inr=140) then
    raise exception 'Cross-year receipt, statuses or balances are incorrect';
  end if;
  begin
    perform public.record_contribution_plan_payment_manual(v_member,v_today,140,'cash',v_plan,v_allocations,null);
    raise exception 'Overpayment was incorrectly accepted';
  exception when check_violation then null;
  end;
end
$$;
set constraints all immediate;
rollback;
