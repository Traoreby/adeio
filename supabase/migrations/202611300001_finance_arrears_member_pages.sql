-- Read-only member summary and member detail over existing INR dues/allocations.
-- No independent debt table is introduced and existing finance roles stay intact.

create or replace function public.get_finance_arrears_members(
  p_term_id uuid default null,
  p_member_status text default null,
  p_search text default null,
  p_limit integer default 50,
  p_offset integer default 0
)
returns table(
  member_id uuid,
  member_number text,
  first_name text,
  last_name text,
  member_status text,
  overdue_due_count bigint,
  total_claim_inr bigint,
  total_paid_inr bigint,
  total_remaining_inr bigint,
  total_arrear_members bigint,
  total_count bigint
)
language sql stable security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
  with due_balances as (
    select d.id as due_id, d.member_id, d.plan_id,
      d.amount_due_inr::bigint as amount_due_inr,
      coalesce(sum(a.amount_inr), 0)::bigint as amount_paid_inr
    from public.contribution_dues d
    left join public.contribution_allocations a on a.due_id = d.id
    where d.currency_code = 'INR'
      and not d.is_not_concerned
      and d.due_on <= (now() at time zone 'Asia/Kolkata')::date
    group by d.id, d.member_id, d.plan_id, d.amount_due_inr
  ), member_arrears as (
    select m.id as member_id, m.member_number, m.first_name, m.last_name,
      case when m.status = 'former'::public.member_status then 'archived' else 'active' end::text as member_status,
      count(b.due_id)::bigint as overdue_due_count,
      sum(b.amount_due_inr)::bigint as total_claim_inr,
      sum(b.amount_paid_inr)::bigint as total_paid_inr,
      sum(greatest(0, b.amount_due_inr - b.amount_paid_inr))::bigint as total_remaining_inr
    from due_balances b
    join public.members m on m.id = b.member_id
    join public.contribution_plans p on p.id = b.plan_id
    left join public.executive_terms t on t.id = p.executive_term_id
    where public.is_finance_staff()
      and m.status in ('active'::public.member_status, 'former'::public.member_status)
      and b.amount_paid_inr < b.amount_due_inr
      and (p_term_id is null or t.id = p_term_id)
      and (p_member_status is null
        or (p_member_status = 'archived' and m.status = 'former'::public.member_status)
        or (p_member_status = 'active' and m.status = 'active'::public.member_status))
      and (coalesce(trim(p_search), '') = '' or
        concat_ws(' ', m.first_name, m.last_name, m.member_number) ilike '%' || trim(p_search) || '%')
    group by m.id, m.member_number, m.first_name, m.last_name, m.status
  ), stats as (
    select count(*)::bigint as total_arrear_members,
      coalesce(sum(total_claim_inr), 0)::bigint as total_claim_inr,
      coalesce(sum(total_paid_inr), 0)::bigint as total_paid_inr,
      coalesce(sum(total_remaining_inr), 0)::bigint as total_remaining_inr
    from member_arrears
  ), page as (
    select * from member_arrears
    order by total_remaining_inr desc, last_name, first_name, member_number
    limit least(greatest(coalesce(p_limit, 50), 1), 100)
    offset greatest(coalesce(p_offset, 0), 0)
  )
  select page.member_id, page.member_number, page.first_name, page.last_name,
    page.member_status, page.overdue_due_count, page.total_claim_inr,
    page.total_paid_inr, page.total_remaining_inr, stats.total_arrear_members,
    stats.total_arrear_members as total_count
  from page cross join stats
  order by page.total_remaining_inr desc, page.last_name, page.first_name, page.member_number;
$$;
revoke all on function public.get_finance_arrears_members(uuid, text, text, integer, integer) from public, anon;
grant execute on function public.get_finance_arrears_members(uuid, text, text, integer, integer) to authenticated;

create or replace function public.get_finance_member_arrears(
  p_member_id uuid,
  p_limit integer default 50,
  p_offset integer default 0
)
returns table(
  member_id uuid,
  member_number text,
  first_name text,
  last_name text,
  member_status text,
  due_id uuid,
  term_id uuid,
  term_title text,
  plan_name text,
  period_start date,
  due_on date,
  due_year integer,
  amount_due_inr bigint,
  amount_paid_inr bigint,
  amount_remaining_inr bigint,
  payment_status text,
  overdue_due_count bigint,
  total_claim_inr bigint,
  total_paid_inr bigint,
  total_remaining_inr bigint,
  total_count bigint
)
language sql stable security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
  with member_info as (
    select m.id as member_id, m.member_number, m.first_name, m.last_name,
      case when m.status = 'former'::public.member_status then 'archived' else 'active' end::text as member_status
    from public.members m
    where m.id = p_member_id
      and m.status in ('active'::public.member_status, 'former'::public.member_status)
      and public.is_finance_staff()
  ), due_balances as (
    select d.id as due_id, d.member_id, d.plan_id, d.period_start, d.due_on,
      d.amount_due_inr::bigint as amount_due_inr,
      coalesce(sum(a.amount_inr), 0)::bigint as amount_paid_inr
    from public.contribution_dues d
    left join public.contribution_allocations a on a.due_id = d.id
    where d.member_id = p_member_id
      and d.currency_code = 'INR'
      and not d.is_not_concerned
      and d.due_on <= (now() at time zone 'Asia/Kolkata')::date
    group by d.id, d.member_id, d.plan_id, d.period_start, d.due_on, d.amount_due_inr
  ), arrears as (
    select b.due_id, b.member_id, b.plan_id, b.period_start, b.due_on,
      b.amount_due_inr, b.amount_paid_inr,
      greatest(0, b.amount_due_inr - b.amount_paid_inr)::bigint as amount_remaining_inr,
      case when b.amount_paid_inr > 0 then 'partial' else 'unpaid' end::text as payment_status
    from due_balances b
    where b.amount_paid_inr < b.amount_due_inr
  ), stats as (
    select count(*)::bigint as overdue_due_count,
      coalesce(sum(amount_due_inr), 0)::bigint as total_claim_inr,
      coalesce(sum(amount_paid_inr), 0)::bigint as total_paid_inr,
      coalesce(sum(amount_remaining_inr), 0)::bigint as total_remaining_inr
    from arrears
  ), page as (
    select a.*, p.name as plan_name, t.id as term_id, t.title as term_title
    from arrears a
    join public.contribution_plans p on p.id = a.plan_id
    left join public.executive_terms t on t.id = p.executive_term_id
    order by a.due_on, a.period_start, a.due_id
    limit least(greatest(coalesce(p_limit, 50), 1), 100)
    offset greatest(coalesce(p_offset, 0), 0)
  )
  select mi.member_id, mi.member_number, mi.first_name, mi.last_name, mi.member_status,
    page.due_id, page.term_id, page.term_title, page.plan_name, page.period_start,
    page.due_on, extract(year from page.period_start)::integer as due_year,
    page.amount_due_inr, page.amount_paid_inr, page.amount_remaining_inr,
    page.payment_status, stats.overdue_due_count, stats.total_claim_inr,
    stats.total_paid_inr, stats.total_remaining_inr, stats.overdue_due_count as total_count
  from member_info mi
  cross join stats
  left join page on true
  order by page.due_on nulls last, page.period_start nulls last, page.due_id nulls last;
$$;
revoke all on function public.get_finance_member_arrears(uuid, integer, integer) from public, anon;
grant execute on function public.get_finance_member_arrears(uuid, integer, integer) to authenticated;
