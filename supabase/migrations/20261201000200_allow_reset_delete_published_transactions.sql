-- Keep published financial transactions immutable for normal operations and
-- member deletion. Permit DELETE only inside the active, service-role reset RPC.
create or replace function public.prevent_published_transaction_rewrite()
returns trigger
language plpgsql
set search_path = pg_catalog, public, auth, pg_temp
as $$
begin
  if tg_op = 'DELETE' and public.adeio_system_reset_context_active() then
    return old;
  end if;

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
