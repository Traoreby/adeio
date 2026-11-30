-- Fix the durable reset-run creation RPC. The previous body declared a local
-- variable named run_id and also queried system_reset_targets.run_id, which
-- PostgreSQL rejects as ambiguous inside PL/pgSQL (SQLSTATE 42702).
-- This changes only the function body; it does not create or alter any data.

create or replace function public.create_adeio_system_reset_run(
  p_actor_id uuid,
  p_inventory jsonb,
  p_auth_user_ids uuid[],
  p_storage_targets jsonb
)
returns uuid
language plpgsql security definer
set search_path = pg_catalog, public, auth, extensions, pg_temp
as $$
declare
  v_run_id uuid;
begin
  if auth.role() <> 'service_role' then
    raise exception 'SERVICE_ROLE_REQUIRED' using errcode = '42501';
  end if;
  if p_actor_id is null or p_inventory is null or jsonb_typeof(p_inventory) <> 'object'
     or p_storage_targets is null or jsonb_typeof(p_storage_targets) <> 'array' then
    raise exception 'RESET_INPUT_INVALID' using errcode = '22023';
  end if;
  if (select count(*) from public.user_roles where role = 'super_admin'::public.app_role) <> 1
     or not exists (
       select 1 from public.user_roles where user_id = p_actor_id and role = 'super_admin'::public.app_role
     ) then
    raise exception 'SOLE_SUPER_ADMIN_MISMATCH' using errcode = '42501';
  end if;

  insert into public.system_reset_runs (
    initiated_by, preserved_super_admin_id, status, phase, inventory
  ) values (
    p_actor_id, p_actor_id, 'running', 'database_pending', p_inventory
  ) returning id into v_run_id;

  insert into public.system_reset_targets (run_id, target_type, auth_user_id)
  select v_run_id, 'auth_user', auth_target.target_id
  from unnest(coalesce(p_auth_user_ids, array[]::uuid[])) as auth_target(target_id)
  where auth_target.target_id <> p_actor_id
  on conflict do nothing;

  insert into public.system_reset_targets (run_id, target_type, bucket_id, object_name)
  select v_run_id, 'storage_object', storage_target.bucket_id, storage_target.object_name
  from jsonb_to_recordset(p_storage_targets) as storage_target(bucket_id text, object_name text)
  where storage_target.bucket_id in ('member-photos', 'financial-attachments', 'financial-reports')
    and storage_target.bucket_id <> 'official-documents'
    and storage_target.object_name is not null
    and storage_target.object_name <> ''
    and left(storage_target.object_name, 1) <> '/'
    and not (storage_target.object_name ~ '(^|/)\.\.(/|$)')
  on conflict do nothing;

  if (
    select count(*)
    from public.system_reset_targets as reset_target
    where reset_target.run_id = v_run_id
      and reset_target.target_type = 'storage_object'
  ) <> jsonb_array_length(p_storage_targets) then
    raise exception 'RESET_STORAGE_MANIFEST_INVALID' using errcode = '22023';
  end if;

  return v_run_id;
end;
$$;
