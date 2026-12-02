-- A2 financial transaction corrections. Run only on a disposable Supabase test project.
-- All fixtures and mutations are rolled back at the end of this file.
begin;

create temporary table a2_test_users(role_name text primary key, user_id uuid not null) on commit drop;
insert into a2_test_users values
  ('treasurer','a2000000-0000-4000-8000-000000000001'),
  ('auditor','a2000000-0000-4000-8000-000000000002'),
  ('super_admin','a2000000-0000-4000-8000-000000000003'),
  ('member','a2000000-0000-4000-8000-000000000004'),
  ('admin','a2000000-0000-4000-8000-000000000005');

-- The fixture Auth users are isolated by this transaction and are not production accounts.
insert into auth.users(id,aud,role,email,encrypted_password,raw_app_meta_data,raw_user_meta_data,created_at,updated_at)
select user_id,'authenticated','authenticated',role_name||'@a2.test','', '{}'::jsonb,'{}'::jsonb,now(),now()
from a2_test_users;
insert into public.profiles(user_id,display_name,mfa_enabled)
select user_id,'A2 test '||role_name,false from a2_test_users
on conflict(user_id) do update set mfa_enabled=false;
insert into public.user_roles(user_id,role)
select user_id,role_name::public.app_role from a2_test_users
on conflict do nothing;

insert into public.transaction_categories(name,direction,is_active)
values ('A2 test income','income',true),('A2 test expense','expense',true)
on conflict(name) do update set is_active=true;

create temporary table a2_test_transactions(
  role_name text not null,
  action_name text not null,
  transaction_id uuid not null,
  primary key(role_name,action_name)
) on commit drop;

grant select on a2_test_users, a2_test_transactions to authenticated, service_role;

create or replace function pg_temp.assert_rejected(statement text, expected_state text)
returns void language plpgsql as $$
declare actual_state text;
begin
  begin
    execute statement;
  exception when others then
    get stacked diagnostics actual_state = returned_sqlstate;
  end;
  if actual_state is distinct from expected_state then
    raise exception 'Expected SQLSTATE %, got % for: %',expected_state,coalesce(actual_state,'success'),statement;
  end if;
end;
$$;

do $$
declare
  test_user record;
  action_name text;
  new_id uuid;
  income_category uuid;
begin
  select id into income_category from public.transaction_categories where name='A2 test income';
  for test_user in select * from a2_test_users where role_name in ('treasurer','auditor','super_admin') loop
    foreach action_name in array array['cancel','correct','delete'] loop
      insert into public.financial_transactions(
        occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,
        payment_method,is_published,published_at,created_by
      ) values (
        date '2026-02-01','income',income_category,'A2 fixture '||test_user.role_name||' '||action_name,
        null,1000,'INR','online',true,now(),test_user.user_id
      ) returning id into new_id;
      insert into a2_test_transactions values(test_user.role_name,action_name,new_id);
    end loop;
  end loop;
end;
$$;

-- Payment-origin operations are immutable through the operation RPCs.
insert into public.members(id,member_number,first_name,last_name,joined_year,exit_year,status)
values ('a2000000-0000-4000-8000-000000000020','ADEIO-2026-A2T1','A2','Fixture',2026,2200,'active');
insert into public.financial_transactions(
  id,occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,payment_method,is_published,published_at
) values (
  'a2000000-0000-4000-8000-000000000021',date '2026-03-10','income',
  (select id from public.transaction_categories where name='A2 test income'),'A2 payment-linked fixture',
  null,700,'INR','online',true,now()
);
insert into public.contribution_payments(
  member_id,paid_on,amount_fcfa,amount_inr,currency_code,payment_method,financial_transaction_id,reference
) values (
  'a2000000-0000-4000-8000-000000000020',date '2026-03-10',null,700,'INR','online',
  'a2000000-0000-4000-8000-000000000021','A2-TEST-PAYMENT'
);
-- Complete allocation fixture; validate deferred constraints before ROLLBACK.
select set_config('request.jwt.claims',jsonb_build_object('sub',(select user_id from a2_test_users where role_name='super_admin'),'role','authenticated','aal','aal2')::text,true);
insert into public.executive_terms(id,title,starts_on,ends_on,is_current)
values('a2000000-0000-4000-8000-000000000060','A2 historical dues','1997-01-01','1997-12-31',false);
do $$ declare v_plan uuid; v_due uuid; begin
 v_plan:=public.create_contribution_plan_for_term('a2000000-0000-4000-8000-000000000060',700);
 insert into public.contribution_dues(member_id,plan_id,period_start,period_end,due_on,amount_due_fcfa,amount_due_inr,currency_code)
 values('a2000000-0000-4000-8000-000000000020',v_plan,'1997-01-01','1997-01-31','1997-01-31',null,700,'INR') returning id into v_due;
 insert into public.contribution_allocations(payment_id,due_id,member_id,amount_fcfa,amount_inr)
 select p.id,v_due,p.member_id,null,700 from public.contribution_payments p where p.financial_transaction_id='a2000000-0000-4000-8000-000000000021';
end $$;

do $$
begin
  perform set_config('request.jwt.claims',jsonb_build_object('sub',(select user_id from a2_test_users where role_name='treasurer'),'role','authenticated','aal','aal2')::text,true);
  perform pg_temp.assert_rejected(
    'select public.cancel_financial_transaction(''a2000000-0000-4000-8000-000000000021'',''Motif paiement A2 assez long'')','55000');
  perform pg_temp.assert_rejected(
    'select public.delete_financial_transaction(''a2000000-0000-4000-8000-000000000021'',''Motif paiement A2 assez long'',array[''a2000000-0000-4000-8000-000000000021''::uuid])','55000');
end;
$$;

-- A published report blocks operations in its date range; withdrawing it
-- removes that blocker without altering the transaction.
insert into public.financial_transactions(
  id,occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,payment_method,is_published,published_at
) values (
  'a2000000-0000-4000-8000-000000000022',date '2026-04-15','income',
  (select id from public.transaction_categories where name='A2 test income'),'A2 report-period fixture',
  null,900,'INR','online',true,now()
);
insert into public.financial_reports(id,title,period_start,period_end,summary,storage_path,file_name,mime_type,published_at,created_by,status,report_data)
values ('a2000000-0000-4000-8000-000000000023','A2 test report',date '2026-04-01',date '2026-04-30','A2 test','a2-test/report.pdf','report.pdf','application/pdf',null,
  (select user_id from a2_test_users where role_name='treasurer'),'draft','{}'::jsonb)
;
do $$
declare actor_id uuid;
begin
  actor_id:=(select user_id from a2_test_users where role_name='treasurer');
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor_id,'role','authenticated','aal','aal2')::text,true);
  perform public.publish_financial_report('a2000000-0000-4000-8000-000000000023',date '2026-04-01',date '2026-04-30','{}'::jsonb);
  perform pg_temp.assert_rejected(
    'select public.cancel_financial_transaction(''a2000000-0000-4000-8000-000000000022'',''Motif bilan A2 assez long'')','55000');
  perform pg_temp.assert_rejected(
    'select public.delete_financial_transaction(''a2000000-0000-4000-8000-000000000022'',''Motif bilan A2 assez long'',array[''a2000000-0000-4000-8000-000000000022''::uuid])','55000');
  perform public.withdraw_financial_report('a2000000-0000-4000-8000-000000000023','Retrait test A2 suffisamment motivé');
  perform public.cancel_financial_transaction('a2000000-0000-4000-8000-000000000022','Motif après retrait A2 assez long');
end;
$$;

-- Each current finance role can invoke every operation RPC; signed totals reconcile.
set local role authenticated;
do $$
declare test_row record; actor_id uuid; reverse_id uuid; replacement_id uuid; result_id uuid;
begin
  for test_row in select * from a2_test_transactions order by role_name,action_name loop
    select user_id into actor_id from a2_test_users where role_name=test_row.role_name;
    perform set_config('request.jwt.claims',jsonb_build_object('sub',actor_id,'role','authenticated','aal','aal2','email',test_row.role_name||'@a2.test')::text,true);
    if test_row.action_name='cancel' then
      result_id:=public.cancel_financial_transaction(test_row.transaction_id,'Motif de test A2 suffisamment long');
      if not exists(select 1 from public.financial_transactions where id=result_id and correction_of=test_row.transaction_id and correction_kind='reversal') then
        raise exception 'Cancellation did not create its linked reversal.';
      end if;
      if (select sum(case direction when 'income' then amount_inr else -amount_inr end) from public.financial_transactions where id=test_row.transaction_id or correction_of=test_row.transaction_id) <> 0 then
        raise exception 'Cancellation signed total is not zero.';
      end if;
    elsif test_row.action_name='correct' then
      select result.reversal_id,result.replacement_id into reverse_id,replacement_id
      from public.correct_financial_transaction(test_row.transaction_id,'Motif de correction A2 suffisamment long',
        date '2026-02-02',(select id from public.transaction_categories where name='A2 test income'),
        'A2 opération corrigée',2,500,2500,'online') as result;
      if not exists(select 1 from public.financial_transactions where id=reverse_id and correction_of=test_row.transaction_id and correction_kind='reversal')
        or not exists(select 1 from public.financial_transactions where id=replacement_id and correction_of=test_row.transaction_id and correction_kind='replacement') then
        raise exception 'Correction pair or parent links are invalid.';
      end if;
      if (select sum(case direction when 'income' then amount_inr else -amount_inr end) from public.financial_transactions where id=test_row.transaction_id or correction_of=test_row.transaction_id) <> 2500 then
        raise exception 'Corrected signed total does not equal replacement amount.';
      end if;
    else
      perform public.delete_financial_transaction(test_row.transaction_id,'Motif de suppression A2 suffisamment long',array[test_row.transaction_id]);
      if exists(select 1 from public.financial_transactions where id=test_row.transaction_id) then raise exception 'Delete RPC left the operation.'; end if;
      -- Audit is checked after RESET ROLE; treasurer has no audit-read grant.
    end if;
  end loop;
end;
$$;

reset role;

-- A correction added after the UI preview invalidates that preview; neither the
-- root nor its descendant is removed until the exact confirmed set is supplied.
insert into public.financial_transactions(
  id,occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,payment_method,is_published,published_at
) values (
  'a2000000-0000-4000-8000-000000000031',date '2026-05-10','income',
  (select id from public.transaction_categories where name='A2 test income'),'A2 preview-race fixture',null,333,'INR','online',true,now()
);
do $$
declare reversal_id uuid; deleted_count integer; v_actor_id uuid;
begin
  v_actor_id := (select user_id from a2_test_users where role_name='treasurer');
  perform set_config('request.jwt.claims',jsonb_build_object('sub',v_actor_id,'role','authenticated','aal','aal2')::text,true);
  reversal_id := public.cancel_financial_transaction('a2000000-0000-4000-8000-000000000031','Motif test aperçu A2 suffisamment long');
  perform pg_temp.assert_rejected(
    'select public.delete_financial_transaction(''a2000000-0000-4000-8000-000000000031'',''Motif suppression aperçu A2 suffisamment long'',array[''a2000000-0000-4000-8000-000000000031''::uuid])',
    '40001');
  if not exists(select 1 from public.financial_transactions where id='a2000000-0000-4000-8000-000000000031')
    or not exists(select 1 from public.financial_transactions where id=reversal_id) then
    raise exception 'A stale preview deleted part of the correction chain.';
  end if;
  deleted_count := public.delete_financial_transaction(
    'a2000000-0000-4000-8000-000000000031','Motif suppression chaîne A2 suffisamment long',
    array['a2000000-0000-4000-8000-000000000031'::uuid,reversal_id]);
  if deleted_count <> 2 or exists(select 1 from public.financial_transactions where id in ('a2000000-0000-4000-8000-000000000031',reversal_id)) then
    raise exception 'The exact previewed chain was not fully removed.';
  end if;
  if not exists(select 1 from public.audit_log where target_table='financial_transactions'
    and actor_id=v_actor_id and before_value->>'__correction_reason'='Motif suppression chaîne A2 suffisamment long'
    and after_value->>'__deleted'='true') then
    raise exception 'The deleted chain reason or author is missing from audit_log.';
  end if;
end;
$$;

-- A member and a simple admin are refused for each correction RPC.
set local role authenticated;
do $$
declare test_row record; actor_id uuid; sql_text text;
begin
  for test_row in select * from a2_test_transactions where role_name='treasurer' loop
    foreach actor_id in array array[
      (select user_id from a2_test_users where role_name='member'),
      (select user_id from a2_test_users where role_name='admin')
    ] loop
      perform set_config('request.jwt.claims',jsonb_build_object('sub',actor_id,'role','authenticated','aal','aal2')::text,true);
      sql_text:=case test_row.action_name
        when 'cancel' then format('select public.cancel_financial_transaction(%L::uuid,%L)',test_row.transaction_id,'Motif de test refusé suffisamment long')
        when 'correct' then format('select * from public.correct_financial_transaction(%L::uuid,%L,current_date,(select id from public.transaction_categories where name=%L),%L,1,1,1,%L::public.payment_method)',
          test_row.transaction_id,'Motif de test refusé suffisamment long','A2 test income','test','online')
        else format('select public.delete_financial_transaction(%L::uuid,%L,array[%L::uuid])',test_row.transaction_id,'Motif de test refusé suffisamment long',test_row.transaction_id)
      end;
      perform pg_temp.assert_rejected(sql_text,'42501');
    end loop;
  end loop;
end;
$$;

reset role;

-- SQL Editor context (no authenticated actor) must also be blocked.
select set_config('request.jwt.claims','{}',true);
do $$
declare target_id uuid := (select transaction_id from a2_test_transactions where role_name='treasurer' and action_name='cancel');
begin
  perform pg_temp.assert_rejected(format('update public.financial_transactions set label=%L where id=%L','direct editor update',target_id),'55000');
  perform pg_temp.assert_rejected(format('delete from public.financial_transactions where id=%L',target_id),'55000');
end;
$$;

-- Published DML remains denied for service_role and for authenticated finance users.
set local role service_role;
do $$
declare target_id uuid := (select transaction_id from a2_test_transactions where role_name='treasurer' and action_name='cancel');
begin
  perform pg_temp.assert_rejected(format('update public.financial_transactions set label=%L where id=%L','direct service update',target_id),'55000');
  perform pg_temp.assert_rejected(format('delete from public.financial_transactions where id=%L',target_id),'55000');
end;
$$;
reset role;

set local role authenticated;
select set_config('request.jwt.claims',jsonb_build_object('sub',(select user_id from a2_test_users where role_name='treasurer'),'role','authenticated','aal','aal2')::text,true);
do $$
declare target_id uuid := (select transaction_id from a2_test_transactions where role_name='treasurer' and action_name='cancel');
begin
  perform pg_temp.assert_rejected(format('update public.financial_transactions set label=%L where id=%L','direct finance update',target_id),'55000');
  perform pg_temp.assert_rejected(format('delete from public.financial_transactions where id=%L',target_id),'55000');
end;
$$;
reset role;

-- Verify before/after snapshots, author and reason on corrected rows.
do $$ begin
  if exists(select 1 from a2_test_transactions fixture join a2_test_users actor using(role_name)
    where fixture.action_name='delete' and not exists(select 1 from public.audit_log a
      where a.target_table='financial_transactions' and a.target_id=fixture.transaction_id::text
        and a.actor_id=actor.user_id and a.before_value is not null and a.after_value->>'__deleted'='true')) then
    raise exception 'An authorized role deletion is missing its before snapshot, author or tombstone.';
  end if;
end $$;
do $$
begin
  if not exists(select 1 from public.audit_log where target_table='financial_transactions'
    and before_value->>'__correction_reason'='Motif de correction A2 suffisamment long'
    and after_value->>'__financial_transaction_action'='correct'
    and actor_id=(select user_id from a2_test_users where role_name='super_admin')) then
    raise exception 'A2 correction audit snapshot, author, or reason is missing.';
  end if;
end;
$$;

-- Validate effective grants for the three intended roles.
do $$
begin
  if not has_function_privilege('authenticated','public.cancel_financial_transaction(uuid,text)','EXECUTE')
    or not has_function_privilege('authenticated','public.correct_financial_transaction(uuid,text,date,uuid,text,numeric,numeric,bigint,public.payment_method)','EXECUTE')
    or not has_function_privilege('authenticated','public.delete_financial_transaction(uuid,text,uuid[])','EXECUTE') then
    raise exception 'Authenticated lacks expected execute grants for A2 RPCs.';
  end if;
end;
$$;

set constraints all immediate;
rollback;
