-- Optional rollback of 2027 availability. Use only if 2027 was absent or
-- inactive before applying 00900. Preserve the reference and financial history.
update public.financial_years
set is_active = false,
    updated_at = now(),
    updated_by = auth.uid()
where year = 2027 and is_active;
