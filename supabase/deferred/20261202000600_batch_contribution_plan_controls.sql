-- Reuse the existing per-plan permission check and business rules.
create function public.get_contribution_plan_controls_batch(p_plan_ids uuid[])
returns table (
  plan_id uuid,
  has_dues boolean,
  has_payments boolean,
  has_allocations boolean,
  can_edit_start boolean,
  can_delete boolean
)
language sql stable security invoker
set search_path = pg_catalog, public, auth, pg_temp
as $$
  select requested.id, controls.*
  from (
    select distinct ids.id
    from unnest(p_plan_ids) as ids(id)
    limit 50
  ) requested
  cross join lateral public.get_contribution_plan_controls(requested.id) controls;
$$;

revoke all on function public.get_contribution_plan_controls_batch(uuid[]) from public, anon;
grant execute on function public.get_contribution_plan_controls_batch(uuid[]) to authenticated;
