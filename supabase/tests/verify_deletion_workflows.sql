-- INDEPENDENT DISPOSABLE SUPABASE ONLY. Requires migrations through 00500.
-- SQL test fixtures only: no Auth admin API, no actual Storage files. All ROLLBACK.
-- Sequential stale-preview/lease tests below are not a two-connection load test.
-- Independently: hold a claimed operation in session A, claim it in session B,
-- expect 55P03 after A commits; then let its lease expire and verify B can resume.
-- External test: fail Storage/Auth requests on a disposable account after the
-- SQL checkpoint, resume with the SAME operation ID and verify all targets.
begin;
set local request.jwt.claims = '{}';
create function pg_temp.assert_true(p_value boolean,p_message text) returns void language plpgsql as $$
begin if p_value is distinct from true then raise exception '%',p_message; end if; end $$;
create function pg_temp.assert_rejected(p_sql text,p_state text) returns void language plpgsql as $$
declare v_state text; begin
  begin execute p_sql; exception when others then get stacked diagnostics v_state=returned_sqlstate; end;
  if v_state is distinct from p_state then raise exception 'Expected %, got %: %',p_state,coalesce(v_state,'success'),p_sql; end if;
end $$;

insert into auth.users(id,aud,role,email,encrypted_password,raw_app_meta_data,raw_user_meta_data,created_at,updated_at) values
 ('bc000000-0000-4000-8000-000000000001','authenticated','authenticated','bc-owner@test.invalid','','{}','{}',now(),now()),
 ('bc000000-0000-4000-8000-000000000002','authenticated','authenticated','bc-treasurer@test.invalid','','{}','{}',now(),now()),
 ('bc000000-0000-4000-8000-000000000003','authenticated','authenticated','bc-member@test.invalid','','{}','{}',now(),now()),
 ('bc000000-0000-4000-8000-000000000004','authenticated','authenticated','bc-admin@test.invalid','','{}','{}',now(),now()),
 ('bc000000-0000-4000-8000-000000000005','authenticated','authenticated','bc-auditor@test.invalid','','{}','{}',now(),now());
update public.profiles set mfa_enabled=false where user_id in (
 'bc000000-0000-4000-8000-000000000001','bc000000-0000-4000-8000-000000000002',
 'bc000000-0000-4000-8000-000000000003','bc000000-0000-4000-8000-000000000004','bc000000-0000-4000-8000-000000000005');
insert into public.user_roles(user_id,role) values
 ('bc000000-0000-4000-8000-000000000001','super_admin'),('bc000000-0000-4000-8000-000000000002','treasurer'),
 ('bc000000-0000-4000-8000-000000000004','admin'),('bc000000-0000-4000-8000-000000000005','auditor');
set local request.jwt.claims = '{"sub":"bc000000-0000-4000-8000-000000000001","role":"authenticated","aal":"aal2"}';
insert into public.executive_terms(id,title,starts_on,ends_on,is_current) values
 ('bc000000-0000-4000-8000-000000000011','BC empty','1998-01-01','1998-12-31',false),
 ('bc000000-0000-4000-8000-000000000012','BC history','1999-01-01','1999-12-31',false),
 ('bc000000-0000-4000-8000-000000000013','BC direct guard','2000-01-01','2000-12-31',false),
 ('bc000000-0000-4000-8000-000000000014','BC future','2198-01-01','2198-12-31',false),
 ('bc000000-0000-4000-8000-000000000015','BC active',date_trunc('year',current_date)::date,(date_trunc('year',current_date)+interval '1 year - 1 day')::date,true);
create temporary table bc_state(key text primary key,value uuid) on commit drop;
grant select,insert,update on bc_state to authenticated;
insert into bc_state values
 ('empty_plan',public.create_contribution_plan_for_term('bc000000-0000-4000-8000-000000000011',700)),
 ('history_plan',public.create_contribution_plan_for_term('bc000000-0000-4000-8000-000000000012',700));
-- Complete valid active cycle, no reliance on a missing onboarding exception.
insert into public.members(id,user_id,member_number,first_name,last_name,joined_year,exit_year,status) values
 ('bc000000-0000-4000-8000-000000000021','bc000000-0000-4000-8000-000000000002','ADEIO-2026-BC01','Finance','Protected',2026,2200,'active'),
 ('bc000000-0000-4000-8000-000000000022',null,'ADEIO-2026-BC02','Alice','Keep',2026,2200,'active'),
 ('bc000000-0000-4000-8000-000000000023',null,'ADEIO-2026-BC03','Bob','Delete',2026,2200,'active'),
 ('bc000000-0000-4000-8000-000000000024',null,'ADEIO-2026-BC04','Changed','Preview',2026,2200,'active'),
 ('bc000000-0000-4000-8000-000000000025','bc000000-0000-4000-8000-000000000003','ADEIO-2026-BC05','Pending','Auth',2026,2200,'active');
insert into public.contribution_dues(member_id,plan_id,period_start,period_end,due_on,amount_due_fcfa,amount_due_inr,currency_code)
 select m.id,b.value,'1999-01-01','1999-01-31','1999-01-31',null,700,'INR'
 from public.members m cross join bc_state b where b.key='history_plan' and m.id in (
 'bc000000-0000-4000-8000-000000000021','bc000000-0000-4000-8000-000000000022','bc000000-0000-4000-8000-000000000023');

-- Real payment/partial allocation and an A1-style corrected receipt chain.
insert into public.financial_transactions(id,occurred_on,direction,label,amount_fcfa,amount_inr,currency_code,payment_method,is_published,published_at,correction_of) values
 ('bc000000-0000-4000-8000-000000000041','1999-01-20','income','BC original',null,700,'INR','cash',true,now(),null),
 ('bc000000-0000-4000-8000-000000000042','1999-01-20','expense','BC reversal',null,700,'INR','cash',true,now(),'bc000000-0000-4000-8000-000000000041'),
 ('bc000000-0000-4000-8000-000000000043','1999-01-21','income','BC replacement',null,500,'INR','cash',true,now(),'bc000000-0000-4000-8000-000000000042'),
 ('bc000000-0000-4000-8000-000000000044','1999-01-20','income','BC keep finance',null,400,'INR','cash',true,now(),null);
insert into public.contribution_payments(id,member_id,paid_on,amount_fcfa,amount_inr,currency_code,payment_method,financial_transaction_id,reference) values
 ('bc000000-0000-4000-8000-000000000051','bc000000-0000-4000-8000-000000000023','1999-01-21',null,500,'INR','cash','bc000000-0000-4000-8000-000000000043','BC-DELETE-PAYMENT'),
 ('bc000000-0000-4000-8000-000000000052','bc000000-0000-4000-8000-000000000022','1999-01-20',null,400,'INR','cash','bc000000-0000-4000-8000-000000000044','BC-KEEP-PAYMENT');
insert into public.contribution_allocations(payment_id,due_id,member_id,amount_fcfa,amount_inr)
 select p.id,d.id,p.member_id,null,p.amount_inr from public.contribution_payments p
 join public.contribution_dues d on d.member_id=p.member_id
 where p.id in ('bc000000-0000-4000-8000-000000000051','bc000000-0000-4000-8000-000000000052');

-- C: latest plan protections survive. Empty term deletion detaches, not deletes.
set local role authenticated;
select pg_temp.assert_rejected('select public.prepare_member_deletion(''bc000000-0000-4000-8000-000000000021'',''ADEIO-2026-BC01'',''delete'',''Test protected finance role'')','42501');
select pg_temp.assert_rejected('select public.anonymize_member(''bc000000-0000-4000-8000-000000000021'',''ADEIO-2026-BC99'')','42501');
select public.delete_executive_term('bc000000-0000-4000-8000-000000000011','Test suppression mandat vide');
select pg_temp.assert_true(exists(select 1 from public.contribution_plans p join bc_state s on p.id=s.value where s.key='empty_plan' and p.executive_term_id is null and p.status='finished'),'Empty plan not retained');
select pg_temp.assert_rejected('select public.delete_executive_term(''bc000000-0000-4000-8000-000000000012'',''Test mandat historique conservé'')','55000');
select pg_temp.assert_rejected('select public.delete_executive_term(''bc000000-0000-4000-8000-000000000014'',''Test mandat futur protégé'')','55000');
select pg_temp.assert_rejected('select public.delete_executive_term(''bc000000-0000-4000-8000-000000000015'',''Test mandat actif protégé'')','55000');
select public.update_unstarted_contribution_plan_start((select value from bc_state where key='empty_plan'),'1998-02-01');
select public.update_unstarted_contribution_plan_start((select value from bc_state where key='empty_plan'),'1998-01-01');
reset role;
select pg_temp.assert_rejected('update public.contribution_plans set first_due_period_start=''1999-02-01'' where id=(select value from bc_state where key=''history_plan'')','23514');

insert into public.executive_terms(id,title,starts_on,ends_on,is_current)
values('bc000000-0000-4000-8000-000000000016','BC explicit reattachment','1998-01-01','1998-12-31',false);
set local role authenticated;
select public.attach_unstarted_contribution_plan_to_term((select value from bc_state where key='empty_plan'),'bc000000-0000-4000-8000-000000000016');
reset role;
-- C: Admin can still UPDATE a mandate, but DELETE has no applicable policy.
set local role authenticated;
set local request.jwt.claims = '{"sub":"bc000000-0000-4000-8000-000000000004","role":"authenticated","aal":"aal2"}';
do $$ declare v_count integer; begin
 update public.executive_terms set is_current=false where id='bc000000-0000-4000-8000-000000000013';
 get diagnostics v_count=row_count;
 perform pg_temp.assert_true(v_count=1,'Admin lost mandate UPDATE permission');
end $$;
delete from public.executive_terms where id='bc000000-0000-4000-8000-000000000013';
select pg_temp.assert_true(exists(select 1 from public.executive_terms where id='bc000000-0000-4000-8000-000000000013'),'Admin deleted a mandate directly');
select pg_temp.assert_rejected('select public.delete_executive_term(''bc000000-0000-4000-8000-000000000013'',''Test refus administrateur simple'')','42501');
-- B: every non-Super-Admin role is rejected through real authenticated grants.
do $$ declare v_id uuid; begin
 foreach v_id in array array['bc000000-0000-4000-8000-000000000002'::uuid,'bc000000-0000-4000-8000-000000000003'::uuid,'bc000000-0000-4000-8000-000000000004'::uuid,'bc000000-0000-4000-8000-000000000005'::uuid] loop
   perform set_config('request.jwt.claims',jsonb_build_object('sub',v_id,'role','authenticated','aal','aal2')::text,true);
   perform pg_temp.assert_rejected('select public.prepare_member_deletion(''bc000000-0000-4000-8000-000000000022'',''ADEIO-2026-BC02'',''keep'',''Test refus rôles non autorisés'')','42501');
 end loop;
end $$;
reset role;
set local request.jwt.claims = '{"sub":"bc000000-0000-4000-8000-000000000001","role":"authenticated","aal":"aal2"}';

-- A published report must protect deletion, but cannot be rewritten by keep mode.
insert into public.financial_reports(id,title,period_start,period_end,summary,storage_path,file_name,mime_type,published_at,created_by,status,report_data)
values('bc000000-0000-4000-8000-000000000031','BC published','1999-01-01','1999-12-31','Test','bc-test/report.pdf','report.pdf','application/pdf',null,auth.uid(),'draft','{}');
select public.publish_financial_report('bc000000-0000-4000-8000-000000000031','1999-01-01','1999-12-31','{}');
create temporary table bc_report_snapshot as select to_jsonb(r) data from public.financial_reports r where r.id='bc000000-0000-4000-8000-000000000031';
create temporary table bc_audit_before as select id,actor_id,action,target_table,target_id,created_at from public.audit_log;

set local role authenticated;
insert into bc_state values('delete',public.prepare_member_deletion('bc000000-0000-4000-8000-000000000023','ADEIO-2026-BC03','delete','Test suppression financière protégée'));
insert into bc_state values('delete_token',public.claim_member_deletion((select value from bc_state where key='delete'),true));
select pg_temp.assert_rejected('select public.execute_member_deletion_database((select value from bc_state where key=''delete''),(select value from bc_state where key=''delete_token''))','55000');
select public.fail_member_deletion((select value from bc_state where key='delete'),(select value from bc_state where key='delete_token'),'{"code":"55000","step":"database","message":"Published report fixture"}');

insert into bc_state values('keep',public.prepare_member_deletion('bc000000-0000-4000-8000-000000000022','ADEIO-2026-BC02','keep','Test conservation des preuves financières'));
insert into bc_state values('keep_token',public.claim_member_deletion((select value from bc_state where key='keep'),true));
-- Second caller cannot claim an already valid lease (same owner included).
select pg_temp.assert_rejected('select public.claim_member_deletion((select value from bc_state where key=''keep''),true)','55P03');
select public.execute_member_deletion_database((select value from bc_state where key='keep'),(select value from bc_state where key='keep_token'));
select public.fail_member_deletion((select value from bc_state where key='keep'),(select value from bc_state where key='keep_token'),'{"code":"SIMULATED_NETWORK_LOSS","step":"storage"}');
update bc_state set value=public.claim_member_deletion((select value from bc_state where key='keep'),true) where key='keep_token';
-- Re-executing the DB step returns immediately. No new SQL deletion or audit redaction.
select public.execute_member_deletion_database((select value from bc_state where key='keep'),(select value from bc_state where key='keep_token'));
select public.finish_member_deletion((select value from bc_state where key='keep'),(select value from bc_state where key='keep_token'));
select pg_temp.assert_true(exists(select 1 from public.members where id='bc000000-0000-4000-8000-000000000022' and first_name='Membre supprimé' and status='former'),'Keep mode missing pseudonymous member');
select pg_temp.assert_true(exists(select 1 from public.contribution_dues where member_id='bc000000-0000-4000-8000-000000000022' and amount_due_inr=700),'Keep mode changed finance');
select pg_temp.assert_true(exists(select 1 from public.contribution_payments where id='bc000000-0000-4000-8000-000000000052' and amount_inr=400),'Keep mode changed payment');
select pg_temp.assert_true((select sum(amount_inr) from public.contribution_allocations where payment_id='bc000000-0000-4000-8000-000000000052')=400,'Keep mode changed allocations');
reset role;
select pg_temp.assert_true((select to_jsonb(r) from public.financial_reports r where r.id='bc000000-0000-4000-8000-000000000031')=(select data from bc_report_snapshot),'Published report changed');
select pg_temp.assert_true(not exists(select 1 from bc_audit_before b left join public.audit_log a using(id) where a.id is null or (a.actor_id,a.action,a.target_table,a.target_id,a.created_at) is distinct from (b.actor_id,b.action,b.target_table,b.target_id,b.created_at)),'Audit identities, author or history removed');
select pg_temp.assert_true(not exists(select 1 from public.audit_log a where a.target_table='members' and a.target_id='bc000000-0000-4000-8000-000000000022' and (a.before_value->>'first_name'='Alice' or a.after_value->>'first_name'='Alice')),'Personal name survived scoped audit anonymization');

-- Withdrawal allows SQL deletion; same operation ID and original targets survive.
set local role authenticated;
select public.withdraw_financial_report('bc000000-0000-4000-8000-000000000031','Test retrait pour suppression autorisée');
update bc_state set value=public.claim_member_deletion((select value from bc_state where key='delete'),true) where key='delete_token';
select public.execute_member_deletion_database((select value from bc_state where key='delete'),(select value from bc_state where key='delete_token'));
select public.finish_member_deletion((select value from bc_state where key='delete'),(select value from bc_state where key='delete_token'));
select pg_temp.assert_true(not exists(select 1 from public.members where id='bc000000-0000-4000-8000-000000000023'),'Delete mode left member');
select pg_temp.assert_true(not exists(select 1 from public.financial_transactions where id in ('bc000000-0000-4000-8000-000000000041','bc000000-0000-4000-8000-000000000042','bc000000-0000-4000-8000-000000000043')),'Delete mode omitted a payment correction ancestor');
select pg_temp.assert_true(not exists(select 1 from public.contribution_allocations where member_id='bc000000-0000-4000-8000-000000000023'),'Delete mode left allocations');

-- A changed preview causes rollback, not a wider deletion.
insert into bc_state values('changed',public.prepare_member_deletion('bc000000-0000-4000-8000-000000000024','ADEIO-2026-BC04','delete','Test modification après aperçu'));
reset role;
update public.members set last_name='Concurrent edit' where id='bc000000-0000-4000-8000-000000000024';
set local role authenticated;
insert into bc_state values('changed_token',public.claim_member_deletion((select value from bc_state where key='changed'),true));
select pg_temp.assert_rejected('select public.execute_member_deletion_database((select value from bc_state where key=''changed''),(select value from bc_state where key=''changed_token''))','40001');
select pg_temp.assert_true(exists(select 1 from public.members where id='bc000000-0000-4000-8000-000000000024'),'Stale preview deleted member');

-- Auth is intentionally NOT removed by this script. Completion must be refused.
insert into bc_state values('auth',public.prepare_member_deletion('bc000000-0000-4000-8000-000000000025','ADEIO-2026-BC05','keep','Test reprise externe sans supprimer Auth'));
insert into bc_state values('auth_token',public.claim_member_deletion((select value from bc_state where key='auth'),true));
select public.execute_member_deletion_database((select value from bc_state where key='auth'),(select value from bc_state where key='auth_token'));
select pg_temp.assert_rejected('select public.finish_member_deletion((select value from bc_state where key=''auth''),(select value from bc_state where key=''auth_token''))','55000');
select public.fail_member_deletion((select value from bc_state where key='auth'),(select value from bc_state where key='auth_token'),'{"code":"AUTH_UNAVAILABLE","step":"auth"}');
update bc_state set value=public.claim_member_deletion((select value from bc_state where key='auth'),true) where key='auth_token';
select pg_temp.assert_true(exists(select 1 from public.member_deletion_targets t where t.operation_id=(select value from bc_state where key='auth') and t.kind='auth' and not t.done),'Resume lost original Auth target');
select pg_temp.assert_true((select status<>'completed' from public.member_deletion_operations where id=(select value from bc_state where key='auth')),'Incomplete operation presented as completed');
reset role;

-- Direct SQL Editor/service writes to audit and mandate remain refused.
set local request.jwt.claims = '{}';
select pg_temp.assert_rejected('update public.audit_log set after_value=''{}'' where id=(select min(id) from public.audit_log)','55000');
select pg_temp.assert_rejected('delete from public.audit_log where id=(select min(id) from public.audit_log)','55000');
set local role service_role;
select pg_temp.assert_rejected('delete from public.executive_terms where id=''bc000000-0000-4000-8000-000000000013''','42501');
select pg_temp.assert_rejected('delete from public.audit_log where id=(select min(id) from public.audit_log)','55000');
reset role;
select pg_temp.assert_true(exists(select 1 from auth.users where id='bc000000-0000-4000-8000-000000000001'),'Super Admin removed');
select pg_temp.assert_true(
  public.redact_deleted_member_identity('{"reason":"Malik a validé le paiement de Ali","member_id":"Ali","first_name":"Ali","amount_inr":700}',
    'Membre supprimé n° test',array['Ali','Mal'])=
    '{"reason":"Malik a validé le paiement de Membre supprimé n° test","member_id":"Ali","first_name":"Membre supprimé n° test","amount_inr":700}'::jsonb,
  'Identity redaction changed unrelated text, technical identifiers or amounts');
set constraints all immediate;
rollback;
