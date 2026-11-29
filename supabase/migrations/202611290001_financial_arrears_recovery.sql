-- Allow authorized finance staff to recover outstanding INR dues from archived
-- members without changing member status or creating replacement dues.
-- Existing dues, payments and allocations remain the sole source of truth.

create or replace function public.get_finance_recovery_members(p_year integer, p_member_id uuid default null)
returns table(id uuid, member_number text, first_name text, last_name text, member_status text)
language sql stable security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
  select m.id, m.member_number, m.first_name, m.last_name,
    case when m.status = 'former'::public.member_status then 'archived' else m.status::text end
  from public.members m
  where public.is_finance_staff()
    and p_year between 1900 and 2200
    and m.status in ('active'::public.member_status, 'former'::public.member_status)
    and (p_member_id is null or m.id = p_member_id)
    and exists (
      select 1
      from public.contribution_dues d
      left join lateral (
        select coalesce(sum(a.amount_inr), 0)::bigint as paid_inr
        from public.contribution_allocations a
        where a.due_id = d.id
      ) paid on true
      where d.member_id = m.id
        and d.currency_code = 'INR'
        and not d.is_not_concerned
        and d.period_start >= make_date(p_year, 1, 1)
        and d.period_start < make_date(p_year + 1, 1, 1)
        and d.amount_due_inr > paid.paid_inr
        and (m.status = 'active'::public.member_status or d.due_on <= (now() at time zone 'Asia/Kolkata')::date)
    )
  order by m.last_name, m.first_name, m.member_number
  limit 500;
$$;
revoke all on function public.get_finance_recovery_members(integer, uuid) from public, anon;
grant execute on function public.get_finance_recovery_members(integer, uuid) to authenticated;

create or replace function public.get_finance_arrears(
  p_term_id uuid default null,
  p_member_status text default null,
  p_year integer default null,
  p_search text default null,
  p_limit integer default 50,
  p_offset integer default 0
)
returns table(
  due_id uuid,
  member_id uuid,
  member_number text,
  first_name text,
  last_name text,
  member_status text,
  period_start date,
  due_on date,
  due_year integer,
  plan_id uuid,
  plan_name text,
  term_id uuid,
  term_title text,
  amount_due_inr bigint,
  amount_paid_inr bigint,
  amount_remaining_inr bigint,
  payment_status text,
  total_arrear_members bigint,
  total_claim_inr bigint,
  total_paid_inr bigint,
  total_remaining_inr bigint,
  total_count bigint
)
language sql stable security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
  with due_balances as (
    select d.id as due_id, d.member_id, d.plan_id, d.period_start, d.due_on,
      d.amount_due_inr::bigint as amount_due_inr,
      coalesce(sum(a.amount_inr), 0)::bigint as amount_paid_inr
    from public.contribution_dues d
    left join public.contribution_allocations a on a.due_id = d.id
    where d.currency_code = 'INR'
      and not d.is_not_concerned
      and d.due_on <= (now() at time zone 'Asia/Kolkata')::date
    group by d.id, d.member_id, d.plan_id, d.period_start, d.due_on, d.amount_due_inr
  ), rows as (
    select b.due_id, m.id as member_id, m.member_number, m.first_name, m.last_name,
      case when m.status = 'former'::public.member_status then 'archived' else m.status::text end as member_status,
      b.period_start, b.due_on,
      extract(year from b.period_start)::integer as due_year,
      p.id as plan_id, p.name as plan_name, t.id as term_id, t.title as term_title,
      b.amount_due_inr,
      b.amount_paid_inr,
      greatest(0, b.amount_due_inr - b.amount_paid_inr)::bigint as amount_remaining_inr,
      case when b.amount_paid_inr > 0 then 'partial' else 'unpaid' end as payment_status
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
        or m.status::text = p_member_status)
      and (p_year is null or extract(year from b.period_start)::integer = p_year)
      and (coalesce(trim(p_search), '') = '' or
        concat_ws(' ', m.first_name, m.last_name, m.member_number) ilike '%' || trim(p_search) || '%')
  ), stats as (
    select count(distinct member_id)::bigint as total_arrear_members,
      coalesce(sum(amount_due_inr), 0)::bigint as total_claim_inr,
      coalesce(sum(amount_paid_inr), 0)::bigint as total_paid_inr,
      coalesce(sum(amount_remaining_inr), 0)::bigint as total_remaining_inr
    from rows
  )
  select rows.due_id, rows.member_id, rows.member_number, rows.first_name, rows.last_name,
    rows.member_status, rows.period_start, rows.due_on, rows.due_year,
    rows.plan_id, rows.plan_name, rows.term_id, rows.term_title,
    rows.amount_due_inr, rows.amount_paid_inr, rows.amount_remaining_inr,
    rows.payment_status, stats.total_arrear_members, stats.total_claim_inr,
    stats.total_paid_inr, stats.total_remaining_inr, count(*) over()::bigint
  from rows cross join stats
  order by rows.due_on, rows.last_name, rows.first_name, rows.due_id
  limit least(greatest(coalesce(p_limit, 50), 1), 100)
  offset greatest(coalesce(p_offset, 0), 0);
$$;
revoke all on function public.get_finance_arrears(uuid, text, integer, text, integer, integer) from public, anon;
grant execute on function public.get_finance_arrears(uuid, text, integer, text, integer, integer) to authenticated;

-- Keep the existing finance overview and CSV arrears export aligned with the
-- same exclusion for non-concerned months. Preserve their signatures/grants.
create or replace function public.get_finance_overdue_summary_inr(p_as_of date default current_date)
returns table(members_overdue bigint, overdue_periods bigint, overdue_amount_inr bigint)
language sql stable set search_path = public
as $$
  with due_scope as (
    select d.id, d.member_id, d.due_on, d.amount_due_inr
    from public.contribution_dues d
    where d.currency_code = 'INR' and not d.is_not_concerned and d.due_on <= p_as_of
  ), paid_by_due as (
    select a.due_id, sum(a.amount_inr)::bigint as paid_inr
    from public.contribution_allocations a join due_scope d on d.id = a.due_id group by a.due_id
  ), overdue as (
    select d.member_id, d.id, d.amount_due_inr - coalesce(p.paid_inr, 0) as remaining_inr
    from due_scope d left join paid_by_due p on p.due_id = d.id
    where d.amount_due_inr > coalesce(p.paid_inr, 0)
  )
  select count(distinct member_id)::bigint, count(*)::bigint, coalesce(sum(remaining_inr), 0)::bigint
  from overdue where public.is_finance_staff();
$$;

create or replace function public.get_finance_overdue_export_inr(p_as_of date default current_date)
returns table(member_number text, first_name text, last_name text, overdue_periods bigint, oldest_due_on date, overdue_amount_inr bigint)
language sql stable security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
  with due_scope as (
    select d.id, d.member_id, d.due_on, d.amount_due_inr
    from public.contribution_dues d
    where d.currency_code = 'INR' and not d.is_not_concerned and d.due_on <= p_as_of
  ), paid_by_due as (
    select a.due_id, sum(a.amount_inr)::bigint as paid_inr
    from public.contribution_allocations a join due_scope d on d.id = a.due_id group by a.due_id
  ), overdue as (
    select d.member_id, d.due_on, d.amount_due_inr - coalesce(p.paid_inr, 0) as remaining_inr
    from due_scope d left join paid_by_due p on p.due_id = d.id
    where d.amount_due_inr > coalesce(p.paid_inr, 0)
  ), by_member as (
    select member_id, count(*)::bigint as period_count, min(due_on) as oldest_due,
      sum(remaining_inr)::bigint as remaining_inr
    from overdue group by member_id
  )
  select m.member_number, m.first_name, m.last_name, o.period_count, o.oldest_due, o.remaining_inr
  from by_member o join public.members m on m.id = o.member_id
  where public.is_finance_staff()
  order by o.oldest_due, m.last_name, m.first_name, m.member_number;
$$;

-- Keep the existing payment form consistent with the durable due flag: a
-- non-concerned month is visible but never shown as payable or as an arrear.
create or replace function public.get_contribution_month_breakdown(p_member_id uuid, p_year integer)
returns table(due_id uuid, month_number integer, month_due_inr bigint, month_paid_inr bigint,
  month_remaining_inr bigint, payment_status text)
language sql stable set search_path = public
as $$
  with months as (
    select generate_series(1, 12)::integer as month_number
  ), monthly as (
    select d.id, extract(month from d.period_start)::integer as month_number,
      case when d.is_not_concerned then 0 else d.amount_due_inr end::bigint as due_inr,
      case when d.is_not_concerned then 0 else coalesce(sum(a.amount_inr), 0)::bigint end as paid_inr,
      d.is_not_concerned, d.due_on, m.status::text as member_status
    from public.contribution_dues d
    left join public.contribution_allocations a on a.due_id = d.id
    join public.members m on m.id = d.member_id
    where d.member_id = p_member_id and d.currency_code = 'INR'
      and d.period_start >= make_date(p_year, 1, 1) and d.period_start < make_date(p_year + 1, 1, 1)
    group by d.id, d.period_start, d.amount_due_inr, d.is_not_concerned, d.due_on, m.status
  )
  select monthly.id, months.month_number,
    coalesce(monthly.due_inr, 0)::bigint, coalesce(monthly.paid_inr, 0)::bigint,
    case when monthly.is_not_concerned then 0
      else greatest(0, coalesce(monthly.due_inr, 0) - coalesce(monthly.paid_inr, 0))::bigint end,
    case when monthly.id is null then 'not_generated'
      when monthly.is_not_concerned then 'not_concerned'
      when monthly.member_status = 'former' and monthly.due_on > (now() at time zone 'Asia/Kolkata')::date then 'not_due'
      when monthly.paid_inr >= monthly.due_inr then 'paid'
      when monthly.paid_inr > 0 then 'partial'
      else 'unpaid' end
  from months
  left join monthly using (month_number)
  where public.is_finance_staff()
  order by months.month_number;
$$;

-- Preserve the original authorization, receipt creation and manual allocation
-- checks. Archived members may only settle existing overdue balances.
create or replace function public.record_contribution_payment_manual(
  p_member_id uuid,
  p_paid_on date,
  p_amount_inr bigint,
  p_payment_method public.payment_method,
  p_financial_year integer,
  p_allocations jsonb,
  p_note text default null
)
returns table(payment_id uuid, payment_reference text)
language plpgsql security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  member_row public.members%rowtype;
  category_id uuid;
  transaction_id uuid;
  new_payment_id uuid;
  reference_value text := 'ADEIO-INR-' || upper(substr(extensions.gen_random_uuid()::text, 1, 12));
  allocation_record record;
  allocated_total bigint;
  allocation_count bigint;
  distinct_allocation_count bigint;
  due_row public.contribution_dues%rowtype;
begin
  if not public.is_finance_staff() then
    raise exception 'Accès réservé au personnel financier.' using errcode = '42501';
  end if;
  if p_paid_on is null or p_paid_on > (now() at time zone 'Asia/Kolkata')::date
     or p_amount_inr is null or p_amount_inr <= 0 or p_amount_inr > 1000000000000
     or p_financial_year is null or p_financial_year not between 1900 and 2200
     or p_payment_method not in ('cash', 'online')
     or p_allocations is null or jsonb_typeof(p_allocations) <> 'array' or jsonb_array_length(p_allocations) = 0
     or length(coalesce(p_note, '')) > 500 then
    raise exception 'Les données du paiement sont invalides.' using errcode = '22023';
  end if;

  select coalesce(sum((item ->> 'amount_inr')::bigint), 0), count(*)::bigint,
         count(distinct (item ->> 'due_id')::uuid)::bigint
  into allocated_total, allocation_count, distinct_allocation_count
  from jsonb_array_elements(p_allocations) item;
  if allocated_total <> p_amount_inr or allocation_count <> distinct_allocation_count
     or exists (select 1 from jsonb_array_elements(p_allocations) item where (item ->> 'amount_inr')::bigint <= 0) then
    raise exception 'La somme des affectations doit correspondre exactement au montant reçu, sans doublon.' using errcode = '23514';
  end if;

  select * into member_row
  from public.members
  where id = p_member_id and status in ('active'::public.member_status, 'former'::public.member_status)
  for update;
  if not found then raise exception 'Le membre est introuvable ou ne peut pas recevoir un recouvrement.' using errcode = 'P0002'; end if;

  if member_row.status = 'former'::public.member_status and exists (
    select 1
    from jsonb_array_elements(p_allocations) item
    left join public.contribution_dues d
      on d.id = (item ->> 'due_id')::uuid
     and d.member_id = p_member_id
     and d.currency_code = 'INR'
     and d.period_start >= make_date(p_financial_year, 1, 1)
     and d.period_start < make_date(p_financial_year + 1, 1, 1)
    left join lateral (
      select coalesce(sum(a.amount_inr), 0)::bigint as paid_inr
      from public.contribution_allocations a
      where a.due_id = d.id
    ) paid on true
    where d.id is null
       or d.is_not_concerned
       or d.due_on > p_paid_on
       or d.amount_due_inr <= paid.paid_inr
       or (item ->> 'amount_inr')::bigint > d.amount_due_inr - paid.paid_inr
  ) then
    raise exception 'Un compte archivé peut uniquement régler le solde d’échéances historiques déjà dues.' using errcode = '23514';
  end if;

  select id into category_id from public.transaction_categories
    where name = 'Cotisations' and direction = 'income' and is_active limit 1;
  if category_id is null then
    insert into public.transaction_categories(name, direction) values ('Cotisations', 'income') returning id into category_id;
  end if;

  insert into public.financial_transactions(occurred_on, direction, category_id, label, amount_fcfa, amount_inr,
    currency_code, payment_method, created_by)
  values (p_paid_on, 'income', category_id, 'Cotisation · ' || member_row.member_number || ' · ' || reference_value,
    null, p_amount_inr, 'INR', p_payment_method, auth.uid()) returning id into transaction_id;
  insert into public.contribution_payments(member_id, paid_on, amount_fcfa, amount_inr, currency_code,
    payment_method, financial_transaction_id, note, reference, recorded_by_label, created_by)
  values (p_member_id, p_paid_on, null, p_amount_inr, 'INR', p_payment_method, transaction_id,
    nullif(trim(p_note), ''), reference_value, nullif(auth.jwt() ->> 'email', ''), auth.uid()) returning id into new_payment_id;

  for allocation_record in
    select (item ->> 'due_id')::uuid as due_id, (item ->> 'amount_inr')::bigint as amount_inr
    from jsonb_array_elements(p_allocations) item order by (item ->> 'due_id')::uuid
  loop
    select * into due_row from public.contribution_dues
    where id = allocation_record.due_id and member_id = p_member_id and currency_code = 'INR'
      and period_start >= make_date(p_financial_year, 1, 1)
      and period_start < make_date(p_financial_year + 1, 1, 1)
    for update;
    if not found then raise exception 'Un mois sélectionné ne correspond pas à ce membre, à cette année ou à un plan INR.' using errcode = '23514'; end if;
    if due_row.is_not_concerned then
      raise exception 'Une échéance déclarée non concernée ne peut recevoir aucun paiement.' using errcode = '23514';
    end if;
    if member_row.status = 'former'::public.member_status and p_paid_on > (now() at time zone 'Asia/Kolkata')::date then
      raise exception 'La date réelle du recouvrement ne peut pas être ultérieure à aujourd’hui.' using errcode = '23514';
    end if;
    insert into public.contribution_allocations(payment_id, due_id, member_id, amount_fcfa, amount_inr)
    values (new_payment_id, due_row.id, p_member_id, null, allocation_record.amount_inr);
  end loop;

  update public.financial_transactions set is_published = true, published_at = now() where id = transaction_id;
  return query select new_payment_id, reference_value;
end;
$$;
revoke all on function public.record_contribution_payment_manual(uuid, date, bigint, public.payment_method, integer, jsonb, text) from public, anon;
grant execute on function public.record_contribution_payment_manual(uuid, date, bigint, public.payment_method, integer, jsonb, text) to authenticated;
