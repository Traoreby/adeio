-- Make the existing 2027 INR dues selectable. Keep prior years unchanged.
insert into public.financial_years as fy (year, is_active)
values (2027, true)
on conflict (year) do update
set is_active = excluded.is_active,
    updated_at = now(),
    updated_by = auth.uid()
where not fy.is_active;
