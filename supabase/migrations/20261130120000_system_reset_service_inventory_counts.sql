-- Count reset inventory through a narrowly-scoped SECURITY DEFINER RPC.
-- The service_role intentionally has no direct SELECT grant on most business
-- tables; this avoids broadening table privileges or changing any RLS policy.

create or replace function public.get_adeio_system_reset_inventory_counts(p_actor_id uuid)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  table_name text;
  row_count bigint;
  original_state text;
  original_message text;
  table_counts jsonb := '{}'::jsonb;
  super_admin_ids jsonb;
  actor_roles jsonb;
  actor_profile_count bigint;
  unclassified_tables jsonb;
  known_tables text[] := array[
    'announcements','audit_log','contribution_allocations','contribution_dues',
    'contribution_payments','contribution_plan_tariff_changes','contribution_plan_tariffs',
    'contribution_plans','documents','executive_members','executive_positions','executive_terms',
    'financial_attachments','financial_reports','financial_transactions','financial_years',
    'member_card_issuances','member_card_official_assets','member_card_reviews',
    'member_education_periods','member_institutions','member_lifecycle_events','member_onboarding',
    'member_private_details','member_qr_tokens','members','membership_periods','profiles','settings',
    'study_programs','system_reset_locks','system_reset_runs','system_reset_targets',
    'transaction_categories','user_roles'
  ];
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  if p_actor_id is null then
    raise exception 'RESET_ACTOR_REQUIRED' using errcode = '22023';
  end if;

  select coalesce(jsonb_agg(ur.user_id order by ur.user_id), '[]'::jsonb)
  into super_admin_ids
  from public.user_roles ur
  where ur.role = 'super_admin'::public.app_role;

  select coalesce(jsonb_agg(ur.role::text order by ur.role::text), '[]'::jsonb)
  into actor_roles
  from public.user_roles ur
  where ur.user_id = p_actor_id;

  select count(*) into actor_profile_count
  from public.profiles p
  where p.user_id = p_actor_id;

  foreach table_name in array known_tables loop
    if to_regclass(format('public.%I', table_name)) is null then
      raise exception using
        errcode = 'P0001',
        message = format('RESET_COUNT_UNAVAILABLE:%s:42P01', table_name),
        detail = 'The classified relation does not exist in schema public.';
    end if;
    begin
      execute format('select count(*) from public.%I', table_name) into row_count;
    exception when others then
      get stacked diagnostics
        original_state = returned_sqlstate,
        original_message = message_text;
      raise exception using
        errcode = 'P0001',
        message = format('RESET_COUNT_UNAVAILABLE:%s:%s', table_name, original_state),
        detail = original_message;
    end;
    table_counts := table_counts || jsonb_build_object(table_name, row_count);
  end loop;

  unclassified_tables := public.inspect_adeio_system_reset_inventory() -> 'unclassified_tables_with_data';

  return jsonb_build_object(
    'table_counts', table_counts,
    'super_admin_ids', super_admin_ids,
    'actor_roles', actor_roles,
    'actor_profile_count', actor_profile_count,
    'unclassified_tables_with_data', coalesce(unclassified_tables, '[]'::jsonb)
  );
end;
$$;

revoke all on function public.get_adeio_system_reset_inventory_counts(uuid) from public, anon, authenticated;
grant execute on function public.get_adeio_system_reset_inventory_counts(uuid) to service_role;
