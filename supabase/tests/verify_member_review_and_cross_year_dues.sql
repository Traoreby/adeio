-- Independent synthetic fixtures only. Run while the fixture mandate is current.
-- psql variables: manager_id (Super Admin), plan_id, member_id (one of three
-- fully billed eligible members), missing_count (>0, for other eligible members).
-- Fixture plan: 2026-08-22 to 2027-08-21, locked first period 2026-08-22,
-- 36 existing dues (12 each for three members). No production data.
\set ON_ERROR_STOP on
begin;
select set_config('request.jwt.claims',
  jsonb_build_object('sub', :'manager_id'::uuid, 'role', 'authenticated', 'aal', 'aal2')::text, true),
  set_config('adeio.test_plan', :'plan_id'::uuid::text, true),
  set_config('adeio.test_member', :'member_id'::uuid::text, true),
  set_config('adeio.test_missing', :'missing_count'::integer::text, true);
set local role authenticated;

do $$
declare
  v_plan uuid := current_setting('adeio.test_plan')::uuid;
  v_member uuid := current_setting('adeio.test_member')::uuid;
  v_missing integer := current_setting('adeio.test_missing')::integer;
  v_before jsonb;
  v_join integer;
  v_exit integer;
  v_created integer;
begin
  select jsonb_object_agg(d.id, to_jsonb(d)) into v_before
    from public.contribution_dues d where d.plan_id = v_plan;
  if v_before is null or (select count(*) from jsonb_object_keys(v_before)) <> 36 or v_missing <= 0 then
    raise exception 'Expected 36 existing fixture dues and a positive missing count';
  end if;
  if (select count(*) from public.contribution_dues d where d.plan_id = v_plan and d.member_id = v_member) <> 12 then
    raise exception 'The review fixture must already have all 12 dues';
  end if;
  select m.joined_year, m.exit_year into strict v_join, v_exit from public.members m where m.id = v_member;
  perform public.review_member_card(v_member, 'approved', v_join, v_exit, null);
  if not exists (select 1 from public.member_card_reviews r where r.member_id = v_member and r.review_status = 'approved') then
    raise exception 'Explicit member review did not persist approval';
  end if;
  v_created := public.generate_contribution_dues_inr(v_plan, 2026, date '2026-08-22', true);
  if v_created is distinct from v_missing then
    raise exception 'Expected % missing dues, got %', v_missing, v_created;
  end if;
  v_created := public.generate_contribution_dues_inr(v_plan, 2026, date '2026-08-22', true);
  if v_created is distinct from 0 then raise exception 'Repeated generation created duplicates'; end if;
  if exists (select 1 from jsonb_each(v_before) b
    left join public.contribution_dues d on d.id = b.key::uuid
    where to_jsonb(d) is distinct from b.value) then
    raise exception 'Existing dues were changed or removed';
  end if;
  if not exists (select 1 from public.contribution_plans p
    where p.id = v_plan and p.first_due_period_start = date '2026-08-22') then
    raise exception 'Historical first period changed';
  end if;
  if exists (select 1 from public.contribution_dues d where d.plan_id = v_plan and
    (d.period_start < date '2026-08-22' or d.period_end > date '2027-08-21')) or exists (
    select 1 from generate_series(0, 6) as g(i) where not exists (
      select 1 from public.contribution_dues d where d.plan_id = v_plan and d.member_id = v_member
        and d.period_start = (date '2027-01-22' + make_interval(months => g.i))::date
        and d.period_end = (date '2027-01-22' + make_interval(months => g.i + 1) - interval '1 day')::date
    )
  ) then raise exception 'Cross-year periods do not match the mandate'; end if;
end
$$;
rollback;
