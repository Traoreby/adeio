-- Store technical failure details in the durable reset journal.
alter table public.system_reset_runs
  add column if not exists error_detail text;

alter table public.system_reset_targets
  add column if not exists error_detail text;
