-- Preserve the two narrowly scoped deletion paths for immutable contribution
-- payments: the authorized full-system reset RPC and the existing
-- Super Admin member-permanent-deletion flow.
create or replace function public.prevent_contribution_payment_rewrite()
returns trigger
language plpgsql
set search_path = public, auth
as $$
begin
  if tg_op = 'DELETE'
     and public.adeio_system_reset_context_active() then
    return old;
  end if;

  if tg_op = 'DELETE'
     and auth.uid() is not null
     and public.is_super_admin()
     and current_setting('adeio.member_permanent_deletion_member_id', true) = old.member_id::text then
    return old;
  end if;

  raise exception 'Un paiement de cotisation ne peut pas être modifié ou supprimé hors de la suppression complète autorisée du membre.'
    using errcode = '55000';
end;
$$;
