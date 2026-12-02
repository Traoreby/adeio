-- Existing annual payment RPC remains available to its existing callers.
create or replace function public.get_finance_plan_payment_members(p_plan_id uuid, p_member_id uuid default null)
returns table(id uuid, member_number text, first_name text, last_name text, member_status text)
language sql stable security definer set search_path = pg_catalog, public, auth, pg_temp
as $$
  select m.id, m.member_number, m.first_name, m.last_name,
    case when m.status = 'former'::public.member_status then 'archived' else m.status::text end
  from public.members m
  where public.is_finance_staff()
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
        and d.plan_id = p_plan_id
        and d.amount_due_inr > paid.paid_inr
        and (m.status = 'active'::public.member_status or d.due_on <= (now() at time zone 'Asia/Kolkata')::date)
    )
  order by m.last_name, m.first_name, m.member_number
  limit 500;
$$;
revoke all on function public.get_finance_plan_payment_members(uuid, uuid) from public, anon;
grant execute on function public.get_finance_plan_payment_members(uuid, uuid) to authenticated;


-- One receipt and one payment for allocations within an existing plan.
create or replace function public.record_contribution_plan_payment_manual(
  p_member_id uuid,
  p_paid_on date,
  p_amount_inr bigint,
  p_payment_method public.payment_method,
  p_plan_id uuid,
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
     or p_plan_id is null
     or p_payment_method not in ('cash', 'online')
     or p_allocations is null or jsonb_typeof(p_allocations) <> 'array' or jsonb_array_length(p_allocations) not between 1 and 12
     or length(coalesce(p_note, '')) > 500 then
    raise exception 'Les données du paiement sont invalides.' using errcode = '22023';
  end if;
  if not exists (
    select 1 from public.contribution_plans p
    where p.id = p_plan_id and p.currency_code = 'INR'
  ) then
    raise exception 'Le plan INR est introuvable.' using errcode = '22023';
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
     and d.plan_id = p_plan_id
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
      and plan_id = p_plan_id
    for update;
    if not found then raise exception 'Un mois sélectionné ne correspond pas à ce membre ou au plan INR sélectionné.' using errcode = '23514'; end if;
    if due_row.is_not_concerned then
      raise exception 'Une échéance déclarée non concernée ne peut recevoir aucun paiement.' using errcode = '23514';
    end if;
    if not exists (select 1 from public.financial_years fy
      where fy.year = extract(year from due_row.period_start)::integer and fy.is_active) then
      raise exception 'L’année financière d’une échéance n’est pas active.' using errcode = '22023';
    end if;
    if allocation_record.amount_inr > due_row.amount_due_inr -
      (select coalesce(sum(a.amount_inr), 0) from public.contribution_allocations a where a.due_id = due_row.id) then
      raise exception 'Une affectation dépasse le solde restant.' using errcode = '23514';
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
revoke all on function public.record_contribution_plan_payment_manual(uuid, date, bigint, public.payment_method, uuid, jsonb, text) from public, anon;
grant execute on function public.record_contribution_plan_payment_manual(uuid, date, bigint, public.payment_method, uuid, jsonb, text) to authenticated;

-- Staff-only read model shared by plan payment, annual details and dashboard.
create function public.get_finance_plan_due_details(p_plan_id uuid default null, p_member_id uuid default null)
returns table(plan_id uuid, member_id uuid, due_id uuid, period_start date, due_on date,
  month_number integer, month_due_inr bigint, month_paid_inr bigint,
  month_remaining_inr bigint, paid_early_inr bigint, payment_status text)
language sql stable security invoker set search_path = pg_catalog, public, auth, pg_temp
as $$
  select d.plan_id, d.member_id, d.id, d.period_start, d.due_on,
    extract(month from d.period_start)::integer,
    case when d.is_not_concerned then 0 else d.amount_due_inr end,
    case when d.is_not_concerned then 0 else a.paid end,
    case when d.is_not_concerned then 0 else greatest(0, d.amount_due_inr - a.paid) end,
    case when d.is_not_concerned then 0 else a.early end,
    case when d.is_not_concerned then 'not_concerned'
      when a.paid >= d.amount_due_inr and a.early >= d.amount_due_inr then 'paid_early'
      when a.paid >= d.amount_due_inr then 'paid'
      when m.status = 'former' and d.due_on > (now() at time zone 'Asia/Kolkata')::date then 'not_due'
      when d.due_on <= (now() at time zone 'Asia/Kolkata')::date then 'overdue'
      when a.paid > 0 then 'partial'
      else 'unpaid' end
  from public.contribution_dues d
  join public.members m on m.id = d.member_id
  cross join lateral (
    select coalesce(sum(a.amount_inr),0)::bigint paid,
      coalesce(sum(a.amount_inr) filter (where p.paid_on < d.due_on),0)::bigint early
    from public.contribution_allocations a
    join public.contribution_payments p on p.id = a.payment_id and p.currency_code = 'INR'
    where a.due_id = d.id
  ) a
  where public.is_finance_staff() and d.currency_code = 'INR'
    and (p_plan_id is null or d.plan_id = p_plan_id)
    and (p_member_id is null or d.member_id = p_member_id)
  order by d.period_start, d.id;
$$;
revoke all on function public.get_finance_plan_due_details(uuid, uuid) from public, anon;
grant execute on function public.get_finance_plan_due_details(uuid, uuid) to authenticated;

create function public.get_finance_contribution_plan_totals()
returns table(plan_id uuid, expected_inr bigint, collected_inr bigint, remaining_inr bigint,
  due_inr bigint, future_inr bigint, due_remaining_inr bigint, future_remaining_inr bigint,
  paid_early_inr bigint, members_paid bigint, members_with_balance bigint)
language sql stable security invoker set search_path = pg_catalog, public, auth, pg_temp
as $$
  with by_member as (
    select d.plan_id, d.member_id, sum(d.month_due_inr) expected,
      sum(d.month_paid_inr) collected, sum(d.month_remaining_inr) remaining,
      coalesce(sum(d.month_due_inr) filter (where d.due_on <= (now() at time zone 'Asia/Kolkata')::date),0) due_amt,
      coalesce(sum(d.month_due_inr) filter (where d.due_on > (now() at time zone 'Asia/Kolkata')::date),0) future_amt,
      coalesce(sum(d.month_remaining_inr) filter (where d.due_on <= (now() at time zone 'Asia/Kolkata')::date),0) due_balance,
      coalesce(sum(d.month_remaining_inr) filter (where d.due_on > (now() at time zone 'Asia/Kolkata')::date),0) future_balance,
      sum(d.paid_early_inr) early
    from public.get_finance_plan_due_details() d
    where d.payment_status <> 'not_concerned'
    group by d.plan_id, d.member_id
  )
  select b.plan_id, sum(b.expected)::bigint, sum(b.collected)::bigint,
    sum(b.remaining)::bigint, sum(b.due_amt)::bigint, sum(b.future_amt)::bigint,
    sum(b.due_balance)::bigint, sum(b.future_balance)::bigint, sum(b.early)::bigint,
    count(*) filter (where b.remaining = 0), count(*) filter (where b.remaining > 0)
  from by_member b group by b.plan_id;
$$;
revoke all on function public.get_finance_contribution_plan_totals() from public, anon;
grant execute on function public.get_finance_contribution_plan_totals() to authenticated;

-- Keep the annual RPC signature, with the same month grid and richer statuses.
create or replace function public.get_contribution_month_breakdown(p_member_id uuid, p_year integer)
returns table(due_id uuid, month_number integer, month_due_inr bigint, month_paid_inr bigint,
  month_remaining_inr bigint, payment_status text)
language sql stable set search_path = pg_catalog, public, auth, pg_temp
as $$
  select d.due_id, m.month_number, coalesce(d.month_due_inr,0),
    coalesce(d.month_paid_inr,0), coalesce(d.month_remaining_inr,0),
    coalesce(d.payment_status,'not_generated')
  from generate_series(1,12) m(month_number)
  left join public.get_finance_plan_due_details(null,p_member_id) d
    on d.month_number = m.month_number and d.period_start >= make_date(p_year,1,1)
    and d.period_start < make_date(p_year+1,1,1)
  where public.is_finance_staff()
  order by m.month_number;
$$;
