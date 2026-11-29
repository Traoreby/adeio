-- Central reference for selectable financial years. Existing INR years are
-- seeded without rewriting or converting any historical financial data.
create table if not exists public.financial_years (
  year integer primary key check (year between 1900 and 2200),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  created_by uuid references auth.users(id) on delete set null,
  updated_at timestamptz not null default now(),
  updated_by uuid references auth.users(id) on delete set null
);

alter table public.financial_years enable row level security;

drop policy if exists financial_years_finance_read on public.financial_years;
create policy financial_years_finance_read on public.financial_years
  for select to authenticated using (public.is_finance_staff());

drop policy if exists financial_years_super_admin_insert on public.financial_years;
create policy financial_years_super_admin_insert on public.financial_years
  for insert to authenticated with check (public.is_super_admin());

drop policy if exists financial_years_super_admin_update on public.financial_years;
create policy financial_years_super_admin_update on public.financial_years
  for update to authenticated using (public.is_super_admin()) with check (public.is_super_admin());

grant select, insert, update on public.financial_years to authenticated;
revoke delete on public.financial_years from public, anon, authenticated;

with referenced_years as (
  select extract(year from d.period_start)::integer as year
  from public.contribution_dues d where d.currency_code = 'INR'
  union
  select extract(year from p.paid_on)::integer
  from public.contribution_payments p where p.currency_code = 'INR'
  union
  select extract(year from t.occurred_on)::integer
  from public.financial_transactions t where t.currency_code = 'INR'
  union
  select years.year_value
  from public.contribution_plans p
  cross join lateral generate_series(
    extract(year from p.starts_on)::integer,
    extract(year from coalesce(p.ends_on, p.starts_on))::integer
  ) as years(year_value)
  where p.currency_code = 'INR'
  union
  select extract(year from (now() at time zone 'Asia/Kolkata'))::integer
)
insert into public.financial_years(year, is_active)
select year, true from referenced_years where year between 1900 and 2200
on conflict (year) do nothing;

-- Keep the existing payment RPC behavior and permissions while enforcing the
-- active financial-year reference for direct authenticated RPC calls too.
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
  if not exists (
    select 1 from public.financial_years fy
    where fy.year = p_financial_year and fy.is_active
  ) then
    raise exception 'L’année financière n’existe pas ou n’est pas active.' using errcode = '22023';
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
