-- A1 regression checks. Run only on a disposable database with the fixtures
-- described below. Every fixture change is rolled back at the end.
-- Required fixtures: at least three INR payments with sufficient remaining
-- eligible dues outside published report periods; Auth actors with treasurer,
-- auditor, super_admin, member and admin roles; and a member linked to an Auth
-- account carrying an admin/finance role.

begin;

-- Preserve role/user fixture IDs before simulating application roles.
create temporary table a1_actor_fixtures(role_name text primary key, user_id uuid not null) on commit drop;
insert into a1_actor_fixtures(role_name, user_id)
select requested.role_name, actor.user_id
from unnest(array['treasurer','auditor','super_admin','member','admin']) requested(role_name)
cross join lateral (
  select r.user_id from public.user_roles r
  where r.role::text = requested.role_name order by r.user_id limit 1
) actor;
grant select on a1_actor_fixtures to authenticated;

-- Check access to the existing RPC paths and ensure they remain SECURITY
-- DEFINER entry points after direct table-write privileges are removed.
do $$
begin
  if not exists (select 1 from pg_proc where oid = 'public.generate_contribution_dues_inr(uuid,integer,date,boolean)'::regprocedure and prosecdef)
     or not has_function_privilege('authenticated', 'public.generate_contribution_dues_inr(uuid,integer,date,boolean)', 'execute') then
    raise exception 'Existing INR due-generation RPC is unavailable or not SECURITY DEFINER';
  end if;
  if not exists (select 1 from pg_proc where oid = 'public.record_contribution_payment_manual(uuid,date,bigint,public.payment_method,integer,jsonb,text)'::regprocedure and prosecdef)
     or not has_function_privilege('authenticated', 'public.record_contribution_payment_manual(uuid,date,bigint,public.payment_method,integer,jsonb,text)', 'execute') then
    raise exception 'Existing payment-recording RPC is unavailable or not SECURITY DEFINER';
  end if;
  if not exists (select 1 from pg_proc where oid = 'public.set_contribution_due_not_concerned(uuid,boolean,text)'::regprocedure and prosecdef)
     or not has_function_privilege('authenticated', 'public.set_contribution_due_not_concerned(uuid,boolean,text)', 'execute') then
    raise exception 'Existing not-concerned RPC is unavailable or not SECURITY DEFINER';
  end if;
end;
$$;

-- RLS/table grants and the direct-write guard must refuse service_role DML.
do $$
begin
  if has_table_privilege('service_role', 'public.contribution_dues', 'INSERT,UPDATE,DELETE,TRUNCATE')
     or has_table_privilege('service_role', 'public.contribution_allocations', 'INSERT,UPDATE,DELETE,TRUNCATE') then
    raise exception 'FAIL: service_role still has direct write privileges on dues/allocations';
  end if;
end;
$$;
set local role authenticated;
do $$
begin
  if has_table_privilege('authenticated', 'public.contribution_dues', 'INSERT,UPDATE,DELETE,TRUNCATE')
     or has_table_privilege('authenticated', 'public.contribution_allocations', 'INSERT,UPDATE,DELETE,TRUNCATE') then
    raise exception 'FAIL: authenticated still has direct write privileges on dues/allocations';
  end if;
end;
$$;

do $$
declare
  v_role_names text[] := array['treasurer', 'auditor', 'super_admin'];
  v_role text;
  v_actor_id uuid;
  v_admin_id uuid;
  v_blocked_member_id uuid;
  v_blocked_member_number text;
  v_payment record;
  v_used_payment_ids uuid[] := array[]::uuid[];
  v_corrected_id uuid;
  v_original_tx_id uuid;
  v_claims jsonb;
  v_allocation_sum bigint;
  v_payment_amount bigint;
  v_reason text := 'A1 SQL regression correction reason';
  v_delete_reason text := 'A1 SQL regression deletion reason';
  v_actor_role text;
  v_has_audit boolean;
begin
  foreach v_role in array v_role_names loop
    select f.user_id into v_actor_id from a1_actor_fixtures f where f.role_name = v_role;
    if v_actor_id is null then raise exception 'Fixture manquant : utilisateur avec rôle %', v_role; end if;
    select case
      when bool_or(r.role::text = 'super_admin') then 'super_admin'
      when bool_or(r.role::text = 'treasurer') then 'treasurer'
      when bool_or(r.role::text = 'auditor') then 'auditor'
      else 'unknown'
    end into v_actor_role
    from public.user_roles r where r.user_id = v_actor_id;

    v_claims := jsonb_build_object('sub', v_actor_id::text, 'role', 'authenticated', 'aal', 'aal2');
    perform set_config('request.jwt.claims', v_claims::text, true);
    perform set_config('request.jwt.claim.sub', v_actor_id::text, true);
    perform set_config('request.jwt.claim.role', 'authenticated', true);

    select p.id, p.member_id, p.paid_on, p.amount_inr, p.payment_method, p.note,
           p.financial_transaction_id
      into v_payment
    from public.contribution_payments p
    where p.currency_code = 'INR'
      and not (p.id = any(v_used_payment_ids))
      and not exists (
        select 1 from public.financial_reports report
        where report.published_at is not null
          and p.paid_on between report.period_start and report.period_end
      )
      and p.amount_inr <= coalesce((
        select sum(greatest(0, d.amount_due_inr - coalesce((
          select sum(a.amount_inr) from public.contribution_allocations a
          where a.due_id = d.id and a.payment_id <> p.id
        ), 0)))
        from public.contribution_dues d
        where d.member_id = p.member_id and d.currency_code = 'INR'
          and not d.is_not_concerned
      ), 0)
    order by p.paid_on, p.id
    limit 1;
    if v_payment.id is null then
      raise exception 'Fixture manquant : paiement INR sans bilan publié et avec échéances disponibles (%).', v_role;
    end if;
    v_used_payment_ids := array_append(v_used_payment_ids, v_payment.id);

    -- Direct writes as a finance user must be denied even though read access remains.
    begin
      update public.contribution_dues set not_concerned_reason = 'direct write test'
      where id = (select d.id from public.contribution_dues d where d.member_id = v_payment.member_id limit 1);
      raise exception 'FAIL: % direct due UPDATE was not denied', v_role;
    exception when insufficient_privilege then null;
    end;
    begin
      delete from public.contribution_allocations where payment_id = v_payment.id;
      raise exception 'FAIL: % direct allocation DELETE was not denied', v_role;
    exception when insufficient_privilege then null;
    end;

    select c.payment_id into v_corrected_id
    from public.correct_contribution_payment(
      v_payment.id, v_payment.paid_on, v_payment.amount_inr,
      v_payment.payment_method, v_payment.note, v_reason
    ) c;
    if v_corrected_id is distinct from v_payment.id then raise exception 'FAIL: payment identity changed during correction'; end if;

    select p.amount_inr, coalesce(sum(a.amount_inr), 0)::bigint
      into v_payment_amount, v_allocation_sum
    from public.contribution_payments p
    left join public.contribution_allocations a on a.payment_id = p.id
    where p.id = v_corrected_id group by p.amount_inr;
    if v_payment_amount is null or v_allocation_sum <> v_payment_amount then
      raise exception 'FAIL: allocations do not equal corrected payment for %', v_role;
    end if;
    if exists (
      select 1 from public.contribution_allocations a
      join public.contribution_dues d on d.id = a.due_id
      where a.payment_id = v_corrected_id
        and (a.amount_inr > d.amount_due_inr or d.is_not_concerned)
    ) then raise exception 'FAIL: allocation exceeds or targets a non-concerned due after correction'; end if;
    if exists (
      select 1 from public.contribution_dues d
      left join public.contribution_allocations a on a.due_id = d.id
      where d.member_id = v_payment.member_id and d.currency_code = 'INR'
      group by d.id, d.amount_due_inr
      having coalesce(sum(a.amount_inr), 0) > d.amount_due_inr
    ) then raise exception 'FAIL: aggregate allocations exceed an INR due after correction'; end if;
    if exists (
      select 1
      from public.contribution_allocations later_allocation
      join public.contribution_dues later_due on later_due.id = later_allocation.due_id
      join public.contribution_dues earlier_due on earlier_due.member_id = later_due.member_id
        and earlier_due.currency_code = 'INR' and not earlier_due.is_not_concerned
        and (earlier_due.due_on, earlier_due.period_start, earlier_due.id)
          < (later_due.due_on, later_due.period_start, later_due.id)
      where later_allocation.payment_id = v_corrected_id
        and coalesce((select sum(a.amount_inr) from public.contribution_allocations a where a.due_id = earlier_due.id), 0)
          < earlier_due.amount_due_inr
        and not exists (select 1 from public.contribution_allocations own where own.payment_id = v_corrected_id and own.due_id = earlier_due.id)
    ) then raise exception 'FAIL: correction did not allocate to the oldest outstanding due first'; end if;

    -- Inspect audit rows as Super Admin; the entries must still name the actual actor.
    select f.user_id into v_admin_id from a1_actor_fixtures f where f.role_name = 'super_admin';
    v_claims := jsonb_build_object('sub', v_admin_id::text, 'role', 'authenticated', 'aal', 'aal2');
    perform set_config('request.jwt.claims', v_claims::text, true);
    perform set_config('request.jwt.claim.sub', v_admin_id::text, true);
    select exists (
      select 1 from public.audit_log a
      where a.actor_id = v_actor_id and a.target_table = 'contribution_payments'
        and a.target_id = v_corrected_id::text
        and a.before_value ->> '__correction_reason' = v_reason
        and a.before_value ->> '__correction_actor_role' = v_actor_role
        and a.after_value ->> '__correction_reason' = v_reason
        and a.after_value ->> '__correction_actor_role' = v_actor_role
        and a.before_value ? 'amount_inr' and a.after_value ? 'amount_inr'
    ) into v_has_audit;
    if not v_has_audit then raise exception 'FAIL: before/after, actor and reason missing from audit for %', v_role; end if;

    -- Restore the user context and delete the corrected payment.
    v_claims := jsonb_build_object('sub', v_actor_id::text, 'role', 'authenticated', 'aal', 'aal2');
    perform set_config('request.jwt.claims', v_claims::text, true);
    perform set_config('request.jwt.claim.sub', v_actor_id::text, true);
    perform public.delete_contribution_payment(v_corrected_id, v_delete_reason);
    if exists (select 1 from public.contribution_payments p where p.id = v_corrected_id) then
      raise exception 'FAIL: payment still exists after delete for %', v_role;
    end if;
    select (a.before_value ->> 'financial_transaction_id')::uuid into v_original_tx_id
    from public.audit_log a
    where a.actor_id = v_actor_id and a.target_table = 'contribution_payments'
      and a.target_id = v_corrected_id::text and a.action = 'DELETE'
      and a.before_value ->> '__correction_reason' = v_delete_reason
    order by a.created_at desc limit 1;
    if v_original_tx_id is null or not exists (
      select 1 from public.financial_transactions t
      where t.correction_of = v_original_tx_id and t.is_published and t.direction = 'expense'
    ) then raise exception 'FAIL: delete did not preserve a linked published reversal for %', v_role; end if;
  end loop;

  -- Member and simple Admin are rejected before payment existence is checked.
  foreach v_role in array array['member', 'admin'] loop
    select f.user_id into v_actor_id from a1_actor_fixtures f where f.role_name = v_role;
    if v_actor_id is null then raise exception 'Fixture manquant : utilisateur avec rôle %', v_role; end if;
    v_claims := jsonb_build_object('sub', v_actor_id::text, 'role', 'authenticated', 'aal', 'aal2');
    perform set_config('request.jwt.claims', v_claims::text, true);
    perform set_config('request.jwt.claim.sub', v_actor_id::text, true);
    begin
      perform * from public.correct_contribution_payment(extensions.gen_random_uuid(), current_date, 1, 'cash', null, v_reason);
      raise exception 'FAIL: role % was allowed to correct a payment', v_role;
    exception when insufficient_privilege then null;
    end;
    begin
      perform public.delete_contribution_payment(extensions.gen_random_uuid(), v_delete_reason);
      raise exception 'FAIL: role % was allowed to delete a payment', v_role;
    exception when insufficient_privilege then null;
    end;
  end loop;

  -- A Super Admin may not prepare deletion of a member whose linked Auth account
  -- carries an administrative/finance role. The check runs before unlinking.
  select f.user_id into v_admin_id from a1_actor_fixtures f where f.role_name = 'super_admin';
  select m.id, m.member_number into v_blocked_member_id, v_blocked_member_number
  from public.members m
  join public.user_roles r on r.user_id = m.user_id
  where r.role::text in ('admin', 'super_admin', 'treasurer', 'auditor')
    and m.user_id <> v_admin_id
  order by m.id limit 1;
  if v_blocked_member_id is null then raise exception 'Fixture manquant : membre lié à un compte avec rôle administratif/financier'; end if;
  v_claims := jsonb_build_object('sub', v_admin_id::text, 'role', 'authenticated', 'aal', 'aal2');
  perform set_config('request.jwt.claims', v_claims::text, true);
  perform set_config('request.jwt.claim.sub', v_admin_id::text, true);
  begin
    perform * from public.prepare_member_permanent_deletion(v_blocked_member_id, v_blocked_member_number);
    raise exception 'FAIL: deletion prep accepted an Auth account with an administrative/finance role';
  exception when check_violation then
    if sqlerrm not like 'Le compte lié porte un rôle administratif ou financier%' then raise; end if;
  end;
end;
$$;

rollback;
