-- Independent fixture database only. Provide manager_id and member_id
-- with psql -v, using a finance account and a member with five 2026 and
-- seven 2027 dues at 70 INR for the fixture mandate.
\set ON_ERROR_STOP on
begin;
create temporary table finance_year_snapshot on commit drop as
select 'dues' as kind, to_jsonb(d) as row from public.contribution_dues d
union all select 'payments', to_jsonb(p) from public.contribution_payments p
union all select 'allocations', to_jsonb(a) from public.contribution_allocations a;

\ir ../migrations/20261202000900_activate_financial_year_2027.sql
\ir ../migrations/20261202000900_activate_financial_year_2027.sql

select set_config('request.jwt.claims',
  jsonb_build_object('sub', :'manager_id'::uuid, 'role', 'authenticated', 'aal', 'aal2')::text, true),
  set_config('adeio.test_financial_year_member', :'member_id'::uuid::text, true);
set local role authenticated;
do $$
declare v_member uuid := current_setting('adeio.test_financial_year_member')::uuid;
begin
  if (select count(*) from public.financial_years where year in (2026, 2027) and is_active) <> 2 then
    raise exception 'Both years must be active and readable by finance staff';
  end if;
  if (select count(*) from public.get_contribution_month_breakdown(v_member, 2026)
      where due_id is not null and month_number between 8 and 12 and month_due_inr = 70) <> 5 then
    raise exception 'Expected five fixture dues in the 2026 filter';
  end if;
  if (select count(*) from public.get_contribution_month_breakdown(v_member, 2027)
      where due_id is not null and month_number between 1 and 7 and month_due_inr = 70) <> 7 then
    raise exception 'Expected seven fixture dues in the 2027 filter';
  end if;
end
$$;
reset role;

\ir ../rollbacks/20261202000900_deactivate_financial_year_2027.sql

do $$
begin
  if not exists (select 1 from public.financial_years where year = 2026 and is_active)
     or not exists (select 1 from public.financial_years where year = 2027 and not is_active) then
    raise exception 'Rollback changed 2026 or left 2027 active';
  end if;
  if exists (
    with current_rows as (
      select 'dues' as kind, to_jsonb(d) as row from public.contribution_dues d
      union all select 'payments', to_jsonb(p) from public.contribution_payments p
      union all select 'allocations', to_jsonb(a) from public.contribution_allocations a
    )
    (select * from current_rows except all select * from finance_year_snapshot)
    union all
    (select * from finance_year_snapshot except all select * from current_rows)
  ) then raise exception 'Financial rows changed'; end if;
end
$$;
rollback;
