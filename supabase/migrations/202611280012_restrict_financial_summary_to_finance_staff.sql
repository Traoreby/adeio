-- Financial totals remain available to finance staff, not member accounts.
-- This keeps the association's published reports available to members while
-- preventing direct RPC calls from exposing the aggregate dashboard values.
create or replace function public.get_financial_summary_inr(p_from date default null, p_to date default null)
returns table(total_income_inr bigint, total_expense_inr bigint, net_balance_inr bigint, transaction_count bigint)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if auth.uid() is null or not public.is_finance_staff() then
    raise exception 'Accès réservé au personnel financier autorisé.'
      using errcode = '42501';
  end if;

  return query
  select
    coalesce(sum(t.amount_inr) filter (where t.direction = 'income'), 0)::bigint,
    coalesce(sum(t.amount_inr) filter (where t.direction = 'expense'), 0)::bigint,
    (coalesce(sum(t.amount_inr) filter (where t.direction = 'income'), 0)
      - coalesce(sum(t.amount_inr) filter (where t.direction = 'expense'), 0))::bigint,
    count(*)::bigint
  from public.financial_transactions t
  where t.is_published
    and t.currency_code = 'INR'
    and (p_from is null or t.occurred_on >= p_from)
    and (p_to is null or t.occurred_on <= p_to);
end;
$$;

revoke all on function public.get_financial_summary_inr(date, date) from public, anon;
grant execute on function public.get_financial_summary_inr(date, date) to authenticated;
