-- Keep Supabase's safeupdate protection enabled while allowing the controlled
-- reset RPC to delete its explicitly authorized rows. This migration changes
-- only the body of the existing purge RPC; it does not execute that function.
-- Every DELETE is constrained by the active service-role reset context.

do $$
declare
  v_definition text;
  v_unfiltered_count integer;
  v_delete_count integer;
  v_guarded_delete_count integer;
begin
  if to_regprocedure('public.purge_adeio_operational_data(uuid,uuid,uuid)') is null then
    raise exception 'RESET_PURGE_FUNCTION_MISSING' using errcode = '42883';
  end if;

  v_definition := pg_get_functiondef(
    'public.purge_adeio_operational_data(uuid,uuid,uuid)'::regprocedure
  );

  select count(*) into v_unfiltered_count
  from regexp_matches(
    v_definition,
    'delete[[:space:]]+from[[:space:]]+public\.[a-z_]+[[:space:]]*;',
    'gi'
  );
  if v_unfiltered_count <> 20 then
    raise exception 'RESET_PURGE_UNFILTERED_DELETE_COUNT_UNEXPECTED:%', v_unfiltered_count
      using errcode = '55000';
  end if;

  -- safeupdate requires a WHERE clause for each DELETE. The context helper is
  -- true only for the service-role call currently holding a valid reset run.
  v_definition := regexp_replace(
    v_definition,
    '(delete[[:space:]]+from[[:space:]]+public\.[a-z_]+)[[:space:]]*;',
    '\1 where public.adeio_system_reset_context_active();',
    'gi'
  );

  if position(
    E'delete from public.financial_reports report_row\n    where not exists ('
    in v_definition
  ) = 0 then
    raise exception 'RESET_PURGE_REPORT_DELETE_SHAPE_UNEXPECTED' using errcode = '55000';
  end if;
  v_definition := replace(
    v_definition,
    E'delete from public.financial_reports report_row\n    where not exists (',
    E'delete from public.financial_reports report_row\n    where public.adeio_system_reset_context_active()\n      and not exists ('
  );

  if position(
    E'delete from public.financial_transactions transaction_row\n    where not exists ('
    in v_definition
  ) = 0 then
    raise exception 'RESET_PURGE_TRANSACTION_DELETE_SHAPE_UNEXPECTED' using errcode = '55000';
  end if;
  v_definition := replace(
    v_definition,
    E'delete from public.financial_transactions transaction_row\n    where not exists (',
    E'delete from public.financial_transactions transaction_row\n    where public.adeio_system_reset_context_active()\n      and not exists ('
  );

  if position(
    'delete from public.profiles where user_id <> run_row.preserved_super_admin_id;'
    in v_definition
  ) = 0 then
    raise exception 'RESET_PURGE_PROFILE_DELETE_SHAPE_UNEXPECTED' using errcode = '55000';
  end if;
  v_definition := replace(
    v_definition,
    'delete from public.profiles where user_id <> run_row.preserved_super_admin_id;',
    'delete from public.profiles where public.adeio_system_reset_context_active() and user_id <> run_row.preserved_super_admin_id;'
  );

  if position(
    'delete from public.user_roles where user_id <> run_row.preserved_super_admin_id;'
    in v_definition
  ) = 0 then
    raise exception 'RESET_PURGE_ROLE_DELETE_SHAPE_UNEXPECTED' using errcode = '55000';
  end if;
  v_definition := replace(
    v_definition,
    'delete from public.user_roles where user_id <> run_row.preserved_super_admin_id;',
    'delete from public.user_roles where public.adeio_system_reset_context_active() and user_id <> run_row.preserved_super_admin_id;'
  );

  select count(*) into v_delete_count
  from regexp_matches(v_definition, 'delete[[:space:]]+from[[:space:]]+public\.', 'gi');

  select count(*) into v_guarded_delete_count
  from regexp_matches(
    v_definition,
    'delete[[:space:]]+from[[:space:]]+public\.[^;]*public\.adeio_system_reset_context_active\(\)[^;]*;',
    'gi'
  );

  if v_delete_count <> 24 or v_guarded_delete_count <> v_delete_count then
    raise exception 'RESET_PURGE_DELETE_GUARD_CHECK_FAILED:%:%', v_delete_count, v_guarded_delete_count
      using errcode = '55000';
  end if;

  if v_definition ~* 'delete[[:space:]]+from[[:space:]]+public\.[a-z_]+[[:space:]]*;' then
    raise exception 'RESET_PURGE_UNFILTERED_DELETE_REMAINS' using errcode = '55000';
  end if;

  -- CREATE OR REPLACE preserves the existing function identity, owner, grants,
  -- security-definer status and search_path. No reset RPC is invoked here.
  execute v_definition;
end;
$$;
