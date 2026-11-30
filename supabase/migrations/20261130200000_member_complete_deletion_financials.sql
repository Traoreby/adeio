-- Extend the existing Super Admin member deletion path to remove
-- member-linked financial dues, payments, allocations and their ledger rows.
-- Published financial immutability remains enforced outside this exact path.

-- Allow deleting immutable contribution entries only from the explicit,
-- Super Admin-only member deletion transaction context.
create or replace function public.prevent_contribution_payment_rewrite()
returns trigger language plpgsql set search_path = public, auth
as $$
begin
  if tg_op = 'DELETE'
     and auth.uid() is not null
     and public.is_super_admin()
     and current_setting('adeio.member_permanent_deletion_member_id', true) = old.member_id::text then
    return old;
  end if;
  raise exception 'Un paiement de cotisation ne peut pas être modifié ou supprimé hors de la suppression complète autorisée du membre.' using errcode = '55000';
end;
$$;

-- Published transaction immutability remains the default. The exception covers
-- only transaction IDs derived from the target member's own contribution payments.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger language plpgsql set search_path = public, auth
as $$
begin
  if tg_op = 'DELETE' and old.is_published then
    if auth.uid() is not null
       and public.is_super_admin()
       and old.id::text = any(string_to_array(coalesce(current_setting('adeio.member_permanent_deletion_transaction_ids', true), ''), ',')) then
      return old;
    end if;
    raise exception 'Une opération publiée ne peut pas être supprimée.' using errcode = '55000';
  end if;
  if tg_op = 'UPDATE' and old.is_published then
    raise exception 'Une opération publiée est immuable ; créez une écriture rectificative.' using errcode = '55000';
  end if;
  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

-- Fix member permanent deletion against the protected membership/education history triggers.
-- The transaction-local marker is set only after the authenticated Super Admin and safety checks pass.

create or replace function public.prepare_member_permanent_deletion(
  p_member_id uuid,
  p_expected_member_number text
)
returns table(auth_user_id uuid, member_photo_path text, restore_member_link boolean)
language plpgsql
security definer
set search_path = public, auth
as $$
declare
  member_row public.members%rowtype;
  onboarding_user_id uuid;
  historical_user_ids uuid[];
  target_user_id uuid;
begin
  if auth.uid() is null or not public.is_super_admin() then
    raise exception 'SUPER_ADMIN_REQUIRED' using errcode = '42501';
  end if;

  select * into member_row
  from public.members
  where id = p_member_id
  for update;

  if not found then
    raise exception 'MEMBER_NOT_FOUND' using errcode = 'P0002';
  end if;
  if p_expected_member_number is null or p_expected_member_number <> member_row.member_number then
    raise exception 'MEMBER_CONFIRMATION_MISMATCH' using errcode = '22023';
  end if;
  if member_row.photo_path is not null and left(member_row.photo_path, length(p_member_id::text) + 1) <> (p_member_id::text || '/') then
    raise exception 'MEMBER_PHOTO_PATH_CONFLICT' using errcode = '23514';
  end if;

  select o.user_id into onboarding_user_id
  from public.member_onboarding o
  where o.member_id = p_member_id;

  select coalesce(array_agg(distinct case when v.user_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then v.user_id::uuid end), array[]::uuid[])
    into historical_user_ids
  from public.audit_log a
  cross join lateral (values (a.before_value ->> 'user_id'), (a.after_value ->> 'user_id')) as v(user_id)
  where a.target_table = 'members'
    and a.target_id = p_member_id::text
    and v.user_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';

  if cardinality(historical_user_ids) > 1 then
    raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514';
  end if;
  if member_row.user_id is not null and onboarding_user_id is not null and member_row.user_id <> onboarding_user_id then
    raise exception 'MEMBER_AUTH_LINK_CONFLICT' using errcode = '23514';
  end if;
  if member_row.user_id is not null and cardinality(historical_user_ids) = 1 and member_row.user_id <> historical_user_ids[1] then
    raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514';
  end if;
  if onboarding_user_id is not null and cardinality(historical_user_ids) = 1 and onboarding_user_id <> historical_user_ids[1] then
    raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514';
  end if;

  target_user_id := coalesce(member_row.user_id, onboarding_user_id, historical_user_ids[1]);
  if target_user_id is not null and exists (
    select 1 from public.members other_member
    where other_member.user_id = target_user_id and other_member.id <> p_member_id
  ) then
    raise exception 'MEMBER_AUTH_LINK_CONFLICT' using errcode = '23514';
  end if;
  if target_user_id = auth.uid() then
    raise exception 'CANNOT_DELETE_CURRENT_SUPER_ADMIN' using errcode = '42501';
  end if;



  -- Auth.users has a RESTRICT FK from members.user_id. Unlink only after all
  -- guards pass; the app restores this link if Auth deletion fails.
  perform set_config('adeio.anonymize_member_id', p_member_id::text, true);

  if member_row.user_id is not null then
    update public.members set user_id = null where id = p_member_id;
  end if;

  return query select target_user_id, member_row.photo_path, member_row.user_id is not null;
end;
$$;

create or replace function public.finalize_member_permanent_deletion(
  p_member_id uuid,
  p_expected_member_number text
)
returns void
language plpgsql
security definer
set search_path = public, auth, extensions
as $$
declare
  member_row public.members%rowtype;
  onboarding_user_id uuid;
  historical_user_ids uuid[];
  related_audit_ids text[];
  linked_transaction_ids uuid[];
  linked_transaction_delete_order uuid[];
  target_transaction_id uuid;
  target_user_id uuid;
begin
  if auth.uid() is null or not public.is_super_admin() then
    raise exception 'SUPER_ADMIN_REQUIRED' using errcode = '42501';
  end if;

  select * into member_row
  from public.members
  where id = p_member_id
  for update;
  if not found then raise exception 'MEMBER_NOT_FOUND' using errcode = 'P0002'; end if;
  if p_expected_member_number is null or p_expected_member_number <> member_row.member_number then
    raise exception 'MEMBER_CONFIRMATION_MISMATCH' using errcode = '22023';
  end if;
  if member_row.user_id is not null then
    raise exception 'AUTH_ACCOUNT_STILL_LINKED' using errcode = '23514';
  end if;

  select o.user_id into onboarding_user_id
  from public.member_onboarding o
  where o.member_id = p_member_id;
  if onboarding_user_id is not null and exists (select 1 from auth.users u where u.id = onboarding_user_id) then
    raise exception 'AUTH_ACCOUNT_STILL_PRESENT' using errcode = '23514';
  end if;

  select coalesce(array_agg(distinct case when v.user_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then v.user_id::uuid end), array[]::uuid[])
    into historical_user_ids
  from public.audit_log a
  cross join lateral (values (a.before_value ->> 'user_id'), (a.after_value ->> 'user_id')) as v(user_id)
  where a.target_table = 'members'
    and a.target_id = p_member_id::text
    and v.user_id ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  if cardinality(historical_user_ids) > 1 then
    raise exception 'MEMBER_AUTH_HISTORY_CONFLICT' using errcode = '23514';
  end if;
  if exists (select 1 from auth.users u where u.id = any(historical_user_ids)) then
    raise exception 'AUTH_ACCOUNT_STILL_PRESENT' using errcode = '23514';
  end if;
  if exists (
    select 1 from public.members other_member
    where other_member.user_id = any(historical_user_ids) and other_member.id <> p_member_id
  ) then
    raise exception 'MEMBER_AUTH_LINK_CONFLICT' using errcode = '23514';
  end if;

  with recursive related_transactions(id, depth, path) as (
    select payment.financial_transaction_id, 0, array[payment.financial_transaction_id]::uuid[]
    from public.contribution_payments payment where payment.member_id = p_member_id
    union all
    select child.id, parent.depth + 1, parent.path || child.id
    from public.financial_transactions child
    join related_transactions parent on child.correction_of = parent.id
    where not child.id = any(parent.path)
  )
  select coalesce(array_agg(distinct id), array[]::uuid[]) into linked_transaction_ids
  from related_transactions;

  with recursive related_transactions(id, depth, path) as (
    select payment.financial_transaction_id, 0, array[payment.financial_transaction_id]::uuid[]
    from public.contribution_payments payment where payment.member_id = p_member_id
    union all
    select child.id, parent.depth + 1, parent.path || child.id
    from public.financial_transactions child
    join related_transactions parent on child.correction_of = parent.id
    where not child.id = any(parent.path)
  ), depths as (
    select id, max(depth) as depth from related_transactions group by id
  )
  select coalesce(array_agg(id order by depth desc), array[]::uuid[]) into linked_transaction_delete_order
  from depths;

  select coalesce(array_agg(id), array[]::text[]) into related_audit_ids
  from (
    select p_member_id::text as id
    union select review.member_id::text from public.member_card_reviews review where review.member_id = p_member_id
    union select unnest(historical_user_ids)::text
    union select user_id::text || ':member' from unnest(historical_user_ids) as historical(user_id)
    union select membership.id::text from public.membership_periods membership where membership.member_id = p_member_id
    union select qr.id::text from public.member_qr_tokens qr where qr.member_id = p_member_id
    union select issuance.id::text from public.member_card_issuances issuance where issuance.member_id = p_member_id
    union select executive.id::text from public.executive_members executive where executive.member_id = p_member_id
    union select due.id::text from public.contribution_dues due where due.member_id = p_member_id
    union select education.id::text from public.member_education_periods education where education.member_id = p_member_id
    union select lifecycle.id::text from public.member_lifecycle_events lifecycle where lifecycle.member_id = p_member_id
    union select payment.id::text from public.contribution_payments payment where payment.member_id = p_member_id
    union select allocation.payment_id::text || ':' || allocation.due_id::text from public.contribution_allocations allocation where allocation.member_id = p_member_id
    union select unnest(linked_transaction_ids)::text
    union select attachment.id::text from public.financial_attachments attachment where attachment.transaction_id = any(linked_transaction_ids)
  ) related;

  -- Auth deletion nulls actor_id FKs. Also redact this account UUID wherever
  -- an unrelated audit snapshot recorded it as a creator or related user.
  foreach target_user_id in array historical_user_ids loop
    update public.audit_log a
    set before_value = public.scrub_member_user_id(a.before_value, target_user_id),
        after_value = public.scrub_member_user_id(a.after_value, target_user_id)
    where (a.before_value is not null and a.before_value::text like '%' || target_user_id::text || '%')
       or (a.after_value is not null and a.after_value::text like '%' || target_user_id::text || '%');
  end loop;

  perform set_config('adeio.anonymize_member_id', p_member_id::text, true);
  perform set_config('adeio.member_permanent_deletion_member_id', p_member_id::text, true);
  perform set_config('adeio.member_permanent_deletion_transaction_ids', array_to_string(linked_transaction_ids, ','), true);

  delete from public.contribution_allocations where member_id = p_member_id;
  delete from public.financial_attachments where transaction_id = any(linked_transaction_ids);
  delete from public.contribution_payments where member_id = p_member_id;
  foreach target_transaction_id in array linked_transaction_delete_order loop
    delete from public.financial_transactions where id = target_transaction_id;
  end loop;

  -- Member-linked financial records are deleted inside this Super Admin RPC;
  -- unrelated association entries authored by the member remain with a null creator.
  delete from public.contribution_dues where member_id = p_member_id;
  delete from public.executive_members where member_id = p_member_id;
  delete from public.member_education_periods where member_id = p_member_id;
  delete from public.member_lifecycle_events where member_id = p_member_id;
  delete from public.member_onboarding where member_id = p_member_id;
  delete from public.member_qr_tokens where member_id = p_member_id;
  delete from public.member_private_details where member_id = p_member_id;
  delete from public.membership_periods where member_id = p_member_id;
  delete from public.members where id = p_member_id;

  -- Remove identifying audit snapshots for this record and its account. Keep
  -- one non-identifying audit entry that records that a permanent deletion ran.
  delete from public.audit_log
  where target_id = any(related_audit_ids)
    and target_table = any(array[
      'members','member_private_details','membership_periods','member_qr_tokens',
      'member_card_reviews','member_card_issuances',
      'executive_members','contribution_dues','contribution_payments',
      'contribution_allocations','financial_transactions','financial_attachments','profiles','user_roles','member_onboarding',
      'member_education_periods','member_lifecycle_events'
    ]::text[]);

  insert into public.audit_log(actor_id, action, target_table, target_id, before_value, after_value)
  values (auth.uid(), 'DELETE', 'member_permanent_deletion', extensions.gen_random_uuid()::text,
    null, jsonb_build_object('member_data_permanently_deleted', true));
end;
$$;

revoke all on function public.prepare_member_permanent_deletion(uuid, text) from public, anon;
revoke all on function public.finalize_member_permanent_deletion(uuid, text) from public, anon;
grant execute on function public.prepare_member_permanent_deletion(uuid, text) to authenticated;
grant execute on function public.finalize_member_permanent_deletion(uuid, text) to authenticated;
