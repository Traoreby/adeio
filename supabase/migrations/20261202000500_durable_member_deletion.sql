begin;

-- B: PostgreSQL, Storage and Auth are separate commits. Never infer completion
-- from the absence of a member row. This ledger survives all three phases.
create table public.member_deletion_operations (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null,
  member_id uuid not null,
  auth_user_id uuid,
  finance_mode text not null check (finance_mode in ('keep','delete')),
  reason text not null check (length(trim(reason)) between 10 and 1000),
  status text not null default 'prepared' check (status in ('prepared','running','failed','completed','cancelled')),
  database_done boolean not null default false,
  preview_hash text not null,
  preview jsonb not null,
  audit_ids text[] not null default '{}',
  identity_values text[] not null default '{}',
  lease_token uuid,
  lease_expires_at timestamptz,
  last_error jsonb,
  events jsonb not null default '[]',
  created_at timestamptz not null default now(),
  completed_at timestamptz
);
create unique index member_deletion_one_open on public.member_deletion_operations(member_id)
  where status not in ('completed','cancelled');
create table public.member_deletion_targets (
  id uuid primary key default gen_random_uuid(),
  operation_id uuid not null references public.member_deletion_operations(id),
  kind text not null check (kind in ('storage','auth')),
  bucket text not null default '',
  target text not null,
  done boolean not null default false,
  completed_at timestamptz,
  unique(operation_id,kind,bucket,target),
  check ((kind='auth' and bucket='') or
         (kind='storage' and bucket in ('member-photos','financial-attachments')))
);
alter table public.member_deletion_operations enable row level security;
alter table public.member_deletion_targets enable row level security;
revoke all on public.member_deletion_operations, public.member_deletion_targets from anon, authenticated, service_role;
grant select on public.member_deletion_operations, public.member_deletion_targets to authenticated;
create policy member_deletion_owner_read on public.member_deletion_operations for select to authenticated
  using (owner_id=auth.uid() and public.is_super_admin());
create policy member_deletion_targets_owner_read on public.member_deletion_targets for select to authenticated
  using (exists(select 1 from public.member_deletion_operations o where o.id=operation_id and o.owner_id=auth.uid() and public.is_super_admin()));

-- Keep authorship UUIDs even when Auth is removed. Never SET NULL an audit author.
-- Metadata only: no audit row is updated by this migration.
alter table public.audit_log drop constraint if exists audit_log_actor_id_fkey;

-- Internal helpers are not exposed as RPCs. All public entry points check both
-- the verified JWT identity and the existing MFA-aware Super Admin helper.
create function public.member_deletion_require_actor() returns void
language plpgsql stable security definer set search_path=pg_catalog,public,auth,pg_temp as $$
begin
  if auth.uid() is null or not public.is_super_admin()
    or not exists(select 1 from public.profiles p where p.user_id=auth.uid()
      and p.mfa_enabled is not null and (not p.mfa_enabled or auth.jwt()->>'aal'='aal2')) then
    raise exception 'Super Admin identifié et contrôle MFA valides requis.' using errcode='42501';
  end if;
end;
$$;

create function public.member_deletion_check_account(p_user_id uuid,p_member_id uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_fk record; v_used boolean;
begin
  if p_user_id is null then return; end if;
  if p_user_id=auth.uid() or p_user_id='2390db40-e9a5-4574-a90e-cdfca7c61455'::uuid
    or exists(select 1 from public.user_roles r where r.user_id=p_user_id and r.role<>'member') then
    raise exception 'Le compte lié porte un rôle administratif ou financier, ou est le Super Admin protégé.' using errcode='42501';
  end if;
  -- An ex-staff author may have lost their role. Do not silently null their
  -- authorship in immutable finance/history via an Auth foreign-key cascade.
  for v_fk in
    select c.relname as table_name, a.attname as column_name
    from pg_constraint k join pg_class c on c.oid=k.conrelid
    join pg_namespace n on n.oid=c.relnamespace
    join pg_attribute a on a.attrelid=c.oid and a.attnum=k.conkey[1]
    where k.contype='f' and k.confrelid='auth.users'::regclass and n.nspname='public'
      and c.relname not in ('profiles','user_roles','member_onboarding')
      and not (c.relname='members' and a.attname='user_id')
  loop
    if v_fk.table_name='members' then
      execute format('select exists(select 1 from public.%I where %I=$1 and id<>$2)',v_fk.table_name,v_fk.column_name) into v_used using p_user_id,p_member_id;
    elsif v_fk.table_name in ('membership_periods','member_education_periods','member_lifecycle_events','member_qr_tokens','member_card_reviews','member_card_issuances','executive_members') then
      execute format('select exists(select 1 from public.%I where %I=$1 and member_id<>$2)',v_fk.table_name,v_fk.column_name) into v_used using p_user_id,p_member_id;
    else
      execute format('select exists(select 1 from public.%I where %I=$1)',v_fk.table_name,v_fk.column_name) into v_used using p_user_id;
    end if;
    if v_used then
      raise exception 'Ce compte est auteur ou référent dans %.%. Sa suppression nécessite de préserver cette attribution.',v_fk.table_name,v_fk.column_name using errcode='55000';
    end if;
  end loop;
end;
$$;

create function public.member_deletion_finance_ids(p_member_id uuid) returns uuid[]
language sql stable security definer set search_path=pg_catalog,public,auth,pg_temp as $$
  with recursive ancestors(id,correction_of,path) as (
    select t.id,t.correction_of,array[t.id] from public.contribution_payments p
      join public.financial_transactions t on t.id=p.financial_transaction_id where p.member_id=p_member_id
    union all
    select t.id,t.correction_of,a.path||t.id from ancestors a
      join public.financial_transactions t on t.id=a.correction_of where not t.id=any(a.path)
  ), roots as (select distinct a.id from ancestors a where a.correction_of is null), chain(id,depth,path) as (
    select r.id,0,array[r.id] from roots r
    union all
    select t.id,c.depth+1,c.path||t.id from chain c join public.financial_transactions t on t.correction_of=c.id where not t.id=any(c.path)
  ), ordered as (select c.id,max(c.depth) as depth from chain c group by c.id)
  select coalesce(array_agg(o.id order by o.depth desc,o.id),'{}'::uuid[]) from ordered o;
$$;

create function public.member_deletion_preview(p_member_id uuid,p_mode text) returns jsonb
language plpgsql stable security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_result jsonb; v_ids uuid[]:=public.member_deletion_finance_ids(p_member_id);
begin
  select jsonb_build_object(
    'member',to_jsonb(m),
    'private',coalesce((select to_jsonb(d) from public.member_private_details d where d.member_id=m.id),'null'),
    'onboarding',coalesce((select to_jsonb(o) from public.member_onboarding o where o.member_id=m.id),'null'),
    'periods',coalesce((select jsonb_agg(to_jsonb(p) order by p.id) from public.membership_periods p where p.member_id=m.id),'[]'),
    'education',coalesce((select jsonb_agg(to_jsonb(e) order by e.id) from public.member_education_periods e where e.member_id=m.id),'[]'),
    'cards',coalesce((select jsonb_agg(to_jsonb(c) order by c.id) from public.member_card_issuances c where c.member_id=m.id),'[]'),
    'dues',coalesce((select jsonb_agg(to_jsonb(d) order by d.id) from public.contribution_dues d where d.member_id=m.id),'[]'),
    'payments',coalesce((select jsonb_agg(to_jsonb(p) order by p.id) from public.contribution_payments p where p.member_id=m.id),'[]'),
    'allocations',coalesce((select jsonb_agg(to_jsonb(a) order by a.payment_id,a.due_id) from public.contribution_allocations a where a.member_id=m.id),'[]'),
    'transactions',coalesce((select jsonb_agg(to_jsonb(t) order by t.id) from public.financial_transactions t where t.id=any(v_ids)),'[]'),
    'files',coalesce((select jsonb_agg(jsonb_build_object('bucket',o.bucket_id,'path',o.name,'updated_at',o.updated_at) order by o.bucket_id,o.name)
      from storage.objects o where (o.bucket_id='member-photos' and starts_with(o.name,m.id::text||'/')) or
        (p_mode='delete' and o.bucket_id='financial-attachments' and exists(select 1 from public.financial_attachments a where a.transaction_id=any(v_ids) and a.storage_path=o.name))),'[]'),
    'attachments',coalesce((select jsonb_agg(to_jsonb(a) order by a.id) from public.financial_attachments a where a.transaction_id=any(v_ids)),'[]')
  ) into v_result from public.members m where m.id=p_member_id;
  if v_result is null then raise exception 'Membre introuvable.' using errcode='P0002'; end if;
  return v_result;
end;
$$;

create function public.prepare_member_deletion(p_member_id uuid,p_expected_member_number text,p_mode text,p_reason text) returns uuid
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_member public.members%rowtype; v_user uuid; v_users uuid[]; v_preview jsonb; v_op uuid;
begin
  perform public.member_deletion_require_actor();
  if p_mode not in ('keep','delete') or p_mode is null or length(trim(coalesce(p_reason,''))) not between 10 and 1000 then
    raise exception 'Choisissez le traitement financier et un motif de 10 à 1000 caractères.' using errcode='22023';
  end if;
  select * into v_member from public.members m where m.id=p_member_id for update;
  if not found then raise exception 'Membre introuvable.' using errcode='P0002'; end if;
  if p_expected_member_number is distinct from v_member.member_number then raise exception 'Le numéro ADEIO de confirmation ne correspond pas.' using errcode='22023'; end if;
  select array_agg(distinct u.id) into v_users from (
    select v_member.user_id as id
    union select o.user_id from public.member_onboarding o where o.member_id=p_member_id
    union select (v.value)::uuid from public.audit_log a
      cross join lateral (values(a.before_value->>'user_id'),(a.after_value->>'user_id')) v(value)
      where a.target_table='members' and a.target_id=p_member_id::text and v.value ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
  ) u where u.id is not null;
  if coalesce(cardinality(v_users),0)>1 then raise exception 'Plusieurs comptes apparaissent dans l’historique de cette fiche. Vérification manuelle nécessaire.' using errcode='23514'; end if;
  v_user:=v_users[1];
  perform public.member_deletion_check_account(v_user,p_member_id);
  if exists(select 1 from public.members m where m.user_id=v_user and m.id<>p_member_id) then raise exception 'Compte déjà lié à une autre fiche.' using errcode='23514'; end if;
  if v_member.photo_path is not null and not starts_with(v_member.photo_path,p_member_id::text||'/') then raise exception 'Photo hors du dossier du membre : suppression refusée.' using errcode='23514'; end if;
  if exists(select 1 from public.member_deletion_operations o where o.member_id=p_member_id and o.status not in ('completed','cancelled')) then
    raise exception 'Une suppression est déjà préparée pour ce membre. Ouvrez son suivi.' using errcode='55000';
  end if;
  v_preview:=public.member_deletion_preview(p_member_id,p_mode);
  insert into public.member_deletion_operations(owner_id,member_id,auth_user_id,finance_mode,reason,preview_hash,preview,identity_values)
    values(auth.uid(),p_member_id,v_user,p_mode,trim(p_reason),md5(v_preview::text),
      jsonb_build_object('member_number',v_member.member_number,'member_name',v_member.first_name||' '||v_member.last_name,
        'dues',jsonb_array_length(v_preview->'dues'),'payments',jsonb_array_length(v_preview->'payments'),
        'transactions',jsonb_array_length(v_preview->'transactions'),'files',jsonb_array_length(v_preview->'files')),
      array_remove(array[v_member.first_name,v_member.last_name,v_member.first_name||' '||v_member.last_name,v_member.photo_path,
        (select d.email from public.member_private_details d where d.member_id=p_member_id),
        (select d.phone from public.member_private_details d where d.member_id=p_member_id)],null)) returning id into v_op;
  insert into public.member_deletion_targets(operation_id,kind,bucket,target)
    select v_op,'storage',f->>'bucket',f->>'path' from jsonb_array_elements(v_preview->'files') f;
  if v_user is not null then insert into public.member_deletion_targets(operation_id,kind,target) values(v_op,'auth',v_user::text); end if;
  return v_op;
end;
$$;

create function public.claim_member_deletion(p_operation_id uuid,p_confirm boolean) returns uuid
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_op public.member_deletion_operations%rowtype; v_token uuid:=gen_random_uuid();
begin
  perform public.member_deletion_require_actor();
  if p_confirm is distinct from true then raise exception 'Confirmation explicite requise.' using errcode='22023'; end if;
  select * into v_op from public.member_deletion_operations o where o.id=p_operation_id for update;
  if not found or v_op.owner_id<>auth.uid() then raise exception 'Opération inaccessible.' using errcode='42501'; end if;
  if v_op.status in ('completed','cancelled') then raise exception 'Cette opération ne peut pas être reprise.' using errcode='55000'; end if;
  if v_op.lease_expires_at>clock_timestamp() then raise exception 'Une exécution est déjà en cours. Attendez sa fin.' using errcode='55P03'; end if;
  perform public.member_deletion_check_account(v_op.auth_user_id,v_op.member_id);
  update public.member_deletion_operations o set lease_token=v_token,lease_expires_at=clock_timestamp()+interval '3 minutes',status='running',last_error=null,events=o.events||jsonb_build_array(jsonb_build_object('step','claim','actor',auth.uid(),'at',clock_timestamp())) where o.id=v_op.id;
  return v_token;
end;
$$;

create function public.assert_member_deletion_lease(p_operation_id uuid,p_token uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_op public.member_deletion_operations%rowtype;
begin
  perform public.member_deletion_require_actor();
  select * into v_op from public.member_deletion_operations o where o.id=p_operation_id for update;
  if not found or v_op.owner_id<>auth.uid() or v_op.status<>'running' or p_token is null
    or v_op.lease_token is distinct from p_token or v_op.lease_expires_at is null or v_op.lease_expires_at<=clock_timestamp() then
    raise exception 'Verrou perdu ou expiré : aucune nouvelle étape ne peut démarrer.' using errcode='55P03';
  end if;
  perform public.member_deletion_check_account(v_op.auth_user_id,v_op.member_id);
  update public.member_deletion_operations o set lease_expires_at=clock_timestamp()+interval '3 minutes' where o.id=v_op.id;
end;
$$;

-- Redact identity fields, not financial evidence. UUIDs, dates, amounts, author,
-- action, reason and table/key associations remain. No DELETE of audit records.
create function public.redact_deleted_member_identity(p_value jsonb,p_label text,p_values text[]) returns jsonb
language plpgsql immutable set search_path=pg_catalog,public,pg_temp as $$
declare v_result jsonb; v_key text; v_item jsonb; v_text text; v_identity text;
  v_tail text; v_redacted text; v_position integer; v_length integer;
begin
  if p_value is null then return null; end if;
  if jsonb_typeof(p_value)='object' then
    v_result:='{}';
    for v_key,v_item in select key,value from jsonb_each(p_value) loop
      if v_key ~* '^(first_name|last_name|full_name|display_name|name|email|phone|telephone|address|photo_path|photo_url|study_program|institution|review_comment|note|token|token_hash)$' then
        v_result:=v_result||jsonb_build_object(v_key,case when v_item='null'::jsonb then v_item else to_jsonb(p_label) end);
      elsif v_key ~ '(^id$|_ids?$|_at$)' then
        v_result:=v_result||jsonb_build_object(v_key,v_item);
      else v_result:=v_result||jsonb_build_object(v_key,public.redact_deleted_member_identity(v_item,p_label,p_values)); end if;
    end loop;
    return v_result;
  elsif jsonb_typeof(p_value)='array' then
    select coalesce(jsonb_agg(public.redact_deleted_member_identity(value,p_label,p_values) order by ord),'[]') into v_result from jsonb_array_elements(p_value) with ordinality a(value,ord);
    return v_result;
  elsif jsonb_typeof(p_value)='string' then
    v_text:=p_value#>>'{}';
    foreach v_identity in array p_values loop
      -- Literal, whole-token replacement: a short name must not alter an
      -- unrelated word, identifier or the evidence contained in a reason.
      if length(v_identity)>=3 then
        v_tail:=v_text; v_redacted:=''; v_length:=length(v_identity);
        loop
          v_position:=strpos(v_tail,v_identity);
          exit when v_position=0;
          if (v_position=1 or substr(v_tail,v_position-1,1)!~'[[:alnum:]_]')
            and (v_position+v_length>length(v_tail) or substr(v_tail,v_position+v_length,1)!~'[[:alnum:]_]') then
            v_redacted:=v_redacted||left(v_tail,v_position-1)||p_label;
          else
            v_redacted:=v_redacted||left(v_tail,v_position+v_length-1);
          end if;
          v_tail:=substr(v_tail,v_position+v_length);
        end loop;
        v_text:=v_redacted||v_tail;
      end if;
    end loop;
    return to_jsonb(v_text);
  end if;
  return p_value;
end;
$$;

create function public.guard_member_deletion_audit() returns trigger
language plpgsql set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_op public.member_deletion_operations%rowtype;
begin
  if tg_op='UPDATE' and current_user='postgres' and public.is_super_admin() then
    select * into v_op from public.member_deletion_operations o
    where o.id::text=current_setting('adeio.member_audit_redaction_operation',true)
      and o.owner_id=auth.uid() and o.status='running' and o.lease_expires_at>clock_timestamp();
    if found and (old.target_table||':'||old.target_id)=any(v_op.audit_ids)
      and (to_jsonb(new)-'before_value'-'after_value')=(to_jsonb(old)-'before_value'-'after_value')
      and new.before_value is not distinct from public.redact_deleted_member_identity(old.before_value,'Membre supprimé n° '||v_op.member_id,v_op.identity_values)
      and new.after_value is not distinct from public.redact_deleted_member_identity(old.after_value,'Membre supprimé n° '||v_op.member_id,v_op.identity_values) then return new; end if;
  end if;
  raise exception 'Le journal d’audit est en ajout seul ; seules les identités peuvent être anonymisées par le workflow contrôlé.' using errcode='55000';
end;
$$;
create trigger audit_log_immutable before update or delete on public.audit_log for each row execute function public.guard_member_deletion_audit();

create function public.redact_member_deletion_audit(p_operation_id uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_op public.member_deletion_operations%rowtype; v_count integer;
begin
  perform public.member_deletion_require_actor();
  select * into v_op from public.member_deletion_operations o where o.id=p_operation_id and o.owner_id=auth.uid() and o.status='running' for update;
  if not found then raise exception 'Anonymisation hors du workflow refusée.' using errcode='42501'; end if;
  perform set_config('adeio.member_audit_redaction_operation',v_op.id::text,true);
  update public.audit_log a set
    before_value=public.redact_deleted_member_identity(a.before_value,'Membre supprimé n° '||v_op.member_id,v_op.identity_values),
    after_value=public.redact_deleted_member_identity(a.after_value,'Membre supprimé n° '||v_op.member_id,v_op.identity_values)
    where (a.target_table||':'||a.target_id)=any(v_op.audit_ids);
  get diagnostics v_count=row_count;
  insert into public.audit_log(actor_id,action,target_table,target_id,after_value) values(auth.uid(),'UPDATE','member_deletion_operations',v_op.id::text,
    jsonb_build_object('action','anonymize_identity','member_id',v_op.member_id,'reason',v_op.reason,'actor_role','super_admin','audit_rows_preserved',v_count));
  perform set_config('adeio.member_audit_redaction_operation','',true);
end;
$$;

create function public.execute_member_deletion_database(p_operation_id uuid,p_token uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_op public.member_deletion_operations%rowtype; v_ids uuid[]; v_id uuid; v_audit_ids text[]; v_title text;
begin
  perform public.assert_member_deletion_lease(p_operation_id,p_token);
  select * into v_op from public.member_deletion_operations o where o.id=p_operation_id for update;
  if v_op.database_done then return; end if;
  -- Prevent a new report, allocation, correction or member update between
  -- validation and commit. Deadlock/serialization failure rolls back this phase.
  lock table public.financial_reports in share mode;
  lock table public.user_roles,public.members,public.contribution_dues,public.contribution_payments,
    public.contribution_allocations,public.financial_transactions,public.financial_attachments in share row exclusive mode;
  perform public.member_deletion_check_account(v_op.auth_user_id,v_op.member_id);
  if md5(public.member_deletion_preview(v_op.member_id,v_op.finance_mode)::text)<>v_op.preview_hash then
    raise exception 'Les données ont changé depuis la préparation. Annulez cette préparation et vérifiez un nouvel aperçu.' using errcode='40001';
  end if;
  if exists(select 1 from public.members m where m.user_id=v_op.auth_user_id and m.id<>v_op.member_id) then raise exception 'Le compte a été rattaché à une autre fiche.' using errcode='23514'; end if;
  v_ids:=public.member_deletion_finance_ids(v_op.member_id);
  if v_op.finance_mode='delete' then
    select r.title into v_title from public.financial_reports r where r.status='published' and (
      exists(select 1 from public.financial_transactions t where t.id=any(v_ids) and t.occurred_on between r.period_start and r.period_end)
      or exists(select 1 from public.contribution_payments p where p.member_id=v_op.member_id and p.paid_on between r.period_start and r.period_end)
      or exists(select 1 from public.contribution_dues d where d.member_id=v_op.member_id and d.due_on between r.period_start and r.period_end)) limit 1;
    if found then raise exception 'Suppression financière refusée : le bilan % est publié. Retirez-le pour correction ou conservez les finances.',v_title using errcode='55000'; end if;
    if exists(select 1 from public.contribution_payments p where p.financial_transaction_id=any(v_ids) and p.member_id<>v_op.member_id) then raise exception 'Chaîne financière partagée avec un autre membre.' using errcode='55000'; end if;
  end if;
  perform set_config('adeio.anonymize_member_id',v_op.member_id::text,true);
  if v_op.finance_mode='keep' then
    update public.members m set first_name='Membre supprimé',last_name=m.id::text,user_id=null,
      photo_path=null,photo_public_consent=false,status='former',archived_at=coalesce(m.archived_at,now()),
      created_by=case when m.created_by=v_op.auth_user_id then null else m.created_by end,
      photo_updated_by=case when m.photo_updated_by=v_op.auth_user_id then null else m.photo_updated_by end where m.id=v_op.member_id;
  end if;
  select array_agg(distinct s.key) into v_audit_ids from (
    select 'members:'||v_op.member_id key
    union select 'member_private_details:'||v_op.member_id
    union select 'member_card_reviews:'||v_op.member_id
    union select 'member_onboarding:'||v_op.auth_user_id
    union select 'profiles:'||v_op.auth_user_id
    union select 'user_roles:'||v_op.auth_user_id||':member'
    union select a.target_table||':'||a.target_id from public.audit_log a
      where a.target_table in ('members','profiles','member_private_details','membership_periods','member_onboarding',
        'member_education_periods','member_lifecycle_events','member_card_issuances','member_card_reviews',
        'member_qr_tokens','executive_members','contribution_dues','contribution_payments','contribution_allocations')
      and (a.before_value->>'member_id'=v_op.member_id::text or a.after_value->>'member_id'=v_op.member_id::text
        or a.before_value->>'user_id'=v_op.auth_user_id::text or a.after_value->>'user_id'=v_op.auth_user_id::text)
    union select 'membership_periods:'||m.id from public.membership_periods m where m.member_id=v_op.member_id
    union select 'member_education_periods:'||e.id from public.member_education_periods e where e.member_id=v_op.member_id
    union select 'member_lifecycle_events:'||e.id from public.member_lifecycle_events e where e.member_id=v_op.member_id
    union select 'member_qr_tokens:'||q.id from public.member_qr_tokens q where q.member_id=v_op.member_id
    union select 'member_card_issuances:'||c.id from public.member_card_issuances c where c.member_id=v_op.member_id
    union select 'executive_members:'||e.id from public.executive_members e where e.member_id=v_op.member_id
    union select 'contribution_dues:'||d.id from public.contribution_dues d where d.member_id=v_op.member_id
    union select 'contribution_payments:'||p.id from public.contribution_payments p where p.member_id=v_op.member_id
    union select 'contribution_allocations:'||a.payment_id||':'||a.due_id from public.contribution_allocations a where a.member_id=v_op.member_id
    union select 'financial_transactions:'||unnest(v_ids)
    union select 'financial_attachments:'||a.id from public.financial_attachments a where a.transaction_id=any(v_ids)
  ) s where s.key is not null;
  update public.member_deletion_operations o set audit_ids=v_audit_ids where o.id=v_op.id;
  perform set_config('adeio.member_deletion_database_operation',v_op.id::text,true);
  perform set_config('adeio.anonymize_member_id',v_op.member_id::text,true);
  if v_op.finance_mode='delete' then
    perform set_config('adeio.member_permanent_deletion_member_id',v_op.member_id::text,true);
    perform set_config('adeio.member_permanent_deletion_transaction_ids',array_to_string(v_ids,','),true);
    delete from public.contribution_allocations a where a.member_id=v_op.member_id;
    delete from public.financial_attachments a where a.transaction_id=any(v_ids);
    delete from public.contribution_payments p where p.member_id=v_op.member_id;
    foreach v_id in array v_ids loop delete from public.financial_transactions t where t.id=v_id; end loop;
    delete from public.contribution_dues d where d.member_id=v_op.member_id;
  end if;
  -- Card snapshots contain names, education and photo references: remove the
  -- personal issuance, preserving official assets and a redacted audit snapshot.
  insert into public.audit_log(actor_id,action,target_table,target_id,before_value)
    select auth.uid(),'DELETE','member_card_issuances',c.id::text,to_jsonb(c) from public.member_card_issuances c where c.member_id=v_op.member_id;
  delete from public.member_card_issuances c where c.member_id=v_op.member_id;
  insert into public.audit_log(actor_id,action,target_table,target_id,before_value)
    select auth.uid(),'DELETE','member_card_reviews',c.member_id::text,to_jsonb(c) from public.member_card_reviews c where c.member_id=v_op.member_id;
  insert into public.audit_log(actor_id,action,target_table,target_id,before_value)
    select auth.uid(),'DELETE','member_education_periods',e.id::text,to_jsonb(e) from public.member_education_periods e where e.member_id=v_op.member_id;
  insert into public.audit_log(actor_id,action,target_table,target_id,before_value)
    select auth.uid(),'DELETE','member_lifecycle_events',e.id::text,to_jsonb(e) from public.member_lifecycle_events e where e.member_id=v_op.member_id;
  insert into public.audit_log(actor_id,action,target_table,target_id,before_value)
    select auth.uid(),'DELETE','member_onboarding',o.user_id::text,to_jsonb(o) from public.member_onboarding o where o.member_id=v_op.member_id;
  delete from public.member_card_reviews c where c.member_id=v_op.member_id;
  delete from public.member_qr_tokens q where q.member_id=v_op.member_id;
  delete from public.executive_members e where e.member_id=v_op.member_id;
  delete from public.member_education_periods e where e.member_id=v_op.member_id;
  delete from public.member_lifecycle_events e where e.member_id=v_op.member_id;
  delete from public.member_onboarding o where o.member_id=v_op.member_id;
  delete from public.member_private_details d where d.member_id=v_op.member_id;
  delete from public.membership_periods m where m.member_id=v_op.member_id;
  if v_op.finance_mode='delete' then delete from public.members m where m.id=v_op.member_id; end if;
  update public.member_deletion_operations o set database_done=true,events=o.events||jsonb_build_array(jsonb_build_object('step','database','result','completed','at',clock_timestamp())) where o.id=v_op.id;
  perform public.redact_member_deletion_audit(v_op.id);
  insert into public.audit_log(actor_id,action,target_table,target_id,after_value) values(auth.uid(),'DELETE','member_deletion_operations',v_op.id::text,
    jsonb_build_object('step','database','member_id',v_op.member_id,'reason',v_op.reason,'actor_role','super_admin','finance_mode',v_op.finance_mode,'preview',v_op.preview-'member_name'));
  perform set_config('adeio.member_deletion_database_operation','',true);
  perform set_config('adeio.anonymize_member_id','',true);
  perform set_config('adeio.member_permanent_deletion_member_id','',true);
  perform set_config('adeio.member_permanent_deletion_transaction_ids','',true);
end;
$$;

-- After the SQL commit, disallow re-linking/re-activating the pseudonymous
-- member or granting the pending Auth target administrative powers.
create function public.guard_pending_member_deletion() returns trigger
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_row jsonb:=case when tg_op='DELETE' then to_jsonb(old) else to_jsonb(new) end; v_op public.member_deletion_operations%rowtype;
begin
  if tg_table_name='members' and tg_op='DELETE' and not exists (
    select 1 from public.member_deletion_operations o where o.member_id=(v_row->>'id')::uuid
      and o.owner_id=auth.uid() and o.status='running' and public.is_super_admin()
      and o.id::text=current_setting('adeio.member_deletion_database_operation',true)) then
    raise exception 'La suppression d’un membre exige le workflow suivi du Super Admin.' using errcode='42501';
  end if;
  select * into v_op from public.member_deletion_operations o where o.status<>'cancelled' and o.database_done and
    ((tg_table_name='members' and (o.member_id=(v_row->>'id')::uuid or o.auth_user_id=(v_row->>'user_id')::uuid))
      or (tg_table_name in ('user_roles','member_onboarding') and o.auth_user_id=(v_row->>'user_id')::uuid)) limit 1;
  if found and current_setting('adeio.member_deletion_database_operation',true) is distinct from v_op.id::text then
    -- Auth's final cascade is allowed only for removal of the ordinary member role.
    if tg_table_name='user_roles' and tg_op='DELETE' and to_jsonb(old)->>'role'='member' and not exists(select 1 from auth.users u where u.id=v_op.auth_user_id) then return old; end if;
    raise exception 'Cette identité appartient à une suppression suivie ; aucune réactivation ou attribution de rôle n’est autorisée.' using errcode='55000';
  end if;
  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;
create trigger members_pending_deletion_guard before insert or update or delete on public.members for each row execute function public.guard_pending_member_deletion();
create trigger roles_pending_deletion_guard before insert or update or delete on public.user_roles for each row execute function public.guard_pending_member_deletion();
create trigger onboarding_pending_deletion_guard before insert or update or delete on public.member_onboarding for each row execute function public.guard_pending_member_deletion();

create function public.complete_member_deletion_target(p_operation_id uuid,p_token uuid,p_target_id uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_target public.member_deletion_targets%rowtype;
begin
  perform public.assert_member_deletion_lease(p_operation_id,p_token);
  if not exists(select 1 from public.member_deletion_operations o where o.id=p_operation_id and o.database_done) then raise exception 'La phase en base doit être terminée.' using errcode='55000'; end if;
  select * into v_target from public.member_deletion_targets t where t.id=p_target_id and t.operation_id=p_operation_id for update;
  if not found then raise exception 'Cible inconnue.' using errcode='22023'; end if;
  if (v_target.kind='auth' and exists(select 1 from auth.users u where u.id=v_target.target::uuid))
    or (v_target.kind='storage' and exists(select 1 from storage.objects o where o.bucket_id=v_target.bucket and o.name=v_target.target)) then
    raise exception 'La cible existe encore. La suppression ne peut pas être déclarée terminée.' using errcode='55000';
  end if;
  update public.member_deletion_targets t set done=true,completed_at=now() where t.id=v_target.id;
  update public.member_deletion_operations o set events=o.events||jsonb_build_array(jsonb_build_object('step',v_target.kind,'target_id',v_target.id,'result','completed','at',clock_timestamp())) where o.id=p_operation_id;
end;
$$;

create function public.finish_member_deletion(p_operation_id uuid,p_token uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
declare v_op public.member_deletion_operations%rowtype;
begin
  perform public.assert_member_deletion_lease(p_operation_id,p_token);
  select * into v_op from public.member_deletion_operations o where o.id=p_operation_id;
  if not v_op.database_done or exists(select 1 from public.member_deletion_targets t where t.operation_id=p_operation_id and not t.done)
    or exists(select 1 from auth.users u where u.id=v_op.auth_user_id)
    or exists(select 1 from public.member_deletion_targets t join storage.objects s on s.bucket_id=t.bucket and s.name=t.target where t.operation_id=p_operation_id and t.kind='storage')
    or exists(select 1 from storage.objects s where s.bucket_id='member-photos' and starts_with(s.name,v_op.member_id::text||'/')) then
    raise exception 'Des cibles restent présentes : suppression incomplète.' using errcode='55000';
  end if;
  if exists(select 1 from public.profiles p where p.user_id=v_op.auth_user_id)
    or exists(select 1 from public.user_roles r where r.user_id=v_op.auth_user_id)
    or exists(select 1 from public.member_onboarding m where m.member_id=v_op.member_id or m.user_id=v_op.auth_user_id)
    or exists(select 1 from public.member_card_issuances c where c.member_id=v_op.member_id)
    or exists(select 1 from public.member_private_details d where d.member_id=v_op.member_id) then
    raise exception 'Des données personnelles ou des accès subsistent.' using errcode='55000';
  end if;
  if v_op.finance_mode='delete' and (
    exists(select 1 from public.members m where m.id=v_op.member_id)
    or exists(select 1 from public.contribution_payments p where p.member_id=v_op.member_id)
    or exists(select 1 from public.contribution_dues d where d.member_id=v_op.member_id)
    or exists(select 1 from public.contribution_allocations a where a.member_id=v_op.member_id)) then
    raise exception 'La suppression financière est incomplète.' using errcode='55000';
  end if;
  if v_op.finance_mode='keep' and not exists(select 1 from public.members m where m.id=v_op.member_id
    and m.user_id is null and m.first_name='Membre supprimé' and m.last_name=m.id::text and m.status='former' and m.photo_path is null) then
    raise exception 'La fiche financière pseudonymisée est incohérente.' using errcode='55000';
  end if;
  perform public.redact_member_deletion_audit(v_op.id);
  update public.member_deletion_operations o set status='completed',completed_at=now(),lease_token=null,lease_expires_at=null,
    identity_values='{}',preview=o.preview-'member_name',last_error=null,
    events=public.redact_deleted_member_identity(o.events,'Membre supprimé n° '||o.member_id,o.identity_values)||jsonb_build_array(jsonb_build_object('step','verification','result','completed','at',clock_timestamp())) where o.id=v_op.id;
  insert into public.audit_log(actor_id,action,target_table,target_id,after_value) values(auth.uid(),'UPDATE','member_deletion_operations',v_op.id::text,
    jsonb_build_object('status','completed','member_id',v_op.member_id,'reason',v_op.reason,'actor_role','super_admin'));
end;
$$;

create function public.fail_member_deletion(p_operation_id uuid,p_token uuid,p_error jsonb) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
begin
  perform public.member_deletion_require_actor();
  update public.member_deletion_operations o set status='failed',lease_token=null,lease_expires_at=null,last_error=p_error,
    events=o.events||jsonb_build_array(jsonb_build_object('step','interrupted','error',p_error,'actor',auth.uid(),'at',clock_timestamp()))
    where o.id=p_operation_id and o.owner_id=auth.uid() and o.lease_token=p_token and o.status='running';
  -- A stale worker cannot release a newer worker's lease.
end;
$$;
create function public.cancel_member_deletion_preparation(p_operation_id uuid) returns void
language plpgsql security definer set search_path=pg_catalog,public,auth,pg_temp as $$
begin
  perform public.member_deletion_require_actor();
  update public.member_deletion_operations o set status='cancelled',identity_values='{}',preview=o.preview-'member_name'
    where o.id=p_operation_id and o.owner_id=auth.uid() and not o.database_done
      and o.status in ('prepared','failed') and coalesce(o.lease_expires_at,'-infinity')<=clock_timestamp();
  if not found then raise exception 'La préparation ne peut plus être annulée ; utilisez la reprise.' using errcode='55000'; end if;
end;
$$;

-- Retire the unsafe legacy RPCs: no route can unlink Auth or erase audit rows
-- without the new durable ledger. Definitions retained for migration history.
revoke all on function public.anonymize_member(uuid,text),
  public.prepare_member_permanent_deletion(uuid,text),
  public.cancel_member_permanent_deletion(uuid,text,uuid,boolean),
  public.finalize_member_permanent_deletion(uuid,text) from public,anon,authenticated,service_role;

do $$ declare v_function regprocedure; begin
  for v_function in select p.oid::regprocedure from pg_proc p join pg_namespace n on n.oid=p.pronamespace
    where n.nspname='public' and p.proname in (
      'member_deletion_require_actor','member_deletion_check_account','member_deletion_finance_ids','member_deletion_preview',
      'prepare_member_deletion','claim_member_deletion','assert_member_deletion_lease','redact_deleted_member_identity',
      'guard_member_deletion_audit','redact_member_deletion_audit','execute_member_deletion_database','guard_pending_member_deletion',
      'complete_member_deletion_target','finish_member_deletion','fail_member_deletion','cancel_member_deletion_preparation')
  loop execute format('revoke all on function %s from public,anon,authenticated,service_role',v_function); end loop;
end; $$;
grant execute on function public.prepare_member_deletion(uuid,text,text,text),public.claim_member_deletion(uuid,boolean),
  public.assert_member_deletion_lease(uuid,uuid),public.execute_member_deletion_database(uuid,uuid),
  public.complete_member_deletion_target(uuid,uuid,uuid),public.finish_member_deletion(uuid,uuid),
  public.fail_member_deletion(uuid,uuid,jsonb),public.cancel_member_deletion_preparation(uuid) to authenticated;
commit;
