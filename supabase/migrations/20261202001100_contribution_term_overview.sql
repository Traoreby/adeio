-- Full mandate totals, independent of the annual ledger filter.
create function public.get_finance_contribution_term_overview(p_term_id uuid)
returns table(expected_inr bigint, collected_inr bigint, remaining_inr bigint,
  members_paid bigint, members_with_balance bigint, unpaid_months bigint)
language sql stable security invoker
set search_path = pg_catalog, public, auth, pg_temp
as $$
  with by_member as (
    select d.member_id,
      sum(d.month_due_inr) as expected,
      sum(d.month_paid_inr) as collected,
      count(*) filter (where d.month_remaining_inr > 0) as open_months
    from public.contribution_plans p
    cross join lateral public.get_finance_plan_due_details(p.id, null) d
    where p.executive_term_id = p_term_id and p.currency_code = 'INR'
      and d.payment_status <> 'not_concerned'
    group by d.member_id
  )
  select coalesce(sum(b.expected), 0)::bigint,
    coalesce(sum(b.collected), 0)::bigint,
    coalesce(sum(b.expected - b.collected), 0)::bigint,
    count(*) filter (where b.open_months = 0),
    count(*) filter (where b.open_months > 0),
    coalesce(sum(b.open_months), 0)::bigint
  from by_member b
  having public.is_finance_staff();
$$;

revoke all on function public.get_finance_contribution_term_overview(uuid) from public, anon;
grant execute on function public.get_finance_contribution_term_overview(uuid) to authenticated;
