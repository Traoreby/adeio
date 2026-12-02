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
insert into public.members(id,member_number,first_name,last_name,joined_year,status)
values ('a2000000-0000-4000-8000-000000000020','ADEIO-2026-A2T1','A2','Fixture',2026,'active');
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
do $$
begin
  perform set_config('request.jwt.claims',jsonb_build_object('sub',(select user_id from a2_test_users where role_name='treasurer'),'role','authenticated','aal','aal2')::text,true);
  perform pg_temp.assert_rejected(
    'select public.cancel_financial_transaction(''a2000000-0000-4000-8000-000000000021'',''Motif paiement A2 assez long'')','55000');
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
  perform public.withdraw_financial_report('a2000000-0000-4000-8000-000000000023','Retrait test A2 suffisamment motivé');
  perform public.cancel_financial_transaction('a2000000-0000-4000-8000-000000000022','Motif après retrait A2 assez long');
end;
$$;

-- Each current finance role can invoke every operation RPC; signed totals reconcile.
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
      select reversal_id,replacement_id into reverse_id,replacement_id
      from public.correct_financial_transaction(test_row.transaction_id,'Motif de correction A2 suffisamment long',
        date '2026-02-02',(select id from public.transaction_categories where name='A2 test income'),
        'A2 opération corrigée',2,500,2500,'online');
      if not exists(select 1 from public.financial_transactions where id=reverse_id and correction_of=test_row.transaction_id and correction_kind='reversal')
        or not exists(select 1 from public.financial_transactions where id=replacement_id and correction_of=test_row.transaction_id and correction_kind='replacement') then
        raise exception 'Correction pair or parent links are invalid.';
      end if;
      if (select sum(case direction when 'income' then amount_inr else -amount_inr end) from public.financial_transactions where id=test_row.transaction_id or correction_of=test_row.transaction_id) <> 2500 then
        raise exception 'Corrected signed total does not equal replacement amount.';
      end if;
    else
      perform public.delete_financial_transaction(test_row.transaction_id,'Motif de suppression A2 suffisamment long');
      if exists(select 1 from public.financial_transactions where id=test_row.transaction_id) then raise exception 'Delete RPC left the operation.'; end if;
      if not exists(select 1 from public.audit_log where target_table='financial_transactions' and target_id=test_row.transaction_id::text and after_value->>'__deleted'='true') then
        raise exception 'Delete tombstone is missing from audit_log.';
      end if;
    end if;
  end loop;
end;
$$;

-- A member and a simple admin are refused for each correction RPC.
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
        else format('select public.delete_financial_transaction(%L::uuid,%L)',test_row.transaction_id,'Motif de test refusé suffisamment long')
      end;
      perform pg_temp.assert_rejected(sql_text,'42501');
    end loop;
  end loop;
end;
$$;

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
    or not has_function_privilege('authenticated','public.delete_financial_transaction(uuid,text)','EXECUTE') then
    raise exception 'Authenticated lacks expected execute grants for A2 RPCs.';
  end if;
end;
$$;

rollback;
