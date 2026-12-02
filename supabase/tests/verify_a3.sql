-- A3 correction regression suite. Run only on a disposable Supabase project.
-- Fixtures required: Auth users with treasurer/auditor/super_admin/member/admin
-- roles, an active linked member, and an INR payment with eligible dues not
-- covered by an existing published report. All changes roll back.

begin;

create temporary table a3_actors(role_name text primary key,user_id uuid not null) on commit drop;
insert into a3_actors
select wanted.role_name, selected.user_id
from unnest(array['treasurer','auditor','super_admin','member','admin']) wanted(role_name)
cross join lateral (
  select candidate.user_id from public.user_roles candidate where candidate.role::text=wanted.role_name
    and (wanted.role_name not in ('admin','member') or not exists(select 1 from public.user_roles other_role where other_role.user_id=candidate.user_id and other_role.role::text in ('admin','treasurer','auditor','super_admin')))
    order by candidate.user_id limit 1
) selected;
grant select on a3_actors to authenticated;

create temporary table a3_reports(role_name text,action_name text,report_id uuid primary key) on commit drop;
grant select on a3_reports to authenticated;
grant select on a3_reports to service_role;
create temporary table a3_payment(payment_id uuid primary key,report_id uuid not null) on commit drop;
grant select on a3_payment to authenticated;
create temporary table a3_audit_expected(actor_id uuid,action_name text,report_id uuid,reason text) on commit drop;
grant select,insert on a3_audit_expected to authenticated;

do $$
declare
  who text;
  action text;
  actor uuid;
  report_id uuid;
  payment_id uuid;
  payment_report_id uuid;
  payment_date date;
  claims jsonb;
  n integer:=0;
  start_on date;
begin
  foreach who in array array['treasurer','auditor','super_admin','member','admin'] loop
    select user_id into actor from a3_actors where role_name=who;
    if actor is null then raise exception 'Fixture manquant : rôle %',who; end if;
  end loop;
  foreach who in array array['treasurer','auditor','super_admin'] loop
    foreach action in array array['withdraw','replace','delete','member_visibility'] loop
      n:=n+1; start_on:=date '2098-01-01'+n*2;
      select user_id into actor from a3_actors where role_name=who;
      report_id:=extensions.gen_random_uuid();
      claims:=jsonb_build_object('sub',actor::text,'role','authenticated','aal','aal2');
      perform set_config('request.jwt.claims',claims::text,true);
      perform set_config('request.jwt.claim.sub',actor::text,true);
      perform set_config('request.jwt.claim.role','authenticated',true);
      insert into public.financial_reports(id,title,period_start,period_end,storage_path,file_name,mime_type,published_at,created_by,report_data,version,author_name,published_by,status)
      values(report_id,'A3 test · '||who||' · '||action,start_on,start_on,null,null,null,null,actor,'{}'::jsonb,1,'A3 test',null,'draft');
      perform public.publish_financial_report(report_id,start_on,start_on,'{}'::jsonb);
      insert into a3_reports values(who,action,report_id);
    end loop;
  end loop;

  select p.id,p.paid_on into payment_id,payment_date from public.contribution_payments p
  where p.currency_code='INR'
    and not exists(select 1 from public.financial_reports r where r.status='published' and p.paid_on between r.period_start and r.period_end)
    and p.amount_inr<=coalesce((select sum(greatest(0,d.amount_due_inr-coalesce((select sum(a.amount_inr) from public.contribution_allocations a where a.due_id=d.id and a.payment_id<>p.id),0))) from public.contribution_dues d where d.member_id=p.member_id and d.currency_code='INR' and not d.is_not_concerned),0)
  order by p.paid_on,p.id limit 1;
  if payment_id is null then raise exception 'Fixture manquant : paiement INR avec échéances disponibles.'; end if;
  select user_id into actor from a3_actors where role_name='treasurer';
  payment_report_id:=extensions.gen_random_uuid();
  claims:=jsonb_build_object('sub',actor::text,'role','authenticated','aal','aal2');
  perform set_config('request.jwt.claims',claims::text,true);
  perform set_config('request.jwt.claim.sub',actor::text,true);
  perform set_config('request.jwt.claim.role','authenticated',true);
  insert into public.financial_reports(id,title,period_start,period_end,published_at,created_by,report_data,version,author_name,published_by,status)
    values(payment_report_id,'A3 payment guard test',payment_date,payment_date,null,actor,'{}'::jsonb,1,'A3 test',null,'draft');
  perform public.publish_financial_report(payment_report_id,payment_date,payment_date,'{}'::jsonb);
  insert into a3_payment values(payment_id,payment_report_id);
end;
$$;

-- Direct SQL Editor writes must fail even when RLS is bypassed.
do $$
declare target uuid;
begin
  select report_id into target from a3_reports where role_name='treasurer' and action_name='withdraw';
  begin update public.financial_reports set summary='direct SQL' where id=target; raise exception 'FAIL: SQL Editor UPDATE passed';
  exception when sqlstate '55000' then null; end;
  begin delete from public.financial_reports where id=target; raise exception 'FAIL: SQL Editor DELETE passed';
  exception when sqlstate '55000' then null; end;
end;
$$;

set local role service_role;
set local request.jwt.claims='{"role":"service_role"}';
do $$
declare target uuid;
begin
  select report_id into target from a3_reports where role_name='auditor' and action_name='withdraw';
  begin update public.financial_reports set summary='service direct SQL' where id=target; raise exception 'FAIL: service_role UPDATE passed';
  exception when sqlstate '55000' then null; end;
  begin delete from public.financial_reports where id=target; raise exception 'FAIL: service_role DELETE passed';
  exception when sqlstate '55000' then null; end;
end;
$$;
reset role;

set local role authenticated;
do $$
declare
  who text;
  actor uuid;
  target uuid;
  child_id uuid;
  reason text;
  status_now text;
  payment record;
  payment_report uuid;
  member_actor uuid;
  claims jsonb;
begin
  foreach who in array array['treasurer','auditor','super_admin'] loop
    select user_id into actor from a3_actors where role_name=who;
    perform set_config('request.jwt.claims',jsonb_build_object('sub',actor::text,'role','authenticated','aal','aal2')::text,true);
    perform set_config('request.jwt.claim.sub',actor::text,true);
    perform set_config('request.jwt.claim.role','authenticated',true);

    select report_id into target from a3_reports where role_name=who and action_name='withdraw';
    reason:='A3 withdrawal reason · '||who;
    perform public.withdraw_financial_report(target,reason);
    select status into status_now from public.financial_reports where id=target;
    if status_now<>'withdrawn' or not exists(select 1 from public.financial_reports where id=target and withdrawn_at is not null and withdrawn_by=actor and withdrawal_reason=reason) then raise exception 'FAIL: withdrawal metadata %',who; end if;
    insert into a3_audit_expected values(actor,'withdraw',target,reason);
    perform public.republish_financial_report(target,'A3 republication reason · '||who);
    select status into status_now from public.financial_reports where id=target;
    if status_now<>'published' or not exists(select 1 from public.financial_reports where id=target and republished_at is not null and republished_by=actor and republication_reason='A3 republication reason · '||who) then raise exception 'FAIL: republish metadata %',who; end if;
    insert into a3_audit_expected values(actor,'republish',target,'A3 republication reason · '||who);

    select report_id into target from a3_reports where role_name=who and action_name='replace';
    reason:='A3 replacement reason · '||who;
    child_id:=public.replace_financial_report(target,'{}'::jsonb,reason);
    if not exists(select 1 from public.financial_reports where id=target and status='replaced' and replaced_at is not null and replaced_by=actor and replacement_reason=reason and replaced_by_report_id=child_id)
       or not exists(select 1 from public.financial_reports where id=child_id and status='published' and version=2 and previous_version_id=target and snapshot_hash is not null) then raise exception 'FAIL: replacement/version snapshot %',who; end if;
    insert into a3_audit_expected values(actor,'replace',target,reason);

    select report_id into target from a3_reports where role_name=who and action_name='delete';
    reason:='A3 deletion reason · '||who;
    perform public.delete_financial_report(target,reason);
    if exists(select 1 from public.financial_reports where id=target) then raise exception 'FAIL: delete %',who; end if;
    insert into a3_audit_expected values(actor,'delete',target,reason);
  end loop;

  foreach who in array array['member','admin'] loop
    select user_id into actor from a3_actors where role_name=who;
    perform set_config('request.jwt.claims',jsonb_build_object('sub',actor::text,'role','authenticated','aal','aal2')::text,true);
    perform set_config('request.jwt.claim.sub',actor::text,true);
    target:=(select report_id from a3_reports where role_name='treasurer' and action_name='member_visibility');
    begin perform public.withdraw_financial_report(target,'A3 unauthorized action'); raise exception 'FAIL: % withdrew',who; exception when insufficient_privilege then null; end;
    begin perform public.republish_financial_report(target,'A3 unauthorized action'); raise exception 'FAIL: % republished',who; exception when insufficient_privilege then null; end;
    begin perform public.replace_financial_report(target,'{}'::jsonb,'A3 unauthorized action'); raise exception 'FAIL: % replaced',who; exception when insufficient_privilege then null; end;
    begin perform public.delete_financial_report(target,'A3 unauthorized action'); raise exception 'FAIL: % deleted',who; exception when insufficient_privilege then null; end;
  end loop;

  -- Existing A1 payment: published report blocks it; withdrawal releases it.
  select user_id into actor from a3_actors where role_name='treasurer';
  perform set_config('request.jwt.claims',jsonb_build_object('sub',actor::text,'role','authenticated','aal','aal2')::text,true);
  perform set_config('request.jwt.claim.sub',actor::text,true);
  select p.* into payment from public.contribution_payments p join a3_payment f on f.payment_id=p.id;
  if payment.id is null then raise exception 'Fixture manquant : paiement INR avec solde disponible.'; end if;
  payment_report:=(select report_id from a3_payment limit 1);
  begin
    perform * from public.correct_contribution_payment(payment.id,payment.paid_on,payment.amount_inr,payment.payment_method,payment.note,'A3 payment correction reason');
    raise exception 'FAIL: payment correction passed while report was published';
  exception when sqlstate '55000' then
    if sqlerrm not like 'Ce paiement appartient à la période du bilan A3 payment guard test, publié.%' then raise; end if;
  end;
  perform public.withdraw_financial_report(payment_report,'A3 payment report withdrawal reason');
  perform * from public.correct_contribution_payment(payment.id,payment.paid_on,payment.amount_inr,payment.payment_method,payment.note,'A3 payment correction reason');
  if (select coalesce(sum(a.amount_inr),0) from public.contribution_allocations a where a.payment_id=payment.id)<>(select p.amount_inr from public.contribution_payments p where p.id=payment.id)
     or exists(select 1 from public.contribution_allocations a join public.contribution_dues d on d.id=a.due_id where a.payment_id=payment.id and (d.is_not_concerned or a.amount_inr>d.amount_due_inr)) then raise exception 'FAIL: allocations/arrears inconsistent after correction'; end if;

  select m.user_id into member_actor from public.members m join public.user_roles r on r.user_id=m.user_id and r.role='member'::public.app_role
  where m.status='active' and not exists(select 1 from public.user_roles sensitive where sensitive.user_id=m.user_id and sensitive.role::text in ('admin','treasurer','auditor','super_admin'))
    and not exists(select 1 from public.member_onboarding o where o.user_id=m.user_id and o.member_id=m.id and o.kind='new_member' and o.status='pending') order by m.id limit 1;
  if member_actor is null then raise exception 'Fixture manquant : membre actif lié à Auth.'; end if;
  perform set_config('request.jwt.claims',jsonb_build_object('sub',member_actor::text,'role','authenticated','aal','aal2')::text,true);
  perform set_config('request.jwt.claim.sub',member_actor::text,true);
  target:=(select report_id from a3_reports where role_name='super_admin' and action_name='member_visibility');
  perform public.withdraw_financial_report(target,'A3 member visibility reason');
  if exists(select 1 from public.financial_reports where id=target) then raise exception 'FAIL: member sees a withdrawn report'; end if;
  select report_id into target from a3_reports where role_name='super_admin' and action_name='replace';
  if not exists(select 1 from public.financial_reports where id=target and status='replaced') then raise exception 'FAIL: member cannot see a replaced historical version'; end if;
  if not exists(select 1 from public.financial_reports report join public.financial_reports old_report on old_report.replaced_by_report_id=report.id where old_report.id=target and report.status='published') then raise exception 'FAIL: member cannot see the current replacement version'; end if;
end;
$$;
reset role;

do $$
begin
  if exists (
    select 1 from a3_audit_expected e
    where not exists(select 1 from public.audit_log a where a.actor_id=e.actor_id and a.target_table='financial_reports' and a.target_id=e.report_id::text
      and a.before_value ->> '__correction_reason'=e.reason and a.before_value ? 'status'
      and a.before_value ->> '__correction_actor_role' in ('treasurer','auditor','super_admin')
      and a.before_value ->> '__financial_report_action'=e.action_name
      and a.after_value ->> '__correction_reason'=e.reason
      and a.after_value ->> '__correction_actor_role' in ('treasurer','auditor','super_admin')
      and a.after_value ->> '__financial_report_action'=e.action_name
      and ((e.action_name='delete' and a.after_value ->> '__deleted'='true') or (e.action_name<>'delete' and a.after_value ? 'status')))
  ) then raise exception 'FAIL: audit lacks before/after, role, action or reason'; end if;
end;
$$;

rollback;
