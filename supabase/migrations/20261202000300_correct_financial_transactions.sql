-- A2: controlled correction of published transactions; A1/A3 guards remain active.

begin;

alter table public.financial_transactions
  add column if not exists quantity numeric(14,2),
  add column if not exists unit_price numeric(14,2),
  add column if not exists correction_kind text,
  add column if not exists corrected_at timestamptz,
  add column if not exists corrected_by uuid references auth.users(id) on delete set null,
  add column if not exists correction_reason text,
  add column if not exists correction_action text;

do $$
begin
  if not exists (select 1 from pg_constraint where conrelid='public.financial_transactions'::regclass and conname='financial_transactions_quantity_nonnegative') then
    alter table public.financial_transactions add constraint financial_transactions_quantity_nonnegative check (quantity is null or quantity > 0);
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.financial_transactions'::regclass and conname='financial_transactions_unit_price_nonnegative') then
    alter table public.financial_transactions add constraint financial_transactions_unit_price_nonnegative check (unit_price is null or unit_price >= 0);
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.financial_transactions'::regclass and conname='financial_transactions_correction_kind_check') then
    alter table public.financial_transactions add constraint financial_transactions_correction_kind_check check (correction_kind is null or correction_kind in ('reversal','replacement'));
  end if;
  if not exists (select 1 from pg_constraint where conrelid='public.financial_transactions'::regclass and conname='financial_transactions_correction_metadata_check') then
    alter table public.financial_transactions add constraint financial_transactions_correction_metadata_check check (
      (corrected_at is null and correction_reason is null and correction_action is null)
      or (corrected_at is not null and corrected_by is not null and length(trim(correction_reason)) >= 10 and correction_action in ('cancelled','corrected'))
    );
  end if;
end;
$$;

create index if not exists financial_transactions_correction_group_idx
  on public.financial_transactions(correction_of, occurred_on, id) where correction_of is not null;

-- Published operations remain immutable for direct DML, including service_role.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  action_context text := current_setting('adeio.financial_transaction_action_context', true);
  action_name text := current_setting('adeio.financial_transaction_action_name', true);
  allowed boolean := false;
begin
  if old.is_published then
    if current_user='postgres' and auth.uid() is not null and public.is_finance_staff() then
      if tg_op='DELETE' then
        allowed := action_name='delete' and action_context='delete:'||old.id::text;
      elsif action_name in ('cancel','correct') and action_context=action_name||':'||old.id::text then
        allowed := (to_jsonb(old)-array['corrected_at','corrected_by','correction_reason','correction_action','updated_at'])
                = (to_jsonb(new)-array['corrected_at','corrected_by','correction_reason','correction_action','updated_at'])
          and new.corrected_at is not null and length(trim(coalesce(new.correction_reason,'')))>=10
          and new.correction_action=case when action_name='cancel' then 'cancelled' else 'corrected' end;
      end if;
    end if;
    if not allowed and not (tg_op='DELETE' and auth.uid() is not null and public.is_super_admin()
      and old.id::text=any(string_to_array(coalesce(current_setting('adeio.member_permanent_deletion_transaction_ids',true),''),','))) then
      raise exception 'Une opération publiée est immuable hors des fonctions financières autorisées.' using errcode='55000';
    end if;
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.prevent_published_transaction_rewrite() from public, anon, authenticated;

-- The same-direction replacement is accepted only from the exact correction RPC.
create or replace function public.validate_transaction_correction()
returns trigger language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare original_row public.financial_transactions%rowtype;
begin
  if new.correction_of is null then return new; end if;
  if new.correction_of=new.id then raise exception 'Une écriture ne peut pas se corriger elle-même.' using errcode='23514'; end if;
  select * into original_row from public.financial_transactions where id=new.correction_of and is_published;
  if not found then raise exception 'Une correction doit cibler une écriture publiée.' using errcode='23514'; end if;
  if new.direction=original_row.direction and new.correction_kind='replacement'
     and current_user='postgres' and auth.uid() is not null and public.is_finance_staff()
     and current_setting('adeio.financial_transaction_action_name',true)='correct'
     and current_setting('adeio.financial_transaction_action_context',true)='correct:'||original_row.id::text then return new; end if;
  if new.direction=original_row.direction then raise exception 'Une écriture rectificative doit être de sens opposé à l’écriture publiée.' using errcode='23514'; end if;
  if new.correction_kind='replacement' then raise exception 'Une opération recréée ne peut être ajoutée que par la fonction de correction autorisée.' using errcode='23514'; end if;
  return new;
end;
$$;
revoke all on function public.validate_transaction_correction() from public, anon, authenticated;

-- Extend A3's existing row audit without adding duplicate summary rows.
create or replace function public.write_audit_log()
returns trigger language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  before_row jsonb;
  after_row jsonb;
  row_data jsonb;
  row_id text;
  reason text;
  transaction_action_name text;
  report_action_name text;
  action_name text;
  actor_role text;
begin
  if tg_table_name in ('financial_transactions','financial_attachments') then
    reason:=coalesce(nullif(current_setting('adeio.financial_transaction_action_reason',true),''),
      nullif(current_setting('adeio.contribution_payment_correction_reason',true),''));
    transaction_action_name:=nullif(current_setting('adeio.financial_transaction_action_name',true),'');
  elsif tg_table_name='financial_reports' then
    reason:=nullif(current_setting('adeio.financial_report_action_reason',true),'');
    report_action_name:=nullif(current_setting('adeio.financial_report_action_name',true),'');
  else
    reason:=nullif(current_setting('adeio.contribution_payment_correction_reason',true),'');
  end if;
  action_name:=coalesce(transaction_action_name,report_action_name);
  if tg_op='INSERT' then after_row:=to_jsonb(new); row_data:=after_row;
  elsif tg_op='UPDATE' then before_row:=to_jsonb(old); after_row:=to_jsonb(new); row_data:=after_row;
  else before_row:=to_jsonb(old); row_data:=before_row; end if;
  if reason is not null then
    actor_role:=case when public.current_user_has_role('super_admin'::public.app_role) then 'super_admin'
      when public.current_user_has_role('treasurer'::public.app_role) then 'treasurer'
      when public.current_user_has_role('auditor'::public.app_role) then 'auditor' else 'unknown' end;
    if before_row is not null then before_row:=before_row||jsonb_build_object('__correction_reason',reason,'__correction_actor_role',actor_role); end if;
    if after_row is not null then after_row:=after_row||jsonb_build_object('__correction_reason',reason,'__correction_actor_role',actor_role); end if;
    if action_name is not null then
      if before_row is not null then
        if transaction_action_name is not null then before_row:=before_row||jsonb_build_object('__financial_transaction_action',transaction_action_name); end if;
        if report_action_name is not null then before_row:=before_row||jsonb_build_object('__financial_report_action',report_action_name); end if;
      end if;
      if after_row is not null then
        if transaction_action_name is not null then after_row:=after_row||jsonb_build_object('__financial_transaction_action',transaction_action_name); end if;
        if report_action_name is not null then after_row:=after_row||jsonb_build_object('__financial_report_action',report_action_name); end if;
      end if;
    end if;
    if tg_op='DELETE' and action_name='delete' and tg_table_name in ('financial_transactions','financial_reports') then
      after_row:=jsonb_build_object('__deleted',true,'__deleted_at',now(),'__correction_reason',reason,
        '__correction_actor_role',actor_role);
      if tg_table_name='financial_transactions' then after_row:=after_row||jsonb_build_object('__financial_transaction_action',action_name); end if;
      if tg_table_name='financial_reports' then after_row:=after_row||jsonb_build_object('__financial_report_action',action_name); end if;
    end if;
    if tg_op='DELETE' then row_data:=before_row; else row_data:=after_row; end if;
  end if;
  row_id:=coalesce(row_data->>'id',row_data->>'key',row_data->>'member_id',row_data->>'transaction_id',row_data->>'user_id','unknown');
  if row_data?'payment_id' and row_data?'due_id' then row_id:=(row_data->>'payment_id')||':'||(row_data->>'due_id'); end if;
  if row_data?'role' then row_id:=row_id||':'||(row_data->>'role'); end if;
  insert into public.audit_log(actor_id,action,target_table,target_id,before_value,after_value)
  values(auth.uid(),tg_op,tg_table_name,row_id,before_row,after_row);
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
revoke all on function public.write_audit_log() from public, anon, authenticated;

create or replace function public.get_financial_transaction_correction_chains(p_transaction_ids uuid[])
returns table(root_id uuid,transaction_id uuid,depth integer,occurred_on date,direction public.financial_direction,
  label text,amount_fcfa bigint,amount_inr bigint,currency_code text,correction_of uuid,correction_kind text,is_published boolean,
  corrected_at timestamptz,corrected_by uuid,corrected_by_name text,correction_reason text)
language plpgsql stable security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Accès réservé au personnel financier.' using errcode='42501'; end if;
  if coalesce(cardinality(p_transaction_ids),0)>100 then raise exception 'La liste des opérations est trop longue.' using errcode='22023'; end if;
  return query with recursive anchors as (
    select distinct t.id from public.financial_transactions t where t.id=any(coalesce(p_transaction_ids,'{}'::uuid[]))
  ), chain(root_id,id,depth) as (
    select anchors.id,anchors.id,0 from anchors
    union all
    select chain.root_id,child.id,chain.depth+1 from chain
      join public.financial_transactions child on child.correction_of=chain.id where chain.depth<20
  )
  select chain.root_id,t.id,chain.depth,t.occurred_on,t.direction,t.label,t.amount_fcfa,t.amount_inr,t.currency_code,t.correction_of,t.correction_kind,t.is_published,
    t.corrected_at,t.corrected_by,profile.display_name,t.correction_reason
  from chain join public.financial_transactions t on t.id=chain.id
  left join public.profiles profile on profile.user_id=t.corrected_by
  order by chain.root_id,chain.depth,t.occurred_on,t.id;
end;
$$;
revoke all on function public.get_financial_transaction_correction_chains(uuid[]) from public, anon;
grant execute on function public.get_financial_transaction_correction_chains(uuid[]) to authenticated;

create or replace function public.cancel_financial_transaction(p_transaction_id uuid,p_reason text)
returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  transaction_row public.financial_transactions%rowtype;
  inverse_category_id uuid;
  inverse_id uuid := extensions.gen_random_uuid();
  published_report_title text;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode='42501'; end if;
  if p_transaction_id is null or length(trim(coalesce(p_reason,'')))<10 then raise exception 'Le motif doit contenir au moins 10 caractères.' using errcode='22023'; end if;
  select * into transaction_row from public.financial_transactions where id=p_transaction_id for update;
  if not found or not transaction_row.is_published then raise exception 'Opération publiée introuvable.' using errcode='P0002'; end if;
  if exists(select 1 from public.contribution_payments payment where payment.financial_transaction_id=transaction_row.id) then
    raise exception 'Cette opération provient d’un paiement de cotisation. Corrigez ou supprimez le paiement depuis Cotisations.' using errcode='55000';
  end if;
  if transaction_row.correction_kind='reversal' or transaction_row.correction_action='cancelled'
     or exists(select 1 from public.financial_transactions child where child.correction_of=transaction_row.id) then
    raise exception 'Cette opération possède déjà une écriture rectificative. Corrigez plutôt l’opération recréée.' using errcode='55000';
  end if;
  select report.title into published_report_title from public.financial_reports report
  where report.status='published' and transaction_row.occurred_on between report.period_start and report.period_end
  order by report.version desc,report.created_at desc limit 1;
  if found then raise exception 'Cette opération appartient à la période du bilan %, publié. Retirez ou remplacez ce bilan, corrigez l’opération, puis republiez-le.',published_report_title using errcode='55000'; end if;
  select category.id into inverse_category_id from public.transaction_categories category
  where category.is_active and category.direction<>transaction_row.direction
  order by case when category.name in ('Autres dépenses','Autres recettes') then 0 else 1 end,category.name limit 1;
  if inverse_category_id is null then raise exception 'Aucune catégorie active de sens opposé n’est disponible.' using errcode='23514'; end if;

  perform set_config('adeio.financial_transaction_action_context','cancel:'||transaction_row.id::text,true);
  perform set_config('adeio.financial_transaction_action_name','cancel',true);
  perform set_config('adeio.financial_transaction_action_reason',trim(p_reason),true);
  insert into public.financial_transactions(occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,
    payment_method,is_published,published_at,correction_of,created_by,quantity,unit_price,correction_kind)
  values(transaction_row.occurred_on,case when transaction_row.direction='income' then 'expense'::public.financial_direction else 'income'::public.financial_direction end,
    inverse_category_id,'Annulation · '||transaction_row.label||' · '||trim(p_reason),transaction_row.amount_fcfa,transaction_row.amount_inr,
    transaction_row.currency_code,transaction_row.payment_method,true,now(),transaction_row.id,auth.uid(),transaction_row.quantity,transaction_row.unit_price,'reversal')
  returning id into inverse_id;
  update public.financial_transactions set corrected_at=now(),corrected_by=auth.uid(),correction_reason=trim(p_reason),correction_action='cancelled'
  where id=transaction_row.id;
  return inverse_id;
end;
$$;
revoke all on function public.cancel_financial_transaction(uuid,text) from public, anon;
grant execute on function public.cancel_financial_transaction(uuid,text) to authenticated;

create or replace function public.correct_financial_transaction(
  p_transaction_id uuid,p_reason text,p_occurred_on date,p_category_id uuid,p_label text,
  p_quantity numeric,p_unit_price numeric,p_amount bigint,p_payment_method public.payment_method
)
returns table(reversal_id uuid,replacement_id uuid)
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  transaction_row public.financial_transactions%rowtype;
  category_row public.transaction_categories%rowtype;
  inverse_category_id uuid;
  new_reversal_id uuid := extensions.gen_random_uuid();
  new_replacement_id uuid := extensions.gen_random_uuid();
  published_report_title text;
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode='42501'; end if;
  if p_transaction_id is null or length(trim(coalesce(p_reason,'')))<10 then raise exception 'Le motif doit contenir au moins 10 caractères.' using errcode='22023'; end if;
  if p_occurred_on is null or length(trim(coalesce(p_label,''))) not between 3 and 180 or p_amount is null or p_amount<=0
     or (p_quantity is not null and p_quantity<=0) or (p_unit_price is not null and p_unit_price<0) then
    raise exception 'Les nouvelles valeurs de l’opération sont invalides.' using errcode='22023';
  end if;
  select * into transaction_row from public.financial_transactions where id=p_transaction_id for update;
  if not found or not transaction_row.is_published then raise exception 'Opération publiée introuvable.' using errcode='P0002'; end if;
  if exists(select 1 from public.contribution_payments payment where payment.financial_transaction_id=transaction_row.id) then
    raise exception 'Cette opération provient d’un paiement de cotisation. Corrigez ou supprimez le paiement depuis Cotisations.' using errcode='55000';
  end if;
  if transaction_row.correction_kind='reversal' or exists(select 1 from public.financial_transactions child where child.correction_of=transaction_row.id) then
    raise exception 'Cette opération possède déjà une écriture rectificative. Corrigez plutôt l’opération recréée.' using errcode='55000';
  end if;
  if (transaction_row.currency_code='INR' and p_amount>1000000000000) or (transaction_row.currency_code='XOF' and p_amount>1000000000000) then
    raise exception 'Le montant dépasse la limite autorisée.' using errcode='22023';
  end if;
  select * into category_row from public.transaction_categories where id=p_category_id and is_active;
  if not found or category_row.direction<>transaction_row.direction then raise exception 'La catégorie doit être active et de même nature que l’opération.' using errcode='22023'; end if;
  select report.title into published_report_title from public.financial_reports report
  where report.status='published' and (transaction_row.occurred_on between report.period_start and report.period_end
    or p_occurred_on between report.period_start and report.period_end)
  order by report.version desc,report.created_at desc limit 1;
  if found then raise exception 'Cette opération appartient à la période du bilan %, publié. Retirez ou remplacez ce bilan, corrigez l’opération, puis republiez-le.',published_report_title using errcode='55000'; end if;
  select category.id into inverse_category_id from public.transaction_categories category
  where category.is_active and category.direction<>transaction_row.direction
  order by case when category.name in ('Autres dépenses','Autres recettes') then 0 else 1 end,category.name limit 1;
  if inverse_category_id is null then raise exception 'Aucune catégorie active de sens opposé n’est disponible.' using errcode='23514'; end if;

  perform set_config('adeio.financial_transaction_action_context','correct:'||transaction_row.id::text,true);
  perform set_config('adeio.financial_transaction_action_name','correct',true);
  perform set_config('adeio.financial_transaction_action_reason',trim(p_reason),true);
  insert into public.financial_transactions(occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,
    payment_method,is_published,published_at,correction_of,created_by,quantity,unit_price,correction_kind)
  values(transaction_row.occurred_on,case when transaction_row.direction='income' then 'expense'::public.financial_direction else 'income'::public.financial_direction end,
    inverse_category_id,'Rectification inverse · '||transaction_row.label||' · '||trim(p_reason),transaction_row.amount_fcfa,transaction_row.amount_inr,
    transaction_row.currency_code,transaction_row.payment_method,true,now(),transaction_row.id,auth.uid(),transaction_row.quantity,transaction_row.unit_price,'reversal')
  returning id into new_reversal_id;
  insert into public.financial_transactions(occurred_on,direction,category_id,label,amount_fcfa,amount_inr,currency_code,
    payment_method,is_published,published_at,correction_of,created_by,quantity,unit_price,correction_kind)
  values(p_occurred_on,transaction_row.direction,p_category_id,trim(p_label),
    case when transaction_row.currency_code='XOF' then p_amount else null end,
    case when transaction_row.currency_code='INR' then p_amount else null end,
    transaction_row.currency_code,p_payment_method,true,now(),transaction_row.id,auth.uid(),p_quantity,p_unit_price,'replacement')
  returning id into new_replacement_id;
  update public.financial_transactions set corrected_at=now(),corrected_by=auth.uid(),correction_reason=trim(p_reason),correction_action='corrected'
  where id=transaction_row.id;
  return query select new_reversal_id,new_replacement_id;
end;
$$;
revoke all on function public.correct_financial_transaction(uuid,text,date,uuid,text,numeric,numeric,bigint,public.payment_method) from public, anon;
grant execute on function public.correct_financial_transaction(uuid,text,date,uuid,text,numeric,numeric,bigint,public.payment_method) to authenticated;

create or replace function public.delete_financial_transaction(p_transaction_id uuid,p_reason text)
returns integer
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  root_row public.financial_transactions%rowtype;
  transaction_id uuid;
  rows_removed integer:=0;
  protected_title text;
  ids uuid[];
begin
  if auth.uid() is null or not public.is_finance_staff() then raise exception 'Action réservée au Trésorier, au Commissaire aux comptes ou au Super Admin.' using errcode='42501'; end if;
  if p_transaction_id is null or length(trim(coalesce(p_reason,'')))<10 then raise exception 'Le motif doit contenir au moins 10 caractères.' using errcode='22023'; end if;
  select * into root_row from public.financial_transactions where id=p_transaction_id for update;
  if not found then raise exception 'Opération introuvable.' using errcode='P0002'; end if;
  if root_row.correction_of is not null then raise exception 'Une écriture rectificative ne se supprime pas seule. Ouvrez l’opération d’origine pour afficher et supprimer toute la chaîne.' using errcode='55000'; end if;
  if not root_row.is_published then raise exception 'La suppression des brouillons reste gérée par le parcours existant.' using errcode='55000'; end if;
  with recursive chain(id,depth) as (
    select root_row.id,0
    union all select child.id,chain.depth+1 from public.financial_transactions child join chain on child.correction_of=chain.id where chain.depth<20
  ) select array_agg(chain.id order by chain.depth desc,chain.id) into ids from chain;
  if exists (
    with recursive chain(id,depth) as (
      select root_row.id,0
      union all select child.id,chain.depth+1 from public.financial_transactions child join chain on child.correction_of=chain.id where chain.depth<20
    )
    select 1 from chain join public.financial_transactions child on child.correction_of=chain.id where chain.depth=20
  ) then raise exception 'La chaîne de corrections dépasse la profondeur autorisée.' using errcode='54000'; end if;
  if exists(select 1 from public.contribution_payments payment where payment.financial_transaction_id=any(ids)) then
    raise exception 'Cette chaîne contient une opération issue d’un paiement de cotisation. Supprimez le paiement depuis Cotisations.' using errcode='55000';
  end if;
  select report.title into protected_title from public.financial_transactions linked
  join public.financial_reports report on report.status='published' and linked.occurred_on between report.period_start and report.period_end
  where linked.id=any(ids) order by report.version desc,report.created_at desc limit 1;
  if found then raise exception 'Cette opération appartient à la période du bilan %, publié. Retirez ou remplacez ce bilan, corrigez l’opération, puis republiez-le.',protected_title using errcode='55000'; end if;
  perform set_config('adeio.financial_transaction_action_name','delete',true);
  perform set_config('adeio.financial_transaction_action_reason',trim(p_reason),true);
  delete from public.financial_attachments where transaction_id=any(ids);
  for transaction_id in select unnest(ids) loop
    perform set_config('adeio.financial_transaction_action_context','delete:'||transaction_id::text,true);
    delete from public.financial_transactions where id=transaction_id;
    rows_removed:=rows_removed+1;
  end loop;
  return rows_removed;
end;
$$;
revoke all on function public.delete_financial_transaction(uuid,text) from public, anon;
grant execute on function public.delete_financial_transaction(uuid,text) to authenticated;

commit;
