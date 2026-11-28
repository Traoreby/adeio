-- Fix the deferred allocation trigger: payment rows do not have payment_id.
-- Keep both constraint triggers and all existing payment data in place.
create or replace function public.assert_contribution_allocation_total()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $$
declare
  target_payment uuid;
  payment_row public.contribution_payments%rowtype;
  total_allocated bigint;
  previous_payment public.contribution_payments%rowtype;
  previous_total bigint;
begin
  if tg_table_name = 'contribution_payments' then
    if tg_op = 'DELETE' then
      target_payment := old.id;
    else
      target_payment := new.id;
    end if;
  else
    if tg_op = 'DELETE' then
      target_payment := old.payment_id;
    else
      target_payment := new.payment_id;
    end if;
  end if;

  select * into payment_row
  from public.contribution_payments
  where id = target_payment;

  -- A payment deleted in the same transaction no longer needs allocation checks.
  if not found then
    return null;
  end if;

  select coalesce(sum(a.amount_inr), 0)::bigint into total_allocated
  from public.contribution_allocations a
  where a.payment_id = target_payment;

  if payment_row.currency_code = 'INR' and total_allocated <> payment_row.amount_inr then
    raise exception 'La somme des affectations doit être exactement égale au montant reçu.'
      using errcode = '23514';
  end if;

  -- Only allocation UPDATE rows have both OLD.payment_id and NEW.payment_id.
  -- Keep this access inside the table-specific branch so payment trigger rows
  -- (which have no payment_id column) never evaluate it.
  if tg_table_name = 'contribution_allocations' then
    if tg_op = 'UPDATE' then
      if old.payment_id is distinct from new.payment_id then
        select * into previous_payment
        from public.contribution_payments
        where id = old.payment_id;

        select coalesce(sum(a.amount_inr), 0)::bigint into previous_total
        from public.contribution_allocations a
        where a.payment_id = old.payment_id;

        if previous_payment.currency_code = 'INR' and previous_total <> previous_payment.amount_inr then
          raise exception 'La modification laisserait un paiement sans répartition complète.'
            using errcode = '23514';
        end if;
      end if;
    end if;
  end if;

  return null;
end;
$$;

-- Operation details and their evidence are limited to the Treasurer and
-- Super Admin, with the existing MFA requirement encapsulated by this helper.
drop policy if exists transactions_published_or_finance_read on public.financial_transactions;
create policy transactions_published_or_finance_read
  on public.financial_transactions for select to authenticated
  using (public.is_contribution_plan_manager());

drop policy if exists transactions_finance_insert on public.financial_transactions;
create policy transactions_finance_insert
  on public.financial_transactions for insert to authenticated
  with check (public.is_contribution_plan_manager());

drop policy if exists transactions_finance_update on public.financial_transactions;
create policy transactions_finance_update
  on public.financial_transactions for update to authenticated
  using (public.is_contribution_plan_manager())
  with check (public.is_contribution_plan_manager());

drop policy if exists transactions_finance_delete_drafts on public.financial_transactions;
create policy transactions_finance_delete_drafts
  on public.financial_transactions for delete to authenticated
  using (public.is_contribution_plan_manager() and not is_published);

drop policy if exists financial_attachments_finance_only on public.financial_attachments;
create policy financial_attachments_finance_only
  on public.financial_attachments for all to authenticated
  using (public.is_contribution_plan_manager())
  with check (public.is_contribution_plan_manager());

drop policy if exists financial_attachments_finance_read on storage.objects;
create policy financial_attachments_finance_read
  on storage.objects for select to authenticated
  using (bucket_id = 'financial-attachments' and public.is_contribution_plan_manager());

drop policy if exists financial_attachments_finance_insert on storage.objects;
create policy financial_attachments_finance_insert
  on storage.objects for insert to authenticated
  with check (bucket_id = 'financial-attachments' and public.is_contribution_plan_manager());

drop policy if exists financial_attachments_draft_cleanup on storage.objects;
create policy financial_attachments_draft_cleanup
  on storage.objects for delete to authenticated
  using (
    bucket_id = 'financial-attachments'
    and public.is_contribution_plan_manager()
    and exists (
      select 1 from public.financial_transactions t
      where t.id::text = split_part(name, '/', 2)
        and not t.is_published
    )
  );

-- Members may keep seeing association-wide totals without gaining row-level
-- access to the operation ledger through the Data API.
create or replace function public.get_financial_summary_inr(p_from date default null, p_to date default null)
returns table(total_income_inr bigint, total_expense_inr bigint, net_balance_inr bigint, transaction_count bigint)
language plpgsql
stable
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if auth.uid() is null
     or not (public.is_current_member() or public.is_finance_staff()) then
    raise exception 'Accès réservé aux membres connectés et au personnel financier.'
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
