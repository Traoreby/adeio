-- Run only on an independent fixture database after approval of migration 00600.
-- Requires 50 synthetic INR plans and a synthetic authorized plan manager.
-- psql -X -v ON_ERROR_STOP=1 -v manager_id=<fixture-uuid> -f <this-file>
\set ON_ERROR_STOP on
begin read only;
select set_config('request.jwt.claims',
  jsonb_build_object('sub', :'manager_id'::uuid, 'role', 'authenticated', 'aal', 'aal2')::text, true);
set local role authenticated;

do $$
declare
  all_ids uuid[];
  sample_ids uuid[];
  expected jsonb;
  actual jsonb;
  sample_size integer;
  old_start timestamptz;
  new_start timestamptz;
  old_elapsed interval;
begin
  select array_agg(p.id order by p.id) into all_ids
  from (select id from public.contribution_plans where currency_code = 'INR' order by id limit 50) p;
  if coalesce(cardinality(all_ids), 0) <> 50 then
    raise exception '50 synthetic INR plans visible to the fixture manager are required';
  end if;

  foreach sample_size in array array[1, 10, 50] loop
    sample_ids := all_ids[1:sample_size];
    old_start := clock_timestamp();
    select jsonb_agg(to_jsonb(c) || jsonb_build_object('plan_id', ids.id) order by ids.id)
      into expected
      from unnest(sample_ids) ids(id)
      cross join lateral public.get_contribution_plan_controls(ids.id) c;
    old_elapsed := clock_timestamp() - old_start;

    new_start := clock_timestamp();
    select jsonb_agg(to_jsonb(c) order by c.plan_id) into actual
      from public.get_contribution_plan_controls_batch(sample_ids) c;
    raise notice '% plans: old SQL %, batch SQL % (excludes network)',
      sample_size, old_elapsed, clock_timestamp() - new_start;

    if actual is distinct from expected or jsonb_array_length(actual) is distinct from sample_size then
      raise exception 'Different controls returned for % plans', sample_size;
    end if;
  end loop;
end
$$;
rollback;
