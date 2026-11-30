-- The production inventory includes financial_reports as operational data.
-- Keep the reset catalog aligned with the actual schema so its read-only
-- preflight can proceed only after every public data table is classified.
create or replace function public.inspect_adeio_system_reset_inventory()
returns jsonb
language plpgsql security definer
set search_path = pg_catalog, public, auth, pg_temp
as $$
declare
  table_row record;
  row_count bigint;
  unclassified jsonb := '[]'::jsonb;
  known_tables text[] := array[
    'profiles','user_roles','settings','members','member_private_details','membership_periods',
    'member_qr_tokens','executive_terms','executive_positions','executive_members','announcements',
    'documents','transaction_categories','financial_transactions','financial_attachments','financial_reports',
    'contribution_plans','contribution_dues','contribution_payments','contribution_allocations','audit_log',
    'member_onboarding','member_education_periods','member_lifecycle_events','member_card_reviews',
    'member_card_official_assets','member_card_issuances','study_programs','member_institutions',
    'contribution_plan_tariff_changes','contribution_plan_tariffs','financial_years',
    'system_reset_runs','system_reset_targets','system_reset_locks'
  ];
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  for table_row in
    select c.relname
    from pg_catalog.pg_class c
    join pg_catalog.pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r','p') and not (c.relname = any(known_tables))
    order by c.relname
  loop
    execute format('select count(*) from public.%I', table_row.relname) into row_count;
    if row_count > 0 then
      unclassified := unclassified || jsonb_build_array(jsonb_build_object('table', table_row.relname, 'rows', row_count));
    end if;
  end loop;
  return jsonb_build_object('unclassified_tables_with_data', unclassified);
end;
$$;

revoke all on function public.inspect_adeio_system_reset_inventory() from public, anon, authenticated;
grant execute on function public.inspect_adeio_system_reset_inventory() to service_role;
